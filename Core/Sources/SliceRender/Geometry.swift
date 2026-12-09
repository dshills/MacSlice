import Foundation
import Metal
import simd
import SliceKit

// MARK: - Mesh vertex buffers

/// De-indexed mesh vertices: position (float3) + crease-aware smooth normal + face normal (both 10-10-10-2 packed).
enum MeshVertexBuilder {
    static let stride = 20

    @inline(__always)
    static func pack(_ n: Vec3) -> UInt32 {
        @inline(__always) func q(_ v: Float) -> UInt32 {
            let c = max(-1, min(1, v.isFinite ? v : 0))
            return UInt32(bitPattern: Int32((c * 511).rounded())) & 0x3FF
        }
        return q(n.x) | (q(n.y) << 10) | (q(n.z) << 20)
    }

    /// Returns raw vertex bytes (`stride` per vertex, 3 vertices per triangle).
    static func build(mesh: Mesh, creaseAngleDegrees: Float = 38) -> (bytes: UnsafeMutableRawPointer, vertexCount: Int) {
        let triCount = mesh.triangleCount
        let vcount = triCount * 3
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: max(vcount, 1) * stride, alignment: 4)
        guard triCount > 0 else { return (bytes, 0) }
        let cosCrease = cos(creaseAngleDegrees * .pi / 180)
        let vertCount = mesh.vertices.count

        mesh.vertices.withUnsafeBufferPointer { verts in
            mesh.indices.withUnsafeBufferPointer { idx in
                // Unit face normals and areas.
                let faceN = UnsafeMutablePointer<Vec3>.allocate(capacity: triCount)
                let faceA = UnsafeMutablePointer<Float>.allocate(capacity: triCount)
                defer {
                    faceN.deallocate()
                    faceA.deallocate()
                }
                let chunk = 16384
                let chunks = (triCount + chunk - 1) / chunk
                DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                    let lo = ci * chunk, hi = min(triCount, lo + chunk)
                    for t in lo..<hi {
                        let a = verts[Int(idx[t * 3])], b = verts[Int(idx[t * 3 + 1])], c = verts[Int(idx[t * 3 + 2])]
                        let n = simd_cross(b - a, c - a)
                        let l = simd_length(n)
                        faceA[t] = l
                        faceN[t] = l > 1e-20 ? n / l : .zero
                    }
                }
                // Vertex → faces adjacency (CSR).
                let offsets = UnsafeMutablePointer<Int32>.allocate(capacity: vertCount + 1)
                offsets.initialize(repeating: 0, count: vertCount + 1)
                defer { offsets.deallocate() }
                for i in 0..<(triCount * 3) { offsets[Int(idx[i]) + 1] += 1 }
                for v in 0..<vertCount { offsets[v + 1] += offsets[v] }
                let cursor = UnsafeMutablePointer<Int32>.allocate(capacity: vertCount)
                cursor.update(from: offsets, count: vertCount)
                defer { cursor.deallocate() }
                let adj = UnsafeMutablePointer<Int32>.allocate(capacity: triCount * 3)
                defer { adj.deallocate() }
                for t in 0..<triCount {
                    for k in 0..<3 {
                        let v = Int(idx[t * 3 + k])
                        adj[Int(cursor[v])] = Int32(t)
                        cursor[v] += 1
                    }
                }
                DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                    let lo = ci * chunk, hi = min(triCount, lo + chunk)
                    for t in lo..<hi {
                        let fn = faceN[t]
                        let packedFace = pack(fn)
                        for k in 0..<3 {
                            let v = Int(idx[t * 3 + k])
                            var sum = Vec3.zero
                            let start = Int(offsets[v]), end = Int(offsets[v + 1])
                            if end - start <= 64 {
                                for j in start..<end {
                                    let g = Int(adj[j])
                                    if simd_dot(faceN[g], fn) >= cosCrease { sum += faceN[g] * faceA[g] }
                                }
                            } else {
                                sum = fn
                            }
                            let l = simd_length(sum)
                            let sn = l > 1e-20 ? sum / l : fn
                            let p = bytes + (t * 3 + k) * stride
                            let pos = verts[v]
                            p.storeBytes(of: pos.x, toByteOffset: 0, as: Float.self)
                            p.storeBytes(of: pos.y, toByteOffset: 4, as: Float.self)
                            p.storeBytes(of: pos.z, toByteOffset: 8, as: Float.self)
                            p.storeBytes(of: pack(sn), toByteOffset: 12, as: UInt32.self)
                            p.storeBytes(of: packedFace, toByteOffset: 16, as: UInt32.self)
                        }
                    }
                }
            }
        }
        return (bytes, vcount)
    }
}

