import Foundation
import simd
import SliceKit

public struct PrimitiveInfo: Identifiable, Sendable {
    public let id: String
    public let name: String
    /// SF Symbol name for menus.
    public let symbol: String
    public let make: @Sendable () -> Mesh

    public init(id: String, name: String, symbol: String, make: @escaping @Sendable () -> Mesh) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.make = make
    }
}

/// Collects triangles and produces a welded, outward-facing, centred mesh.
struct SoupBuilder {
    var soup: [Vec3] = []

    mutating func tri(_ a: Vec3, _ b: Vec3, _ c: Vec3) {
        soup.append(a)
        soup.append(b)
        soup.append(c)
    }

    mutating func quad(_ a: Vec3, _ b: Vec3, _ c: Vec3, _ d: Vec3) {
        tri(a, b, c)
        tri(a, c, d)
    }

    /// Fan-triangulates a convex planar polygon so it faces away from the origin.
    mutating func convexOutward(_ pts: [Vec3]) {
        guard pts.count >= 3 else { return }
        var centroid = Vec3.zero
        for p in pts { centroid += p }
        centroid /= Float(pts.count)
        let normal = simd_cross(pts[1] - pts[0], pts[2] - pts[0])
        let ordered = simd_dot(normal, centroid) >= 0 ? pts : pts.reversed()
        for k in 1..<(ordered.count - 1) { tri(ordered[0], ordered[k], ordered[k + 1]) }
    }

    func mesh(name: String) -> Mesh {
        var m = Mesh.welded(triangleSoup: soup, name: name, tolerance: 1e-4)
        if m.volume() < 0 {
            var idx = m.indices
            var i = 0
            while i + 2 < idx.count {
                idx.swapAt(i + 1, i + 2)
                i += 3
            }
            m = Mesh(name: name, vertices: m.vertices, indices: idx)
        }
        return m.centered()
    }
}

public enum Primitives {
    /// All meshes are centred on the origin, sized in mm, with outward CCW triangles.
    public static func box(size: Vec3) -> Mesh {
        let h = simd_abs(size) * 0.5
        var b = SoupBuilder()
        func v(_ x: Float, _ y: Float, _ z: Float) -> Vec3 { Vec3(x * h.x, y * h.y, z * h.z) }
        b.convexOutward([v(-1, -1, -1), v(1, -1, -1), v(1, 1, -1), v(-1, 1, -1)])
        b.convexOutward([v(-1, -1, 1), v(1, -1, 1), v(1, 1, 1), v(-1, 1, 1)])
        b.convexOutward([v(-1, -1, -1), v(1, -1, -1), v(1, -1, 1), v(-1, -1, 1)])
        b.convexOutward([v(-1, 1, -1), v(1, 1, -1), v(1, 1, 1), v(-1, 1, 1)])
        b.convexOutward([v(-1, -1, -1), v(-1, 1, -1), v(-1, 1, 1), v(-1, -1, 1)])
        b.convexOutward([v(1, -1, -1), v(1, 1, -1), v(1, 1, 1), v(1, -1, 1)])
        return b.mesh(name: "Cube")
    }

    public static func cylinder(radius: Float, height: Float, segments: Int = 64) -> Mesh {
        let n = max(3, segments)
        let h = abs(height) * 0.5
        let ring = circle(radius: abs(radius), count: n)
        var b = SoupBuilder()
        let top = Vec3(0, 0, h), bottom = Vec3(0, 0, -h)
        for i in 0..<n {
            let p0 = ring[i], p1 = ring[(i + 1) % n]
            let a = Vec3(p0.x, p0.y, -h), bb = Vec3(p1.x, p1.y, -h)
            let c = Vec3(p1.x, p1.y, h), d = Vec3(p0.x, p0.y, h)
            b.quad(a, bb, c, d)
            b.tri(top, d, c)
            b.tri(bottom, bb, a)
        }
        return b.mesh(name: "Cylinder")
    }

    public static func cone(radius: Float, height: Float, segments: Int = 64) -> Mesh {
        let n = max(3, segments)
        let h = abs(height) * 0.5
        let ring = circle(radius: abs(radius), count: n)
        var b = SoupBuilder()
        let apex = Vec3(0, 0, h), bottom = Vec3(0, 0, -h)
        for i in 0..<n {
            let p0 = ring[i], p1 = ring[(i + 1) % n]
            let a = Vec3(p0.x, p0.y, -h), bb = Vec3(p1.x, p1.y, -h)
            b.tri(a, bb, apex)
            b.tri(bottom, bb, a)
        }
        return b.mesh(name: "Cone")
    }

