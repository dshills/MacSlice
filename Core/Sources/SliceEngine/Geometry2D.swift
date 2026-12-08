import Foundation
import CoreGraphics
import simd
import SliceKit

typealias Polygon = [Vec2]

@inline(__always) func cross2(_ a: Vec2, _ b: Vec2) -> Double { a.x * b.y - a.y * b.x }
@inline(__always) func dot2(_ a: Vec2, _ b: Vec2) -> Double { a.x * b.x + a.y * b.y }
@inline(__always) func dist(_ a: Vec2, _ b: Vec2) -> Double {
    let d = a - b
    return (d.x * d.x + d.y * d.y).squareRoot()
}
@inline(__always) func dist2(_ a: Vec2, _ b: Vec2) -> Double {
    let d = a - b
    return d.x * d.x + d.y * d.y
}

func signedArea(_ p: Polygon) -> Double {
    guard p.count >= 3 else { return 0 }
    var s = 0.0
    var prev = p[p.count - 1]
    for q in p {
        s += prev.x * q.y - q.x * prev.y
        prev = q
    }
    return s * 0.5
}

func closedLength(_ p: Polygon) -> Double {
    guard p.count >= 2 else { return 0 }
    var s = 0.0
    var prev = p[p.count - 1]
    for q in p {
        s += dist(prev, q)
        prev = q
    }
    return s
}

func openLength(_ p: [Vec2]) -> Double {
    guard p.count >= 2 else { return 0 }
    var s = 0.0
    for i in 1..<p.count { s += dist(p[i - 1], p[i]) }
    return s
}

func pointInPolygon(_ pt: Vec2, _ poly: Polygon) -> Bool {
    var inside = false
    var j = poly.count - 1
    for i in 0..<poly.count {
        let a = poly[i], b = poly[j]
        if (a.y > pt.y) != (b.y > pt.y) {
            let x = a.x + (pt.y - a.y) / (b.y - a.y) * (b.x - a.x)
            if x > pt.x { inside.toggle() }
        }
        j = i
    }
    return inside
}

func polygonBounds(_ p: Polygon) -> (min: Vec2, max: Vec2) {
    var lo = Vec2(.infinity, .infinity), hi = Vec2(-.infinity, -.infinity)
    for q in p {
        lo = simd_min(lo, q)
        hi = simd_max(hi, q)
    }
    return (lo, hi)
}

/// Distance from `p` to segment `a`–`b`.
func segmentDistance(_ p: Vec2, _ a: Vec2, _ b: Vec2) -> Double {
    let ab = b - a
    let l2 = dot2(ab, ab)
    if l2 < 1e-18 { return dist(p, a) }
    let t = Swift.max(0, Swift.min(1, dot2(p - a, ab) / l2))
    return dist(p, a + ab * t)
}

/// Douglas–Peucker on an open polyline (end points are kept).
func simplifyOpen(_ pts: [Vec2], tolerance: Double) -> [Vec2] {
    guard pts.count > 2 else { return pts }
    var keep = [Bool](repeating: false, count: pts.count)
    keep[0] = true
    keep[pts.count - 1] = true
    var stack: [(Int, Int)] = [(0, pts.count - 1)]
    while let (s, e) = stack.popLast() {
        if e <= s + 1 { continue }
        var maxD = 0.0
        var idx = -1
        let a = pts[s], b = pts[e]
        for i in (s + 1)..<e {
            let d = segmentDistance(pts[i], a, b)
            if d > maxD {
                maxD = d
                idx = i
            }
        }
        if maxD > tolerance, idx >= 0 {
            keep[idx] = true
            stack.append((s, idx))
            stack.append((idx, e))
        }
    }
    var out: [Vec2] = []
    out.reserveCapacity(pts.count / 2)
    for i in 0..<pts.count where keep[i] { out.append(pts[i]) }
    return out
}

