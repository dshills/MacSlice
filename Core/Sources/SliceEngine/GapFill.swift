import Foundation
import CoreGraphics
import simd
import SliceKit

/// A single extrusion line of non-standard width: a thin wall, or the fill of a sliver between walls.
struct GapLine {
    var pts: [Vec2]
    /// Extrusion width (mm).
    var width: Double
    var closed: Bool
}

/// Finds the centrelines of the thin parts of an area and turns them into variable-width lines.
///
/// The approach is a sampled medial axis: points are taken along the area's boundary and a ray is cast
/// inward along the boundary normal. Where the opposite side is close enough, the centre of the circle
/// that touches both sides is a centreline point and its diameter is the local thickness. Each centreline
/// is found twice (once from either side); the second copy is dropped. Parts of the area that are thicker
/// than the widest printable line produce no hits, so the area does not have to be reduced to its thin
/// parts first — which keeps this to polygon work, with no extra path booleans.
enum GapFill {
    /// A boundary of the searched area.
    struct Contour {
        var poly: Polygon
        /// +1 when the searched area lies to the left of the contour's direction of travel, −1 when to the right.
        var sign: Double
        /// Half the width of the bead centred on this boundary (0 when the boundary is a real edge).
        var halfBead: Double
        /// Half the spacing that bead takes up next to a neighbour (0 when the boundary is a real edge).
        var halfSpacing: Double
    }

    struct Result {
        var lines: [GapLine] = []
        /// Area the lines occupy between the boundaries (only when asked for), so it can be taken out of an infill area.
        var cover: Region = .empty
    }

    /// Arc-length spacing of boundary samples (mm).
    static let sampleStep = 0.3

    /// The contours of `region`, as boundaries of the region itself.
    static func contours(of region: Region, halfBead: Double, halfSpacing: Double) -> [Contour] {
        if region.isEmpty { return [] }
        var out: [Contour] = []
        // The same loops that become walls (see `buildGeom`).
        for poly in region.polygons(minArea: 0.02) where closedLength(poly) > 1.0 {
            guard let s = inwardSign(poly, region) else { continue }
            out.append(Contour(poly: poly, sign: s, halfBead: halfBead, halfSpacing: halfSpacing))
        }
        return out
    }

    /// Grows a region by `d` with sharp corners. CoreGraphics bevels the joins of strokes thinner than
    /// about a third of a unit whatever the miter limit, which would chamfer every corner of a region
    /// that is shrunk and grown back; stroking a scaled-up copy avoids that.
    static func grow(_ region: Region, by d: Double) -> Region {
        if region.isEmpty || d < 1e-9 { return region }
        var k = 1.0
        while 2 * d * k < 1 { k *= 2 }
        if k == 1 { return region.offset(d) }
        var up = CGAffineTransform(scaleX: k, y: k)
        var down = CGAffineTransform(scaleX: 1 / k, y: 1 / k)
        guard let big = region.path.copy(using: &up) else { return region.offset(d) }
        let stroke = big.copy(strokingWithWidth: 2 * d * k, lineCap: .butt, lineJoin: .miter, miterLimit: 3)
        guard let small = stroke.copy(using: &down) else { return region.offset(d) }
        return Region(path: region.path.union(small, using: .winding))
    }

    /// The same contours as boundaries of the area outside them.
    static func flipped(_ contours: [Contour]) -> [Contour] {
        contours.map { Contour(poly: $0.poly, sign: -$0.sign, halfBead: $0.halfBead, halfSpacing: $0.halfSpacing) }
    }

