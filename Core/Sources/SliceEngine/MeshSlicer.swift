import Foundation
import simd
import SliceKit

/// Cuts triangle meshes with horizontal planes and chains the intersection segments into closed loops.
enum MeshSlicer {
    private struct Seg {
        var startKey: UInt64
        var endKey: UInt64
        var p: Vec2
        var q: Vec2
    }

    /// - Parameters:
    ///   - mesh: mesh in world (bed) coordinates.
    ///   - zs: ascending slice plane heights.
    /// - Returns: for each plane, the raw oriented loops (outer boundaries counter-clockwise for a well-formed mesh).
    static func slice(mesh: Mesh, zs: [Double], isCancelled: @escaping @Sendable () -> Bool) -> [[Polygon]] {
        let n = zs.count
        guard n > 0, mesh.triangleCount > 0 else { return [[Polygon]](repeating: [], count: n) }
        let zf = zs.map { Float($0) }

        // Bucket triangles by the planes they cross: plane k is crossed when zmin < z_k <= zmax.
        var buckets = [[Int32]](repeating: [], count: n)
        let verts = mesh.vertices
        let idx = mesh.indices
        for t in 0..<mesh.triangleCount {
            let a = verts[Int(idx[t * 3])].z, b = verts[Int(idx[t * 3 + 1])].z, c = verts[Int(idx[t * 3 + 2])].z
            let lo = Swift.min(a, Swift.min(b, c)), hi = Swift.max(a, Swift.max(b, c))
            if lo == hi { continue }
            // first k with z_k > lo
            var l = 0, r = n
            while l < r {
                let m = (l + r) / 2
                if zf[m] > lo { r = m } else { l = m + 1 }
            }
            var k = l
            while k < n && zf[k] <= hi {
                buckets[k].append(Int32(t))
                k += 1
            }
        }

        let meshBox = UncheckedBox(value: mesh)
        let bucketBox = UncheckedBox(value: buckets)
        return parallelMap(n) { k in
            if isCancelled() { return [] }
            return sliceLayer(mesh: meshBox.value, tris: bucketBox.value[k], z: zf[k])
        }
    }

    private static func sliceLayer(mesh: Mesh, tris: [Int32], z: Float) -> [Polygon] {
        if tris.isEmpty { return [] }
        let verts = mesh.vertices
        let idx = mesh.indices
        var segs: [Seg] = []
        segs.reserveCapacity(tris.count)

        @inline(__always) func edgeKey(_ i: UInt32, _ j: UInt32) -> UInt64 {
            i < j ? (UInt64(i) << 32 | UInt64(j)) : (UInt64(j) << 32 | UInt64(i))
        }
        @inline(__always) func crossPoint(_ a: Vec3, _ b: Vec3) -> Vec2 {
            let t = Double(z - a.z) / Double(b.z - a.z)
            return Vec2(Double(a.x) + (Double(b.x) - Double(a.x)) * t, Double(a.y) + (Double(b.y) - Double(a.y)) * t)
        }

        for t32 in tris {
            let t = Int(t32)
            let i0 = idx[t * 3], i1 = idx[t * 3 + 1], i2 = idx[t * 3 + 2]
            let a = verts[Int(i0)], b = verts[Int(i1)], c = verts[Int(i2)]
            let ua = a.z >= z, ub = b.z >= z, uc = c.z >= z
            // Find the two edges whose endpoints lie on different sides.
            if ua == ub && ub == uc { continue }
            var k0: UInt64 = 0, k1: UInt64 = 0
            var p0 = Vec2(0, 0), p1 = Vec2(0, 0)
            // Exactly two of the three edges cross the plane.
            if ua != ub {
                k0 = edgeKey(i0, i1)
                p0 = crossPoint(a, b)
                if ub != uc {
                    k1 = edgeKey(i1, i2)
                    p1 = crossPoint(b, c)
                } else {
                    k1 = edgeKey(i2, i0)
                    p1 = crossPoint(c, a)
                }
            } else {
                k0 = edgeKey(i1, i2)
                p0 = crossPoint(b, c)
                k1 = edgeKey(i2, i0)
                p1 = crossPoint(c, a)
            }
            // Orient so the solid is on the left: direction = z × n.
            let nrm = simd_cross(b - a, c - a)
            let dir = Vec2(Double(-nrm.y), Double(nrm.x))
            if dot2(p1 - p0, dir) < 0 {
                segs.append(Seg(startKey: k1, endKey: k0, p: p1, q: p0))
            } else {
                segs.append(Seg(startKey: k0, endKey: k1, p: p0, q: p1))
            }
        }
        if segs.isEmpty { return [] }

        // Chain: follow endKey → a segment starting (or, for badly oriented meshes, ending) at that edge.
        var byStart: [UInt64: Int32] = [:]
        byStart.reserveCapacity(segs.count)
        var nextSameStart = [Int32](repeating: -1, count: segs.count)
        var byEnd: [UInt64: Int32] = [:]
        var nextSameEnd = [Int32](repeating: -1, count: segs.count)
        byEnd.reserveCapacity(segs.count)
        for (i, s) in segs.enumerated() {
            if let prev = byStart[s.startKey] { nextSameStart[i] = prev }
            byStart[s.startKey] = Int32(i)
            if let prev = byEnd[s.endKey] { nextSameEnd[i] = prev }
            byEnd[s.endKey] = Int32(i)
        }
        var used = [Bool](repeating: false, count: segs.count)
        var loops: [Polygon] = []

        func findNext(_ key: UInt64) -> (Int, Bool)? {
            var c = byStart[key] ?? -1
            while c >= 0 {
                if !used[Int(c)] { return (Int(c), false) }
                c = nextSameStart[Int(c)]
            }
            c = byEnd[key] ?? -1
            while c >= 0 {
                if !used[Int(c)] { return (Int(c), true) }
                c = nextSameEnd[Int(c)]
            }
            return nil
        }

        for start in 0..<segs.count where !used[start] {
            used[start] = true
            var loop: Polygon = [segs[start].p]
            let firstKey = segs[start].startKey
            var key = segs[start].endKey
            var lastPoint = segs[start].q
            var closed = false
            while true {
                if key == firstKey {
                    closed = true
                    break
                }
                guard let (ni, flipped) = findNext(key) else { break }
                used[ni] = true
                let s = segs[ni]
                if flipped {
                    loop.append(s.q)
                    key = s.startKey
                    lastPoint = s.p
                } else {
                    loop.append(s.p)
                    key = s.endKey
                    lastPoint = s.q
                }
            }
            if !closed {
                // Open chain (hole in the mesh): keep the dangling end and close the gap straight across.
                loop.append(lastPoint)
            }
            if loop.count >= 3 {
                let simplified = simplifyClosed(loop, tolerance: 0.008)
                if simplified.count >= 3, abs(signedArea(simplified)) > 1e-4 {
                    loops.append(simplified)
                }
            }
        }
        return loops
    }
}

