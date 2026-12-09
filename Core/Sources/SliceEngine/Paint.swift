import Foundation
import CoreGraphics
import simd
import SliceKit

/// Turns brush paint on model triangles into per-layer data the pipeline understands.
///
/// Supports: every painted triangle contributes its XY footprint to the layers whose overhang it can
/// be part of. `SupportGenerator` computes the overhang of layer `i` as "outline of `i` minus outline of
/// `i − 1`", which is the piece of the surface between the two slice planes, so a triangle is clipped to
/// that Z slab before it is projected. The footprints are grown a little so neighbouring triangles fuse
/// and the paint reliably covers the overhang computed from the (simplified) layer outlines.
///
/// Seams: points where painted triangles cross a layer's slice plane, i.e. points on that layer's outline.
enum PaintProjection {
    struct Result {
        /// Per layer: areas where supports are forced / forbidden. nil = no such paint anywhere.
        var supportEnforce: [Region]? = nil
        var supportBlock: [Region]? = nil
        /// Per layer: points (bed XY) where painted seam triangles cross the layer plane.
        var seamEnforce: [[Vec2]]? = nil
        var seamBlock: [[Vec2]]? = nil
    }

    /// How far support footprints are grown (mm).
    static let supportGrow = 0.3
    /// Distance between seam sample points along a painted crossing (mm).
    static let seamSpacing = 0.4
    /// Vertical slack when matching triangles to layers (mm).
    private static let zSlack: Float = 0.02

    static func project(models: [SceneObject], zs: [LayerPlanner.LayerZ],
                        isCancelled: @escaping @Sendable () -> Bool) -> Result {
        let n = zs.count
        guard n > 0 else { return Result() }
        // Unpainted projects (the common case) leave here without touching any geometry.
        let painted = models.filter { obj in
            let count = obj.mesh.triangleCount
            return (obj.paint.support.count == count && obj.paint.support.contains { $0 != 0 })
                || (obj.paint.seam.count == count && obj.paint.seam.contains { $0 != 0 })
        }
        guard !painted.isEmpty else { return Result() }

        // Layer i's overhang lies between slice plane i − 1 and slice plane i.
        var slabLo = [Float](repeating: 0, count: n), slabHi = slabLo, planeZ = slabLo
        for i in 0..<n {
            planeZ[i] = Float(zs[i].sliceZ)
            slabLo[i] = Float(i > 0 ? zs[i - 1].sliceZ : zs[i].bottom) - zSlack
            slabHi[i] = planeZ[i] + zSlack
        }

        var enforcePolys = [[Polygon]](repeating: [], count: n), blockPolys = enforcePolys
        var enforcePts = [[Vec2]](repeating: [], count: n), blockPts = enforcePts
        var anySupportEnforce = false, anySupportBlock = false, anySeamEnforce = false, anySeamBlock = false
        var visited = 0

        for obj in painted {
            let mesh = obj.mesh
            let count = mesh.triangleCount
            let m = obj.transform
            let support: [UInt8] = obj.paint.support.count == count ? obj.paint.support : []
            let seam: [UInt8] = obj.paint.seam.count == count ? obj.paint.seam : []

            @inline(__always) func world(_ t: Int) -> (Vec3, Vec3, Vec3) {
                let (a, b, c) = mesh.triangle(t)
                return (m.transformPoint(a), m.transformPoint(b), m.transformPoint(c))
            }

            // Supports
            for t in 0..<support.count where support[t] != 0 {
                visited += 1
                if visited & 0xFFF == 0, isCancelled() { return Result() }
                let enforce = support[t] == MeshPaint.Mark.enforce.rawValue
                let (a, b, c) = world(t)
                let lo = Swift.min(a.z, Swift.min(b.z, c.z)), hi = Swift.max(a.z, Swift.max(b.z, c.z))
                // First layer whose slab reaches up to the triangle.
                var l = 0, r = n
                while l < r {
                    let mid = (l + r) / 2
                    if slabHi[mid] >= lo { r = mid } else { l = mid + 1 }
                }
                var i = l
                while i < n && slabLo[i] <= hi {
                    let poly = clip(a, b, c, zMin: slabLo[i], zMax: slabHi[i])
                    if poly.count >= 3 {
                        if enforce {
                            enforcePolys[i].append(poly)
                            anySupportEnforce = true
                        } else {
                            blockPolys[i].append(poly)
                            anySupportBlock = true
                        }
                    }
                    i += 1
                }
            }

            // Seams
            for t in 0..<seam.count where seam[t] != 0 {
                visited += 1
                if visited & 0xFFF == 0, isCancelled() { return Result() }
                let enforce = seam[t] == MeshPaint.Mark.enforce.rawValue
                let (a, b, c) = world(t)
                let lo = Swift.min(a.z, Swift.min(b.z, c.z)), hi = Swift.max(a.z, Swift.max(b.z, c.z))
                if lo == hi { continue }
                // Same rule as the mesh slicer: plane k is crossed when lo < z_k <= hi.
                var l = 0, r = n
                while l < r {
                    let mid = (l + r) / 2
                    if planeZ[mid] > lo { r = mid } else { l = mid + 1 }
                }
                var i = l
                while i < n && planeZ[i] <= hi {
                    if let (p, q) = crossing(a, b, c, z: planeZ[i]) {
                        let len = dist(p, q)
                        let steps = Swift.max(1, Swift.min(200, Int((len / seamSpacing).rounded(.up))))
                        for k in 0...steps {
                            let pt = p + (q - p) * (Double(k) / Double(steps))
                            if enforce {
                                enforcePts[i].append(pt)
                            } else {
                                blockPts[i].append(pt)
                            }
                        }
                        if enforce { anySeamEnforce = true } else { anySeamBlock = true }
                    }
                    i += 1
                }
            }
        }

        var out = Result()
        if anySupportEnforce {
            let box = UncheckedBox(value: enforcePolys)
            out.supportEnforce = parallelMap(n) { isCancelled() ? .empty : region(box.value[$0]) }
        }
        if anySupportBlock {
            let box = UncheckedBox(value: blockPolys)
            out.supportBlock = parallelMap(n) { isCancelled() ? .empty : region(box.value[$0]) }
        }
        if anySeamEnforce { out.seamEnforce = enforcePts }
        if anySeamBlock { out.seamBlock = blockPts }
        return out
    }