    /// - Parameters:
    ///   - band: boundaries of the area to search. The free space between two facing boundaries is their
    ///     distance less the half spacing of the bead on each.
    ///   - stops: further boundaries a line must not run into (not searched for thin parts).
    ///   - widthAdd: extrusion width = free width + `widthAdd`.
    ///   - minFree, maxFree: range of free widths that get a line.
    ///   - minWidth: narrower lines are widened to this.
    ///   - trimOpenEnds: pull a line back by half its width where it ends because the area widens.
    ///   - coverMinFree: with `wantCover`, also cover (without a line) parts whose free width is below
    ///     `minFree` down to this: nothing fits there, and infill should not be squeezed in either.
    static func lines(band: [Contour], stops: [Contour] = [], widthAdd: Double,
                      minFree: Double, maxFree: Double, minWidth: Double, minLength: Double,
                      trimOpenEnds: Bool = false, wantCover: Bool = false, coverMinFree: Double? = nil) -> Result {
        var result = Result()
        guard !band.isEmpty, maxFree > minFree else { return result }
        let searchMinFree = wantCover ? Swift.min(minFree, coverMinFree ?? minFree) : minFree
        let ds = sampleStep
        let maxT = maxFree + 2 * (band.map(\.halfSpacing).max() ?? 0)
        let grid = RayGrid(band: band, stops: stops, reach: maxT)

        // Sample every contour and cast.
        var runs: [[Hit]] = []
        var runClosed: [Bool] = []
        var edgeBase = 0
        for c in band {
            let poly = c.poly
            let n = poly.count
            defer { edgeBase += n }
            let perimeter = closedLength(poly)
            if n < 3 || perimeter < minLength { continue }
            let count = Swift.max(4, Int((perimeter / ds).rounded()))
            let step = perimeter / Double(count)
            var hits = [Hit?](repeating: nil, count: count)
            var anyValid = false
            var e = 0
            var edgeStart = 0.0
            var a = poly[0], b = poly[1]
            var len = dist(a, b)
            for k in 0..<count {
                let s = (Double(k) + 0.5) * step
                while s > edgeStart + len && e < n - 1 {
                    edgeStart += len
                    e += 1
                    a = poly[e]
                    b = poly[(e + 1) % n]
                    len = dist(a, b)
                }
                if len < 1e-9 { continue }
                let d = (b - a) / len
                let p = a + d * Swift.min(len, Swift.max(0, s - edgeStart))
                let normal = Vec2(-d.y, d.x) * c.sign
                guard let hit = grid.cast(from: p, dir: normal, maxT: maxT * 1.6, skipEdge: edgeBase + e, bandOnly: true) else { continue }
                let n2 = grid.normals[hit.edge]
                let facing = dot2(normal, n2)
                if facing > -0.5 { continue }
                // Circle touching this boundary at p and the line of the edge that was hit.
                let r = dot2(p - grid.ea[hit.edge], n2) / (1 - facing)
                let free = 2 * r - c.halfSpacing - grid.halfSpacing[hit.edge]
                if free < searchMinFree || free > maxFree { continue }
                hits[k] = Hit(mid: p + normal * r, free: free, t: 2 * r)
                anyValid = true
            }
            if !anyValid { continue }

            // Consecutive valid samples form runs (cyclic).
            func jump(_ x: Hit, _ y: Hit) -> Bool {
                dist(x.mid, y.mid) > 2.5 * step + 0.1 || abs(x.t - y.t) > 0.6 * Swift.min(x.t, y.t)
            }
            var breakBefore = [Bool](repeating: false, count: count)
            var hasBreak = false
            for k in 0..<count {
                let prev = hits[(k + count - 1) % count]
                if let cur = hits[k] {
                    if prev == nil || jump(prev!, cur) {
                        breakBefore[k] = true
                        hasBreak = true
                    }
                } else {
                    hasBreak = true
                }
            }
            if !hasBreak {
                runs.append(hits.map { $0! })
                runClosed.append(true)
                continue
            }
            let start = (0..<count).first { breakBefore[$0] } ?? 0
            var cur: [Hit] = []
            for j in 0..<count {
                let k = (start + j) % count
                if hits[k] == nil || breakBefore[k] {
                    if cur.count >= 2 {
                        runs.append(cur)
                        runClosed.append(false)
                    }
                    cur = []
                }
                if let h = hits[k] { cur.append(h) }
            }
            if cur.count >= 2 {
                runs.append(cur)
                runClosed.append(false)
            }
        }
        if runs.isEmpty { return result }

        // Each centreline shows up once per side: keep the first copy, longest runs first.
        let order = runs.indices.sorted { runs[$0].count > runs[$1].count }
        var seen = PointHash(cell: ds)
        let tol = 0.6 * ds
        var pieces: [(hits: [Hit], closed: Bool)] = []
        for r in order {
            let run = runs[r]
            var cur: [Hit] = []
            var broken = false
            var first: Vec2? = nil
            for h in run {
                if let last = cur.last, dist(h.mid, last.mid) < 0.4 * ds { continue }
                if seen.hasNeighbour(h.mid, within: tol, except: cur.last?.mid, first) {
                    broken = true
                    if cur.count >= 2 { pieces.append((cur, false)) }
                    cur = []
                    continue
                }
                if cur.isEmpty && !broken { first = h.mid }
                cur.append(h)
                seen.insert(h.mid)
            }
            if runClosed[r] && !broken && cur.count >= 4 {
                pieces.append((cur, true))
            } else if cur.count >= 2 {
                pieces.append((cur, false))
            }
        }

        // Turn pieces into lines.
        func width(_ free: Double) -> Double { Swift.max(minWidth, free + widthAdd) }
        var coverPath: CGMutablePath? = nil
        for piece in pieces {
            var pts = piece.hits.map(\.mid)
            var fs = piece.hits.map(\.free)
            smooth(&fs)
            var closed = piece.closed
            if closed, dist(pts[0], pts[pts.count - 1]) > 3 * ds { closed = false }
            let meanW = width(fs.reduce(0, +) / Double(fs.count))
            let maxPieceT = piece.hits.map(\.t).max() ?? maxT

            var coverPts = pts
            if !closed {
                // Look for what ends the area beyond each end of the line, then make the line stop where
                // its round cap just meets that boundary's bead.
                let rawLength = openLength(pts)
                for atEnd in [false, true] {
                    let k = pts.count
                    if k < 2 { break }
                    let tip = atEnd ? pts[k - 1] : pts[0]
                    let back = atEnd ? pts[Swift.max(0, k - 3)] : pts[Swift.min(k - 1, 2)]
                    let dv = tip - back
                    let dl = (dv.x * dv.x + dv.y * dv.y).squareRoot()
                    if dl < 1e-6 { continue }
                    let dir = dv / dl
                    let fEnd = atEnd ? fs[k - 1] : fs[0]
                    let w = width(fEnd)
                    let backoff = Swift.min(0.6, rawLength * 0.5)
                    var adjust = 0.0
                    if let hit = grid.cast(from: tip - dir * backoff, dir: dir, maxT: backoff + 2 * ds + 0.5 * maxT,
                                           skipEdge: -1, bandOnly: false),
                       dot2(dir, grid.normals[hit.edge]) < -0.5 {
                        let reach = hit.t - backoff
                        adjust = reach - grid.halfBead[hit.edge] - w / 2 + 0.02
                        if reach > 0 {
                            let wall = tip + dir * reach
                            if atEnd { coverPts.append(wall) } else { coverPts.insert(wall, at: 0) }
                        }
                    } else if trimOpenEnds && fEnd > 0.8 * maxFree {
                        adjust = -w / 2
                    }
                    if adjust > 0.01 {
                        if atEnd {
                            pts.append(tip + dir * adjust)
                            fs.append(fs[k - 1])
                        } else {
                            pts.insert(tip + dir * adjust, at: 0)
                            fs.insert(fs[0], at: 0)
                        }
                    } else if adjust < -0.01 {
                        trim(&pts, &fs, by: -adjust, atEnd: atEnd)
                    }
                }
                if pts.count < 2 { continue }
            }
            let length = closed ? closedLength(pts) : openLength(pts)
            if length < Swift.max(minLength, 2 * meanW) { continue }

            if wantCover {
                let path = coverPath ?? CGMutablePath()
                coverPath = path
                let stroke = CGMutablePath()
                stroke.move(to: CGPoint(x: coverPts[0].x, y: coverPts[0].y))
                for q in coverPts.dropFirst() { stroke.addLine(to: CGPoint(x: q.x, y: q.y)) }
                if closed { stroke.closeSubpath() }
                path.addPath(stroke.copy(strokingWithWidth: maxPieceT + 0.06, lineCap: .butt, lineJoin: .round, miterLimit: 2))
            }

            // Split into runs of near-constant width.
            if closed {
                pts.append(pts[0])
                fs.append(fs[0])
            }
            var k0 = 0
            var lo = fs[0], hi = fs[0], sum = fs[0]
            var chunks: [(from: Int, to: Int, free: Double)] = []
            for k in 1..<pts.count {
                let nlo = Swift.min(lo, fs[k]), nhi = Swift.max(hi, fs[k])
                let w = width((sum + fs[k]) / Double(k - k0 + 1))
                if nhi - nlo > Swift.max(0.04, 0.2 * w) {
                    chunks.append((k0, k, sum / Double(k - k0)))
                    k0 = k
                    lo = fs[k]
                    hi = fs[k]
                    sum = fs[k]
                } else {
                    lo = nlo
                    hi = nhi
                    sum += fs[k]
                }
            }
            if closed && chunks.isEmpty {
                let loop = simplifyClosed(Array(pts.dropLast()), tolerance: 0.012)
                if loop.count >= 3 && sum / Double(pts.count) >= minFree {
                    result.lines.append(GapLine(pts: loop, width: width(sum / Double(pts.count)), closed: true))
                }
                continue
            }
            if k0 < pts.count - 1 { chunks.append((k0, pts.count - 1, sum / Double(pts.count - k0))) }
            for c in chunks where c.to > c.from && c.free >= minFree {
                let line = simplifyOpen(Array(pts[c.from...c.to]), tolerance: 0.012)
                if line.count >= 2 { result.lines.append(GapLine(pts: line, width: width(c.free), closed: false)) }
            }
        }
        if let coverPath, !coverPath.isEmpty {
            result.cover = Region(path: coverPath).normalized()
        }
        return result
    }

