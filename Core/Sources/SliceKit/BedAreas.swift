import Foundation
import simd

/// A rectangle on the bed, in millimetres from the bed's front-left corner (the coordinates the app
/// and the engine work in, whatever the printer's own G-code origin is).
public struct BedRect: Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var depth: Double

    public init(x: Double, y: Double, width: Double, depth: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.depth = depth
    }

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + depth }

    /// True when the two rectangles share more than an edge: they overlap by more than `tolerance`
    /// in both directions.
    public func overlaps(minX ax: Double, minY ay: Double, maxX bx: Double, maxY by: Double, tolerance: Double = 0.01) -> Bool {
        Swift.min(maxX, bx) - Swift.max(minX, ax) > tolerance && Swift.min(maxY, by) - Swift.max(minY, ay) > tolerance
    }

    /// The same rectangle grown by `d` on every side.
    public func grown(by d: Double) -> BedRect {
        BedRect(x: x - d, y: y - d, width: width + 2 * d, depth: depth + 2 * d)
    }

    /// The part of the segment a–b that lies inside the rectangle shrunk by `tolerance`, as the
    /// parameter range along the segment (0 at a, 1 at b), or nil when it stays outside. Touching
    /// an edge does not count.
    public func span(of a: SIMD2<Double>, _ b: SIMD2<Double>, tolerance: Double = 0.01) -> ClosedRange<Double>? {
        let lo = SIMD2(minX + tolerance, minY + tolerance), hi = SIMD2(maxX - tolerance, maxY - tolerance)
        guard lo.x < hi.x, lo.y < hi.y else { return nil }
        // Liang–Barsky clip of the segment against the shrunk rectangle.
        var t0 = 0.0, t1 = 1.0
        let d = b - a
        for axis in 0..<2 {
            let p = d[axis], q0 = a[axis] - lo[axis], q1 = hi[axis] - a[axis]
            if abs(p) < 1e-12 {
                if q0 < 0 || q1 < 0 { return nil }
            } else {
                var ta = -q0 / p, tb = q1 / p
                if ta > tb { swap(&ta, &tb) }
                t0 = Swift.max(t0, ta)
                t1 = Swift.min(t1, tb)
                if t0 > t1 { return nil }
            }
        }
        return t0...t1
    }

    /// True when the segment a–b passes through the inside of the rectangle.
    public func crosses(_ a: SIMD2<Double>, _ b: SIMD2<Double>, tolerance: Double = 0.01) -> Bool {
        span(of: a, b, tolerance: tolerance) != nil
    }

    /// "X0–18 Y0–28 mm", for messages.
    public var label: String {
        func n(_ v: Double) -> String {
            v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
        }
        return "X\(n(minX))–\(n(maxX)) Y\(n(minY))–\(n(maxY)) mm"
    }

    // MARK: Text form

    /// Reads the text form used by `PrinterProfile.unprintableAreas`: rectangles separated by `;`
    /// (or line breaks), each `x, y, width, depth` in millimetres from the bed's front-left corner.
    /// Entries that are not four numbers, or have no area, are skipped.
    public static func parse(_ text: String) -> [BedRect] {
        var out: [BedRect] = []
        for entry in text.split(whereSeparator: { $0 == ";" || $0 == "\n" }) {
            let parts = entry.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\t" })
            let values = parts.compactMap { Double($0) }
            guard parts.count == 4, values.count == 4, values.allSatisfy(\.isFinite), values[2] > 0, values[3] > 0 else { continue }
            out.append(BedRect(x: values[0], y: values[1], width: values[2], depth: values[3]))
        }
        return out
    }

    /// The text form of a list of rectangles: `0,0,18,28; 246,0,10,20`.
    public static func format(_ rects: [BedRect]) -> String {
        func n(_ v: Double) -> String {
            if v == v.rounded() { return String(Int(v)) }
            var s = String(format: "%.3f", v)
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
            return s
        }
        return rects.map { "\(n($0.x)),\(n($0.y)),\(n($0.width)),\(n($0.depth))" }.joined(separator: "; ")
    }

    // MARK: Placing things clear of areas

    /// The position nearest to `wanted` (the front-left corner of a `width` × `depth` footprint)
    /// at which the footprint lies on a `bedWidth` × `bedDepth` bed, `margin` away from its edges
    /// and from every area in `areas`. Nil when there is no such position.
    public static func nearestClearCorner(width: Double, depth: Double, wanted: SIMD2<Double>,
                                          bedWidth: Double, bedDepth: Double, margin: Double,
                                          avoiding areas: [BedRect]) -> SIMD2<Double>? {
        let loX = margin, hiX = bedWidth - width - margin
        let loY = margin, hiY = bedDepth - depth - margin
        guard hiX >= loX - 1e-9, hiY >= loY - 1e-9 else { return nil }
        func clear(_ p: SIMD2<Double>) -> Bool {
            !areas.contains {
                $0.overlaps(minX: p.x - margin, minY: p.y - margin, maxX: p.x + width + margin, maxY: p.y + depth + margin,
                            tolerance: 1e-6)
            }
        }
        var xs = [Swift.min(Swift.max(wanted.x, loX), hiX), loX, hiX]
        var ys = [Swift.min(Swift.max(wanted.y, loY), hiY), loY, hiY]
        for a in areas {
            xs.append(a.maxX + margin)
            xs.append(a.minX - margin - width)
            ys.append(a.maxY + margin)
            ys.append(a.minY - margin - depth)
        }
        xs = xs.filter { $0 >= loX - 1e-9 && $0 <= hiX + 1e-9 }
        ys = ys.filter { $0 >= loY - 1e-9 && $0 <= hiY + 1e-9 }
        var best: SIMD2<Double>? = nil
        var bestDist = Double.infinity
        for x in xs {
            for y in ys {
                let p = SIMD2(x, y)
                let d = (x - wanted.x) * (x - wanted.x) + (y - wanted.y) * (y - wanted.y)
                if d < bestDist - 1e-9, clear(p) {
                    best = p
                    bestDist = d
                }
            }
        }
        return best
    }
}

