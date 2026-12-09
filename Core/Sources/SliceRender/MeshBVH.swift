import Foundation
import simd
import SliceKit

/// Bounding-volume hierarchy over a mesh's triangles (mesh-local coordinates).
///
/// Built once per mesh: triangles are sorted along a Morton curve and split at the median, which gives a
/// balanced tree in O(n) with good enough quality for interactive ray casts and brush queries on
/// million-triangle meshes. Immutable after `init`, so it is safe to query from any thread.
final class MeshBVH: @unchecked Sendable {
    static let leafSize = 8

    struct Node {
        var minX: Float, minY: Float, minZ: Float
        var maxX: Float, maxY: Float, maxZ: Float
        /// Leaf: first entry in `order`. Interior: index of the right child (the left child is `self + 1`).
        var a: Int32
        /// Leaf: triangle count (> 0). Interior: 0.
        var b: Int32
    }

    let mesh: Mesh
    let triangleCount: Int
    let nodeCount: Int
    private let nodes: UnsafeMutablePointer<Node>
    /// Triangle indices in leaf order.
    private let order: UnsafeMutablePointer<UInt32>

    deinit {
        nodes.deallocate()
        order.deallocate()
    }

    init(mesh: Mesh) {
        self.mesh = mesh
        let n = mesh.triangleCount
        triangleCount = n
        order = UnsafeMutablePointer<UInt32>.allocate(capacity: max(n, 1))
        let table = MeshBVH.nodeCountTable(n)
        let total = n <= MeshBVH.leafSize ? 1 : (table[n] ?? 1)
        nodeCount = total
        nodes = UnsafeMutablePointer<Node>.allocate(capacity: max(total, 1))
        nodes.initialize(repeating: Node(minX: 0, minY: 0, minZ: 0, maxX: 0, maxY: 0, maxZ: 0, a: 0, b: 0), count: max(total, 1))
        guard n > 0 else { return }

        let b = mesh.bounds
        let size = b.max - b.min
        let inv = Vec3(size.x > 1e-12 ? 1023.99 / size.x : 0,
                       size.y > 1e-12 ? 1023.99 / size.y : 0,
                       size.z > 1e-12 ? 1023.99 / size.z : 0)
        let origin = b.min

        // --- Morton keys: (30-bit code << 32) | triangle index
        let keys = UnsafeMutablePointer<UInt64>.allocate(capacity: n)
        let scratch = UnsafeMutablePointer<UInt64>.allocate(capacity: n)
        defer {
            keys.deallocate()
            scratch.deallocate()
        }
        let orderPtr = order
        let nodePtr = nodes
        mesh.vertices.withUnsafeBufferPointer { verts in
            mesh.indices.withUnsafeBufferPointer { idx in
                let chunk = 32768
                let chunks = (n + chunk - 1) / chunk
                DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                    let lo = ci * chunk, hi = min(n, lo + chunk)
                    for t in lo..<hi {
                        let c = (verts[Int(idx[t * 3])] + verts[Int(idx[t * 3 + 1])] + verts[Int(idx[t * 3 + 2])]) * (1.0 / 3.0)
                        let q = (c - origin) * inv
                        let code = MeshBVH.spread(q.x) | (MeshBVH.spread(q.y) << 1) | (MeshBVH.spread(q.z) << 2)
                        keys[t] = (UInt64(code) << 32) | UInt64(t)
                    }
                }

                // --- LSD radix sort on the 30 code bits, 10 bits per pass
                var src = keys, dst = scratch
                let counts = UnsafeMutablePointer<Int>.allocate(capacity: 1024)
                defer { counts.deallocate() }
                for pass in 0..<3 {
                    let shift = UInt64(32 + pass * 10)
                    counts.initialize(repeating: 0, count: 1024)
                    for i in 0..<n { counts[Int((src[i] >> shift) & 1023)] += 1 }
                    var sum = 0
                    for k in 0..<1024 {
                        let c = counts[k]
                        counts[k] = sum
                        sum += c
                    }
                    for i in 0..<n {
                        let v = src[i]
                        let k = Int((v >> shift) & 1023)
                        dst[counts[k]] = v
                        counts[k] += 1
                    }
                    swap(&src, &dst)
                }
                for i in 0..<n { orderPtr[i] = UInt32(truncatingIfNeeded: src[i]) }

                // --- Median-split tree over the sorted order, bounds bottom-up
                MeshBVH.build(nodes: nodePtr, order: orderPtr, verts: verts, idx: idx, table: table, node: 0, lo: 0, hi: n, depth: 0)
            }
        }
    }

    @inline(__always)
    private static func spread(_ v: Float) -> UInt32 {
        var x = UInt32(max(0, min(1023, v.isFinite ? v : 0)))
        x = (x | (x << 16)) & 0x030000FF
        x = (x | (x << 8)) & 0x0300F00F
        x = (x | (x << 4)) & 0x030C30C3
        x = (x | (x << 2)) & 0x09249249
        return x
    }

    /// Node counts of every subtree size that occurs when splitting `n` triangles at the median. The count is
    /// a pure function of the size, so sibling subtrees can be built in parallel into a preallocated array.
    static func nodeCountTable(_ n: Int) -> [Int: Int] {
        var memo: [Int: Int] = [:]
        func f(_ n: Int) -> Int {
            if n <= leafSize { return 1 }
            if let m = memo[n] { return m }
            let left = n / 2
            let r = 1 + f(left) + f(n - left)
            memo[n] = r
            return r
        }
        _ = f(n)
        return memo
    }

    private static func build(nodes: UnsafeMutablePointer<Node>, order: UnsafeMutablePointer<UInt32>,
                              verts: UnsafeBufferPointer<Vec3>, idx: UnsafeBufferPointer<UInt32>,
                              table: [Int: Int], node: Int, lo: Int, hi: Int, depth: Int) {
        let count = hi - lo
        if count <= leafSize {
            var mn = Vec3(repeating: .greatestFiniteMagnitude)
            var mx = Vec3(repeating: -.greatestFiniteMagnitude)
            for i in lo..<hi {
                let t = Int(order[i])
                for k in 0..<3 {
                    let p = verts[Int(idx[t * 3 + k])]
                    mn = simd_min(mn, p)
                    mx = simd_max(mx, p)
                }
            }
            nodes[node] = Node(minX: mn.x, minY: mn.y, minZ: mn.z, maxX: mx.x, maxY: mx.y, maxZ: mx.z,
                               a: Int32(lo), b: Int32(count))
            return
        }
        let leftCount = count / 2
        let mid = lo + leftCount
        let left = node + 1
        let right = left + (leftCount <= leafSize ? 1 : (table[leftCount] ?? 1))
        if depth < 4 && count > 65536 {
            DispatchQueue.concurrentPerform(iterations: 2) { side in
                if side == 0 {
                    build(nodes: nodes, order: order, verts: verts, idx: idx, table: table, node: left, lo: lo, hi: mid, depth: depth + 1)
                } else {
                    build(nodes: nodes, order: order, verts: verts, idx: idx, table: table, node: right, lo: mid, hi: hi, depth: depth + 1)
                }
            }
        } else {
            build(nodes: nodes, order: order, verts: verts, idx: idx, table: table, node: left, lo: lo, hi: mid, depth: depth + 1)
            build(nodes: nodes, order: order, verts: verts, idx: idx, table: table, node: right, lo: mid, hi: hi, depth: depth + 1)
        }
        let l = nodes[left], r = nodes[right]
        nodes[node] = Node(minX: min(l.minX, r.minX), minY: min(l.minY, r.minY), minZ: min(l.minZ, r.minZ),
                           maxX: max(l.maxX, r.maxX), maxY: max(l.maxY, r.maxY), maxZ: max(l.maxZ, r.maxZ),
                           a: Int32(right), b: 0)
    }

    // MARK: Queries

    @inline(__always)
    private static func slab(_ nd: Node, _ o: Vec3, _ invD: Vec3, _ tMax: Float) -> Float? {
        let t0 = (Vec3(nd.minX, nd.minY, nd.minZ) - o) * invD
        let t1 = (Vec3(nd.maxX, nd.maxY, nd.maxZ) - o) * invD
        let lo = simd_min(t0, t1), hi = simd_max(t0, t1)
        let tn = max(max(lo.x, lo.y), max(lo.z, 0))
        let tf = min(min(hi.x, hi.y), min(hi.z, tMax))
        return tn <= tf ? tn : nil
    }

    /// Nearest ray hit (two-sided Möller–Trumbore). `direction` need not be normalised; `t` is in units of it.
    func nearestHit(origin: Vec3, direction: Vec3) -> (t: Float, triangle: Int)? {
        guard triangleCount > 0 else { return nil }
        // Avoid infinities from axis-parallel rays; a huge finite inverse behaves the same in the slab test.
        @inline(__always) func safeInv(_ v: Float) -> Float {
            abs(v) > 1e-20 ? 1 / v : (v < 0 ? -1e20 : 1e20)
        }
        let invD = Vec3(safeInv(direction.x), safeInv(direction.y), safeInv(direction.z))
        var best = Float.greatestFiniteMagnitude
        var bestTri = -1
        let nodes = self.nodes, order = self.order
        mesh.vertices.withUnsafeBufferPointer { v in
            mesh.indices.withUnsafeBufferPointer { idx in
                withUnsafeTemporaryAllocation(of: Int32.self, capacity: 96) { stack in
                    var sp = 0
                    stack[0] = 0
                    sp = 1
                    while sp > 0 {
                        sp -= 1
                        let ni = Int(stack[sp])
                        let nd = nodes[ni]
                        guard MeshBVH.slab(nd, origin, invD, best) != nil else { continue }
                        if nd.b > 0 {
                            let start = Int(nd.a)
                            for i in start..<(start + Int(nd.b)) {
                                let t = Int(order[i])
                                let a = v[Int(idx[t * 3])]
                                let e1 = v[Int(idx[t * 3 + 1])] - a
                                let e2 = v[Int(idx[t * 3 + 2])] - a
                                let pv = simd_cross(direction, e2)
                                let det = simd_dot(e1, pv)
                                if abs(det) < 1e-12 { continue }
                                let invDet = 1 / det
                                let tv = origin - a
                                let u = simd_dot(tv, pv) * invDet
                                if u < 0 || u > 1 { continue }
                                let qv = simd_cross(tv, e1)
                                let w = simd_dot(direction, qv) * invDet
                                if w < 0 || u + w > 1 { continue }
                                let dist = simd_dot(e2, qv) * invDet
                                if dist > 1e-5 && dist < best {
                                    best = dist
                                    bestTri = t
                                }
                            }
                        } else if sp + 2 <= 96 {
                            let l = ni + 1, r = Int(nd.a)
                            let tl = MeshBVH.slab(nodes[l], origin, invD, best)
                            let tr = MeshBVH.slab(nodes[r], origin, invD, best)
                            // Push the farther child first so the nearer one is visited next.
                            if let tl, let tr {
                                if tl <= tr {
                                    stack[sp] = Int32(r); stack[sp + 1] = Int32(l)
                                } else {
                                    stack[sp] = Int32(l); stack[sp + 1] = Int32(r)
                                }
                                sp += 2
                            } else if tl != nil {
                                stack[sp] = Int32(l); sp += 1
                            } else if tr != nil {
                                stack[sp] = Int32(r); sp += 1
                            }
                        }
                    }
                }
            }
        }
        return bestTri >= 0 ? (best, bestTri) : nil
    }

    /// Calls `body` with every triangle whose leaf bounds overlap the box (a conservative candidate set).
    func forEachTriangle(overlappingMin bmin: Vec3, max bmax: Vec3, _ body: (Int) -> Void) {
        guard triangleCount > 0 else { return }
        let nodes = self.nodes, order = self.order
        withUnsafeTemporaryAllocation(of: Int32.self, capacity: 96) { stack in
            var sp = 1
            stack[0] = 0
            while sp > 0 {
                sp -= 1
                let ni = Int(stack[sp])
                let nd = nodes[ni]
                if nd.minX > bmax.x || nd.maxX < bmin.x || nd.minY > bmax.y || nd.maxY < bmin.y
                    || nd.minZ > bmax.z || nd.maxZ < bmin.z { continue }
                if nd.b > 0 {
                    let start = Int(nd.a)
                    for i in start..<(start + Int(nd.b)) { body(Int(order[i])) }
                } else if sp + 2 <= 96 {
                    stack[sp] = nd.a
                    stack[sp + 1] = Int32(ni + 1)
                    sp += 2
                }
            }
        }
    }
}

