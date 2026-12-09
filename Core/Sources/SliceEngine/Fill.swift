import Foundation
import simd
import SliceKit

/// Parallel scan lines clipped to a polygon set, in a frame rotated so lines run along +X.
struct ScanRows {
    var ys: [Double] = []
    /// Sorted crossing pairs per row: [x0, x1, x0, x1, …]
    var xs: [[Double]] = []
    var cosA = 1.0
    var sinA = 0.0

    @inline(__always) func toWorld(_ x: Double, _ y: Double) -> Vec2 {
        Vec2(x * cosA - y * sinA, x * sinA + y * cosA)
    }
}

enum Fill {
    /// Intersects scan lines (direction `angle` radians, `spacing` apart, aligned to a global grid shifted by
    /// `phase`) with the polygons using the even-odd rule.
    static func scan(polygons: [Polygon], angle: Double, spacing: Double, phase: Double = 0, minLength: Double = 0.1) -> ScanRows {
        var out = ScanRows()
        out.cosA = cos(angle)
        out.sinA = sin(angle)
        guard spacing > 1e-6 else { return out }
        let c = out.cosA, s = out.sinA
        var minY = Double.infinity, maxY = -Double.infinity
        var rot: [[Vec2]] = []
        rot.reserveCapacity(polygons.count)
        for p in polygons where p.count >= 3 {
            var r = [Vec2](repeating: Vec2(0, 0), count: p.count)
            for i in 0..<p.count {
                let q = p[i]
                let v = Vec2(q.x * c + q.y * s, -q.x * s + q.y * c)
                r[i] = v
                if v.y < minY { minY = v.y }
                if v.y > maxY { maxY = v.y }
            }
            rot.append(r)
        }
        guard minY < maxY else { return out }
        let kMin = Int(((minY - phase) / spacing).rounded(.up))
        let kMax = Int(((maxY - phase) / spacing).rounded(.down))
        guard kMax >= kMin, kMax - kMin < 200_000 else { return out }
        let rowCount = kMax - kMin + 1
        var rows = [[Double]](repeating: [], count: rowCount)
        for r in rot {
            var a = r[r.count - 1]
            for b in r {
                defer { a = b }
                if a.y == b.y { continue }
                let lo = Swift.min(a.y, b.y), hi = Swift.max(a.y, b.y)
                // rows with lo <= y < hi
                let k0 = Swift.max(kMin, Int(((lo - phase) / spacing).rounded(.up)))
                var k1 = Int(((hi - phase) / spacing).rounded(.up)) - 1
                k1 = Swift.min(kMax, k1)
                if k1 < k0 { continue }
                let inv = (b.x - a.x) / (b.y - a.y)
                for k in k0...k1 {
                    let y = Double(k) * spacing + phase
                    rows[k - kMin].append(a.x + (y - a.y) * inv)
                }
            }
        }
        out.ys.reserveCapacity(rowCount)
        out.xs.reserveCapacity(rowCount)
        for k in 0..<rowCount {
            var r = rows[k]
            r.sort()
            var pairs: [Double] = []
            pairs.reserveCapacity(r.count)
            var i = 0
            while i + 1 < r.count {
                if r[i + 1] - r[i] >= minLength {
                    pairs.append(r[i])
                    pairs.append(r[i + 1])
                }
                i += 2
            }
            out.ys.append(Double(k + kMin) * spacing + phase)
            out.xs.append(pairs)
        }
        return out
    }