    public static func sphere(radius: Float, segments: Int = 48) -> Mesh {
        let slices = max(6, segments)
        let stacks = max(3, segments / 2)
        let r = abs(radius)
        // rows[k] is the ring at stack k (1…stacks-1); poles are single points.
        var rows: [[Vec3]] = []
        for k in 1..<stacks {
            let phi = Float.pi * Float(k) / Float(stacks)
            let z = r * cos(phi), rr = r * sin(phi)
            rows.append(circle(radius: rr, count: slices).map { Vec3($0.x, $0.y, z) })
        }
        let north = Vec3(0, 0, r), south = Vec3(0, 0, -r)
        var b = SoupBuilder()
        for j in 0..<slices {
            let j1 = (j + 1) % slices
            b.tri(north, rows[0][j], rows[0][j1])
            for k in 0..<(rows.count - 1) {
                b.quad(rows[k][j], rows[k + 1][j], rows[k + 1][j1], rows[k][j1])
            }
            b.tri(south, rows[rows.count - 1][j1], rows[rows.count - 1][j])
        }
        return b.mesh(name: "Sphere")
    }

    public static func torus(majorRadius: Float, minorRadius: Float, segments: Int = 64, sides: Int = 32) -> Mesh {
        let n = max(3, segments), m = max(3, sides)
        let R = abs(majorRadius), r = min(abs(minorRadius), abs(majorRadius) * 0.999)
        var grid: [[Vec3]] = []
        for i in 0..<n {
            let u = 2 * Float.pi * Float(i) / Float(n)
            var row: [Vec3] = []
            for j in 0..<m {
                let v = 2 * Float.pi * Float(j) / Float(m)
                let d = R + r * cos(v)
                row.append(Vec3(d * cos(u), d * sin(u), r * sin(v)))
            }
            grid.append(row)
        }
        var b = SoupBuilder()
        for i in 0..<n {
            let i1 = (i + 1) % n
            for j in 0..<m {
                let j1 = (j + 1) % m
                b.quad(grid[i][j], grid[i1][j], grid[i1][j1], grid[i][j1])
            }
        }
        return b.mesh(name: "Torus")
    }

    /// Built-in shapes and test parts shown in the app's "Add" menu and exposed over MCP.
    public static let catalog: [PrimitiveInfo] = [
        PrimitiveInfo(id: "cube", name: "Cube", symbol: "cube") { box(size: Vec3(repeating: 20)) },
        PrimitiveInfo(id: "cylinder", name: "Cylinder", symbol: "cylinder") { cylinder(radius: 10, height: 20) },
        PrimitiveInfo(id: "cone", name: "Cone", symbol: "cone") { cone(radius: 10, height: 20) },
        PrimitiveInfo(id: "sphere", name: "Sphere", symbol: "circle") { sphere(radius: 10) },
        PrimitiveInfo(id: "torus", name: "Torus", symbol: "torus") { torus(majorRadius: 12, minorRadius: 4) },
        PrimitiveInfo(id: "calibration-cube", name: "Calibration Cube", symbol: "cube.transparent") { TestParts.calibrationCube() },
        PrimitiveInfo(id: "overhang-test", name: "Overhang Test", symbol: "angle") { TestParts.overhangTest() },
        PrimitiveInfo(id: "bridge-test", name: "Bridge Test", symbol: "rectangle.split.3x1") { TestParts.bridgeTest() },
        PrimitiveInfo(id: "twisted-vase", name: "Twisted Vase", symbol: "tornado") { TestParts.twistedVase() },
        PrimitiveInfo(id: "gear", name: "Gear", symbol: "gearshape") { TestParts.gear() },
    ]

    public static func make(id: String) -> Mesh? {
        catalog.first { $0.id == id.lowercased() }?.make()
    }

    /// Points of a circle in the XY plane, counter-clockwise from +X.
    static func circle(radius: Float, count: Int) -> [SIMD2<Float>] {
        (0..<count).map { i in
            let a = 2 * Float.pi * Float(i) / Float(count)
            return SIMD2<Float>(radius * cos(a), radius * sin(a))
        }
    }
}