    // MARK: Helpers

    private struct Hit {
        var mid: Vec2
        /// Free width between the neighbouring beads.
        var free: Double
        /// Distance between the two boundaries.
        var t: Double
    }

    /// +1 when the inside of the region is to the left of the contour's direction of travel, −1 when to the right.
    private static func inwardSign(_ poly: Polygon, _ region: Region) -> Double? {
        let n = poly.count
        var best = -1
        var bestLen = 0.0
        for i in 0..<n {
            let l = dist2(poly[i], poly[(i + 1) % n])
            if l > bestLen {
                bestLen = l
                best = i
            }
        }
        guard best >= 0, bestLen > 1e-10 else { return nil }
        let a = poly[best], b = poly[(best + 1) % n]
        let d = (b - a) / bestLen.squareRoot()
        let left = Vec2(-d.y, d.x)
        let mid = (a + b) * 0.5
        for eps in [0.004, 0.001] {
            let l = region.contains(mid + left * eps), r = region.contains(mid - left * eps)
            if l != r { return l ? 1 : -1 }
        }
        return nil
    }

    private static func smooth(_ v: inout [Double]) {
        guard v.count >= 3 else { return }
        let src = v
        for i in 1..<(src.count - 1) { v[i] = (src[i - 1] + src[i] + src[i + 1]) / 3 }
    }

