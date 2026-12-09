import Foundation
import simd
import SliceKit

/// Per-axis machine limits the time estimate plans against. Components are X, Y, Z, E.
struct MotionLimits {
    /// Fastest each axis may move (mm/s).
    var maxFeed: SIMD4<Float>
    /// Hardest each axis may accelerate (mm/s²).
    var maxAccel: SIMD4<Float>
    /// Marlin "classic jerk": the largest instantaneous speed change each axis accepts (mm/s).
    var jerk: SIMD4<Float>
    /// Acceleration of extruder-only moves (retract, unretract), mm/s².
    var retractAccel: Float
    /// Set for Klipper, which has no jerk: corners are taken at a speed derived from this
    /// "square corner velocity" (mm/s) and every sequence starts and ends at rest.
    var squareCornerVelocity: Float?

    init(maxFeed: SIMD4<Float>, maxAccel: SIMD4<Float>, jerk: SIMD4<Float>, retractAccel: Float,
         squareCornerVelocity: Float? = nil) {
        self.maxFeed = maxFeed
        self.maxAccel = maxAccel
        self.jerk = jerk
        self.retractAccel = retractAccel
        self.squareCornerVelocity = squareCornerVelocity
    }

    /// Klipper's stock values (Config Reference, `[printer]` and `[extruder]`): `square_corner_velocity: 5.0`,
    /// `minimum_cruise_ratio: 0.5`, `instantaneous_corner_velocity: 1.0`. A printer.cfg may change them;
    /// a printer profile does not carry them.
    static let klipperSquareCornerVelocity: Float = 5
    static let klipperMinimumCruiseRatio: Float = 0.5
    static let klipperExtruderCornerVelocity: Float = 1

    /// Every limit comes from the printer profile, which takes them from the vendor's slicer profile
    /// (see `Printers.swift`). On a Klipper machine the firmware reads its Z and extruder limits from
    /// printer.cfg instead (`max_z_velocity`, `max_z_accel`, `max_extrude_only_velocity`,
    /// `max_extrude_only_accel`); the profile's values stand in for those.
    init(printer pr: PrinterProfile) {
        let xy = Float(Swift.max(1, Swift.max(pr.maxPrintSpeed, pr.maxTravelSpeed)))
        let a = Float(Swift.max(50, pr.maxAcceleration))
        let j = Float(Swift.max(0.1, pr.jerk))
        maxFeed = SIMD4(xy, xy, Float(Swift.max(0.1, pr.maxZSpeed)), Float(Swift.max(0.1, pr.maxExtruderSpeed)))
        maxAccel = SIMD4(a, a, Float(Swift.max(1, pr.maxZAcceleration)), Float(Swift.max(1, pr.maxExtruderAcceleration)))
        jerk = SIMD4(j, j, Float(Swift.max(0.01, pr.zJerk)), Float(Swift.max(0.01, pr.eJerk)))
        retractAccel = Float(Swift.max(1, pr.maxRetractAcceleration))
        squareCornerVelocity = pr.flavor == .klipper ? Self.klipperSquareCornerVelocity : nil
    }
}

/// One straight move for the planner: signed axis travel (X, Y, Z, E in mm), requested speed and acceleration.
struct MotionBlock {
    var delta: SIMD4<Float>
    /// Requested speed, mm/s.
    var feed: Float
    /// The acceleration in force for the move (the last `M204` / `SET_VELOCITY_LIMIT ACCEL`), mm/s².
    /// Marlin runs extruder-only moves at the retract acceleration instead; Klipper still reads this
    /// value for them (it bounds how fast they may peak).
    var accel: Float
}