/// Lazily built, thread-safe store of one `MeshBVH` per mesh.
final class MeshBVHCache: @unchecked Sendable {
    private final class Entry: @unchecked Sendable {
        let mesh: Mesh
        let group = DispatchGroup()
        var bvh: MeshBVH?
        init(mesh: Mesh) { self.mesh = mesh }
    }

    private let lock = NSLock()
    private var entries: [ObjectIdentifier: Entry] = [:]

    private func entry(for mesh: Mesh) -> Entry {
        lock.lock()
        defer { lock.unlock() }
        let key = ObjectIdentifier(mesh)
        if let e = entries[key] { return e }
        let e = Entry(mesh: mesh)
        entries[key] = e
        e.group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let built = MeshBVH(mesh: mesh)
            self.lock.lock()
            e.bvh = built
            self.lock.unlock()
            e.group.leave()
        }
        return e
    }

    /// Starts building in the background if needed.
    func prewarm(_ mesh: Mesh) {
        _ = entry(for: mesh)
    }

    /// The hierarchy for `mesh`, waiting for the build when it is still in progress.
    func get(_ mesh: Mesh) -> MeshBVH {
        let e = entry(for: mesh)
        e.group.wait()
        lock.lock()
        defer { lock.unlock() }
        return e.bvh!
    }

    /// The hierarchy only when it is already built (never blocks).
    func ready(_ mesh: Mesh) -> MeshBVH? {
        lock.lock()
        defer { lock.unlock() }
        return entries[ObjectIdentifier(mesh)]?.bvh
    }

    func prune(keeping meshes: Set<ObjectIdentifier>) {
        lock.lock()
        entries = entries.filter { meshes.contains($0.key) }
        lock.unlock()
    }
}