// MARK: - Tool path instances

/// GPU instance stream for a sliced print: one 48-byte record per drawable move, in print order.
final class ToolpathBuffers: @unchecked Sendable {
    static let instanceStride = 48

    let buffer: MTLBuffer?
    let instanceCount: Int
    /// `layerStart[i]` = first instance of layer i; count = layers + 1.
    let layerStart: [Int]
    let speedRange: ClosedRange<Float>
    let heightRange: ClosedRange<Float>
    let widthRange: ClosedRange<Float>
    let fanRange: ClosedRange<Float>
    let flowRange: ClosedRange<Float>
    let bounds: BoundingBox

    var layerCount: Int { layerStart.count - 1 }

    init(buffer: MTLBuffer?, instanceCount: Int, layerStart: [Int], speedRange: ClosedRange<Float>,
         heightRange: ClosedRange<Float>, widthRange: ClosedRange<Float>, fanRange: ClosedRange<Float>,
         flowRange: ClosedRange<Float>, bounds: BoundingBox) {
        self.buffer = buffer
        self.instanceCount = instanceCount
        self.layerStart = layerStart
        self.speedRange = speedRange
        self.heightRange = heightRange
        self.widthRange = widthRange
        self.fanRange = fanRange
        self.flowRange = flowRange
        self.bounds = bounds
    }

    func range(for mode: ToolpathColorMode) -> ClosedRange<Float> {
        switch mode {
        case .feature, .filament: return 0...1
        case .speed: return speedRange
        case .layerHeight: return heightRange
        case .lineWidth: return widthRange
        case .fan: return fanRange
        case .flow: return flowRange
        }
    }

    /// End position of an instance (for the nozzle marker).
    func endPosition(ofInstance i: Int) -> Vec3? {
        guard let buffer, i >= 0, i < instanceCount else { return nil }
        let p = buffer.contents() + i * ToolpathBuffers.instanceStride + 16
        return Vec3(p.load(fromByteOffset: 0, as: Float.self),
                    p.load(fromByteOffset: 4, as: Float.self),
                    p.load(fromByteOffset: 8, as: Float.self))
    }
}

enum ToolpathBuilder {
    private struct Acc {
        var speed: (Float, Float) = (.greatestFiniteMagnitude, -.greatestFiniteMagnitude)
        var height: (Float, Float) = (.greatestFiniteMagnitude, -.greatestFiniteMagnitude)
        var width: (Float, Float) = (.greatestFiniteMagnitude, -.greatestFiniteMagnitude)
        var fan: (Float, Float) = (.greatestFiniteMagnitude, -.greatestFiniteMagnitude)
        var flow: (Float, Float) = (.greatestFiniteMagnitude, -.greatestFiniteMagnitude)
        var bounds = BoundingBox.empty

        @inline(__always) static func add(_ r: inout (Float, Float), _ v: Float) {
            if v < r.0 { r.0 = v }
            if v > r.1 { r.1 = v }
        }
        mutating func merge(_ o: Acc) {
            Acc.add(&speed, o.speed.0); Acc.add(&speed, o.speed.1)
            Acc.add(&height, o.height.0); Acc.add(&height, o.height.1)
            Acc.add(&width, o.width.0); Acc.add(&width, o.width.1)
            Acc.add(&fan, o.fan.0); Acc.add(&fan, o.fan.1)
            Acc.add(&flow, o.flow.0); Acc.add(&flow, o.flow.1)
            bounds = bounds.union(o.bounds)
        }
    }

    @inline(__always)
    private static func isDrawable(_ m: ToolMove, from p: Vec3) -> Bool {
        guard m.feature.isExtrusion || m.feature == .travel else { return false }
        let dx = m.x - p.x, dy = m.y - p.y, dz = m.z - p.z
        return dx * dx + dy * dy + dz * dz > 1e-10
    }

    private static func niceRange(_ r: (Float, Float)) -> ClosedRange<Float> {
        guard r.0 <= r.1, r.0.isFinite, r.1.isFinite else { return 0...1 }
        if r.1 - r.0 < 1e-4 {
            // Degenerate: centre the single value so it maps to the middle of the gradient.
            let pad = max(abs(r.0) * 0.05, 0.01)
            return (r.0 - pad)...(r.1 + pad)
        }
        return r.0...r.1
    }