    /// Removes `amount` mm from one end of a polyline.
    private static func trim(_ pts: inout [Vec2], _ vals: inout [Double], by amount: Double, atEnd: Bool) {
        var left = amount
        while pts.count >= 2 && left > 0 {
            let i = atEnd ? pts.count - 1 : 0
            let j = atEnd ? pts.count - 2 : 1
            let l = dist(pts[i], pts[j])
            if l <= left {
                pts.remove(at: i)
                vals.remove(at: i)
                left -= l
            } else {
                pts[i] = pts[i] + (pts[j] - pts[i]) * (left / l)
                left = 0
            }
        }
        if left > 0 || pts.count < 2 {
            pts.removeAll()
            vals.removeAll()
        }
    }
}

/// Edges of a set of contours in a uniform grid, for short ray casts.
private struct RayGrid {
    private(set) var ea: [Vec2] = []
    private var eb: [Vec2] = []
    /// Unit normal per edge, pointing into the searched area.
    private(set) var normals: [Vec2] = []
    private(set) var halfBead: [Double] = []
    private(set) var halfSpacing: [Double] = []
    private var bandEdges = 0
    private var origin = Vec2(0, 0)
    private var cell = 1.0
    private var nx = 1, ny = 1
    private var cellStart: [Int32] = []
    private var cellEdges: [Int32] = []

    init(band: [GapFill.Contour], stops: [GapFill.Contour], reach: Double) {
        var lo = Vec2(.infinity, .infinity), hi = Vec2(-.infinity, -.infinity)
        var count = 0
        for c in band { count += c.poly.count }
        bandEdges = count
        for c in stops { count += c.poly.count }
        guard count > 0 else { return }
        ea.reserveCapacity(count)
        eb.reserveCapacity(count)
        normals.reserveCapacity(count)
        halfBead.reserveCapacity(count)
        halfSpacing.reserveCapacity(count)
        for group in [band, stops] {
            for c in group {
                let p = c.poly
                for i in 0..<p.count {
                    let a = p[i], b = p[(i + 1) % p.count]
                    lo = simd_min(lo, a)
                    hi = simd_max(hi, a)
                    ea.append(a)
                    eb.append(b)
                    let d = b - a
                    let l = (d.x * d.x + d.y * d.y).squareRoot()
                    normals.append(l > 1e-12 ? Vec2(-d.y, d.x) * (c.sign / l) : Vec2(0, 0))
                    halfBead.append(c.halfBead)
                    halfSpacing.append(c.halfSpacing)
                }
            }
        }
        let size = hi - lo
        // Cells about as big as a ray is long, but no more than ~250k of them.
        cell = Swift.max(Swift.max(0.5, reach), (Swift.max(1e-6, size.x * size.y) / 250_000).squareRoot())
        origin = lo - Vec2(cell * 0.01, cell * 0.01)
        nx = Swift.max(1, Int((size.x + cell * 0.02) / cell) + 1)
        ny = Swift.max(1, Int((size.y + cell * 0.02) / cell) + 1)
        // Two passes: count, then fill.
        var counts = [Int32](repeating: 0, count: nx * ny + 1)
        for i in 0..<count {
            let (c0, c1, r0, r1) = span(i)
            for r in r0...r1 {
                for c in c0...c1 { counts[r * nx + c + 1] += 1 }
            }
        }
        for k in 1..<counts.count { counts[k] += counts[k - 1] }
        cellStart = counts
        cellEdges = [Int32](repeating: 0, count: Int(counts[counts.count - 1]))
        var fill = Array(counts.dropLast())
        for i in 0..<count {
            let (c0, c1, r0, r1) = span(i)
            for r in r0...r1 {
                for c in c0...c1 {
                    let k = r * nx + c
                    cellEdges[Int(fill[k])] = Int32(i)
                    fill[k] += 1
                }
            }
        }
    }