/// Time model of a Marlin-style motion planner, the same one PrusaSlicer's estimate re-implements:
/// every move is a trapezoid (accelerate, cruise, brake) under per-axis speed and acceleration limits,
/// and the speed carried through a junction is bounded per axis by the firmware's jerk setting.
enum MotionPlanner {
    /// Seconds each block takes, written to `durations` (resized to `blocks.count`). Returns the total.
    /// The sequence starts and ends at the jerk speed, as firmware does with an empty queue.
    @discardableResult
    static func plan(_ blocks: [MotionBlock], limits: MotionLimits, durations: inout [Float]) -> Double {
        let n = blocks.count
        if durations.count != n { durations = [Float](repeating: 0, count: n) }
        guard n > 0 else { return 0 }
        if let scv = limits.squareCornerVelocity {
            return planKlipper(blocks, limits: limits, squareCornerVelocity: scv, durations: &durations)
        }
        var dist = [Float](repeating: 0, count: n)
        var cruise = [Float](repeating: 0, count: n)
        var acc = [Float](repeating: 0, count: n)
        var safe = [Float](repeating: 0, count: n)
        // entry[i]: speed at the start of block i. Blocks without movement are skipped by index chaining.
        var entry = [Float](repeating: 0, count: n)
        var prevIndex = -1
        var prevAxis = SIMD4<Float>.zero   // signed axis speeds of the previous moving block at cruise
        var prevCruise: Float = 0
        var prevSafe: Float = 0
        for i in 0..<n {
            let b = blocks[i]
            let d = b.delta
            let xyz = (d.x * d.x + d.y * d.y + d.z * d.z).squareRoot()
            let extruderOnly = xyz <= 1e-6
            let l = extruderOnly ? abs(d.w) : xyz
            guard l > 1e-6 else { continue }
            dist[i] = l
            let unit = d / l
            let mag = simd_abs(unit)
            // Speed: the requested feedrate, scaled down until no axis exceeds its limit.
            var v = Swift.max(0.01, b.feed)
            var a = extruderOnly ? limits.retractAccel : Swift.max(1, b.accel)
            for k in 0..<4 where mag[k] > 1e-6 {
                if v * mag[k] > limits.maxFeed[k] { v = limits.maxFeed[k] / mag[k] }
                if a * mag[k] > limits.maxAccel[k] { a = limits.maxAccel[k] / mag[k] }
            }
            cruise[i] = v
            acc[i] = a
            let axis = unit * v
            // The speed this block may start from or stop at with no help from its neighbours.
            var s = v
            for k in 0..<4 where abs(axis[k]) > limits.jerk[k] { s = Swift.min(s, limits.jerk[k]) }
            safe[i] = s
            var vj = s
            if prevIndex >= 0, prevCruise > 1e-4 {
                // Classic jerk: carry the slower of the two speeds through the junction, then scale it
                // until no axis changes speed by more than its jerk. An axis that reverses or starts
                // from rest counts its larger speed, not the sum.
                let prevFaster = prevCruise > v
                let ratio = prevFaster ? v / prevCruise : prevCruise / v
                vj = prevFaster ? v : prevCruise
                var factor: Float = 1
                var limited = false
                for k in 0..<4 {
                    var vExit = prevAxis[k], vEntry = axis[k]
                    // Firmware scales only the outgoing speed here; the incoming move counts at full speed.
                    if prevFaster { vExit *= ratio }
                    if limited { vExit *= factor; vEntry *= factor }
                    let change: Float
                    if vExit > vEntry {
                        change = (vEntry > 0 || vExit < 0) ? vExit - vEntry : Swift.max(vExit, -vEntry)
                    } else {
                        change = (vEntry < 0 || vExit > 0) ? vEntry - vExit : Swift.max(-vExit, vEntry)
                    }
                    if change > limits.jerk[k] {
                        factor *= limits.jerk[k] / change
                        limited = true
                    }
                }
                if limited { vj *= factor }
                // Slower than a standing start on both sides: the machine stops and starts again anyway.
                let threshold = vj * 0.99
                if prevSafe > threshold && s > threshold { vj = s }
            }
            entry[i] = vj
            prevIndex = i
            prevAxis = axis
            prevCruise = v
            prevSafe = s
        }
        guard prevIndex >= 0 else {
            for i in 0..<n { durations[i] = 0 }
            return 0
        }
        // Look-ahead. A junction can be no faster than the block before it can accelerate to, nor than
        // the block after it can brake from; the last block ends at its standing-stop speed.
        var last = -1
        for i in 0..<n where dist[i] > 0 {
            if last >= 0 {
                entry[i] = Swift.min(entry[i], (entry[last] * entry[last] + 2 * acc[last] * dist[last]).squareRoot())
            }
            last = i
        }
        var exitSpeed = safe[prevIndex]
        var total = 0.0
        for i in stride(from: n - 1, through: 0, by: -1) {
            let l = dist[i]
            guard l > 0 else {
                durations[i] = 0
                continue
            }
            let a = acc[i], v = cruise[i]
            let v1 = Swift.min(exitSpeed, v)
            let v0 = Swift.min(entry[i], v, (v1 * v1 + 2 * a * l).squareRoot())
            entry[i] = v0
            let da = (v * v - v0 * v0) / (2 * a), dd = (v * v - v1 * v1) / (2 * a)
            var t: Float
            if da + dd <= l {
                t = (v - v0) / a + (v - v1) / a + (l - da - dd) / v
            } else {
                // Too short to reach the requested speed: accelerate to a peak, then brake.
                let vp = Swift.max(Swift.max(v0, v1), ((2 * a * l + v0 * v0 + v1 * v1) / 2).squareRoot())
                t = (vp - v0) / a + (vp - v1) / a
                if t <= 0 { t = 2 * l / Swift.max(0.01, v0 + v1) }
            }
            durations[i] = t
            total += Double(t)
            exitSpeed = v0
        }
        return total
    }