/// Removes duplicate points and vertices that deviate less than `tolerance` from the outline.
func simplifyClosed(_ poly: Polygon, tolerance: Double) -> Polygon {
    var p: Polygon = []
    p.reserveCapacity(poly.count)
    for q in poly {
        if let last = p.last, dist2(last, q) < 1e-10 { continue }
        p.append(q)
    }
    while p.count > 1, dist2(p[0], p[p.count - 1]) < 1e-10 { p.removeLast() }
    guard p.count > 4 else { return p }
    // Split at the two extreme points so each half is an open polyline.
    var far = 0
    var maxD = 0.0
    for i in 1..<p.count {
        let d = dist2(p[0], p[i])
        if d > maxD {
            maxD = d
            far = i
        }
    }
    let first = simplifyOpen(Array(p[0...far]), tolerance: tolerance)
    let second = simplifyOpen(Array(p[far...]) + [p[0]], tolerance: tolerance)
    var out = first
    out.removeLast()
    out.append(contentsOf: second)
    out.removeLast()
    return out
}

// MARK: - Region (CoreGraphics-backed polygon set with holes)

/// A filled 2D area. Boolean operations and offsetting are delegated to CoreGraphics' path
/// booleans (non-zero winding), which are robust, fast and thread-safe.
struct Region: @unchecked Sendable {
    let path: CGPath

    static let empty = Region(path: CGMutablePath())

    init(path: CGPath) {
        self.path = path
    }

    init(polygons: [Polygon]) {
        let m = CGMutablePath()
        for p in polygons where p.count >= 3 {
            m.move(to: CGPoint(x: p[0].x, y: p[0].y))
            for i in 1..<p.count { m.addLine(to: CGPoint(x: p[i].x, y: p[i].y)) }
            m.closeSubpath()
        }
        self.path = m
    }

    var isEmpty: Bool { path.isEmpty }

    var bounds: CGRect { path.isEmpty ? .zero : path.boundingBoxOfPath }

    /// Resolves overlaps and self-intersections (non-zero winding).
    func normalized() -> Region {
        isEmpty ? self : Region(path: path.normalized(using: .winding))
    }

    func union(_ other: Region) -> Region {
        if isEmpty { return other }
        if other.isEmpty { return self }
        return Region(path: path.union(other.path, using: .winding))
    }

    func subtracting(_ other: Region) -> Region {
        if isEmpty || other.isEmpty { return self }
        return Region(path: path.subtracting(other.path, using: .winding))
    }

    func intersection(_ other: Region) -> Region {
        if isEmpty || other.isEmpty { return .empty }
        return Region(path: path.intersection(other.path, using: .winding))
    }

    /// Grows (d > 0) or shrinks (d < 0) the region by `d` millimetres.
    func offset(_ d: Double, round: Bool = false) -> Region {
        if isEmpty || abs(d) < 1e-9 { return self }
        var stroke = path.copy(strokingWithWidth: abs(d) * 2, lineCap: .butt,
                               lineJoin: round ? .round : .miter, miterLimit: 3)
        if round { stroke = stroke.flattened(threshold: 0.02) }
        let r = d > 0 ? path.union(stroke, using: .winding) : path.subtracting(stroke, using: .winding)
        return Region(path: r)
    }

    /// Removes features thinner than 2·d (morphological opening).
    func opened(_ d: Double) -> Region {
        let shrunk = offset(-d)
        if shrunk.isEmpty || shrunk.area() < 1e-4 { return .empty }
        return shrunk.offset(d)
    }

    /// All contours (outer boundaries and holes), simplified.
    func polygons(tolerance: Double = 0.0125, minArea: Double = 1e-4) -> [Polygon] {
        if path.isEmpty { return [] }
        var out: [Polygon] = []
        var cur: Polygon = []
        func finish() {
            if cur.count >= 3 {
                let s = simplifyClosed(cur, tolerance: tolerance)
                if s.count >= 3, abs(signedArea(s)) >= minArea { out.append(s) }
            }
            cur.removeAll(keepingCapacity: true)
        }
        path.applyWithBlock { e in
            let el = e.pointee
            switch el.type {
            case .moveToPoint:
                finish()
                cur.append(Vec2(Double(el.points[0].x), Double(el.points[0].y)))
            case .addLineToPoint:
                cur.append(Vec2(Double(el.points[0].x), Double(el.points[0].y)))
            case .addQuadCurveToPoint:
                guard let p0 = cur.last else { break }
                let c = Vec2(Double(el.points[0].x), Double(el.points[0].y))
                let p1 = Vec2(Double(el.points[1].x), Double(el.points[1].y))
                for k in 1...6 {
                    let t = Double(k) / 6, u = 1 - t
                    cur.append(p0 * (u * u) + c * (2 * u * t) + p1 * (t * t))
                }
            case .addCurveToPoint:
                guard let p0 = cur.last else { break }
                let c1 = Vec2(Double(el.points[0].x), Double(el.points[0].y))
                let c2 = Vec2(Double(el.points[1].x), Double(el.points[1].y))
                let p1 = Vec2(Double(el.points[2].x), Double(el.points[2].y))
                for k in 1...8 {
                    let t = Double(k) / 8, u = 1 - t
                    cur.append(p0 * (u * u * u) + c1 * (3 * u * u * t) + c2 * (3 * u * t * t) + p1 * (t * t * t))
                }
            case .closeSubpath:
                finish()
            @unknown default:
                break
            }
        }
        finish()
        return out
    }