    // MARK: Geometry

    /// The part of triangle `abc` with zMin ≤ z ≤ zMax, projected onto the bed.
    private static func clip(_ a: Vec3, _ b: Vec3, _ c: Vec3, zMin: Float, zMax: Float) -> Polygon {
        var poly: [Vec3] = [a, b, c]
        if a.z < zMin || b.z < zMin || c.z < zMin { poly = clip(poly, z: zMin, keepAbove: true) }
        if poly.count >= 3, a.z > zMax || b.z > zMax || c.z > zMax { poly = clip(poly, z: zMax, keepAbove: false) }
        guard poly.count >= 3 else { return [] }
        return poly.map { Vec2(Double($0.x), Double($0.y)) }
    }

    /// One Sutherland–Hodgman pass against a horizontal plane.
    private static func clip(_ poly: [Vec3], z: Float, keepAbove: Bool) -> [Vec3] {
        var out: [Vec3] = []
        out.reserveCapacity(poly.count + 1)
        @inline(__always) func inside(_ p: Vec3) -> Bool { keepAbove ? p.z >= z : p.z <= z }
        for k in 0..<poly.count {
            let cur = poly[k], next = poly[(k + 1) % poly.count]
            let ci = inside(cur), ni = inside(next)
            if ci { out.append(cur) }
            if ci != ni {
                let t = (z - cur.z) / (next.z - cur.z)
                out.append(cur + (next - cur) * t)
            }
        }
        return out
    }

    /// Segment where triangle `abc` crosses the plane at height `z` (bed XY), if it does.
    private static func crossing(_ a: Vec3, _ b: Vec3, _ c: Vec3, z: Float) -> (Vec2, Vec2)? {
        let ua = a.z >= z, ub = b.z >= z, uc = c.z >= z
        if ua == ub && ub == uc { return nil }
        @inline(__always) func cross(_ p: Vec3, _ q: Vec3) -> Vec2 {
            let t = Double(z - p.z) / Double(q.z - p.z)
            return Vec2(Double(p.x) + (Double(q.x) - Double(p.x)) * t, Double(p.y) + (Double(q.y) - Double(p.y)) * t)
        }
        var pts: [Vec2] = []
        pts.reserveCapacity(2)
        if ua != ub { pts.append(cross(a, b)) }
        if ub != uc { pts.append(cross(b, c)) }
        if uc != ua { pts.append(cross(c, a)) }
        return pts.count == 2 ? (pts[0], pts[1]) : nil
    }

    /// Union of the footprints, grown by `supportGrow`. Thin and degenerate footprints (steep or vertical
    /// faces) still leave a strip of that width.
    private static func region(_ polys: [Polygon]) -> Region {
        if polys.isEmpty { return .empty }
        let fill = CGMutablePath(), outline = CGMutablePath()
        for p in polys {
            let area = signedArea(p)
            func add(_ path: CGMutablePath, reversed: Bool) {
                let pts = reversed ? Array(p.reversed()) : p
                path.move(to: CGPoint(x: pts[0].x, y: pts[0].y))
                for k in 1..<pts.count { path.addLine(to: CGPoint(x: pts[k].x, y: pts[k].y)) }
                path.closeSubpath()
            }
            add(outline, reversed: false)
            // Same orientation everywhere, so overlapping footprints add up under the winding rule.
            if abs(area) > 1e-6 { add(fill, reversed: area < 0) }
        }
        let stroke = outline.copy(strokingWithWidth: supportGrow * 2, lineCap: .butt, lineJoin: .miter, miterLimit: 2)
        let merged = fill.isEmpty ? stroke.normalized(using: .winding) : fill.union(stroke, using: .winding)
        let simple = Region(path: merged).polygons(tolerance: 0.02, minArea: 0.005)
        return simple.isEmpty ? .empty : Region(polygons: simple)
    }
}