    /// Klipper's look-ahead, following `klippy/toolhead.py` (`Move.__init__`, `limit_speed`, `calc_junction`,
    /// `set_junction`, `LookAheadQueue.flush`), `kinematics/extruder.py` (`check_move`, `calc_junction`) and
    /// the Z limit of `kinematics/cartesian.py` / `corexy.py` (`check_move`) statement by statement.
    /// Speeds are tracked squared, as Klipper does. `MotionBlock.accel` is the toolhead's `max_accel` in
    /// force for the move (the last `SET_VELOCITY_LIMIT ACCEL`), for extruder-only moves too.
    /// The whole sequence is one look-ahead queue that starts and ends at rest.
    private static func planKlipper(_ blocks: [MotionBlock], limits: MotionLimits, squareCornerVelocity scv: Float,
                                    durations: inout [Float]) -> Double {
        let n = blocks.count
        let cruiseRatio = 1 - MotionLimits.klipperMinimumCruiseRatio
        let cornerE = MotionLimits.klipperExtruderCornerVelocity
        // junction_deviation · max_accel = square_corner_velocity² (√2 − 1).
        let jdMaxAccel = scv * scv * (Float(2).squareRoot() - 1)
        let maxVelocity = Swift.max(limits.maxFeed.x, limits.maxFeed.y)
        let maxToolAccel = Swift.max(limits.maxAccel.x, limits.maxAccel.y)
        // max_extrude_only_accel: the profile has a retraction and an extruder-axis figure; neither may be exceeded.
        let extruderAccel = Swift.min(limits.retractAccel, limits.maxAccel.w)
        var dist = [Float](repeating: 0, count: n)
        var acc = [Float](repeating: 0, count: n)
        var maxCruise2 = [Float](repeating: 0, count: n)
        var delta2 = [Float](repeating: 0, count: n)        // delta_v2
        var mcrDelta2 = [Float](repeating: 0, count: n)     // mcr_delta_v2
        var maxStart2 = [Float](repeating: 0, count: n)     // max_start_v2
        var maxMcrStart2 = [Float](repeating: 0, count: n)  // max_mcr_start_v2
        var jdAccel = [Float](repeating: 0, count: n)       // junction_deviation · accel
        var prev = -1
        var prevUnit = SIMD4<Float>.zero
        var prevKinematic = false
        for i in 0..<n {
            let b = blocks[i]
            let d = b.delta
            let xyz = (d.x * d.x + d.y * d.y + d.z * d.z).squareRoot()
            let kinematic = xyz > 1e-6
            let l = kinematic ? xyz : abs(d.w)
            guard l > 1e-6 else { continue }
            dist[i] = l
            let unit = d / l
            // Move.__init__
            let toolAccel = Swift.min(Swift.max(1, b.accel), maxToolAccel)
            let feed = Swift.max(0.01, b.feed)
            var a = kinematic ? toolAccel : 99999999.9
            var cruise2 = kinematic ? Swift.min(feed, maxVelocity) : feed
            cruise2 *= cruise2
            var d2 = 2 * l * a
            var mcr2 = 2 * l * toolAccel * cruiseRatio
            // Move.limit_speed
            func limitSpeed(_ speed: Float, _ accel: Float) {
                if speed * speed < cruise2 { cruise2 = speed * speed }
                a = Swift.min(a, accel)
                d2 = 2 * l * a
                mcr2 = Swift.min(mcr2, d2)
            }
            // Kinematics check_move: a move with Z travel keeps its Z component inside the Z limits.
            if kinematic, abs(d.z) > 1e-6 {
                let zRatio = l / abs(d.z)
                limitSpeed(limits.maxFeed.z * zRatio, limits.maxAccel.z * zRatio)
            }
            // Extruder check_move: a move without XY travel, or one that retracts, keeps to the extruder's limits.
            if abs(d.w) > 1e-9, (abs(d.x) <= 1e-6 && abs(d.y) <= 1e-6) || unit.w < 0 {
                let inv = 1 / abs(unit.w)
                limitSpeed(limits.maxFeed.w * inv, extruderAccel * inv)
            }
            acc[i] = a
            maxCruise2[i] = cruise2
            delta2[i] = d2
            mcrDelta2[i] = mcr2
            jdAccel[i] = jdMaxAccel / toolAccel * a
            // Move.calc_junction, against the move queued just before this one.
            if prev >= 0, kinematic, prevKinematic {
                let diffE = unit.w - prevUnit.w
                let extruder2 = diffE != 0 ? (cornerE / abs(diffE)) * (cornerE / abs(diffE)) : cruise2
                var start2 = Swift.min(cruise2, maxCruise2[prev], maxStart2[prev] + delta2[prev], extruder2)
                let cosTheta = -(unit.x * prevUnit.x + unit.y * prevUnit.y + unit.z * prevUnit.z)
                let sinHalf = Swift.max(0.5 * (1 - cosTheta), 0).squareRoot()
                let cosHalf = Swift.max(0.5 * (1 + cosTheta), 0).squareRoot()
                let oneMinusSin = 1 - sinHalf
                if oneMinusSin > 0, cosHalf > 0 {
                    let r = sinHalf / oneMinusSin
                    let quarterTan = 0.25 * sinHalf / cosHalf
                    start2 = Swift.min(start2, Swift.min(r * jdAccel[i], r * jdAccel[prev]),
                                       Swift.min(d2 * quarterTan, delta2[prev] * quarterTan))
                }
                maxStart2[i] = start2
                maxMcrStart2[i] = Swift.min(start2, maxMcrStart2[prev] + mcrDelta2[prev])
            }
            prev = i
            prevUnit = unit
            prevKinematic = kinematic
        }
        // LookAheadQueue.flush: last move first, assuming a full stop after it. A move that only brakes
        // learns its cruise speed in the forward pass, from the move before it.
        var start2s = [Float](repeating: 0, count: n)
        var cruise2s = [Float](repeating: -1, count: n)
        var end2s = [Float](repeating: 0, count: n)
        var nextStart2: Float = 0, nextMcrStart2: Float = 0, peakCruise2: Float = 0
        var pending = 0
        for i in stride(from: n - 1, through: 0, by: -1) where dist[i] > 0 {
            let reachableStart2 = nextStart2 + delta2[i]
            let start2 = Swift.min(maxStart2[i], reachableStart2)
            pending += 1
            let reachMcrStart2 = nextMcrStart2 + mcrDelta2[i]
            let mcrStart2 = Swift.min(maxMcrStart2[i], reachMcrStart2)
            if mcrStart2 < reachMcrStart2 {
                // This move can accelerate.
                if mcrStart2 + mcrDelta2[i] > nextMcrStart2 || pending > 1 {
                    // It can also brake, or it is a full-acceleration move followed by full-braking ones.
                    peakCruise2 = (mcrStart2 + reachMcrStart2) * 0.5
                }
                cruise2s[i] = Swift.min((start2 + reachableStart2) * 0.5, maxCruise2[i], peakCruise2)
                pending = 0
            }
            start2s[i] = start2
            end2s[i] = nextStart2
            nextStart2 = start2
            nextMcrStart2 = mcrStart2
        }
        var total = 0.0
        var prevCruise2: Float = 0
        for i in 0..<n {
            guard dist[i] > 0 else {
                durations[i] = 0
                continue
            }
            var cruise2 = cruise2s[i]
            if cruise2 < 0 { cruise2 = Swift.min(prevCruise2, start2s[i]) }
            prevCruise2 = cruise2
            // Move.set_junction
            let start2 = Swift.min(start2s[i], cruise2), end2 = Swift.min(end2s[i], cruise2)
            let half = 0.5 / acc[i]
            let accelD = (cruise2 - start2) * half, decelD = (cruise2 - end2) * half
            let cruiseD = dist[i] - accelD - decelD
            let vs = start2.squareRoot(), vc = cruise2.squareRoot(), ve = end2.squareRoot()
            var t: Float = 0
            if accelD > 0 { t += accelD / ((vs + vc) * 0.5) }
            if cruiseD > 0, vc > 0 { t += cruiseD / vc }
            if decelD > 0 { t += decelD / ((ve + vc) * 0.5) }
            durations[i] = t
            total += Double(t)
        }
        return total
    }
}

