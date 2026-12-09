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

    /// Z and E jerk are not part of a printer profile. 0.4 and 4.5 mm/s are the Original Prusa MK3S machine
    /// limits (`M205 Z0.40 E4.50` in Prusa's profile); Marlin's stock defaults (0.3 and 5.0) sit either side.
    static let zJerk: Float = 0.4
    static let eJerk: Float = 4.5
    /// Extruder limits not carried by a profile: Prusa's MK3S values (`M203 E120`, `M201 E5000`).
    static let eMaxFeed: Float = 120
    static let eMaxAccel: Float = 5000

    init(printer pr: PrinterProfile) {
        let xy = Float(Swift.max(1, Swift.max(pr.maxPrintSpeed, pr.maxTravelSpeed)))
        let a = Float(Swift.max(50, pr.maxAcceleration))
        let j = Float(Swift.max(1, pr.jerk))
        let retract = Float(Swift.max(100, pr.maxRetractAcceleration))
        maxFeed = SIMD4(xy, xy, Float(Swift.max(1, pr.maxZSpeed)), Swift.max(Self.eMaxFeed, Float(Swift.max(pr.retractSpeed, pr.deretractSpeed))))
        maxAccel = SIMD4(a, a, Float(Swift.max(20, pr.maxZAcceleration)), Swift.max(Self.eMaxAccel, retract))
        jerk = SIMD4(j, j, Self.zJerk, Self.eJerk)
        retractAccel = retract
        squareCornerVelocity = pr.flavor == .klipper ? Self.klipperSquareCornerVelocity : nil
    }
}

/// One straight move for the planner: signed axis travel (X, Y, Z, E in mm), requested speed and acceleration.
struct MotionBlock {
    var delta: SIMD4<Float>
    /// Requested speed, mm/s.
    var feed: Float
    /// Requested acceleration for a move with XYZ travel, mm/s². Extruder-only moves use the retract acceleration.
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

