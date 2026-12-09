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

/// Closed boundary contours indexed so that a point can be matched to the place on the boundary it
/// sits on, and stretches of boundary can be walked between two such places.
struct ContourIndex {
    let contours: [Polygon]
    /// cum[c][k] = boundary length from vertex 0 to vertex k; cum[c][n] is the whole loop.
    private let cum: [[Double]]
    private let cell: Double
    private struct Entry {
        var key: UInt64
        var contour: Int32
        var edge: Int32
    }
    /// Edges by grid cell, sorted by cell key.
    private var entries: [Entry] = []

    init(contours: [Polygon], cell: Double = 1.0) {
        self.contours = contours
        self.cell = cell
        var cum: [[Double]] = []
        cum.reserveCapacity(contours.count)
        var entries: [Entry] = []
        for (c, poly) in contours.enumerated() {
            let n = poly.count
            var cu = [Double](repeating: 0, count: n + 1)
            for e in 0..<n {
                let a = poly[e], b = poly[(e + 1) % n]
                let len = dist(a, b)
                cu[e + 1] = cu[e] + len
                // Sample the edge every half cell; `locate` looks two cells around its point.
                let steps = Swift.max(1, Int((len / (cell * 0.5)).rounded(.up)))
                var lastKey: UInt64 = .max
                for k in 0...steps {
                    let p = a + (b - a) * (Double(k) / Double(steps))
                    let key = ContourIndex.key(Int((p.x / cell).rounded(.down)), Int((p.y / cell).rounded(.down)))
                    if key != lastKey {
                        entries.append(Entry(key: key, contour: Int32(c), edge: Int32(e)))
                        lastKey = key
                    }
                }
            }
            cum.append(cu)
        }
        entries.sort { $0.key < $1.key }
        self.cum = cum
        self.entries = entries
    }

    @inline(__always) private static func key(_ ix: Int, _ iy: Int) -> UInt64 {
        (UInt64(UInt32(truncatingIfNeeded: ix)) << 32) | UInt64(UInt32(truncatingIfNeeded: iy))
    }

    /// Length of contour `c`.
    func total(_ c: Int) -> Double { cum[c][contours[c].count] }