/// Times G-code text with the motion planner, the way firmware would run it: the hand-written start
/// and end sequences of a printer profile, or a whole file from another slicer.
///
/// Counted: `G0`/`G1` moves (and `G2`/`G3` as their chord) and `G4` dwells. Tracked without taking
/// time: `G90`/`G91`, `M82`/`M83`, `G92`, `M220`, the acceleration and limit commands (`M201`, `M203`,
/// `M204`, `M205`, `SET_VELOCITY_LIMIT`). Not counted: heating, homing (`G28`, which leaves the homed
/// axes at 0), bed levelling and anything a macro does; the machine is taken to stand still across them.
struct GCodeMotion {
    var limits: MotionLimits
    /// Head position in G-code coordinates. Before homing it is taken to be the origin.
    var position = SIMD3<Float>(0, 0, 0)
    var feed: Float = 25   // Marlin's power-on feedrate, 1500 mm/min
    var feedFactor: Float = 1
    var printAccel: Float
    var travelAccel: Float
    /// Ceilings a slicer applies to `M204` values (PrusaSlicer: `machine_max_acceleration_extruding` / `_travel`).
    var maxPrintAccel = Float.infinity
    var maxTravelAccel = Float.infinity
    var relativeXYZ = false
    /// Set by `M82` / `M83`; until then the extruder follows `G90` / `G91`.
    var relativeE: Bool? = nil
    /// Seconds so far, dwells included. Complete once `finish()` has run.
    private(set) var seconds = 0.0
    private(set) var dwellSeconds = 0.0
    private(set) var moveCount = 0
    private var eAbs: Float = 0
    private var pending: [MotionBlock] = []