/// Closest point to `p` on triangle `abc` (Ericson, Real-Time Collision Detection §5.1.5).
@inline(__always)
func closestPointOnTriangle(_ p: Vec3, _ a: Vec3, _ b: Vec3, _ c: Vec3) -> Vec3 {
    let ab = b - a, ac = c - a, ap = p - a
    let d1 = simd_dot(ab, ap), d2 = simd_dot(ac, ap)
    if d1 <= 0 && d2 <= 0 { return a }
    let bp = p - b
    let d3 = simd_dot(ab, bp), d4 = simd_dot(ac, bp)
    if d3 >= 0 && d4 <= d3 { return b }
    let vc = d1 * d4 - d3 * d2
    if vc <= 0 && d1 >= 0 && d3 <= 0 {
        let v = d1 / (d1 - d3)
        return a + ab * v
    }
    let cp = p - c
    let d5 = simd_dot(ab, cp), d6 = simd_dot(ac, cp)
    if d6 >= 0 && d5 <= d6 { return c }
    let vb = d5 * d2 - d1 * d6
    if vb <= 0 && d2 >= 0 && d6 <= 0 {
        let w = d2 / (d2 - d6)
        return a + ac * w
    }
    let va = d3 * d6 - d5 * d4
    if va <= 0 && (d4 - d3) >= 0 && (d5 - d6) >= 0 {
        let w = (d4 - d3) / ((d4 - d3) + (d5 - d6))
        return b + (c - b) * w
    }
    let denom = 1 / (va + vb + vc)
    let v = vb * denom, w = vc * denom
    return a + ab * v + ac * w
}
