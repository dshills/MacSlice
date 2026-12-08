import Foundation
import simd

/// 3D point / vector in millimetres (bed coordinates: X right, Y back, Z up).
public typealias Vec3 = SIMD3<Float>
/// 2D point used by the slicing pipeline (double precision, millimetres).
public typealias Vec2 = SIMD2<Double>

public struct BoundingBox: Sendable, Equatable {
    public var min: Vec3
    public var max: Vec3

    public static let empty = BoundingBox(
        min: Vec3(repeating: .greatestFiniteMagnitude),
        max: Vec3(repeating: -.greatestFiniteMagnitude))

    public init(min: Vec3, max: Vec3) {
        self.min = min
        self.max = max
    }

    public var isEmpty: Bool { min.x > max.x || min.y > max.y || min.z > max.z }
    public var size: Vec3 { isEmpty ? .zero : max - min }
    public var center: Vec3 { isEmpty ? .zero : (min + max) * 0.5 }

    public mutating func expand(_ p: Vec3) {
        min = simd_min(min, p)
        max = simd_max(max, p)
    }

    public func union(_ other: BoundingBox) -> BoundingBox {
        if isEmpty { return other }
        if other.isEmpty { return self }
        return BoundingBox(min: simd_min(min, other.min), max: simd_max(max, other.max))
    }
}

public extension simd_float4x4 {
    static let identity = matrix_identity_float4x4

    init(translation t: Vec3) {
        self = matrix_identity_float4x4
        columns.3 = SIMD4<Float>(t.x, t.y, t.z, 1)
    }

    init(scale s: Vec3) {
        self = simd_float4x4(diagonal: SIMD4<Float>(s.x, s.y, s.z, 1))
    }

    init(rotation q: simd_quatf) {
        self = simd_matrix4x4(q)
    }

    func transformPoint(_ p: Vec3) -> Vec3 {
        let r = self * SIMD4<Float>(p.x, p.y, p.z, 1)
        return Vec3(r.x, r.y, r.z)
    }

    func transformDirection(_ d: Vec3) -> Vec3 {
        let r = self * SIMD4<Float>(d.x, d.y, d.z, 0)
        return Vec3(r.x, r.y, r.z)
    }
}

public extension simd_quatf {
    static let identity = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

    /// Builds a rotation from XYZ Euler angles in degrees (applied X, then Y, then Z).
    init(eulerDegrees e: Vec3) {
        let r = e * (.pi / 180)
        let qx = simd_quatf(angle: r.x, axis: Vec3(1, 0, 0))
        let qy = simd_quatf(angle: r.y, axis: Vec3(0, 1, 0))
        let qz = simd_quatf(angle: r.z, axis: Vec3(0, 0, 1))
        self = qz * qy * qx
    }

    /// XYZ Euler angles in degrees matching `init(eulerDegrees:)`.
    var eulerDegrees: Vec3 {
        let m = simd_matrix3x3(self)
        // m = Rz * Ry * Rx
        let sy = -m.columns.0.z
        let y: Float
        let x: Float
        let z: Float
        if abs(sy) < 0.99999 {
            y = asin(sy)
            x = atan2(m.columns.1.z, m.columns.2.z)
            z = atan2(m.columns.0.y, m.columns.0.x)
        } else {
            y = sy > 0 ? .pi / 2 : -.pi / 2
            x = atan2(-m.columns.2.y, m.columns.1.y)
            z = 0
        }
        return Vec3(x, y, z) * (180 / .pi)
    }
}