    typealias Word = (letter: UInt8, value: Float?)

    init(limits: MotionLimits, accel: Float) {
        self.limits = limits
        printAccel = accel
        travelAccel = accel
    }

    /// Seconds the given G-code takes from a standing start to a standing stop.
    static func seconds(of text: String, limits: MotionLimits, accel: Float,
                        configure: (inout GCodeMotion) -> Void = { _ in }) -> Double {
        var m = GCodeMotion(limits: limits, accel: accel)
        configure(&m)
        m.run(text)
        return m.finish()
    }

    /// Plans the moves read so far as one sequence that ends at rest.
    @discardableResult
    mutating func finish() -> Double {
        if !pending.isEmpty {
            var durations: [Float] = []
            seconds += MotionPlanner.plan(pending, limits: limits, durations: &durations)
            pending.removeAll(keepingCapacity: true)
        }
        return seconds
    }

    mutating func run(_ text: String) {
        let bytes = Array(text.utf8)
        var words: [Word] = []
        let n = bytes.count
        var i = 0
        while i < n {
            var end = i
            while end < n, bytes[end] != 10, bytes[end] != 13 { end += 1 }
            var stop = i
            while stop < end, bytes[stop] != 59 { stop += 1 }   // ';' starts a comment
            if stop > i { line(bytes, i, stop, &words) }
            i = end + 1
        }
    }