public extension PrinterProfile {
    /// The parts of the plate the printer cannot print on, from `unprintableAreas`, cut to the bed.
    var unprintableRects: [BedRect] {
        guard !unprintableAreas.isEmpty else { return [] }
        return BedRect.parse(unprintableAreas).compactMap { r in
            let x0 = Swift.max(0, r.minX), y0 = Swift.max(0, r.minY)
            let x1 = Swift.min(bedWidth, r.maxX), y1 = Swift.min(bedDepth, r.maxY)
            return x1 - x0 > 1e-6 && y1 - y0 > 1e-6 ? BedRect(x: x0, y: y0, width: x1 - x0, depth: y1 - y0) : nil
        }
    }
}

public extension SceneObject {
    /// The first of `areas` that the object stands over: some part of the object, seen from above,
    /// lies inside it. Touching an area's edge does not count. Exact (tests the triangles), after a
    /// quick rejection on the bounds.
    func firstAreaUnderFootprint(_ areas: [BedRect], bounds: BoundingBox? = nil) -> BedRect? {
        guard !areas.isEmpty, mesh.triangleCount > 0 else { return nil }
        let b = bounds ?? worldBounds()
        guard !b.isEmpty else { return nil }
        let near = areas.filter {
            $0.overlaps(minX: Double(b.min.x), minY: Double(b.min.y), maxX: Double(b.max.x), maxY: Double(b.max.y))
        }
        guard !near.isEmpty else { return nil }
        let m = transform
        // Project every vertex once; only X and Y matter.
        let pts: [SIMD2<Double>] = mesh.vertices.map {
            let w = m.transformPoint($0)
            return SIMD2(Double(w.x), Double(w.y))
        }
        let idx = mesh.indices
        for area in near {
            var t = 0
            while t + 2 < idx.count {
                if BedRect.triangle(pts[Int(idx[t])], pts[Int(idx[t + 1])], pts[Int(idx[t + 2])], overlaps: area) { return area }
                t += 3
            }
        }
        return nil
    }
}

extension BedRect {
    /// Separating-axis test of a triangle (possibly flattened to a line by the projection) against a
    /// rectangle. Overlap has to be deeper than `tolerance` on every axis to count.
    static func triangle(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>, overlaps r: BedRect,
                         tolerance: Double = 0.01) -> Bool {
        // Two intervals overlap deeper than the tolerance. A triangle seen edge-on has no width along
        // its own normal (and a vertical wall none along X or Y): it counts when its line runs through
        // the rectangle clear of the rectangle's edges.
        func apart(_ tMin: Double, _ tMax: Double, _ rMin: Double, _ rMax: Double) -> Bool {
            if tMax - tMin < 1e-9 { return tMin <= rMin + tolerance || tMin >= rMax - tolerance }
            return Swift.min(tMax, rMax) - Swift.max(tMin, rMin) <= tolerance
        }
        // The rectangle's own axes.
        if apart(Swift.min(a.x, b.x, c.x), Swift.max(a.x, b.x, c.x), r.minX, r.maxX) { return false }
        if apart(Swift.min(a.y, b.y, c.y), Swift.max(a.y, b.y, c.y), r.minY, r.maxY) { return false }
        // The triangle's edge normals.
        let corners = [SIMD2(r.minX, r.minY), SIMD2(r.maxX, r.minY), SIMD2(r.maxX, r.maxY), SIMD2(r.minX, r.maxY)]
        let tri = [a, b, c]
        for i in 0..<3 {
            let e = tri[(i + 1) % 3] - tri[i]
            let len = (e.x * e.x + e.y * e.y).squareRoot()
            guard len > 1e-9 else { continue }
            let n = SIMD2(-e.y, e.x) / len
            var tMin = Double.infinity, tMax = -Double.infinity
            for p in tri {
                let d = p.x * n.x + p.y * n.y
                tMin = Swift.min(tMin, d)
                tMax = Swift.max(tMax, d)
            }
            var rMin = Double.infinity, rMax = -Double.infinity
            for p in corners {
                let d = p.x * n.x + p.y * n.y
                rMin = Swift.min(rMin, d)
                rMax = Swift.max(rMax, d)
            }
            if apart(tMin, tMax, rMin, rMax) { return false }
        }
        return true
    }
}

public extension ProjectModel {
    /// The unprintable area of the bed the object stands over, if any (see
    /// `PrinterProfile.unprintableAreas`). Helper volumes are never printed and never count.
    func unprintableArea(under object: SceneObject) -> BedRect? {
        guard object.role.isPrinted else { return nil }
        return object.firstAreaUnderFootprint(settings.printer.unprintableRects)
    }
}