/// Original procedural test parts.
enum TestParts {
    /// 20 mm cube with 1 mm chamfers on every edge and corner (the bottom chamfer relieves elephant foot).
    static func calibrationCube(size: Float = 20, chamfer: Float = 1) -> Mesh {
        let h = size * 0.5, c = min(chamfer, size * 0.25)
        // Vertex on the face perpendicular to `axis`, nearest the corner with the given signs.
        func v(_ axis: Int, _ s: SIMD3<Float>) -> Vec3 {
            var p = s * (h - c)
            p[axis] = s[axis] * h
            return p
        }
        var b = SoupBuilder()
        let signs: [Float] = [-1, 1]
        for axis in 0..<3 {
            let u = (axis + 1) % 3, w = (axis + 2) % 3
            // Faces.
            for sa in signs {
                var pts: [Vec3] = []
                for (su, sw) in [(-1, -1), (1, -1), (1, 1), (-1, 1)] as [(Float, Float)] {
                    var s = SIMD3<Float>(repeating: 0)
                    s[axis] = sa
                    s[u] = su
                    s[w] = sw
                    pts.append(v(axis, s))
                }
                b.convexOutward(pts)
            }
            // Edge chamfers running along `axis` (between the faces perpendicular to u and w).
            for su in signs {
                for sw in signs {
                    var lo = SIMD3<Float>(repeating: 0), hi = SIMD3<Float>(repeating: 0)
                    lo[axis] = -1; lo[u] = su; lo[w] = sw
                    hi[axis] = 1; hi[u] = su; hi[w] = sw
                    b.convexOutward([v(u, lo), v(u, hi), v(w, hi), v(w, lo)])
                }
            }
        }
        // Corner chamfers.
        for sx in signs {
            for sy in signs {
                for sz in signs {
                    let s = SIMD3<Float>(sx, sy, sz)
                    b.convexOutward([v(0, s), v(1, s), v(2, s)])
                }
            }
        }
        return b.mesh(name: "Calibration Cube")
    }

