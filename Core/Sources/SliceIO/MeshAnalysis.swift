import Foundation
import simd
import SliceKit

public struct MeshStats: Sendable {
    public var triangleCount: Int
    public var vertexCount: Int
    /// mm³
    public var volume: Float
    /// mm²
    public var surfaceArea: Float
    public var size: Vec3
    /// Every edge is shared by exactly two triangles.
    public var isWatertight: Bool
    /// Number of edges that are not shared by exactly two triangles.
    public var openEdgeCount: Int

    public init(triangleCount: Int, vertexCount: Int, volume: Float, surfaceArea: Float, size: Vec3,
                isWatertight: Bool, openEdgeCount: Int) {
        self.triangleCount = triangleCount
        self.vertexCount = vertexCount
        self.volume = volume
        self.surfaceArea = surfaceArea
        self.size = size
        self.isWatertight = isWatertight
        self.openEdgeCount = openEdgeCount
    }
}

public enum MeshAnalysis {
    public static func stats(for mesh: Mesh) -> MeshStats {
        var edges: [UInt64: Int32] = [:]
        edges.reserveCapacity(mesh.indices.count * 3 / 4)
        let idx = mesh.indices
        var i = 0
        while i + 2 < idx.count {
            for k in 0..<3 {
                let a = idx[i + k], b = idx[i + (k + 1) % 3]
                let key = a < b ? (UInt64(a) << 32 | UInt64(b)) : (UInt64(b) << 32 | UInt64(a))
                edges[key, default: 0] += 1
            }
            i += 3
        }
        var open = 0
        for (_, count) in edges where count != 2 { open += 1 }
        return MeshStats(triangleCount: mesh.triangleCount, vertexCount: mesh.vertices.count,
                         volume: mesh.volume(), surfaceArea: mesh.surfaceArea(), size: mesh.bounds.size,
                         isWatertight: open == 0 && mesh.triangleCount > 0, openEdgeCount: open)
    }

    /// Rotation that lays the mesh on its best supporting face (largest flat facet the mesh can rest on,
    /// preferring orientations with the least overhang and the lowest centre of mass).
    /// `mesh` is in local coordinates; `current` is the object's present rotation. Returns the new absolute rotation.
    public static func layFlatRotation(for mesh: Mesh, current: simd_quatf = .identity) -> simd_quatf {
        let triCount = mesh.triangleCount
        guard triCount > 0 else { return current }

        // Per-triangle unit normal and area.
        var normals = [Vec3](repeating: .zero, count: triCount)
        var areas = [Float](repeating: 0, count: triCount)
        var centroid = Vec3.zero
        var totalArea: Float = 0
        struct Key: Hashable { let x: Int16, y: Int16, z: Int16 }
        var clusters: [Key: (sum: Vec3, area: Float)] = [:]
        for t in 0..<triCount {
            let (a, b, c) = mesh.triangle(t)
            let cr = simd_cross(b - a, c - a)
            let len = simd_length(cr)
            guard len > 1e-12 else { continue }
            let n = cr / len
            let area = len * 0.5
            normals[t] = n
            areas[t] = area
            centroid += (a + b + c) * (area / 3)
            totalArea += area
            let key = Key(x: Int16((n.x * 50).rounded()), y: Int16((n.y * 50).rounded()), z: Int16((n.z * 50).rounded()))
            if let e = clusters[key] {
                clusters[key] = (e.sum + n * area, e.area + area)
            } else {
                clusters[key] = (n * area, area)
            }
        }
        guard totalArea > 0 else { return current }
        centroid /= totalArea

        let currentDownLocal = simd_normalize(current.inverse.act(Vec3(0, 0, -1)))
        var candidates: [Vec3] = [currentDownLocal]
        for c in clusters.values.sorted(by: { $0.area > $1.area }).prefix(32) {
            let len = simd_length(c.sum)
            if len > 1e-9 { candidates.append(c.sum / len) }
        }

        let diag = simd_length(mesh.bounds.size)
        let planeEps = max(0.02, diag * 1e-3)
        let overhangCos = sin(Float(45) * .pi / 180)

        struct Score { var dir: Vec3; var contact: Float; var overhang: Float; var comHeight: Float; var align: Float }
        var scores: [Score] = []
        let verts = mesh.vertices
        let idx = mesh.indices
        for d in candidates {
            var maxDot = -Float.greatestFiniteMagnitude
            for v in verts { maxDot = max(maxDot, simd_dot(v, d)) }
            let limit = maxDot - planeEps
            var contact: Float = 0, overhang: Float = 0
            for t in 0..<triCount where areas[t] > 0 {
                let facing = simd_dot(normals[t], d)
                guard facing > overhangCos else { continue }
                if facing > 0.9994 {
                    let a = verts[Int(idx[t * 3])], b = verts[Int(idx[t * 3 + 1])], c = verts[Int(idx[t * 3 + 2])]
                    if simd_dot(a, d) > limit && simd_dot(b, d) > limit && simd_dot(c, d) > limit {
                        contact += areas[t]
                        continue
                    }
                }
                overhang += areas[t]
            }
            scores.append(Score(dir: d, contact: contact, overhang: overhang,
                                comHeight: maxDot - simd_dot(centroid, d), align: simd_dot(d, currentDownLocal)))
        }

        guard let bestContact = scores.map(\.contact).max(), bestContact > 1e-6 else { return current }
        var pool = scores.filter { $0.contact >= bestContact * 0.95 }
        let minOverhang = pool.map(\.overhang).min() ?? 0
        pool = pool.filter { $0.overhang <= minOverhang * 1.05 + totalArea * 1e-4 }
        let minHeight = pool.map(\.comHeight).min() ?? 0
        pool = pool.filter { $0.comHeight <= minHeight + planeEps }
        guard let best = pool.max(by: { $0.align < $1.align }) else { return current }

        let worldDir = simd_normalize(current.act(best.dir))
        let delta = rotation(from: worldDir, to: Vec3(0, 0, -1))
        return simd_normalize(delta * current)
    }

    /// Area (mm²) of downward faces steeper than `angle` degrees from vertical that are not on the bed,
    /// for a mesh already in world coordinates.
    public static func overhangArea(worldMesh: Mesh, angle: Float) -> Float {
        guard worldMesh.triangleCount > 0 else { return 0 }
        let threshold = sin(max(0, min(90, angle)) * .pi / 180)
        let bedZ = worldMesh.bounds.min.z + 0.05
        var total: Double = 0
        for t in 0..<worldMesh.triangleCount {
            let (a, b, c) = worldMesh.triangle(t)
            let cr = simd_cross(b - a, c - a)
            let len = simd_length(cr)
            guard len > 1e-12 else { continue }
            guard -cr.z / len > threshold else { continue }
            if a.z < bedZ && b.z < bedZ && c.z < bedZ { continue }
            total += Double(len) * 0.5
        }
        return Float(total)
    }

    /// Shortest rotation taking unit vector `a` onto unit vector `b`.
    static func rotation(from a: Vec3, to b: Vec3) -> simd_quatf {
        let d = simd_dot(a, b)
        if d > 0.999999 { return .identity }
        if d < -0.999999 {
            // Opposite vectors: rotate half a turn about any perpendicular axis.
            var axis = simd_cross(a, Vec3(1, 0, 0))
            if simd_length_squared(axis) < 1e-6 { axis = simd_cross(a, Vec3(0, 1, 0)) }
            return simd_quatf(angle: .pi, axis: simd_normalize(axis))
        }
        return simd_quatf(from: a, to: b)
    }
}
