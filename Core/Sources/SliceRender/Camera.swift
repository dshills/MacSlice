import Foundation
import simd
import SliceKit

/// Turntable camera: orbits `target` with Z up.
struct OrbitCamera: Equatable {
    var target: Vec3 = Vec3(110, 110, 0)
    var distance: Float = 500
    /// Azimuth of the eye around the target, radians (−90° = looking along +Y from the front).
    var yaw: Float = -60 * .pi / 180
    /// Elevation of the eye, radians.
    var pitch: Float = 32 * .pi / 180
    var fovY: Float = 35 * .pi / 180

    static let maxPitch: Float = 89.9 * .pi / 180

    var offsetDirection: Vec3 {
        Vec3(cos(pitch) * cos(yaw), cos(pitch) * sin(yaw), sin(pitch))
    }

    var eye: Vec3 { target + offsetDirection * distance }
    var forward: Vec3 { -offsetDirection }
    var right: Vec3 {
        let r = simd_cross(forward, Vec3(0, 0, 1))
        let l = simd_length(r)
        return l > 1e-5 ? r / l : Vec3(-sin(yaw), cos(yaw), 0)
    }
    var up: Vec3 { simd_normalize(simd_cross(right, forward)) }

    func viewMatrix() -> simd_float4x4 {
        let e = eye
        let z = simd_normalize(e - target)
        let x = right
        let y = simd_cross(z, x)
        return simd_float4x4(columns: (
            SIMD4(x.x, y.x, z.x, 0),
            SIMD4(x.y, y.y, z.y, 0),
            SIMD4(x.z, y.z, z.z, 0),
            SIMD4(-simd_dot(x, e), -simd_dot(y, e), -simd_dot(z, e), 1)))
    }

    static func perspective(fovY: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
        let ys = 1 / tan(fovY * 0.5)
        let xs = ys / max(aspect, 0.01)
        let zs = far / (near - far)
        return simd_float4x4(columns: (
            SIMD4(xs, 0, 0, 0),
            SIMD4(0, ys, 0, 0),
            SIMD4(0, 0, zs, -1),
            SIMD4(0, 0, zs * near, 0)))
    }

    mutating func clampPitch() {
        pitch = max(-OrbitCamera.maxPitch, min(OrbitCamera.maxPitch, pitch))
    }

    /// Positions the camera so every corner of `bounds` is inside the frustum, keeping the current angles.
    mutating func frame(bounds: BoundingBox, aspect: Float, margin: Float = 1.08) {
        guard !bounds.isEmpty else { return }
        let c = bounds.center
        target = c
        let tanV = tan(fovY * 0.5)
        let tanH = tanV * max(aspect, 0.01)
        let r = right, u = up, f = forward
        var d: Float = 1
        for corner in bounds.corners {
            let v = corner - c
            let z = simd_dot(v, f)
            d = max(d, abs(simd_dot(v, r)) / tanH - z, abs(simd_dot(v, u)) / tanV - z)
        }
        distance = d * margin
    }

    static func interpolate(_ a: OrbitCamera, _ b: OrbitCamera, _ t: Float) -> OrbitCamera {
        var c = b
        c.target = a.target + (b.target - a.target) * t
        // Interpolate distance in log space for a constant-feel zoom.
        c.distance = exp(log(max(a.distance, 1e-3)) + (log(max(b.distance, 1e-3)) - log(max(a.distance, 1e-3))) * t)
        var dy = (b.yaw - a.yaw).truncatingRemainder(dividingBy: 2 * .pi)
        if dy > .pi { dy -= 2 * .pi }
        if dy < -.pi { dy += 2 * .pi }
        c.yaw = a.yaw + dy * t
        c.pitch = a.pitch + (b.pitch - a.pitch) * t
        c.fovY = a.fovY + (b.fovY - a.fovY) * t
        return c
    }
}

struct Ray {
    var origin: Vec3
    var direction: Vec3

    func at(_ t: Float) -> Vec3 { origin + direction * t }

    /// Intersection parameter with the horizontal plane z = h, nil when parallel or behind.
    func intersectHorizontalPlane(z h: Float) -> Float? {
        guard abs(direction.z) > 1e-6 else { return nil }
        let t = (h - origin.z) / direction.z
        return t > 0 ? t : nil
    }
}

extension BoundingBox {
    var corners: [Vec3] {
        [Vec3(min.x, min.y, min.z), Vec3(max.x, min.y, min.z), Vec3(min.x, max.y, min.z), Vec3(max.x, max.y, min.z),
         Vec3(min.x, min.y, max.z), Vec3(max.x, min.y, max.z), Vec3(min.x, max.y, max.z), Vec3(max.x, max.y, max.z)]
    }

    func transformed(by m: simd_float4x4) -> BoundingBox {
        guard !isEmpty else { return self }
        var b = BoundingBox.empty
        for c in corners { b.expand(m.transformPoint(c)) }
        return b
    }

    /// Slab test. Returns entry distance (≥ 0) or nil.
    func intersect(_ ray: Ray) -> Float? {
        var tmin: Float = 0
        var tmax: Float = .greatestFiniteMagnitude
        for a in 0..<3 {
            let o = ray.origin[a], d = ray.direction[a]
            if abs(d) < 1e-12 {
                if o < min[a] || o > max[a] { return nil }
            } else {
                var t0 = (min[a] - o) / d
                var t1 = (max[a] - o) / d
                if t0 > t1 { swap(&t0, &t1) }
                tmin = Swift.max(tmin, t0)
                tmax = Swift.min(tmax, t1)
                if tmin > tmax { return nil }
            }
        }
        return tmin
    }
}