    private static func upper(_ c: UInt8) -> UInt8 { c >= 97 && c <= 122 ? c - 32 : c }
    private static func isLetter(_ c: UInt8) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) }
    private static func isDigit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }
    private static func isNumberByte(_ c: UInt8) -> Bool { isDigit(c) || c == 46 || c == 45 || c == 43 }

    private static func number(_ bytes: [UInt8], _ from: Int, _ to: Int) -> Float? {
        guard to > from else { return nil }
        return Float(String(decoding: bytes[from..<to], as: UTF8.self))
    }

    private mutating func line(_ bytes: [UInt8], _ from: Int, _ n: Int, _ words: inout [Word]) {
        var i = from
        while i < n, bytes[i] == 32 || bytes[i] == 9 { i += 1 }
        guard i < n else { return }
        // Optional line number: N123
        if Self.upper(bytes[i]) == 78, i + 1 < n, Self.isDigit(bytes[i + 1]) {
            i += 1
            while i < n, Self.isNumberByte(bytes[i]) { i += 1 }
            while i < n, bytes[i] == 32 || bytes[i] == 9 { i += 1 }
            guard i < n else { return }
        }
        let letter = Self.upper(bytes[i])
        let classic = (letter == 71 || letter == 77 || letter == 84) && i + 1 < n && Self.isDigit(bytes[i + 1])
        if !classic {
            // An extended command or macro: NAME KEY=VALUE ...
            var e = i
            while e < n, bytes[e] != 32, bytes[e] != 9 { e += 1 }
            let name = String(decoding: bytes[i..<e], as: UTF8.self).uppercased()
            extended(name, String(decoding: bytes[e..<n], as: UTF8.self))
            return
        }
        var c = i + 1
        while c < n, Self.isDigit(bytes[c]) { c += 1 }
        let code = Int(Self.number(bytes, i + 1, c) ?? -1)
        // Sub-code (M862.3): skipped.
        if c < n, bytes[c] == 46 {
            c += 1
            while c < n, Self.isDigit(bytes[c]) { c += 1 }
        }
        words.removeAll(keepingCapacity: true)
        while c < n {
            let b = bytes[c]
            if b == 34 {   // quoted text
                c += 1
                while c < n, bytes[c] != 34 { c += 1 }
                c += 1
            } else if b == 42 {   // checksum
                break
            } else if Self.isLetter(b) {
                var e = c + 1
                while e < n, Self.isNumberByte(bytes[e]) { e += 1 }
                words.append((Self.upper(b), Self.number(bytes, c + 1, e)))
                c = e
            } else {
                c += 1
            }
        }
        switch letter {
        case 71: gCommand(code, words)
        case 77: mCommand(code, words)
        default: break   // T<n>: a tool change takes no modelled time here
        }
    }

    private mutating func gCommand(_ code: Int, _ words: [Word]) {
        switch code {
        case 0, 1, 2, 3:
            var target = position
            var de: Float = 0
            let relE = relativeE ?? relativeXYZ
            for (c, value) in words {
                guard let v = value else { continue }
                switch c {
                case 88: target.x = relativeXYZ ? position.x + v : v
                case 89: target.y = relativeXYZ ? position.y + v : v
                case 90: target.z = relativeXYZ ? position.z + v : v
                case 69:
                    de = relE ? v : v - eAbs
                    eAbs = relE ? eAbs + v : v
                case 70: if v > 0 { feed = v / 60 }
                default: break
                }
            }
            let d = target - position
            let moving = simd_length(d) > 1e-6
            guard moving || abs(de) > 1e-6 else { return }
            // As PrusaSlicer classes them: a move with XYZ travel and no forward extrusion is a travel.
            let travel = moving && de <= 0
            let accel = travel ? Swift.min(travelAccel, maxTravelAccel) : Swift.min(printAccel, maxPrintAccel)
            pending.append(MotionBlock(delta: SIMD4(d.x, d.y, d.z, de), feed: feed * feedFactor, accel: accel))
            moveCount += 1
            position = target
        case 4:
            // Dwell: the planner empties first. Marlin reads P as milliseconds and S as seconds (S wins).
            finish()
            var ms: Float = 0
            for (c, value) in words where c == 80 {
                if let v = value { ms = v }
            }
            for (c, value) in words where c == 83 {
                if let v = value { ms = v * 1000 }
            }
            if ms > 0 {
                seconds += Double(ms) / 1000
                dwellSeconds += Double(ms) / 1000
            }
        case 28:
            // Homing: not timed. The homed axes end at 0.
            finish()
            var named = false
            for (c, _) in words {
                switch c {
                case 88: position.x = 0; named = true
                case 89: position.y = 0; named = true
                case 90: position.z = 0; named = true
                default: break
                }
            }
            if !named { position = .zero }
        case 90: relativeXYZ = false
        case 91: relativeXYZ = true
        case 92:
            var any = false
            for (c, value) in words {
                guard let v = value else { continue }
                switch c {
                case 88: position.x = v; any = true
                case 89: position.y = v; any = true
                case 90: position.z = v; any = true
                case 69: eAbs = v; any = true
                default: break
                }
            }
            if !any {
                position = .zero
                eAbs = 0
            }
        case 10, 11, 20, 21:
            break
        default:
            // Bed levelling and other probing (G29, G80, G33, G34, …): not timed.
            finish()
        }
    }

    private mutating func mCommand(_ code: Int, _ words: [Word]) {
        // A limit that changes applies to the moves after it: the ones read so far are planned first.
        func axes(_ current: SIMD4<Float>) -> SIMD4<Float> {
            var target = current
            for (c, value) in words {
                guard let v = value, v > 0 else { continue }
                switch c {
                case 88: target.x = v
                case 89: target.y = v
                case 90: target.z = v
                case 69: target.w = v
                default: break
                }
            }
            return target
        }
        func setRetractAccel(_ v: Float) {
            if v != limits.retractAccel { finish() }
            limits.retractAccel = v
        }
        switch code {
        case 82: relativeE = false
        case 83: relativeE = true
        case 201:
            let v = axes(limits.maxAccel)
            if v != limits.maxAccel { finish() }
            limits.maxAccel = v
        case 203:
            let v = axes(limits.maxFeed)
            if v != limits.maxFeed { finish() }
            limits.maxFeed = v
        case 205:
            let v = axes(limits.jerk)
            if v != limits.jerk { finish() }
            limits.jerk = v
        case 204:
            // Legacy Marlin form, as Prusa firmware reads it: S = print and travel, and then T = retract.
            // Without S: P = print, T = travel, R = retract.
            var hasS = false
            for (c, value) in words where c == 83 {
                guard let v = value, v > 0 else { continue }
                hasS = true
                printAccel = v
                travelAccel = v
            }
            for (c, value) in words {
                guard let v = value, v > 0 else { continue }
                switch c {
                case 84: if hasS { setRetractAccel(v) } else { travelAccel = v }
                case 80: printAccel = v
                case 82: setRetractAccel(v)
                default: break
                }
            }
        case 220:
            for (c, value) in words where c == 83 {
                if let v = value, v > 0 { feedFactor = v / 100 }
            }
        case 0, 1, 25, 109, 116, 190, 191, 226, 400, 600, 601, 701, 702:
            // Waits for a temperature, for the user or for the queue to empty: the machine stands still.
            finish()
        default:
            break
        }
    }

    private mutating func extended(_ name: String, _ rest: String) {
        switch name {
        case "SET_VELOCITY_LIMIT":
            for part in rest.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                let kv = part.split(separator: "=", maxSplits: 1)
                guard kv.count == 2, let v = Float(kv[1]), v > 0 else { continue }
                switch kv[0].uppercased() {
                case "ACCEL":
                    printAccel = v
                    travelAccel = v
                case "VELOCITY":
                    if v != limits.maxFeed.x || v != limits.maxFeed.y { finish() }
                    limits.maxFeed.x = v
                    limits.maxFeed.y = v
                case "SQUARE_CORNER_VELOCITY":
                    if let scv = limits.squareCornerVelocity, scv != v {
                        finish()
                        limits.squareCornerVelocity = v
                    }
                default: break
                }
            }
        case "SET_PRESSURE_ADVANCE", "SET_RETRACTION", "SET_FAN_SPEED", "SET_HEATER_TEMPERATURE", "SET_GCODE_VARIABLE",
             "SET_INPUT_SHAPER", "SET_DISPLAY_TEXT", "SET_PRINT_STATS_INFO", "RESPOND", "TIMELAPSE_TAKE_FRAME",
             "EXCLUDE_OBJECT_DEFINE", "EXCLUDE_OBJECT_START", "EXCLUDE_OBJECT_END":
            break
        default:
            // A macro may heat, home, probe or move: none of that is known here, so the machine is taken to stop.
            finish()
        }
    }
}