    /// Chains scan segments of adjacent rows into zig-zag polylines.
    /// - Parameters:
    ///   - maxConnect: longest allowed connecting move between rows.
    ///   - monotonic: only extend a chain when every overlapping segment of the previous row is already printed,
    ///     so lines are always laid next to an existing neighbour from the same side.
    ///   - canConnect: optional veto for a connection (world coordinates).
    static func link(_ rows: ScanRows, maxConnect: Double, monotonic: Bool,
                     canConnect: ((Vec2, Vec2) -> Bool)? = nil) -> [[Vec2]] {
        var used: [[Bool]] = rows.xs.map { [Bool](repeating: false, count: $0.count / 2) }
        var out: [[Vec2]] = []
        let maxC2 = maxConnect * maxConnect
        for r0 in 0..<rows.xs.count {
            for s0 in 0..<used[r0].count where !used[r0][s0] {
                var path: [Vec2] = []
                var r = r0, s = s0
                var leftToRight = true
                while true {
                    used[r][s] = true
                    let xa = rows.xs[r][s * 2], xb = rows.xs[r][s * 2 + 1]
                    let y = rows.ys[r]
                    let endX: Double
                    if leftToRight {
                        path.append(rows.toWorld(xa, y))
                        path.append(rows.toWorld(xb, y))
                        endX = xb
                    } else {
                        path.append(rows.toWorld(xb, y))
                        path.append(rows.toWorld(xa, y))
                        endX = xa
                    }
                    let nr = r + 1
                    guard nr < rows.xs.count else { break }
                    let dy = rows.ys[nr] - y
                    // Pick the unused segment in the next row whose nearer end is closest to where we are.
                    var best = -1
                    var bestD = maxC2
                    var bestStartsLeft = true
                    for c in 0..<used[nr].count where !used[nr][c] {
                        let ca = rows.xs[nr][c * 2], cb = rows.xs[nr][c * 2 + 1]
                        let da = (ca - endX) * (ca - endX) + dy * dy
                        let db = (cb - endX) * (cb - endX) + dy * dy
                        if da < bestD {
                            bestD = da
                            best = c
                            bestStartsLeft = true
                        }
                        if db < bestD {
                            bestD = db
                            best = c
                            bestStartsLeft = false
                        }
                    }
                    guard best >= 0 else { break }
                    if monotonic {
                        let ca = rows.xs[nr][best * 2], cb = rows.xs[nr][best * 2 + 1]
                        var blocked = false
                        for p in 0..<used[r].count where !used[r][p] {
                            let pa = rows.xs[r][p * 2], pb = rows.xs[r][p * 2 + 1]
                            if pa < cb && pb > ca {
                                blocked = true
                                break
                            }
                        }
                        if blocked { break }
                    }
                    if let canConnect {
                        // Test between points pulled slightly into each segment so a connection that runs
                        // along the boundary is not rejected by rounding.
                        let inset = 0.05
                        let fromX = leftToRight ? endX - inset : endX + inset
                        let nx = bestStartsLeft ? rows.xs[nr][best * 2] + inset : rows.xs[nr][best * 2 + 1] - inset
                        if !canConnect(rows.toWorld(fromX, y), rows.toWorld(nx, rows.ys[nr])) { break }
                    }
                    r = nr
                    s = best
                    leftToRight = bestStartsLeft
                }
                if path.count >= 2 { out.append(path) }
            }
        }
        return out
    }

    /// Separate straight lines (no linking).
    static func lines(_ rows: ScanRows) -> [[Vec2]] {
        var out: [[Vec2]] = []
        for r in 0..<rows.xs.count {
            let y = rows.ys[r]
            var i = 0
            // Alternate direction row by row to shorten travel.
            let flip = r % 2 == 1
            let row = rows.xs[r]
            while i + 1 < row.count {
                let a = rows.toWorld(row[i], y), b = rows.toWorld(row[i + 1], y)
                out.append(flip ? [b, a] : [a, b])
                i += 2
            }
        }
        return out
    }

    /// Solid rectilinear fill: tightly spaced zig-zag lines.
    static func solid(polygons: [Polygon], angle: Double, spacing: Double, monotonic: Bool = true) -> [[Vec2]] {
        let rows = scan(polygons: polygons, angle: angle, spacing: spacing, phase: spacing * 0.5, minLength: spacing * 0.4)
        return link(rows, maxConnect: spacing * 3.5, monotonic: monotonic)
    }

    /// Closed loops stepping inward by `spacing` until nothing is left.
    static func concentric(region: Region, spacing: Double, maxLoops: Int = 400) -> [Polygon] {
        var out: [Polygon] = []
        var d = spacing * 0.5
        for _ in 0..<maxLoops {
            let r = region.offset(-d)
            if r.isEmpty { break }
            let polys = r.polygons(minArea: spacing * spacing * 0.5)
            if polys.isEmpty { break }
            out.append(contentsOf: polys)
            d += spacing
        }
        return out
    }