/// Decides the Z position and thickness of every layer.
enum LayerPlanner {
    struct LayerZ {
        var bottom: Double
        var top: Double
        var height: Double { top - bottom }
        var sliceZ: Double { (top + bottom) * 0.5 }
    }

    static func plan(objects: [Mesh], settings: PrintSettings) -> [LayerZ] {
        let p = settings.process
        var maxZ = 0.0
        for m in objects where !m.bounds.isEmpty { maxZ = Swift.max(maxZ, Double(m.bounds.max.z)) }
        maxZ = Swift.min(maxZ, settings.printer.maxHeight)
        let nozzle = settings.printer.nozzleDiameter
        let first = Swift.max(0.05, Swift.min(p.firstLayerHeight, nozzle * 0.9))
        let base = Swift.max(0.04, Swift.min(p.layerHeight, nozzle * 0.9))
        guard maxZ > first * 0.5 else { return [] }

        var layers: [LayerZ] = [LayerZ(bottom: 0, top: first)]
        if p.adaptiveLayers && !p.spiralVase {
            let lo = Swift.max(0.04, Swift.min(p.adaptiveMinHeight, base))
            let hi = Swift.max(base, Swift.min(p.adaptiveMaxHeight, nozzle * 0.9))
            // Profile of the largest layer height that keeps the stair-step error under `cusp` at each Z.
            let binSize = 0.02
            let bins = Int((maxZ / binSize).rounded(.up)) + 2
            var allowed = [Float](repeating: Float(hi), count: bins)
            let cusp = base * 0.4
            for m in objects {
                for t in 0..<m.triangleCount {
                    let (a, b, c) = m.triangle(t)
                    let n = simd_cross(b - a, c - a)
                    let len = simd_length(n)
                    if len < 1e-12 { continue }
                    let nz = Double(abs(n.z / len))
                    if nz < 0.02 || nz > 0.9995 { continue }
                    let h = Float(Swift.max(lo, Swift.min(hi, cusp / nz)))
                    let zlo = Swift.min(a.z, Swift.min(b.z, c.z)), zhi = Swift.max(a.z, Swift.max(b.z, c.z))
                    let b0 = Swift.max(0, Int(Double(zlo) / binSize)), b1 = Swift.min(bins - 1, Int(Double(zhi) / binSize))
                    if b0 > b1 { continue }
                    for i in b0...b1 where allowed[i] > h { allowed[i] = h }
                }
            }
            var z = first
            var prev = base
            while z < maxZ - 1e-6 {
                var h = Swift.min(hi, prev * 1.5)
                // Shrink until the whole span satisfies its own limit.
                for _ in 0..<8 {
                    let b0 = Swift.min(bins - 1, Int(z / binSize)), b1 = Swift.min(bins - 1, Int((z + h) / binSize))
                    var m = Float(hi)
                    for i in b0...b1 where allowed[i] < m { m = allowed[i] }
                    if Double(m) >= h - 1e-9 { break }
                    h = Swift.max(lo, Double(m))
                }
                h = (h * 100).rounded() / 100
                h = Swift.max(lo, Swift.min(hi, h))
                if maxZ - (z + h) < lo * 0.5 { h = maxZ - z }
                layers.append(LayerZ(bottom: z, top: z + h))
                z += h
                prev = h
            }
        } else {
            var z = first
            while z < maxZ - base * 0.5 {
                layers.append(LayerZ(bottom: z, top: z + base))
                z += base
            }
        }
        return layers
    }
}