    /// Klipper's look-ahead (`toolhead.py`): junction speed from the square corner velocity
    /// ("junction deviation"), a full stop at a reversal and around extruder-only moves, and
    /// `minimum_cruise_ratio`, which keeps a move from peaking so high that it would have to brake
    /// straight away. Speeds are tracked squared, as Klipper does.
    private static func planKlipper(_ blocks: [MotionBlock], limits: MotionLimits, squareCornerVelocity scv: Float,
                                    durations: inout [Float]) -> Double {
        let n = blocks.count
        let decelRatio = 1 - MotionLimits.klipperMinimumCruiseRatio
        let cornerE = MotionLimits.klipperExtruderCornerVelocity
        // R_jd · junction_deviation · accel, with junction_deviation = scv² (√2 − 1) / accel.
        let jdAccel = scv * scv * (Float(2).squareRoot() - 1)
        var dist = [Float](repeating: 0, count: n)
        var acc = [Float](repeating: 0, count: n)
        var maxCruise2 = [Float](repeating: 0, count: n)
        var delta2 = [Float](repeating: 0, count: n)
        var smoothDelta2 = [Float](repeating: 0, count: n)
        var maxStart2 = [Float](repeating: 0, count: n)
        var maxSmoothed2 = [Float](repeating: 0, count: n)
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
            var v = Swift.max(0.01, b.feed)
            var a = Swift.max(1, b.accel)
            var smoothAccel = a * decelRatio
            if kinematic {
                v = Swift.min(v, Swift.max(limits.maxFeed.x, limits.maxFeed.y))
                a = Swift.min(a, Swift.max(limits.maxAccel.x, limits.maxAccel.y))
                smoothAccel = a * decelRatio
                if abs(unit.z) > 1e-6 {
                    v = Swift.min(v, limits.maxFeed.z / abs(unit.z))
                    a = Swift.min(a, limits.maxAccel.z / abs(unit.z))
                }
            } else {
                v = Swift.min(v, limits.maxFeed.w)
                a = limits.retractAccel
            }
            acc[i] = a
            maxCruise2[i] = v * v
            delta2[i] = 2 * l * a
            smoothDelta2[i] = Swift.min(2 * l * smoothAccel, delta2[i])
            if prev >= 0, kinematic, prevKinematic {
                let cosTheta = -(unit.x * prevUnit.x + unit.y * prevUnit.y + unit.z * prevUnit.z)
                if cosTheta <= 0.999999 {
                    let c = Swift.max(cosTheta, -0.999999)
                    let sinHalf = (0.5 * (1 - c)).squareRoot()
                    let r = sinHalf / (1 - sinHalf)
                    let tanHalf = sinHalf / (0.5 * (1 + c)).squareRoot()
                    var start2 = Swift.min(r * jdAccel, 0.5 * l * tanHalf * a, 0.5 * dist[prev] * tanHalf * acc[prev])
                    let diffE = abs(unit.w - prevUnit.w)
                    if diffE > 1e-9 { start2 = Swift.min(start2, (cornerE / diffE) * (cornerE / diffE)) }
                    start2 = Swift.min(start2, maxCruise2[i], maxCruise2[prev], maxStart2[prev] + delta2[prev])
                    maxStart2[i] = start2
                    maxSmoothed2[i] = Swift.min(start2, maxSmoothed2[prev] + smoothDelta2[prev])
                }
            }
            prev = i
            prevUnit = unit
            prevKinematic = kinematic
        }
        var total = 0.0
        func set(_ i: Int, _ start2: Float, _ cruise2: Float, _ end2: Float) {
            let half = 0.5 / acc[i]
            let accelD = Swift.max(0, (cruise2 - start2) * half), decelD = Swift.max(0, (cruise2 - end2) * half)
            let cruiseD = Swift.max(0, dist[i] - accelD - decelD)
            let vs = start2.squareRoot(), vc = cruise2.squareRoot(), ve = end2.squareRoot()
            var t: Float = 0
            if accelD > 0 { t += accelD / ((vs + vc) * 0.5) }
            if cruiseD > 0, vc > 0 { t += cruiseD / vc }
            if decelD > 0 { t += decelD / ((ve + vc) * 0.5) }
            durations[i] = t
            total += Double(t)
        }
        // Last move first, assuming a full stop after it.
        var delayed: [(index: Int, start2: Float, end2: Float)] = []
        var nextEnd2: Float = 0, nextSmoothed2: Float = 0, peakCruise2: Float = 0
        for i in stride(from: n - 1, through: 0, by: -1) {
            guard dist[i] > 0 else {
                durations[i] = 0
                continue
            }
            let reachableStart2 = nextEnd2 + delta2[i]
            let start2 = Swift.min(maxStart2[i], reachableStart2)
            let reachableSmoothed2 = nextSmoothed2 + smoothDelta2[i]
            let smoothed2 = Swift.min(maxSmoothed2[i], reachableSmoothed2)
            if smoothed2 < reachableSmoothed2 {
                // This move can accelerate.
                if smoothed2 + smoothDelta2[i] > nextSmoothed2 || !delayed.isEmpty {
                    // It can also brake, or it is a full-acceleration move after full-braking ones.
                    peakCruise2 = Swift.min(maxCruise2[i], (smoothed2 + reachableSmoothed2) * 0.5)
                    if !delayed.isEmpty {
                        var mc2 = peakCruise2
                        for m in delayed.reversed() {
                            mc2 = Swift.min(mc2, m.start2)
                            set(m.index, Swift.min(m.start2, mc2), mc2, Swift.min(m.end2, mc2))
                        }
                        delayed.removeAll(keepingCapacity: true)
                    }
                }
                let cruise2 = Swift.min((start2 + reachableStart2) * 0.5, maxCruise2[i], peakCruise2)
                set(i, Swift.min(start2, cruise2), cruise2, Swift.min(nextEnd2, cruise2))
            } else {
                // Pure braking: its cruise speed is known once the peak before it is.
                delayed.append((i, start2, nextEnd2))
            }
            nextEnd2 = start2
            nextSmoothed2 = smoothed2
        }
        return total
    }
}