    private func span(_ i: Int) -> (Int, Int, Int, Int) {
        let a = ea[i], b = eb[i]
        return (col(Swift.min(a.x, b.x)), col(Swift.max(a.x, b.x)), row(Swift.min(a.y, b.y)), row(Swift.max(a.y, b.y)))
    }

    @inline(__always) private func col(_ x: Double) -> Int { Swift.max(0, Swift.min(nx - 1, Int((x - origin.x) / cell))) }
    @inline(__always) private func row(_ y: Double) -> Int { Swift.max(0, Swift.min(ny - 1, Int((y - origin.y) / cell))) }

    /// The nearest edge crossed by the ray from `p` along unit vector `n`, within `maxT`.
    func cast(from p: Vec2, dir n: Vec2, maxT: Double, skipEdge: Int, bandOnly: Bool) -> (t: Double, edge: Int)? {
        guard !cellStart.isEmpty else { return nil }
        let q = p + n * maxT
        let c0 = col(Swift.min(p.x, q.x)), c1 = col(Swift.max(p.x, q.x))
        let r0 = row(Swift.min(p.y, q.y)), r1 = row(Swift.max(p.y, q.y))
        var best = Double.infinity
        var bestEdge = -1
        let limit = bandOnly ? bandEdges : ea.count
        for r in r0...r1 {
            for c in c0...c1 {
                let k = r * nx + c
                var j = Int(cellStart[k])
                let end = Int(cellStart[k + 1])
                while j < end {
                    let i = Int(cellEdges[j])
                    j += 1
                    if i == skipEdge || i >= limit { continue }
                    let a = ea[i]
                    let e = eb[i] - a
                    let denom = cross2(n, e)
                    if abs(denom) < 1e-12 { continue }
                    let ap = a - p
                    let t = cross2(ap, e) / denom
                    if t <= 1e-4 || t > maxT || t >= best { continue }
                    let u = cross2(ap, n) / denom
                    if u < -1e-9 || u > 1 + 1e-9 { continue }
                    best = t
                    bestEdge = i
                }
            }
        }
        return bestEdge >= 0 ? (best, bestEdge) : nil
    }
}

/// Points in a hash grid for "is anything already near here" queries.
private struct PointHash {
    private let cell: Double
    private var cells: [SIMD2<Int32>: [Vec2]] = [:]

    init(cell: Double) {
        self.cell = cell
    }

    @inline(__always) private func key(_ p: Vec2) -> SIMD2<Int32> {
        SIMD2(Int32((p.x / cell).rounded(.down)), Int32((p.y / cell).rounded(.down)))
    }

    mutating func insert(_ p: Vec2) {
        cells[key(p), default: []].append(p)
    }

    func hasNeighbour(_ p: Vec2, within r: Double, except a: Vec2?, _ b: Vec2?) -> Bool {
        let k = key(p)
        let r2 = r * r
        for dy in Int32(-1)...1 {
            for dx in Int32(-1)...1 {
                guard let pts = cells[SIMD2(k.x + dx, k.y + dy)] else { continue }
                for q in pts where dist2(p, q) < r2 {
                    if let a, dist2(q, a) < 1e-18 { continue }
                    if let b, dist2(q, b) < 1e-18 { continue }
                    return true
                }
            }
        }
        return false
    }
}