    /// A base strip carrying a row of fins that lean over at 20°…70° from vertical.
    static func overhangTest() -> Mesh {
        let angles: [Float] = [20, 30, 40, 50, 60, 70]
        let base: Float = 3, finHeight: Float = 10, finWidth: Float = 3, pitch: Float = 9, margin: Float = 4
        let length = margin + Float(angles.count - 1) * pitch + finWidth + margin
        var profile: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(length, 0), SIMD2(length, base)]
        for i in stride(from: angles.count - 1, through: 0, by: -1) {
            let x = margin + Float(i) * pitch
            let shift = finHeight * tan(angles[i] * .pi / 180)
            profile.append(SIMD2(x + finWidth, base))
            profile.append(SIMD2(x + finWidth + shift, base + finHeight))
            profile.append(SIMD2(x + shift, base + finHeight))
            profile.append(SIMD2(x, base))
        }
        profile.append(SIMD2(0, base))
        return extrudeXZ(profile, depth: 10, name: "Overhang Test")
    }

    /// Five pillars joined by a beam, leaving unsupported spans of 8, 16, 24 and 32 mm.
    static func bridgeTest() -> Mesh {
        let gaps: [Float] = [8, 16, 24, 32]
        let pillar: Float = 4, height: Float = 10, beam: Float = 2
        var profile: [SIMD2<Float>] = [SIMD2(0, 0)]
        var x: Float = 0
        for g in gaps {
            x += pillar
            profile.append(SIMD2(x, 0))
            profile.append(SIMD2(x, height))
            x += g
            profile.append(SIMD2(x, height))
            profile.append(SIMD2(x, 0))
        }
        x += pillar
        profile.append(SIMD2(x, 0))
        profile.append(SIMD2(x, height + beam))
        profile.append(SIMD2(0, height + beam))
        return extrudeXZ(profile, depth: 8, name: "Bridge Test")
    }

    /// Solid five-lobed vase whose cross-section swells and twists with height. Print in vase mode.
    static func twistedVase(height: Float = 70, lobes: Int = 5, twistDegrees: Float = 110) -> Mesh {
        let layers = 70, around = 120
        var rings: [[Vec3]] = []
        for k in 0...layers {
            let t = Float(k) / Float(layers)
            let radius = 15 + 6 * sin(.pi * (0.15 + 0.95 * t))
            let twist = twistDegrees * .pi / 180 * t
            var ring: [Vec3] = []
            for j in 0..<around {
                let a = 2 * Float.pi * Float(j) / Float(around)
                let r = radius * (1 + 0.1 * cos(Float(lobes) * a))
                ring.append(Vec3(r * cos(a + twist), r * sin(a + twist), t * height))
            }
            rings.append(ring)
        }
        var b = SoupBuilder()
        let bottom = Vec3(0, 0, 0), top = Vec3(0, 0, height)
        for j in 0..<around {
            let j1 = (j + 1) % around
            b.tri(bottom, rings[0][j1], rings[0][j])
            for k in 0..<layers {
                b.quad(rings[k][j], rings[k][j1], rings[k + 1][j1], rings[k + 1][j])
            }
            b.tri(top, rings[layers][j], rings[layers][j1])
        }
        return b.mesh(name: "Twisted Vase")
    }

    /// Spur gear with trapezoidal teeth and a centre bore.
    static func gear(teeth: Int = 16, module m: Float = 2, thickness: Float = 8, bore: Float = 4) -> Mesh {
        let pitchRadius = m * Float(teeth) / 2
        let tip = pitchRadius + m, root = pitchRadius - 1.25 * m
        let pitch = 2 * Float.pi / Float(teeth)
        let profile: [(Float, Float)] = [(0, root), (0.2, root), (0.35, tip), (0.65, tip), (0.8, root)]
        var outer: [SIMD2<Float>] = [], inner: [SIMD2<Float>] = []
        for t in 0..<teeth {
            for (f, r) in profile {
                let a = (Float(t) + f) * pitch
                outer.append(SIMD2(r * cos(a), r * sin(a)))
                inner.append(SIMD2(bore * cos(a), bore * sin(a)))
            }
        }
        let n = outer.count, h = thickness / 2
        var b = SoupBuilder()
        for k in 0..<n {
            let k1 = (k + 1) % n
            let ot0 = Vec3(outer[k].x, outer[k].y, h), ot1 = Vec3(outer[k1].x, outer[k1].y, h)
            let ob0 = Vec3(outer[k].x, outer[k].y, -h), ob1 = Vec3(outer[k1].x, outer[k1].y, -h)
            let it0 = Vec3(inner[k].x, inner[k].y, h), it1 = Vec3(inner[k1].x, inner[k1].y, h)
            let ib0 = Vec3(inner[k].x, inner[k].y, -h), ib1 = Vec3(inner[k1].x, inner[k1].y, -h)
            b.quad(it0, ot0, ot1, it1)   // top
            b.quad(ib0, ib1, ob1, ob0)   // bottom
            b.quad(ob0, ob1, ot1, ot0)   // tooth flanks
            b.quad(ib0, it0, it1, ib1)   // bore
        }
        return b.mesh(name: "Gear")
    }

    // MARK: Extrusion helpers

    /// Extrudes a simple polygon given in the XZ plane along Y.
    static func extrudeXZ(_ profile: [SIMD2<Float>], depth: Float, name: String) -> Mesh {
        var pts = profile
        if signedArea(pts) < 0 { pts.reverse() }
        let tris = triangulate(pts)
        let h = depth / 2
        func front(_ i: Int) -> Vec3 { Vec3(pts[i].x, -h, pts[i].y) }
        func back(_ i: Int) -> Vec3 { Vec3(pts[i].x, h, pts[i].y) }
        var b = SoupBuilder()
        for (a, bb, c) in tris {
            b.tri(front(a), front(bb), front(c))
            b.tri(back(a), back(c), back(bb))
        }
        for i in 0..<pts.count {
            let j = (i + 1) % pts.count
            b.quad(front(i), back(i), back(j), front(j))
        }
        return b.mesh(name: name)
    }

    static func signedArea(_ pts: [SIMD2<Float>]) -> Float {
        var a: Float = 0
        for i in 0..<pts.count {
            let p = pts[i], q = pts[(i + 1) % pts.count]
            a += p.x * q.y - q.x * p.y
        }
        return a / 2
    }

    /// Ear-clipping triangulation of a simple counter-clockwise polygon.
    static func triangulate(_ pts: [SIMD2<Float>]) -> [(Int, Int, Int)] {
        var idx = Array(0..<pts.count)
        var out: [(Int, Int, Int)] = []
        func cross(_ o: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        func isEar(_ i: Int, strict: Bool) -> Bool {
            let m = idx.count
            let ia = idx[(i + m - 1) % m], ib = idx[i], ic = idx[(i + 1) % m]
            let a = pts[ia], b = pts[ib], c = pts[ic]
            guard cross(a, b, c) > 1e-6 else { return false }
            let eps: Float = strict ? 1e-6 : -1e-6
            for k in idx where k != ia && k != ib && k != ic {
                let p = pts[k]
                if cross(a, b, p) > eps && cross(b, c, p) > eps && cross(c, a, p) > eps { return false }
            }
            return true
        }
        while idx.count > 3 {
            // Prefer ears whose diagonal touches no other vertex; fall back to the strict-interior test.
            var ear = (0..<idx.count).first { isEar($0, strict: false) }
            if ear == nil { ear = (0..<idx.count).first { isEar($0, strict: true) } }
            let i = ear ?? 0
            let m = idx.count
            out.append((idx[(i + m - 1) % m], idx[i], idx[(i + 1) % m]))
            idx.remove(at: i)
        }
        if idx.count == 3 { out.append((idx[0], idx[1], idx[2])) }
        return out
    }
}