    /// Filled area in mm² (assumes a normalised region: holes wind opposite to their outer contour).
    func area() -> Double {
        if path.isEmpty { return 0 }
        var total = 0.0
        var start = CGPoint.zero
        var prev = CGPoint.zero
        var acc = 0.0
        var open = false
        path.applyWithBlock { e in
            let el = e.pointee
            switch el.type {
            case .moveToPoint:
                if open { acc += Double(prev.x * start.y - start.x * prev.y) }
                total += acc
                acc = 0
                start = el.points[0]
                prev = start
                open = true
            case .addLineToPoint, .addQuadCurveToPoint, .addCurveToPoint:
                let n = el.type == .addLineToPoint ? 0 : (el.type == .addQuadCurveToPoint ? 1 : 2)
                let p = el.points[n]
                acc += Double(prev.x * p.y - p.x * prev.y)
                prev = p
            case .closeSubpath:
                acc += Double(prev.x * start.y - start.x * prev.y)
                prev = start
                open = false
            @unknown default:
                break
            }
        }
        if open { acc += Double(prev.x * start.y - start.x * prev.y) }
        total += acc
        return abs(total) * 0.5
    }

    func contains(_ p: Vec2) -> Bool {
        path.contains(CGPoint(x: p.x, y: p.y), using: .winding)
    }
}

/// Outer contours of a polygon set (those nested inside an even number of other contours),
/// re-oriented counter-clockwise, with their holes clockwise.
struct Island {
    var outer: Polygon
    var holes: [Polygon]
    var boundsMin: Vec2
    var boundsMax: Vec2
    var area: Double
}

func buildIslands(_ polys: [Polygon]) -> [Island] {
    let n = polys.count
    if n == 0 { return [] }
    let bounds = polys.map { polygonBounds($0) }
    let areas = polys.map { abs(signedArea($0)) }
    // depth[i] = number of polygons containing polygon i
    var depth = [Int](repeating: 0, count: n)
    var parent = [Int](repeating: -1, count: n)
    for i in 0..<n {
        let probe = polys[i][0]
        var bestArea = Double.infinity
        for j in 0..<n where j != i && areas[j] > areas[i] {
            let b = bounds[j]
            if probe.x < b.min.x || probe.x > b.max.x || probe.y < b.min.y || probe.y > b.max.y { continue }
            if pointInPolygon(probe, polys[j]) {
                depth[i] += 1
                if areas[j] < bestArea {
                    bestArea = areas[j]
                    parent[i] = j
                }
            }
        }
    }
    var islandIndex = [Int](repeating: -1, count: n)
    var islands: [Island] = []
    for i in 0..<n where depth[i] % 2 == 0 {
        var o = polys[i]
        if signedArea(o) < 0 { o.reverse() }
        islandIndex[i] = islands.count
        islands.append(Island(outer: o, holes: [], boundsMin: bounds[i].min, boundsMax: bounds[i].max, area: areas[i]))
    }
    for i in 0..<n where depth[i] % 2 == 1 {
        let p = parent[i]
        guard p >= 0, islandIndex[p] >= 0 else { continue }
        var h = polys[i]
        if signedArea(h) > 0 { h.reverse() }
        islands[islandIndex[p]].holes.append(h)
        islands[islandIndex[p]].area -= areas[i]
    }
    return islands
}

