import Foundation
import SliceKit

/// Finds runs of short extrusion segments that lie on a circle so the G-code writer can replace
/// them with a single `G2` / `G3` arc.
enum ArcFitter {
    /// An arc that replaces moves `first...last` of a layer.
    struct Span {
        /// Index of the last move the arc replaces (the arc starts where move `first - 1` ended).
        var last: Int
        /// Circle centre, bed coordinates (mm).
        var cx: Double
        var cy: Double
        var radius: Double
        /// `G2` when true, `G3` (counter-clockwise seen from above) when false.
        var clockwise: Bool
        /// Filament fed over the whole arc (sum of the replaced moves).
        var e: Double
    }

    /// Fewest segments worth turning into an arc.
    static let minSegments = 3
    /// Arcs never sweep more than this (radians): a full circle is split.
    static let maxSweep = 1.9 * Double.pi
    static let minRadius = 0.2
    static let maxRadius = 2000.0
    /// Longest window examined, to bound the cost per arc.
    static let maxSegments = 400

    /// Arcs for one layer, keyed by the index of the first move each one replaces.
    static func fit(layer: SlicedLayer, tolerance: Double) -> [Int: Span] {
        fit(moves: layer.moves, start: layer.start, tolerance: tolerance)
    }

    /// The same for a layer still being planned: `start` is where the head is before the first move.
    static func fit(moves: [ToolMove], start: Vec3, tolerance: Double) -> [Int: Span] {
        guard moves.count >= minSegments else { return [:] }
        let tol = Swift.max(0.001, tolerance)
        var out: [Int: Span] = [:]

        // Split the layer into runs of consecutive extrusion moves that share everything but position.
        var px = Double(start.x), py = Double(start.y), pz = Double(start.z)
        var runStart = -1                // index of the first move in the current run
        var pts: [Vec2] = []             // pts[0] = position before the run; pts[j] = end of move runStart + j - 1
        var ratio = 0.0                  // filament per mm of the run, for consistency

        func flush(upTo end: Int) {
            defer {
                runStart = -1
                pts.removeAll(keepingCapacity: true)
            }
            guard runStart >= 0, pts.count > minSegments else { return }
            fitRun(pts: pts, firstMove: runStart, moves: moves, tol: tol, into: &out)
        }

        for (i, m) in moves.enumerated() {
            let x = Double(m.x), y = Double(m.y), z = Double(m.z)
            let len = ((x - px) * (x - px) + (y - py) * (y - py)).squareRoot()
            let arcable = m.feature.isExtrusion && m.e > 0 && abs(z - pz) < 1e-6 && len > 1e-4
            if arcable {
                var joins = runStart >= 0
                if joins {
                    let f = moves[runStart]
                    joins = f.feature == m.feature && f.width == m.width && f.height == m.height
                        && f.feedrate == m.feedrate && f.tool == m.tool && f.fan == m.fan
                    // Same line cross-section: variable-width paths must stay as lines.
                    if joins, len > 0.05, ratio > 0, abs(Double(m.e) / len - ratio) > ratio * 0.03 { joins = false }
                }
                if !joins {
                    flush(upTo: i)
                    runStart = i
                    pts.append(Vec2(px, py))
                    ratio = len > 0.05 ? Double(m.e) / len : 0
                } else if ratio == 0, len > 0.05 {
                    ratio = Double(m.e) / len
                }
                pts.append(Vec2(x, y))
            } else {
                flush(upTo: i)
            }
            px = x
            py = y
            pz = z
        }
        flush(upTo: moves.count)
        return out
    }

    /// Greedy fit inside one run: grow each arc as far as it stays within tolerance.
    private static func fitRun(pts: [Vec2], firstMove: Int, moves: [ToolMove], tol: Double, into out: inout [Int: Span]) {
        let k = pts.count - 1            // segments in the run
        var s = 0
        while s + minSegments <= k {
            var best: (end: Int, c: Vec2, r: Double, cw: Bool)? = nil
            var e = s + minSegments
            let limit = Swift.min(k, s + maxSegments)
            while e <= limit {
                guard let (c, r) = circle(pts[s], pts[(s + e) / 2], pts[e]), r >= minRadius, r <= maxRadius,
                      let cw = check(pts, s, e, c, r, tol) else { break }
                best = (e, c, r, cw)
                e += 1
            }
            if let b = best {
                var sum = 0.0
                for j in (s + 1)...b.end { sum += Double(moves[firstMove + j - 1].e) }
                out[firstMove + s] = Span(last: firstMove + b.end - 1, cx: b.c.x, cy: b.c.y, radius: b.r, clockwise: b.cw, e: sum)
                s = b.end
            } else {
                s += 1
            }
        }
    }