    static func build(result: SliceResult, device: MTLDevice) -> ToolpathBuffers {
        let layers = result.layers
        let n = layers.count
        var counts = [Int](repeating: 0, count: n)
        counts.withUnsafeMutableBufferPointer { cp in
            let cptr = cp.baseAddress!
            DispatchQueue.concurrentPerform(iterations: n) { li in
                let layer = layers[li]
                var p = layer.start
                var c = 0
                for m in layer.moves {
                    if isDrawable(m, from: p) { c += 1 }
                    p = Vec3(m.x, m.y, m.z)
                }
                cptr[li] = c
            }
        }
        var starts = [Int](repeating: 0, count: n + 1)
        for i in 0..<n { starts[i + 1] = starts[i] + counts[i] }
        let total = starts[n]
        guard total > 0,
              let buffer = device.makeBuffer(length: total * ToolpathBuffers.instanceStride, options: .storageModeShared)
        else {
            return ToolpathBuffers(buffer: nil, instanceCount: 0, layerStart: starts, speedRange: 0...1,
                                   heightRange: 0...1, widthRange: 0...1, fanRange: 0...1, flowRange: 0...1,
                                   bounds: .empty)
        }
        buffer.label = "Toolpath instances"
        let base = buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: total * 3)
        var accs = [Acc](repeating: Acc(), count: n)
        let startsCopy = starts
        accs.withUnsafeMutableBufferPointer { ap in
            let aptr = ap.baseAddress!
            DispatchQueue.concurrentPerform(iterations: n) { li in
                let layer = layers[li]
                var p = layer.start
                var out = base + startsCopy[li] * 3
                var acc = Acc()
                for m in layer.moves {
                    let e = Vec3(m.x, m.y, m.z)
                    if isDrawable(m, from: p) {
                        let isTravel = m.feature == .travel
                        let flow = isTravel ? 0 : m.width * m.height * m.feedrate
                        out[0] = SIMD4(p.x, p.y, p.z, isTravel ? 0 : m.width)
                        out[1] = SIMD4(e.x, e.y, e.z, isTravel ? 0 : m.height)
                        out[2] = SIMD4(m.feedrate, flow, Float(m.fan),
                                       Float(Int(m.feature.rawValue) + 32 * min(Int(m.tool), ToolpathPalette.maxTools - 1)))
                        out += 3
                        if !isTravel {
                            Acc.add(&acc.speed, m.feedrate)
                            Acc.add(&acc.height, m.height)
                            Acc.add(&acc.width, m.width)
                            Acc.add(&acc.fan, Float(m.fan))
                            Acc.add(&acc.flow, flow)
                            acc.bounds.expand(p)
                            acc.bounds.expand(e)
                        }
                    }
                    p = e
                }
                aptr[li] = acc
            }
        }
        var total_ = Acc()
        for a in accs { total_.merge(a) }
        return ToolpathBuffers(buffer: buffer, instanceCount: total, layerStart: starts,
                               speedRange: niceRange(total_.speed), heightRange: niceRange(total_.height),
                               widthRange: niceRange(total_.width), fanRange: niceRange(total_.fan),
                               flowRange: niceRange(total_.flow), bounds: total_.bounds)
    }
}

// MARK: - Helper geometry (axes, nozzle, wireframes)

struct ColorVertex {
    var position: SIMD4<Float>
    var color: SIMD4<Float>

    init(_ p: Vec3, _ c: SIMD4<Float>) {
        position = SIMD4(p.x, p.y, p.z, 1)
        color = c
    }
}

enum HelperGeometry {
    /// Cylinder (radius r0 at `from`, r1 at `to`) as triangles, with end caps.
    static func tube(from a: Vec3, to b: Vec3, r0: Float, r1: Float, color: SIMD4<Float>, segments: Int = 20) -> [ColorVertex] {
        var out: [ColorVertex] = []
        let axis = simd_normalize(b - a)
        let ref: Vec3 = abs(axis.z) < 0.9 ? Vec3(0, 0, 1) : Vec3(1, 0, 0)
        let u = simd_normalize(simd_cross(axis, ref))
        let v = simd_cross(axis, u)
        for i in 0..<segments {
            let a0 = Float(i) / Float(segments) * 2 * .pi
            let a1 = Float(i + 1) / Float(segments) * 2 * .pi
            let d0 = u * cos(a0) + v * sin(a0)
            let d1 = u * cos(a1) + v * sin(a1)
            let p00 = a + d0 * r0, p01 = a + d1 * r0
            let p10 = b + d0 * r1, p11 = b + d1 * r1
            if r1 > 0 {
                out += [ColorVertex(p00, color), ColorVertex(p01, color), ColorVertex(p11, color)]
                out += [ColorVertex(p00, color), ColorVertex(p11, color), ColorVertex(p10, color)]
                out += [ColorVertex(b, color), ColorVertex(p10, color), ColorVertex(p11, color)]
            } else {
                out += [ColorVertex(p00, color), ColorVertex(p01, color), ColorVertex(b, color)]
            }
            if r0 > 0 {
                out += [ColorVertex(a, color), ColorVertex(p01, color), ColorVertex(p00, color)]
            }
        }
        return out
    }

