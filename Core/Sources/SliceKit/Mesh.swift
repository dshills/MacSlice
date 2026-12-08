import Foundation
import simd

/// Immutable indexed triangle mesh. Reference type so renderers can cache GPU buffers by identity.
public final class Mesh: @unchecked Sendable {
    public let name: String
    public let vertices: [Vec3]
    /// Triangle list, three indices per triangle, counter-clockwise when seen from outside.
    public let indices: [UInt32]
    public let bounds: BoundingBox

    public init(name: String = "", vertices: [Vec3], indices: [UInt32]) {
        self.name = name
        self.vertices = vertices
        self.indices = indices
        var b = BoundingBox.empty
        for v in vertices { b.expand(v) }
        self.bounds = b
    }

    public var triangleCount: Int { indices.count / 3 }

    @inlinable
    public func triangle(_ i: Int) -> (Vec3, Vec3, Vec3) {
        (vertices[Int(indices[i * 3])], vertices[Int(indices[i * 3 + 1])], vertices[Int(indices[i * 3 + 2])])
    }

    public func renamed(_ newName: String) -> Mesh {
        Mesh(name: newName, vertices: vertices, indices: indices)
    }

    public func transformed(by m: simd_float4x4, name: String? = nil) -> Mesh {
        var out = [Vec3](repeating: .zero, count: vertices.count)
        for i in 0..<vertices.count { out[i] = m.transformPoint(vertices[i]) }
        var idx = indices
        // A mirroring transform flips winding; restore outward-facing triangles.
        if simd_determinant(simd_float3x3(
            Vec3(m.columns.0.x, m.columns.0.y, m.columns.0.z),
            Vec3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
            Vec3(m.columns.2.x, m.columns.2.y, m.columns.2.z))) < 0 {
            var i = 0
            while i + 2 < idx.count {
                idx.swapAt(i + 1, i + 2)
                i += 3
            }
        }
        return Mesh(name: name ?? self.name, vertices: out, indices: idx)
    }

    /// Returns a copy translated so the bounding-box centre sits at the origin.
    public func centered() -> Mesh {
        guard !bounds.isEmpty else { return self }
        return transformed(by: simd_float4x4(translation: -bounds.center))
    }

    /// Signed volume in mm³ (positive for outward-facing closed meshes).
    public func volume() -> Float {
        var v: Double = 0
        for t in 0..<triangleCount {
            let (a, b, c) = triangle(t)
            v += Double(simd_dot(a, simd_cross(b, c)))
        }
        return Float(v / 6)
    }

    public func surfaceArea() -> Float {
        var s: Double = 0
        for t in 0..<triangleCount {
            let (a, b, c) = triangle(t)
            s += Double(simd_length(simd_cross(b - a, c - a))) * 0.5
        }
        return Float(s)
    }

    /// Builds an indexed mesh from a triangle soup (3 vertices per triangle), merging coincident vertices
    /// and dropping degenerate triangles.
    public static func welded(triangleSoup soup: [Vec3], name: String = "", tolerance: Float = 1e-4) -> Mesh {
        struct Key: Hashable { let x: Int64, y: Int64, z: Int64 }
        let inv = 1 / Swift.max(tolerance, 1e-7)
        var map: [Key: UInt32] = [:]
        map.reserveCapacity(soup.count / 2)
        var verts: [Vec3] = []
        verts.reserveCapacity(soup.count / 4)
        var idx: [UInt32] = []
        idx.reserveCapacity(soup.count)
        var tri: [UInt32] = [0, 0, 0]
        var i = 0
        while i + 2 < soup.count {
            for k in 0..<3 {
                let p = soup[i + k]
                let key = Key(x: Int64((p.x * inv).rounded()), y: Int64((p.y * inv).rounded()), z: Int64((p.z * inv).rounded()))
                if let existing = map[key] {
                    tri[k] = existing
                } else {
                    let n = UInt32(verts.count)
                    map[key] = n
                    verts.append(p)
                    tri[k] = n
                }
            }
            if tri[0] != tri[1] && tri[1] != tri[2] && tri[0] != tri[2] {
                idx.append(contentsOf: tri)
            }
            i += 3
        }
        return Mesh(name: name, vertices: verts, indices: idx)
    }
}