    /// Sparse infill for one layer.
    /// - Parameter lineSpacing: centre distance that plain parallel lines would need for the requested density.
    static func sparse(pattern: InfillPattern, region: Region, polygons: [Polygon], edges: EdgeSet,
                       lineSpacing s: Double, baseAngle: Double, layerIndex: Int, z: Double) -> [[Vec2]] {
        let connect = boundaryConnector(edges)
        switch pattern {
        case .lines:
            let ang = baseAngle + (layerIndex % 2 == 0 ? 0 : .pi / 2)
            let rows = scan(polygons: polygons, angle: ang, spacing: s, minLength: 0.4)
            return link(rows, maxConnect: s * 2.2, monotonic: false, canConnect: connect)
        case .grid:
            var out: [[Vec2]] = []
            for k in 0..<2 {
                let rows = scan(polygons: polygons, angle: baseAngle + Double(k) * .pi / 2, spacing: s * 2, minLength: 0.4)
                out.append(contentsOf: link(rows, maxConnect: s * 4.4, monotonic: false, canConnect: connect))
            }
            return out
        case .triangles:
            var out: [[Vec2]] = []
            for k in 0..<3 {
                let rows = scan(polygons: polygons, angle: baseAngle + Double(k) * .pi / 3, spacing: s * 3, minLength: 0.4)
                out.append(contentsOf: lines(rows))
            }
            return out
        case .cubic:
            var out: [[Vec2]] = []
            // Three plane families tilted 54.7° from horizontal: each line set drifts sideways with Z.
            let shift = z * 0.70710678
            for k in 0..<3 {
                let rows = scan(polygons: polygons, angle: baseAngle + Double(k) * 2 * .pi / 3, spacing: s * 3,
                                phase: shift, minLength: 0.4)
                out.append(contentsOf: lines(rows))
            }
            return out
        case .concentric:
            return concentric(region: region, spacing: s).map { loop in loop + [loop[0]] }
        case .honeycomb:
            return clipAll(honeycomb(bounds: region.bounds, side: s * 1.54, lineWidth: Swift.min(0.5, s * 0.3)), edges)
        case .gyroid:
            return clipAll(gyroid(bounds: region.bounds, period: s * 1.97, z: z), edges)
        }
    }

    /// Allows a zig-zag connection only when it stays inside the region and hugs its boundary, so
    /// connections follow the walls instead of cutting across open infill.
    static func boundaryConnector(_ edges: EdgeSet) -> (Vec2, Vec2) -> Bool {
        return { a, b in
            if edges.segmentCrosses(a, b) { return false }
            let d = b - a
            let len = (d.x * d.x + d.y * d.y).squareRoot()
            if len < 1e-6 { return true }
            let n = Vec2(-d.y, d.x) / len * 0.45
            let mid = (a + b) * 0.5
            return edges.segmentCrosses(mid - n, mid + n)
        }
    }

    private static func clipAll(_ polylines: [[Vec2]], _ edges: EdgeSet) -> [[Vec2]] {
        var out: [[Vec2]] = []
        for p in polylines {
            for piece in edges.clip(polyline: p) where openLength(piece) > 0.6 {
                out.append(piece)
            }
        }
        return out
    }

    /// Vertical snakes that together draw a hexagonal grid aligned to global coordinates.
    static func honeycomb(bounds: CGRect, side a: Double, lineWidth w: Double) -> [[Vec2]] {
        guard a > 0.2, bounds.width > 0, bounds.height > 0 else { return [] }
        let colStep = a * 0.8660254
        let j0 = Int((Double(bounds.minX) / colStep).rounded(.down)) - 1
        let j1 = Int((Double(bounds.maxX) / colStep).rounded(.up)) + 1
        let m0 = Int((Double(bounds.minY) / (3 * a)).rounded(.down)) - 1
        let m1 = Int((Double(bounds.maxY) / (3 * a)).rounded(.up)) + 1
        guard j1 - j0 < 5000, m1 - m0 < 5000 else { return [] }
        var out: [[Vec2]] = []
        for j in j0..<j1 {
            // Snake between column j and j+1; even columns have their vertical edges at phase 0.
            let even = (j % 2 + 2) % 2 == 0
            let xl = Double(j) * colStep + w * 0.5, xr = Double(j + 1) * colStep - w * 0.5
            let xA = even ? xl : xr, xB = even ? xr : xl
            var pts: [Vec2] = []
            for m in m0...m1 {
                let y = Double(m) * 3 * a
                pts.append(Vec2(xA, y))
                pts.append(Vec2(xA, y + a))
                pts.append(Vec2(xB, y + 1.5 * a))
                pts.append(Vec2(xB, y + 2.5 * a))
            }
            if (j - j0) % 2 == 1 { pts.reverse() }
            out.append(pts)
        }
        return out
    }