    /// Circle through three points, or nil when they are (nearly) collinear.
    static func circle(_ a: Vec2, _ b: Vec2, _ c: Vec2) -> (Vec2, Double)? {
        let d = 2 * (a.x * (b.y - c.y) + b.x * (c.y - a.y) + c.x * (a.y - b.y))
        let scale = Swift.max(dist2(a, b), dist2(b, c), dist2(a, c))
        guard abs(d) > 1e-9 * Swift.max(1, scale) else { return nil }
        let a2 = a.x * a.x + a.y * a.y, b2 = b.x * b.x + b.y * b.y, c2 = c.x * c.x + c.y * c.y
        let ux = (a2 * (b.y - c.y) + b2 * (c.y - a.y) + c2 * (a.y - b.y)) / d
        let uy = (a2 * (c.x - b.x) + b2 * (a.x - c.x) + c2 * (b.x - a.x)) / d
        let centre = Vec2(ux, uy)
        return (centre, dist(centre, a))
    }

    /// Checks points `s...e` against the circle. Returns the direction (true = clockwise) when every
    /// vertex and every chord midpoint is within tolerance, the path keeps turning the same way and
    /// the sweep stays under `maxSweep`; nil otherwise.
    private static func check(_ pts: [Vec2], _ s: Int, _ e: Int, _ c: Vec2, _ r: Double, _ tol: Double) -> Bool? {
        var sweep = 0.0
        var sign = 0.0
        for j in s...e {
            if abs(dist(pts[j], c) - r) > tol { return nil }
            guard j < e else { break }
            let a = pts[j], b = pts[j + 1]
            let chord = dist(a, b)
            if chord >= 2 * r { return nil }
            // The arc bulges away from the chord by the sagitta; the polyline is the reference.
            let mid = (a + b) * 0.5
            if abs(dist(mid, c) - r) > tol { return nil }
            let turn = cross2(a - c, b - c)
            if turn == 0 { return nil }
            if sign == 0 {
                sign = turn > 0 ? 1 : -1
            } else if (turn > 0 ? 1.0 : -1.0) != sign {
                return nil
            }
            sweep += 2 * asin(Swift.min(1, chord / (2 * r)))
            if sweep > maxSweep { return nil }
        }
        return sign < 0
    }

    /// Centre adjusted so it is exactly equidistant from the start and end as they will be printed
    /// (rounded to the G-code's precision): firmware then sees matching start and end radii.
    static func recentre(cx: Double, cy: Double, from a: Vec2, to b: Vec2) -> Vec2 {
        let d = b - a
        let len2 = d.x * d.x + d.y * d.y
        guard len2 > 1e-12 else { return Vec2(cx, cy) }
        // Project the fitted centre onto the perpendicular bisector of a–b.
        let mid = (a + b) * 0.5
        let t = ((cx - mid.x) * d.x + (cy - mid.y) * d.y) / len2
        return Vec2(cx - d.x * t, cy - d.y * t)
    }
}

extension ArcFitter {
    /// The `G2` / `G3` word list for an arc, without feedrate: `G2 X.. Y.. I.. J.. E..`.
    ///
    /// `start`, `end` and `centre` are in output coordinates. The centre is nudged onto the
    /// perpendicular bisector of the endpoints as they are printed (three decimals), so the start and
    /// end radii the firmware computes agree. Understood by Marlin (ARC_SUPPORT), Klipper
    /// ([gcode_arcs]) and RepRapFirmware. Returns nil when rounding leaves nothing sensible to print.
    static func command(_ arc: Span, start: Vec2, end: Vec2, centre: Vec2) -> String? {
        guard let p = printed(arc, start: start, end: end, centre: centre) else { return nil }
        var s = arc.clockwise ? "G2" : "G3"
        s += " X" + number(p.end.x, 3) + " Y" + number(p.end.y, 3)
        s += " I" + number(p.offset.x, 4) + " J" + number(p.offset.y, 4)
        s += " E" + number(arc.e, 5)
        return s
    }

    /// The arc as the firmware reads it from `command`: start and end at the G-code's three decimals
    /// and the centre offset (`I`, `J`) at its four. Nil exactly when `command` is.
    static func printed(_ arc: Span, start: Vec2, end: Vec2, centre: Vec2) -> (start: Vec2, end: Vec2, offset: Vec2)? {
        func r3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }
        func r4(_ v: Double) -> Double { (v * 10000).rounded() / 10000 }
        let a = Vec2(r3(start.x), r3(start.y)), b = Vec2(r3(end.x), r3(end.y))
        guard dist(a, b) > 0.01 else { return nil }
        let c = recentre(cx: centre.x, cy: centre.y, from: a, to: b)
        let r = dist(c, a)
        guard r >= minRadius * 0.5, abs(r - arc.radius) < Swift.max(0.02, arc.radius * 0.01) else { return nil }
        return (a, b, Vec2(r4(c.x - a.x), r4(c.y - a.y)))
    }

    /// Fixed-point with trailing zeros trimmed, matching the rest of the G-code.
    static func number(_ v: Double, _ decimals: Int) -> String {
        var s = String(format: "%.\(decimals)f", v)
        if s.contains(".") {
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
        }
        return s == "-0" ? "0" : s
    }
}