// MARK: - Edge set with spatial index

/// Polygon edges with a uniform grid for fast point-in-region, segment-crossing and polyline clipping.
/// Not thread-safe (uses an internal visit stamp) — create one per worker.
final class EdgeSet {
    private(set) var ea: [Vec2] = []
    private(set) var eb: [Vec2] = []
    private var origin = Vec2(0, 0)
    private var cell = 1.0
    private var nx = 1, ny = 1
    private var cells: [[Int32]] = []
    private var rows: [[Int32]] = []
    private var stamp: [UInt32] = []
    private var curStamp: UInt32 = 0

    var isEmpty: Bool { ea.isEmpty }

    init(polygons: [Polygon]) {
        var lo = Vec2(.infinity, .infinity), hi = Vec2(-.infinity, -.infinity)
        var count = 0
        for p in polygons where p.count >= 3 {
            count += p.count
            for q in p {
                lo = simd_min(lo, q)
                hi = simd_max(hi, q)
            }
        }
        guard count > 0 else { return }
        ea.reserveCapacity(count)
        eb.reserveCapacity(count)
        for p in polygons where p.count >= 3 {
            var prev = p[p.count - 1]
            for q in p {
                ea.append(prev)
                eb.append(q)
                prev = q
            }
        }
        let size = hi - lo
        let target = Swift.max(1.0, (Double(count)).squareRoot())
        cell = Swift.max(0.5, Swift.max(size.x, size.y) / target)
        origin = lo - Vec2(cell * 0.5, cell * 0.5)
        nx = Swift.max(1, Int((size.x + cell) / cell) + 1)
        ny = Swift.max(1, Int((size.y + cell) / cell) + 1)
        cells = [[Int32]](repeating: [], count: nx * ny)
        rows = [[Int32]](repeating: [], count: ny)
        stamp = [UInt32](repeating: 0, count: ea.count)
        for i in 0..<ea.count {
            let a = ea[i], b = eb[i]
            let r0 = rowIndex(Swift.min(a.y, b.y)), r1 = rowIndex(Swift.max(a.y, b.y))
            for r in r0...r1 {
                rows[r].append(Int32(i))
                forEachCell(inRow: r, a, b) { c in cells[c].append(Int32(i)) }
            }
        }
    }

    @inline(__always) private func rowIndex(_ y: Double) -> Int {
        Swift.max(0, Swift.min(ny - 1, Int((y - origin.y) / cell)))
    }
    @inline(__always) private func colIndex(_ x: Double) -> Int {
        Swift.max(0, Swift.min(nx - 1, Int((x - origin.x) / cell)))
    }

    /// Visits the cells of grid row `r` touched by segment a–b.
    @inline(__always)
    private func forEachCell(inRow r: Int, _ a: Vec2, _ b: Vec2, _ body: (Int) -> Void) {
        let y0 = origin.y + Double(r) * cell, y1 = y0 + cell
        var xa = a.x, xb = b.x
        let dy = b.y - a.y
        if abs(dy) > 1e-12 {
            let ta = Swift.max(0, Swift.min(1, (y0 - a.y) / dy))
            let tb = Swift.max(0, Swift.min(1, (y1 - a.y) / dy))
            xa = a.x + (b.x - a.x) * ta
            xb = a.x + (b.x - a.x) * tb
        }
        let c0 = colIndex(Swift.min(xa, xb) - 1e-9), c1 = colIndex(Swift.max(xa, xb) + 1e-9)
        for c in c0...c1 { body(r * nx + c) }
    }

    /// Even-odd containment test.
    func contains(_ p: Vec2) -> Bool {
        guard !ea.isEmpty else { return false }
        let ry = (p.y - origin.y) / cell
        if ry < 0 || ry >= Double(ny) { return false }
        var inside = false
        for ei in rows[Int(ry)] {
            let a = ea[Int(ei)], b = eb[Int(ei)]
            if (a.y > p.y) != (b.y > p.y) {
                let x = a.x + (p.y - a.y) / (b.y - a.y) * (b.x - a.x)
                if x > p.x { inside.toggle() }
            }
        }
        return inside
    }