    /// The place on the boundary nearest to `p`, if within `tolerance`: the contour and the distance
    /// along it from its first vertex.
    func locate(_ p: Vec2, tolerance: Double) -> (contour: Int, t: Double)? {
        let ix = Int((p.x / cell).rounded(.down)), iy = Int((p.y / cell).rounded(.down))
        var best = tolerance
        var found: (contour: Int, t: Double)? = nil
        for dx in -2...2 {
            for dy in -2...2 {
                let key = ContourIndex.key(ix + dx, iy + dy)
                var lo = 0, hi = entries.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if entries[mid].key < key { lo = mid + 1 } else { hi = mid }
                }
                while lo < entries.count, entries[lo].key == key {
                    let c = Int(entries[lo].contour), e = Int(entries[lo].edge)
                    lo += 1
                    let poly = contours[c]
                    let a = poly[e], b = poly[(e + 1) % poly.count]
                    let ab = b - a
                    let len2 = dot2(ab, ab)
                    let f = len2 < 1e-18 ? 0 : Swift.max(0, Swift.min(1, dot2(p - a, ab) / len2))
                    let d = dist(p, a + ab * f)
                    if d <= best {
                        best = d
                        found = (c, cum[c][e] + f * len2.squareRoot())
                    }
                }
            }
        }
        return found
    }

    /// Index of the edge that holds distance `t` along contour `c` (0 ≤ t ≤ total).
    private func edge(_ c: Int, _ t: Double) -> Int {
        let cu = cum[c], n = contours[c].count
        var lo = 0, hi = n       // largest e with cu[e] <= t
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if cu[mid] <= t { lo = mid } else { hi = mid }
        }
        return lo
    }

    /// Point at distance `t` along contour `c`; `t` wraps around the loop.
    func point(_ c: Int, _ tIn: Double) -> Vec2 {
        let total = self.total(c)
        guard total > 0 else { return contours[c][0] }
        var t = tIn.truncatingRemainder(dividingBy: total)
        if t < 0 { t += total }
        let poly = contours[c], cu = cum[c]
        let e = edge(c, t)
        let len = cu[e + 1] - cu[e]
        let f = len < 1e-12 ? 0 : (t - cu[e]) / len
        let a = poly[e], b = poly[(e + 1) % poly.count]
        return a + (b - a) * f
    }

    /// The stretch of contour `c` walked forward from `t0` to `t1`, both ends included. Either value may
    /// lie outside 0…total; the walk wraps around the loop, and is never longer than one full turn.
    func arc(_ c: Int, from t0In: Double, to t1In: Double) -> [Vec2] {
        let poly = contours[c], cu = cum[c], n = poly.count, total = self.total(c)
        guard total > 0 else { return [poly[0]] }
        var t0 = t0In.truncatingRemainder(dividingBy: total)
        if t0 < 0 { t0 += total }
        var span = (t1In - t0In).truncatingRemainder(dividingBy: total)
        if span < 0 { span += total }
        let t1 = t0 + span
        var out = [point(c, t0)]
        var k = edge(c, t0) + 1         // next vertex, 1…n (vertex n is vertex 0 again)
        var base = 0.0
        for _ in 0..<(n + 2) {
            if k > n {
                k = 1
                base += total
            }
            let tv = base + cu[k]
            if tv >= t1 - 1e-9 { break }
            if tv > t0 + 1e-9 { out.append(poly[k % n]) }
            k += 1
        }
        out.append(point(c, t1))
        return out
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
    ///   - zigzag: turn round at the end of each row — enter the next row at the end on the side the last
    ///     one was left — whenever that end is within reach. Without it the nearer end wins, and rows
    ///     that cross a narrow strip at a slant are then all printed the same way, joined by short cuts
    ///     back across the strip that leave its far edge without a turn.
    static func link(_ rows: ScanRows, maxConnect: Double, monotonic: Bool, zigzag: Bool = false,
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
                    if zigzag {
                        for c in 0..<used[nr].count where !used[nr][c] {
                            let cx = rows.xs[nr][c * 2 + (leftToRight ? 1 : 0)]
                            let d = (cx - endX) * (cx - endX) + dy * dy
                            if d < bestD {
                                bestD = d
                                best = c
                                bestStartsLeft = !leftToRight
                            }
                        }
                    }
                    if best < 0 {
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

    /// Rows that fill one connected area with a whole number of lines.
    ///
    /// Where fill lines run along an edge, what fits across the area is a whole number of rows, and on
    /// a fixed grid that number is a matter of luck: a strip 2.2 rows wide gets two rows or three, 10 %
    /// too little plastic or 35 % too much. So the rows are fitted to the area instead: the spacing is
    /// stretched or squeezed, by no more than `maxAdjust`, until a whole number of rows spans the area
    /// measured across the lines, and the rows are centred in it. The caller scales the extrusion with
    /// the spacing, so the volume laid down stays that of the area.
    /// - Parameter polygons: one connected area (outline and holes).
    /// - Returns: the row spacing to use and the `phase` that places the rows for `solid`.
    static func fitRows(_ polygons: [Polygon], angle: Double, spacing: Double,
                        maxAdjust: Double = 0.2) -> (spacing: Double, phase: Double) {
        let c = cos(angle), s = sin(angle)
        var lo = Double.infinity, hi = -Double.infinity
        for p in polygons {
            for q in p {
                let y = -q.x * s + q.y * c
                lo = Swift.min(lo, y)
                hi = Swift.max(hi, y)
            }
        }
        let extent = hi - lo
        // Thinner than half a line: nothing to fit, leave it to the shared grid.
        guard spacing > 1e-6, extent.isFinite, extent >= spacing * 0.5 else { return (spacing, spacing * 0.5) }
        let rows = Swift.max(1, (extent / spacing).rounded())
        let fitted = Swift.max(spacing * (1 - maxAdjust), Swift.min(spacing * (1 + maxAdjust), extent / rows))
        return (fitted, lo + (extent - (rows - 1) * fitted) / 2)
    }

    /// Solid rectilinear fill: tightly spaced zig-zag lines.
    ///
    /// The turns of a zig-zag lay down plastic as well as the lines, so a fill whose lines run right up
    /// to the edge of the area puts down more than the area holds — a few percent in a wide area, 15 %
    /// and more in a strip only a few lines wide. Pass `lanes`, the area shrunk by half the line
    /// spacing, to get a fill that adds up: lines are cut back to the lanes wherever a turn joins them,
    /// so the turn runs in a lane of its own beside the wall; a line end with no turn still reaches the
    /// edge of the area; and a line too close to the edge to have a lane (it runs along the edge, or the
    /// area is thinner than a line there) is kept whole.
    ///
    /// `phase` places the rows (see `fitRows`); without it they sit on a grid shared by the whole layer.
    static func solid(polygons: [Polygon], lanes: [Polygon]? = nil, angle: Double, spacing: Double,
                      phase: Double? = nil, monotonic: Bool = true) -> [[Vec2]] {
        let phase = phase ?? spacing * 0.5
        let full = scan(polygons: polygons, angle: angle, spacing: spacing, phase: phase, minLength: spacing * 0.4)
        guard let lanes else { return link(full, maxConnect: spacing * 3.5, monotonic: monotonic) }
        let inner = scan(polygons: lanes, angle: angle, spacing: spacing, phase: phase, minLength: spacing * 0.4)
        var out = link(inner, maxConnect: spacing * 3.5, monotonic: monotonic, zigzag: true)
        guard !full.ys.isEmpty else { return out }

        // Both scans share one row grid; `innerRow[k]` is the lane row at the height of full row k.
        let y0 = full.ys[0]
        @inline(__always) func rowIndex(_ y: Double) -> Int { Int(((y - y0) / spacing).rounded()) }
        var innerRow = [Int](repeating: -1, count: full.ys.count)
        for (r, y) in inner.ys.enumerated() {
            let k = rowIndex(y)
            if k >= 0 && k < innerRow.count { innerRow[k] = r }
        }
        let eps = 1e-6
        let c = full.cosA, s = full.sinA

        // Loose ends: only the first and last point of a chain have no turn attached.
        for i in 0..<out.count where out[i].count >= 2 {
            for atStart in [true, false] {
                let n = out[i].count
                let p = atStart ? out[i][0] : out[i][n - 1]
                let q = atStart ? out[i][1] : out[i][n - 2]
                let x = p.x * c + p.y * s, y = -p.x * s + p.y * c
                let qx = q.x * c + q.y * s
                let k = rowIndex(y)
                guard k >= 0, k < full.xs.count, abs(full.ys[k] - y) < spacing * 0.25 else { continue }
                let row = full.xs[k]
                var j = 0
                while j + 1 < row.count && !(row[j] - eps <= x && x <= row[j + 1] + eps) { j += 2 }
                guard j + 1 < row.count else { continue }
                let isLeft = x < qx
                let target = isLeft ? row[j] : row[j + 1]
                // Another lane segment between this end and the edge: the stretch is not ours to take.
                var blocked = false
                if innerRow[k] >= 0 {
                    let lane = inner.xs[innerRow[k]]
                    var m = 0
                    while m + 1 < lane.count {
                        if isLeft ? (lane[m + 1] < x - eps && lane[m + 1] > target) : (lane[m] > x + eps && lane[m] < target) {
                            blocked = true
                            break
                        }
                        m += 2
                    }
                }
                if blocked || abs(target - x) < eps { continue }
                let moved = full.toWorld(target, full.ys[k])
                if atStart { out[i][0] = moved } else { out[i][n - 1] = moved }
            }
        }

        // Lines that have no lane at all.
        let minOrphan = spacing * 1.5
        var flip = false
        for k in 0..<full.xs.count {
            let row = full.xs[k]
            let lane: [Double] = innerRow[k] >= 0 ? inner.xs[innerRow[k]] : []
            var j = 0
            while j + 1 < row.count {
                defer { j += 2 }
                let x0 = row[j], x1 = row[j + 1]
                if x1 - x0 < minOrphan { continue }
                var covered = false
                var m = 0
                while m + 1 < lane.count {
                    if lane[m] < x1 && lane[m + 1] > x0 {
                        covered = true
                        break
                    }
                    m += 2
                }
                if covered { continue }
                let a = full.toWorld(x0, full.ys[k]), b = full.toWorld(x1, full.ys[k])
                out.append(flip ? [b, a] : [a, b])
                flip.toggle()
            }
        }
        return out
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

    /// Longest stretch of boundary an anchor may follow to join two infill line ends, in mm.
    static let anchorMaxConnect = 50.0
    /// How far an anchor overlaps the wall it runs along, as a fraction of the infill line width. An
    /// anchor has open space on its other side, so it can sit closer to the wall than solid infill does.
    static let anchorWallOverlap = 0.25
    /// Length of the hook that ties an unjoined infill line end to the wall, in line spacings (the
    /// centre distance of fused lines), which is the unit PrusaSlicer's 600 % anchor comes out in.
    static let anchorHookWidths = 6.0
    /// A straight infill line shorter than this many line spacings that lies against the wall along
    /// its whole length (it clips a corner) is not printed. See `anchor`.
    static let anchorSliverWidths = 1.2
    /// A joint no longer than this share of a hook is made even along a stretch of wall that an
    /// infill line runs beside.
    static let anchorShortJoint = 0.5
    /// The gyroid's period in units of the plain-line spacing (line width / density). At 2.44 its line
    /// length per area equals that of parallel lines one line width wide; PrusaSlicer spaces by the
    /// narrower flow spacing instead, which makes its gyroid about 5 % denser, and 2.33 matches that.
    static let gyroidPeriodFactor = 2.33

    /// Sparse infill for one layer.
    ///
    /// The pattern belongs to the object, not to the bed: it is laid out from `origin`, the centre of
    /// the object's bounding box, so moving the object moves its infill with it, and the straight-line
    /// patterns come out symmetric about that point. Lines, grid and triangles put a line of every
    /// direction through the origin; cubic does too at Z = 0 and drifts sideways with height; the
    /// honeycomb centres a hexagon on it; the gyroid is the surface through it.
    /// - Parameters:
    ///   - region: the area being filled (kept for callers; the patterns work from `polygons`).
    ///   - polygons: boundary the infill lines are clipped to. With anchoring this is the centre line
    ///     of the anchors, so it should sit half a line spacing inside the area to be filled.
    ///   - lineSpacing: centre distance that plain parallel lines would need for the requested density.
    ///   - z: height of the layer, for the patterns that change with height.
    ///   - anchorWidth: infill line width. When positive, line ends are joined along the boundary into
    ///     long continuous paths hooked to the wall; zero keeps the lines as plain clipped segments.
    ///   - lane: centre distance at which two neighbouring infill lines fuse.
    ///   - origin: the point the pattern is laid out from.
    static func sparse(pattern: InfillPattern, region: Region, polygons: [Polygon], edges: EdgeSet,
                       lineSpacing s: Double, baseAngle: Double, layerIndex: Int, z: Double,
                       anchorWidth: Double = 0, lane: Double = 0, origin: Vec2 = Vec2(0, 0)) -> [[Vec2]] {
        let anchored = anchorWidth > 0
        let fused = lane > 0 ? lane : anchorWidth
        // Straight lines that only clip a corner are left out; a curved pattern keeps every piece
        // that survived clipping, because in a narrow place (a gear tooth, a thin wall) such a piece
        // and its hooks are all the infill there is.
        func finish(_ raw: [[Vec2]], avoidLines: Bool = true, sliver: Double = anchorSliverWidths) -> [[Vec2]] {
            guard anchored else { return raw }
            return anchor(raw, contours: polygons, lane: fused, maxConnect: anchorMaxConnect,
                          hook: anchorHookWidths * fused, avoidLines: avoidLines, sliver: sliver)
        }
        // Shortest piece of a curved pattern worth printing: 0.8 line spacings, as in PrusaSlicer.
        let minPiece = fused > 0 ? 0.8 * fused : 0.6
        /// Scan-line offset that puts a line of direction `angle` through the origin.
        func through(_ angle: Double) -> Double { -origin.x * sin(angle) + origin.y * cos(angle) }
        let connect = boundaryConnector(edges)
        switch pattern {
        case .lines:
            let ang = baseAngle + (layerIndex % 2 == 0 ? 0 : .pi / 2)
            let rows = scan(polygons: polygons, angle: ang, spacing: s, phase: through(ang), minLength: 0.4)
            if anchored { return finish(lines(rows), avoidLines: false) }
            return link(rows, maxConnect: s * 2.2, monotonic: false, canConnect: connect)
        case .grid:
            var out: [[Vec2]] = []
            for k in 0..<2 {
                let ang = baseAngle + Double(k) * .pi / 2
                let rows = scan(polygons: polygons, angle: ang, spacing: s * 2, phase: through(ang), minLength: 0.4)
                if anchored {
                    out.append(contentsOf: lines(rows))
                } else {
                    out.append(contentsOf: link(rows, maxConnect: s * 4.4, monotonic: false, canConnect: connect))
                }
            }
            return finish(out)
        case .triangles:
            var out: [[Vec2]] = []
            for k in 0..<3 {
                let ang = baseAngle + Double(k) * .pi / 3
                let rows = scan(polygons: polygons, angle: ang, spacing: s * 3, phase: through(ang), minLength: 0.4)
                out.append(contentsOf: lines(rows))
            }
            return finish(out)
        case .cubic:
            var out: [[Vec2]] = []
            // Three plane families tilted 54.7° from horizontal: each line set drifts sideways with Z.
            // The drift depends on the height alone, so the planes run on unbroken from layer to layer.
            let shift = z * 0.70710678
            for k in 0..<3 {
                let ang = baseAngle + Double(k) * 2 * .pi / 3
                let rows = scan(polygons: polygons, angle: ang, spacing: s * 3,
                                phase: through(ang) + shift, minLength: 0.4)
                out.append(contentsOf: lines(rows))
            }
            return finish(out)
        case .concentric:
            return concentricLoops(boundary: polygons, spacing: s, lane: fused).map { loop in loop + [loop[0]] }
        case .honeycomb:
            // `s` is the distance between the snakes that draw the cells, so a hexagon is 2·s across
            // its flats. The snakes run along a different edge direction on each of three layers; the
            // cells themselves stay where they are, because the frame turns about a hexagon's centre.
            // That centre is the origin, which makes the honeycomb of a symmetric part symmetric.
            // (PrusaSlicer has the same cells and layer cycle with the hexagon (s, side) off-centre.)
            let side = s / 0.8660254
            let frame = PatternFrame(origin: origin, angle: baseAngle - Double(layerIndex % 3) * .pi / 3)
            let centre = Vec2(0, 2 * side)          // a hexagon centre of the pattern as generated
            let b = frame.localBounds(polygons).offsetBy(dx: centre.x, dy: centre.y)
            let snakes = honeycomb(bounds: b, side: side, gap: fused > 0 ? fused : Swift.min(0.5, s * 0.3))
            return finish(clipAll(snakes.map { $0.map { frame.world($0 - centre) } }, edges, minLength: minPiece), sliver: 0)
        case .gyroid:
            // The surface sin y·cos x + sin x·cos z + sin z·cos y = 0 about the origin, which is the
            // generator's own surface moved a quarter period along each axis.
            let period = s * gyroidPeriodFactor
            let q = period / 4
            let frame = PatternFrame(origin: origin, angle: baseAngle - .pi / 4)
            let b = frame.localBounds(polygons).offsetBy(dx: -q, dy: -q)
            let waves = gyroid(bounds: b, period: period, z: z - q)
            return finish(clipAll(waves.map { $0.map { frame.world(Vec2($0.x + q, $0.y + q)) } }, edges, minLength: minPiece), sliver: 0)
        }
    }

    /// A pattern's own coordinate frame: turned by `angle` about `origin`.
    struct PatternFrame {
        let origin: Vec2
        let cosA: Double, sinA: Double

        init(origin: Vec2, angle: Double) {
            self.origin = origin
            cosA = cos(angle)
            sinA = sin(angle)
        }

        @inline(__always) func local(_ p: Vec2) -> Vec2 {
            let d = p - origin
            return Vec2(d.x * cosA + d.y * sinA, -d.x * sinA + d.y * cosA)
        }

        @inline(__always) func world(_ p: Vec2) -> Vec2 {
            Vec2(p.x * cosA - p.y * sinA, p.x * sinA + p.y * cosA) + origin
        }

        /// Bounding box of the polygons in this frame.
        func localBounds(_ polygons: [Polygon]) -> CGRect {
            var lo = Vec2(.infinity, .infinity), hi = Vec2(-.infinity, -.infinity)
            for poly in polygons {
                for p in poly {
                    let q = local(p)
                    lo = Vec2(Swift.min(lo.x, q.x), Swift.min(lo.y, q.y))
                    hi = Vec2(Swift.max(hi.x, q.x), Swift.max(hi.y, q.y))
                }
            }
            guard lo.x <= hi.x, lo.y <= hi.y else { return .zero }
            return CGRect(x: lo.x, y: lo.y, width: hi.x - lo.x, height: hi.y - lo.y)
        }
    }

    /// Sparse concentric infill: loops stepping inward by `spacing`, the first one on `boundary`
    /// itself. The boundary is where the anchors of the other patterns run, so the outermost loop
    /// lies against the inner wall and bonds to it, and everything inside hangs on that loop's layers.
    /// A loop is kept only where a line of width `lane` still fits inside it.
    static func concentricLoops(boundary: [Polygon], spacing: Double, lane: Double, maxLoops: Int = 400) -> [Polygon] {
        guard spacing > 1e-3, !boundary.isEmpty else { return [] }
        var out = boundary
        let base = Region(polygons: boundary)
        let half = Swift.max(0.05, lane / 2)
        var d = spacing
        for _ in 1..<maxLoops {
            let r = base.offset(-(d + half))
            if r.isEmpty { break }
            let polys = r.offset(half).polygons(minArea: half * half)
            if polys.isEmpty { break }
            out.append(contentsOf: polys)
            d += spacing
        }
        return out
    }

    // MARK: Anchoring

    /// Joins infill lines into long paths that follow the boundary between line ends.
    ///
    /// Every line end that lies on a contour is matched to its neighbours along that contour. Ends are
    /// paired shortest gap first, each end at most once and never closing a loop, and each pair is
    /// joined by the stretch of contour between them. An end left without a partner gets a short hook
    /// along the contour instead. Because a joint only ever uses the stretch between two neighbouring
    /// ends, joints never overlap one another, never leave the region and never cross a wall.
    ///
    /// A line that meets the wall at a shallow angle runs beside the wall for a while before it gets
    /// there, and in a narrow place (a gear tooth, the gap between a hole and the outside) a line can
    /// run beside a wall it never meets. A joint or hook laid along such a stretch would be printed
    /// on top of that line, so with `avoidLines` the boundary is closed to anchors wherever any infill
    /// line is nearer than a fused line (the last bit of each line, where every anchor has to turn
    /// into it, does not count). A hook stops where the closed stretch begins, and a joint is not
    /// made across one unless it is very short (`anchorShortJoint`). PrusaSlicer's output shows the
    /// same behaviour. Plain lines are exempt: where a wall runs within about 28° of them every one of
    /// their joints would be refused, and the zig-zag would fall apart into single lines.
    /// - Parameters:
    ///   - contours: boundary of the region the lines were clipped to (outer loops and holes).
    ///   - lane: clearance a hook keeps from the next line end, the centre distance of fused lines.
    ///   - maxConnect: longest stretch of contour a joint may follow.
    ///   - hook: length of the hook on an unpaired end.
    ///   - sliver: a line shorter than this many `lane` that only cuts off a sliver of the area
    ///     thinner than a fused line (it clips a corner, or just grazes the boundary) is left out: it
    ///     would lie against the wall along its whole length, and anchoring it would spend far more
    ///     plastic on its two hooks than on the line. Zero keeps every line.
    static func anchor(_ source: [[Vec2]], contours: [Polygon], lane: Double, maxConnect: Double, hook: Double,
                       tolerance: Double = 0.05, avoidLines: Bool = true,
                       sliver: Double = anchorSliverWidths) -> [[Vec2]] {
        var lines = source
        let n = lines.count
        guard n > 0, !contours.isEmpty else { return lines }
        let index = ContourIndex(contours: contours)
        // End 2·i is the start of line i, end 2·i + 1 its finish.
        var endContour = [Int32](repeating: -1, count: 2 * n)
        var endT = [Double](repeating: 0, count: 2 * n)
        var endSlot = [Int32](repeating: -1, count: 2 * n)
        var perContour = [[Int32]](repeating: [], count: contours.count)
        for i in 0..<n where lines[i].count >= 2 {
            let first = lines[i][0], last = lines[i][lines[i].count - 1]
            if dist2(first, last) < 1e-10 { continue }      // closed loop: nothing to join
            let loc0 = index.locate(first, tolerance: tolerance), loc1 = index.locate(last, tolerance: tolerance)
            if lane > 0, sliver > 0, let a = loc0, let b = loc1, a.contour == b.contour {
                // The shorter way round the contour between the two ends, and how far it strays from the line.
                let total = index.total(a.contour)
                var span = (b.t - a.t).truncatingRemainder(dividingBy: total)
                if span < 0 { span += total }
                let forward = span <= total / 2
                let arcLength = forward ? span : total - span
                let pts = lines[i]
                let length = openLength(pts)
                // Only very short lines: a longer one that follows the wall is part of the pattern.
                if length < sliver * lane, arcLength < 2 * length + 4 * lane {
                    let arc = forward ? index.arc(a.contour, from: a.t, to: b.t) : index.arc(a.contour, from: b.t, to: a.t)
                    // Both ways: the wall's corners from the line, and the line's bends from the wall.
                    func strays(_ from: [Vec2], _ to: [Vec2]) -> Bool {
                        for q in from {
                            var nearest = Double.infinity
                            for k in 1..<to.count {
                                let p0 = to[k - 1], d = to[k] - p0
                                let len2 = dot2(d, d)
                                let f = len2 < 1e-18 ? 0 : Swift.max(0, Swift.min(1, dot2(q - p0, d) / len2))
                                nearest = Swift.min(nearest, dist(q, p0 + d * f))
                                if nearest < lane { break }
                            }
                            if nearest >= lane { return true }
                        }
                        return false
                    }
                    if arc.count >= 2, !strays(arc, pts), !strays(pts, arc) {
                        lines[i] = []
                        continue
                    }
                }
            }
            for (e, loc) in [loc0, loc1].enumerated() {
                guard let loc else { continue }
                endContour[2 * i + e] = Int32(loc.contour)
                endT[2 * i + e] = loc.t
                perContour[loc.contour].append(Int32(2 * i + e))
            }
        }

        // How far an anchor may run from each end before it lies on an infill line: forward and
        // backward along the contour. Infinite where no line comes near the wall.
        let clip = 1.7 * lane, near = 0.8 * lane
        var freeForward = [Double](repeating: .infinity, count: 2 * n)
        var freeBackward = [Double](repeating: .infinity, count: 2 * n)
        if lane > 0, avoidLines {
            let touched = touchedStretches(lines: lines, contours: contours, used: perContour.map { !$0.isEmpty },
                                           clip: clip, near: near)
            for c in 0..<contours.count where !perContour[c].isEmpty && !touched[c].isEmpty {
                let ts = touched[c], total = index.total(c)
                for e in perContour[c] {
                    let end = Int(e), t = endT[end]
                    // First touched position at or after t, and last one at or before it (both cyclic).
                    var lo = 0, hi = ts.count
                    while lo < hi {
                        let mid = (lo + hi) / 2
                        if ts[mid] < t { lo = mid + 1 } else { hi = mid }
                    }
                    freeForward[end] = lo < ts.count ? ts[lo] - t : ts[0] + total - t
                    freeBackward[end] = lo > 0 ? t - ts[lo - 1] : t + total - ts[ts.count - 1]
                    if lo < ts.count, ts[lo] == t { freeBackward[end] = 0 }
                }
            }
        }

        // A very short joint is made all the same: its two lines reach the wall almost side by side,
        // and leaving it out would put two hooks there and a travel move between them.
        let blockedLimit = anchorShortJoint * hook
        struct Gap {
            var length: Double
            var a: Int32, b: Int32      // the contour runs forward from end a to end b
        }
        var gaps: [Gap] = []
        for c in 0..<contours.count where !perContour[c].isEmpty {
            perContour[c].sort { x, y in
                let tx = endT[Int(x)], ty = endT[Int(y)]
                return tx != ty ? tx < ty : x < y
            }
            let list = perContour[c], m = list.count
            for k in 0..<m { endSlot[Int(list[k])] = Int32(k) }
            guard m >= 2 else { continue }
            let total = index.total(c)
            for k in 0..<m {
                let a = list[k], b = list[(k + 1) % m]
                var len = endT[Int(b)] - endT[Int(a)]
                if k == m - 1 { len += total }
                // No joint along a stretch that one of its two lines runs beside.
                if len > blockedLimit, freeForward[Int(a)] < len || freeBackward[Int(b)] < len { continue }
                if len <= maxConnect { gaps.append(Gap(length: len, a: a, b: b)) }
            }
        }
        // Shortest first. Lengths are compared in whole microns so that gaps that are equal by
        // construction stay in a fixed order wherever the part sits on the bed.
        gaps.sort { x, y in
            let lx = (x.length * 1000).rounded(), ly = (y.length * 1000).rounded()
            return lx != ly ? lx < ly : x.a < y.a
        }

        var parent = [Int32](repeating: 0, count: n)
        for i in 0..<n { parent[i] = Int32(i) }
        func find(_ x: Int) -> Int {
            var r = x
            while Int(parent[r]) != r { r = Int(parent[r]) }
            var k = x
            while Int(parent[k]) != r {
                let next = Int(parent[k])
                parent[k] = Int32(r)
                k = next
            }
            return r
        }
        var partner = [Int32](repeating: -1, count: 2 * n)
        var forward = [Bool](repeating: false, count: 2 * n)    // the joint runs forward along the contour from this end
        for g in gaps {
            let a = Int(g.a), b = Int(g.b)
            if partner[a] >= 0 || partner[b] >= 0 { continue }
            let ra = find(a / 2), rb = find(b / 2)
            if ra == rb { continue }
            parent[ra] = Int32(rb)
            partner[a] = g.b
            forward[a] = true
            partner[b] = g.a
            forward[b] = false
        }

        /// Hook for an unpaired end: points along the contour leading away from the end.
        func hookArc(_ end: Int) -> [Vec2]? {
            let c = Int(endContour[end])
            guard c >= 0, hook > 0 else { return nil }
            let list = perContour[c], m = list.count, k = Int(endSlot[end])
            let total = index.total(c), t = endT[end]
            var availF: Double, availB: Double
            if m == 1 {
                availF = (total - lane) / 2
                availB = availF
            } else {
                let nextEnd = Int(list[(k + 1) % m]), prevEnd = Int(list[(k - 1 + m) % m])
                var gapF = endT[nextEnd] - t
                if k == m - 1 { gapF += total }
                var gapB = t - endT[prevEnd]
                if k == 0 { gapB += total }
                // A free neighbour may hook towards this end too: each keeps to its own half.
                availF = partner[nextEnd] < 0 ? (gapF - lane) / 2 : gapF - lane
                availB = partner[prevEnd] < 0 ? (gapB - lane) / 2 : gapB - lane
            }
            availF = Swift.min(availF, freeForward[end])
            availB = Swift.min(availB, freeBackward[end])
            var goForward = availF >= availB
            if availF >= hook && availB >= hook {
                // Room both ways: take the gentler turn out of the line.
                let pts = lines[end / 2]
                let dir = end % 2 == 0 ? pts[0] - pts[1] : pts[pts.count - 1] - pts[pts.count - 2]
                let a = index.point(c, t), b = index.point(c, t + Swift.min(0.2, total * 0.25))
                goForward = dot2(dir, b - a) >= 0
            }
            let length = Swift.min(hook, goForward ? availF : availB)
            guard length >= Swift.max(1.0, lane * 2) else { return nil }
            if goForward { return index.arc(c, from: t, to: t + length) }
            return index.arc(c, from: t - length, to: t).reversed()
        }

        var visited = [Bool](repeating: false, count: n)
        var out: [[Vec2]] = []
        out.reserveCapacity(n)
        func append(_ pts: [Vec2], to path: inout [Vec2]) {
            for p in pts {
                if let l = path.last, dist2(l, p) < 1e-10 { continue }
                path.append(p)
            }
        }
        for i in 0..<n where !visited[i] {
            guard lines[i].count >= 2 else {
                visited[i] = true
                continue
            }
            // Chains have two loose ends (joints never close a loop): start from one of them.
            var enter: Int
            if partner[2 * i] < 0 {
                enter = 2 * i
            } else if partner[2 * i + 1] < 0 {
                enter = 2 * i + 1
            } else {
                continue
            }
            var path: [Vec2] = []
            if let h = hookArc(enter) { append(h.reversed(), to: &path) }
            while true {
                let li = enter / 2
                visited[li] = true
                append(enter % 2 == 0 ? lines[li] : lines[li].reversed(), to: &path)
                let exit = enter ^ 1
                let next = Int(partner[exit])
                if next < 0 {
                    if let h = hookArc(exit) { append(h, to: &path) }
                    break
                }
                let c = Int(endContour[exit])
                if forward[exit] {
                    append(index.arc(c, from: endT[exit], to: endT[next]), to: &path)
                } else {
                    append(index.arc(c, from: endT[next], to: endT[exit]).reversed(), to: &path)
                }
                enter = next
            }
            if path.count >= 2 { out.append(path) }
        }
        for i in 0..<n where !visited[i] && lines[i].count >= 2 { out.append(lines[i]) }
        return out
    }

    /// Where infill lines run beside the boundary: for every contour, the distances along it (sorted,
    /// one sample every `near / 2`) at which some line is closer than `near`. An anchor laid there
    /// would be printed onto that line. The last `clip` of each line does not count, because that is
    /// where the line comes in to meet the boundary and where every anchor has to turn into it.
    /// - Parameter used: contours that have line ends on them; the others are skipped.
    static func touchedStretches(lines: [[Vec2]], contours: [Polygon], used: [Bool],
                                 clip: Double, near: Double) -> [[Double]] {
        var out = [[Double]](repeating: [], count: contours.count)
        // The lines without their ends, as plain segments.
        var sa: [Vec2] = [], sb: [Vec2] = []
        var lo = Vec2(.infinity, .infinity), hi = Vec2(-.infinity, -.infinity)
        for pts in lines where pts.count >= 2 {
            let closed = dist2(pts[0], pts[pts.count - 1]) < 1e-10
            let length = openLength(pts)
            let from = closed ? 0 : clip, to = closed ? length : length - clip
            if to <= from { continue }
            var walked = 0.0
            for k in 1..<pts.count {
                let a = pts[k - 1], b = pts[k]
                let len = dist(a, b)
                if len < 1e-9 { continue }
                let f0 = Swift.max(from, walked), f1 = Swift.min(to, walked + len)
                if f1 > f0 {
                    let p = a + (b - a) * ((f0 - walked) / len), q = a + (b - a) * ((f1 - walked) / len)
                    sa.append(p)
                    sb.append(q)
                    lo = Vec2(Swift.min(lo.x, Swift.min(p.x, q.x)), Swift.min(lo.y, Swift.min(p.y, q.y)))
                    hi = Vec2(Swift.max(hi.x, Swift.max(p.x, q.x)), Swift.max(hi.y, Swift.max(p.y, q.y)))
                }
                walked += len
                if walked >= to { break }
            }
        }
        guard !sa.isEmpty else { return out }
        // A uniform grid over the segments: each cell lists the segments that pass through it.
        let cell = Swift.max(1.0, near * 1.5)
        let nx = Int((hi.x - lo.x) / cell) + 1, ny = Int((hi.y - lo.y) / cell) + 1
        guard nx > 0, ny > 0, nx < 100_000, ny < 100_000, nx * ny < 4_000_000 else { return out }
        @inline(__always) func cellOf(_ p: Vec2) -> Int {
            let ix = Swift.max(0, Swift.min(nx - 1, Int((p.x - lo.x) / cell)))
            let iy = Swift.max(0, Swift.min(ny - 1, Int((p.y - lo.y) / cell)))
            return iy * nx + ix
        }
        var pairs: [(cell: Int32, seg: Int32)] = []
        pairs.reserveCapacity(sa.count * 2)
        for s in 0..<sa.count {
            let a = sa[s], b = sb[s]
            let steps = Swift.max(1, Int((dist(a, b) / (cell * 0.5)).rounded(.up)))
            var last = -1
            for k in 0...steps {
                let c = cellOf(a + (b - a) * (Double(k) / Double(steps)))
                if c != last {
                    pairs.append((Int32(c), Int32(s)))
                    last = c
                }
            }
        }
        var start = [Int32](repeating: 0, count: nx * ny + 1)
        for p in pairs { start[Int(p.cell) + 1] += 1 }
        for c in 0..<(nx * ny) { start[c + 1] += start[c] }
        var fill = start
        var segs = [Int32](repeating: 0, count: pairs.count)
        for p in pairs {
            segs[Int(fill[Int(p.cell)])] = p.seg
            fill[Int(p.cell)] += 1
        }
        let near2 = near * near
        func touches(_ p: Vec2) -> Bool {
            if p.x < lo.x - near || p.x > hi.x + near || p.y < lo.y - near || p.y > hi.y + near { return false }
            let ix = Int(((p.x - lo.x) / cell).rounded(.down)), iy = Int(((p.y - lo.y) / cell).rounded(.down))
            for dy in -1...1 {
                let y = iy + dy
                if y < 0 || y >= ny { continue }
                for dx in -1...1 {
                    let x = ix + dx
                    if x < 0 || x >= nx { continue }
                    let c = y * nx + x
                    var k = Int(start[c])
                    let end = Int(start[c + 1])
                    while k < end {
                        let a = sa[Int(segs[k])], ab = sb[Int(segs[k])] - a
                        let len2 = dot2(ab, ab)
                        let f = len2 < 1e-18 ? 0 : Swift.max(0, Swift.min(1, dot2(p - a, ab) / len2))
                        if dist2(p, a + ab * f) < near2 { return true }
                        k += 1
                    }
                }
            }
            return false
        }
        let step = near / 2
        for c in 0..<contours.count where used[c] {
            let poly = contours[c], count = poly.count
            var base = 0.0
            var ts: [Double] = []
            for e in 0..<count {
                let a = poly[e], b = poly[(e + 1) % count]
                let len = dist(a, b)
                if len < 1e-12 { continue }
                let m = Swift.max(1, Int((len / step).rounded(.up)))
                for k in 0..<m {
                    let f = Double(k) / Double(m)
                    if touches(a + (b - a) * f) { ts.append(base + len * f) }
                }
                base += len
            }
            out[c] = ts
        }
        return out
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

    private static func clipAll(_ polylines: [[Vec2]], _ edges: EdgeSet, minLength: Double = 0.6) -> [[Vec2]] {
        var out: [[Vec2]] = []
        for p in polylines {
            for piece in edges.clip(polyline: p) where openLength(piece) > minLength {
                out.append(piece)
            }
        }
        return out
    }

    /// Vertical snakes that together draw a hexagonal grid. Cell walls run along x = j·(side·√3/2);
    /// a snake follows one wall up, crosses to the next, follows that, and crosses back. Two snakes
    /// share every vertical wall and lie `gap` apart there, so those walls are two lines thick and
    /// the slanted ones a single line. Even walls carry their vertical stretches at y = 3·side·m … + side.
    static func honeycomb(bounds: CGRect, side a: Double, gap: Double) -> [[Vec2]] {
        guard a > 0.2, bounds.width > 0, bounds.height > 0 else { return [] }
        let colStep = a * 0.8660254
        let j0 = Int((Double(bounds.minX) / colStep).rounded(.down)) - 1
        let j1 = Int((Double(bounds.maxX) / colStep).rounded(.up)) + 1
        let m0 = Int((Double(bounds.minY) / (3 * a)).rounded(.down)) - 1
        let m1 = Int((Double(bounds.maxY) / (3 * a)).rounded(.up)) + 1
        guard j1 - j0 < 5000, m1 - m0 < 5000 else { return [] }
        // Each snake keeps half the gap from the wall it follows. Its corners stay on the slanted
        // walls, which makes the vertical stretches that much longer at both ends.
        let xo = Swift.min(gap * 0.5, colStep * 0.25)
        let yo = xo / 1.7320508
        var out: [[Vec2]] = []
        for j in j0..<j1 {
            // Snake between wall j and wall j + 1.
            let even = (j % 2 + 2) % 2 == 0
            let xl = Double(j) * colStep + xo, xr = Double(j + 1) * colStep - xo
            let xA = even ? xl : xr, xB = even ? xr : xl
            var pts: [Vec2] = []
            for m in m0...m1 {
                let y = Double(m) * 3 * a
                pts.append(Vec2(xA, y - yo))
                pts.append(Vec2(xA, y + a + yo))
                pts.append(Vec2(xB, y + 1.5 * a - yo))
                pts.append(Vec2(xB, y + 2.5 * a + yo))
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