    static func axes(length: Float = 22) -> [ColorVertex] {
        var out: [ColorVertex] = []
        let o = Vec3(0, 0, 0)
        let r: Float = 0.55
        let head: Float = 5
        let specs: [(Vec3, SIMD3<Float>)] = [
            (Vec3(1, 0, 0), srgbToLinear(SIMD3(0.92, 0.26, 0.24))),
            (Vec3(0, 1, 0), srgbToLinear(SIMD3(0.30, 0.76, 0.28))),
            (Vec3(0, 0, 1), srgbToLinear(SIMD3(0.22, 0.48, 0.96))),
        ]
        for (dir, c) in specs {
            let col = SIMD4(c.x, c.y, c.z, 1)
            out += tube(from: o, to: o + dir * (length - head), r0: r, r1: r, color: col)
            out += tube(from: o + dir * (length - head), to: o + dir * length, r0: r * 2.6, r1: 0, color: col)
        }
        return out
    }

    /// Nozzle marker: cone with its tip at the origin pointing down, plus a short heater block cylinder.
    static func nozzle() -> [ColorVertex] {
        let brass = srgbToLinear(SIMD3(0.86, 0.68, 0.30))
        let steel = srgbToLinear(SIMD3(0.70, 0.72, 0.76))
        var out = tube(from: Vec3(0, 0, 4), to: Vec3(0, 0, 0), r0: 2.6, r1: 0.25, color: SIMD4(brass.x, brass.y, brass.z, 1), segments: 28)
        out += tube(from: Vec3(0, 0, 4), to: Vec3(0, 0, 9), r0: 3.4, r1: 3.4, color: SIMD4(steel.x, steel.y, steel.z, 1), segments: 28)
        return out
    }

    /// The unprintable parts of the bed as a triangle list lying just above the plate: a tint over
    /// each rectangle, diagonal stripes across it and a border around it.
    static func unprintableAreas(bed: BedConfig, fill: SIMD4<Float>, line: SIMD4<Float>) -> [ColorVertex] {
        var out: [ColorVertex] = []
        let z: Float = -0.012
        typealias P = SIMD2<Float>
        func fan(_ poly: [P], _ color: SIMD4<Float>, _ z: Float) {
            guard poly.count >= 3 else { return }
            for i in 1..<(poly.count - 1) {
                out.append(ColorVertex(Vec3(poly[0].x, poly[0].y, z), color))
                out.append(ColorVertex(Vec3(poly[i].x, poly[i].y, z), color))
                out.append(ColorVertex(Vec3(poly[i + 1].x, poly[i + 1].y, z), color))
            }
        }
        /// Keeps the part of a convex polygon where `n·p >= c`.
        func clip(_ poly: [P], _ n: P, _ c: Float) -> [P] {
            var res: [P] = []
            for i in 0..<poly.count {
                let a = poly[i], b = poly[(i + 1) % poly.count]
                let da = simd_dot(n, a) - c, db = simd_dot(n, b) - c
                if da >= 0 { res.append(a) }
                if (da > 0 && db < 0) || (da < 0 && db > 0) { res.append(a + (b - a) * (da / (da - db))) }
            }
            return res
        }
        for r in bed.unprintable {
            let x0 = Float(r.minX), y0 = Float(r.minY), x1 = Float(r.maxX), y1 = Float(r.maxY)
            guard x1 > x0, y1 > y0 else { continue }
            let rect: [P] = [P(x0, y0), P(x1, y0), P(x1, y1), P(x0, y1)]
            fan(rect, fill, z)
            // Stripes along x − y = c, every 4 mm, 1 mm wide (narrower on a thin strip).
            let small = Swift.min(x1 - x0, y1 - y0)
            let spacing: Float = small < 6 ? 3 : 4
            let half: Float = small < 6 ? 0.4 : 0.5
            let reach = half * Float(2).squareRoot()      // half-width measured along c
            var c = ((x0 - y1) / spacing).rounded(.down) * spacing
            while c <= x1 - y0 {
                let band = clip(clip(rect, P(1, -1), c - reach), P(-1, 1), -(c + reach))
                fan(band, line, z + 0.002)
                c += spacing
            }
            // Border, drawn inside the rectangle.
            let t = Swift.min(half * 1.2, small / 2)
            fan([P(x0, y0), P(x1, y0), P(x1, y0 + t), P(x0, y0 + t)], line, z + 0.004)
            fan([P(x0, y1 - t), P(x1, y1 - t), P(x1, y1), P(x0, y1)], line, z + 0.004)
            fan([P(x0, y0 + t), P(x0 + t, y0 + t), P(x0 + t, y1 - t), P(x0, y1 - t)], line, z + 0.004)
            fan([P(x1 - t, y0 + t), P(x1, y0 + t), P(x1, y1 - t), P(x1 - t, y1 - t)], line, z + 0.004)
        }
        return out
    }