    /// Collects crossing parameters t ∈ [0, 1) along p→q.
    private func crossings(_ p: Vec2, _ q: Vec2, into ts: inout [Double]) {
        guard !ea.isEmpty else { return }
        let d = q - p
        let l2 = dot2(d, d)
        if l2 < 1e-18 { return }
        curStamp &+= 1
        if curStamp == 0 {
            for i in 0..<stamp.count { stamp[i] = 0 }
            curStamp = 1
        }
        let rlo = (Swift.min(p.y, q.y) - origin.y) / cell, rhi = (Swift.max(p.y, q.y) - origin.y) / cell
        if rhi < 0 || rlo >= Double(ny) { return }
        let r0 = Swift.max(0, Int(rlo)), r1 = Swift.min(ny - 1, Int(rhi))
        if r0 > r1 { return }
        for r in r0...r1 {
            forEachCell(inRow: r, p, q) { c in
                for ei in cells[c] {
                    let i = Int(ei)
                    if stamp[i] == curStamp { continue }
                    stamp[i] = curStamp
                    let a = ea[i], b = eb[i]
                    let sa = cross2(d, a - p), sb = cross2(d, b - p)
                    if (sa >= 0) == (sb >= 0) { continue }
                    let u = sa / (sa - sb)
                    let x = a + (b - a) * u
                    let t = dot2(x - p, d) / l2
                    if t >= 0 && t < 1 { ts.append(t) }
                }
            }
        }
    }

    /// True when the open segment p–q crosses any edge.
    func segmentCrosses(_ p: Vec2, _ q: Vec2) -> Bool {
        var ts: [Double] = []
        crossings(p, q, into: &ts)
        return !ts.isEmpty
    }

    /// Returns the parts of an open polyline lying inside the region.
    func clip(polyline pts: [Vec2]) -> [[Vec2]] {
        guard pts.count >= 2, !ea.isEmpty else { return [] }
        var out: [[Vec2]] = []
        var inside = contains(pts[0])
        var cur: [Vec2] = inside ? [pts[0]] : []
        var ts: [Double] = []
        for i in 1..<pts.count {
            let p = pts[i - 1], q = pts[i]
            ts.removeAll(keepingCapacity: true)
            crossings(p, q, into: &ts)
            if ts.count > 1 { ts.sort() }
            for t in ts {
                let x = p + (q - p) * t
                if inside {
                    cur.append(x)
                    if cur.count >= 2 { out.append(cur) }
                    cur = []
                } else {
                    cur = [x]
                }
                inside.toggle()
            }
            if inside { cur.append(q) }
        }
        if inside, cur.count >= 2 { out.append(cur) }
        return out
    }
}

// MARK: - Parallel helpers

struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
}

/// Runs `body` for 0..<n on all cores and collects the results in order.
func parallelMap<T>(_ n: Int, _ body: @escaping (Int) -> T) -> [T] {
    if n == 0 { return [] }
    let ptr = UnsafeMutablePointer<T>.allocate(capacity: n)
    let box = UncheckedBox(value: ptr)
    let fn = UncheckedBox(value: body)
    DispatchQueue.concurrentPerform(iterations: n) { i in
        (box.value + i).initialize(to: fn.value(i))
    }
    let out = Array(UnsafeBufferPointer(start: ptr, count: n))
    ptr.deinitialize(count: n)
    ptr.deallocate()
    return out
}

final class ProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var done = 0
    private let total: Int
    private let stage: String
    private let range: ClosedRange<Double>
    private let report: @Sendable (SliceProgress) -> Void
    private var lastReported = -1.0

    init(stage: String, total: Int, range: ClosedRange<Double>, report: @escaping @Sendable (SliceProgress) -> Void) {
        self.stage = stage
        self.total = Swift.max(1, total)
        self.range = range
        self.report = report
        report(SliceProgress(stage: stage, fraction: range.lowerBound))
    }

    func tick() {
        lock.lock()
        done += 1
        let f = range.lowerBound + (range.upperBound - range.lowerBound) * Double(done) / Double(total)
        let shouldReport = f - lastReported >= 0.004
        if shouldReport { lastReported = f }
        lock.unlock()
        if shouldReport { report(SliceProgress(stage: stage, fraction: f)) }
    }
}