    /// Cross-section of the gyroid surface sin x·cos y + sin y·cos z + sin z·cos x = 0 at height z,
    /// extracted with marching squares.
    static func gyroid(bounds: CGRect, period: Double, z: Double) -> [[Vec2]] {
        guard period > 0.5, bounds.width > 0, bounds.height > 0 else { return [] }
        let k = 2 * Double.pi / period
        let step = period / 14
        let x0 = (Double(bounds.minX) / step).rounded(.down) * step - step
        let y0 = (Double(bounds.minY) / step).rounded(.down) * step - step
        let nx = Int((Double(bounds.maxX) - x0) / step) + 3
        let ny = Int((Double(bounds.maxY) - y0) / step) + 3
        guard nx > 1, ny > 1, nx * ny < 6_000_000 else { return [] }
        var sx = [Double](repeating: 0, count: nx), cx = sx
        var sy = [Double](repeating: 0, count: ny), cy = sy
        for i in 0..<nx {
            sx[i] = sin((x0 + Double(i) * step) * k)
            cx[i] = cos((x0 + Double(i) * step) * k)
        }
        for j in 0..<ny {
            sy[j] = sin((y0 + Double(j) * step) * k)
            cy[j] = cos((y0 + Double(j) * step) * k)
        }
        let sz = sin(z * k), cz = cos(z * k)
        @inline(__always) func val(_ i: Int, _ j: Int) -> Double { sx[i] * cy[j] + sy[j] * cz + sz * cx[i] }
        var vals = [Double](repeating: 0, count: nx * ny)
        for j in 0..<ny {
            for i in 0..<nx { vals[j * nx + i] = val(i, j) }
        }
        // Edge ids: horizontal edge (i,j)-(i+1,j) → 2*(j*nx+i); vertical edge (i,j)-(i,j+1) → 2*(j*nx+i)+1
        @inline(__always) func hPoint(_ i: Int, _ j: Int) -> Vec2 {
            let a = vals[j * nx + i], b = vals[j * nx + i + 1]
            let t = a / (a - b)
            return Vec2(x0 + (Double(i) + t) * step, y0 + Double(j) * step)
        }
        @inline(__always) func vPoint(_ i: Int, _ j: Int) -> Vec2 {
            let a = vals[j * nx + i], b = vals[(j + 1) * nx + i]
            let t = a / (a - b)
            return Vec2(x0 + Double(i) * step, y0 + (Double(j) + t) * step)
        }
        struct MSeg {
            var e0: Int32, e1: Int32
        }
        var segs: [MSeg] = []
        var adjacency: [Int32: (Int32, Int32)] = [:]
        func addSeg(_ a: Int, _ b: Int) {
            let id = Int32(segs.count)
            segs.append(MSeg(e0: Int32(a), e1: Int32(b)))
            for e in [Int32(a), Int32(b)] {
                if let cur = adjacency[e] {
                    adjacency[e] = (cur.0, id)
                } else {
                    adjacency[e] = (id, -1)
                }
            }
        }
        for j in 0..<(ny - 1) {
            for i in 0..<(nx - 1) {
                let v0 = vals[j * nx + i], v1 = vals[j * nx + i + 1]
                let v2 = vals[(j + 1) * nx + i + 1], v3 = vals[(j + 1) * nx + i]
                let code = (v0 > 0 ? 1 : 0) | (v1 > 0 ? 2 : 0) | (v2 > 0 ? 4 : 0) | (v3 > 0 ? 8 : 0)
                if code == 0 || code == 15 { continue }
                let bottom = 2 * (j * nx + i), right = 2 * (j * nx + i + 1) + 1
                let top = 2 * ((j + 1) * nx + i), left = 2 * (j * nx + i) + 1
                switch code {
                case 1, 14: addSeg(left, bottom)
                case 2, 13: addSeg(bottom, right)
                case 4, 11: addSeg(right, top)
                case 8, 7: addSeg(top, left)
                case 3, 12: addSeg(left, right)
                case 6, 9: addSeg(bottom, top)
                case 5, 10:
                    let centre = (v0 + v1 + v2 + v3) * 0.25
                    if (centre > 0) == (code == 5) {
                        addSeg(left, top)
                        addSeg(bottom, right)
                    } else {
                        addSeg(left, bottom)
                        addSeg(right, top)
                    }
                default: break
                }
            }
        }
        func point(_ e: Int32) -> Vec2 {
            let cell = Int(e) / 2
            let i = cell % nx, j = cell / nx
            return Int(e) % 2 == 0 ? hPoint(i, j) : vPoint(i, j)
        }
        var used = [Bool](repeating: false, count: segs.count)
        var out: [[Vec2]] = []
        func walk(from seg: Int, edge startEdge: Int32, into pts: inout [Vec2]) {
            var e = startEdge
            var cur = Int32(seg)
            while true {
                guard let adj = adjacency[e] else { break }
                let next = adj.0 == cur ? adj.1 : adj.0
                if next < 0 || used[Int(next)] { break }
                used[Int(next)] = true
                let s = segs[Int(next)]
                e = s.e0 == e ? s.e1 : s.e0
                pts.append(point(e))
                cur = next
            }
        }
        for s in 0..<segs.count where !used[s] {
            used[s] = true
            var fwd: [Vec2] = [point(segs[s].e0), point(segs[s].e1)]
            walk(from: s, edge: segs[s].e1, into: &fwd)
            var back: [Vec2] = []
            walk(from: s, edge: segs[s].e0, into: &back)
            let line = back.reversed() + fwd
            if line.count >= 2 { out.append(simplifyOpen(line, tolerance: 0.02)) }
        }
        return out
    }
}