    /// Build-volume outline as a line list.
    static func volumeLines(bed: BedConfig, color: SIMD4<Float>) -> [ColorVertex] {
        var out: [ColorVertex] = []
        let w = bed.width, d = bed.depth, h = bed.height
        func line(_ a: Vec3, _ b: Vec3, _ alpha: Float = 1) {
            var c = color
            c.w *= alpha
            out.append(ColorVertex(a, c))
            out.append(ColorVertex(b, c))
        }
        // Vertical edges fade out with height so the tall volume does not clutter the view.
        func fadedVertical(_ base: Vec3) {
            var c0 = color, c1 = color
            c0.w *= 1.0
            c1.w *= 0.55
            out.append(ColorVertex(base, c0))
            out.append(ColorVertex(base + Vec3(0, 0, h), c1))
        }
        if bed.isCircular {
            let r = w * 0.5
            let c = Vec3(w * 0.5, d * 0.5, 0)
            let seg = 96
            for i in 0..<seg {
                let a0 = Float(i) / Float(seg) * 2 * .pi
                let a1 = Float(i + 1) / Float(seg) * 2 * .pi
                let p0 = c + Vec3(cos(a0), sin(a0), 0) * r
                let p1 = c + Vec3(cos(a1), sin(a1), 0) * r
                line(p0 + Vec3(0, 0, h), p1 + Vec3(0, 0, h), 0.55)
                if i % (seg / 4) == 0 { fadedVertical(p0) }
            }
        } else {
            let z0: Float = 0
            let c: [Vec3] = [Vec3(0, 0, z0), Vec3(w, 0, z0), Vec3(w, d, z0), Vec3(0, d, z0)]
            for i in 0..<4 {
                line(c[i] + Vec3(0, 0, h), c[(i + 1) % 4] + Vec3(0, 0, h), 0.55)
                fadedVertical(c[i])
            }
        }
        return out
    }

    /// Diamond-section prism template for instanced tool paths: 16 vertices (float4), 36 indices.
    static func prismTemplate() -> (vertices: [SIMD4<Float>], indices: [UInt16]) {
        // Ring order: R, T, L, B.
        let ring: [(Float, Float)] = [(1, 0), (0, 1), (-1, 0), (0, -1)]
        var v: [SIMD4<Float>] = []
        for along in [Float(0), Float(1)] {
            for (x, y) in ring { v.append(SIMD4(x, y, along, 0)) }             // 0–3 start sides, 4–7 end sides
        }
        for (x, y) in ring { v.append(SIMD4(x, y, 0, -1)) }                     // 8–11 start cap
        for (x, y) in ring { v.append(SIMD4(x, y, 1, 1)) }                      // 12–15 end cap
        var idx: [UInt16] = []
        for i in 0..<4 {
            let j = (i + 1) % 4
            let si = UInt16(i), sj = UInt16(j), ei = UInt16(4 + i), ej = UInt16(4 + j)
            idx += [si, ej, sj, si, ei, ej]
        }
        idx += [8, 9, 10, 8, 10, 11]        // start cap: R, T, L / R, L, B
        idx += [12, 15, 14, 12, 14, 13]     // end cap: R, B, L / R, L, T
        return (v, idx)
    }
}
