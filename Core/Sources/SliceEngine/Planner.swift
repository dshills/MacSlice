import Foundation
import simd
import SliceKit

/// Turns per-layer extrusion paths into an ordered list of tool moves: path ordering, seams,
/// travel and retraction, cooling slow-down and time estimation.
struct ToolPlanner {
    let cfg: Cfg
    private var pos = Vec2(0, 0)
    /// Nozzle height before the first move — the start G-code leaves it slightly raised.
    private var z = 2.0
    private var hasExtruded = false
    private var seamHints: [Vec2] = []
    private var rng = SplitMix(seed: 0xC0FFEE)
    private let zSpeed = 10.0

    init(cfg: Cfg) {
        self.cfg = cfg
    }

    // MARK: Layer

    mutating func plan(_ lp: LayerPlan) -> SlicedLayer? {
        let hasPaths = !lp.prelude.isEmpty || !lp.support.isEmpty
            || lp.islands.contains { !$0.outerWalls.isEmpty || !$0.innerWalls.isEmpty || !$0.groups.isEmpty }
        guard hasPaths else { return nil }

        let start = Vec3(Float(pos.x), Float(pos.y), Float(z))
        var moves: [ToolMove] = []
        let edges = EdgeSet(polygons: lp.outlinePolys)
        let fil = cfg.s.filament
        let fanOn = lp.index >= fil.disableFanFirstLayers
        let fan = UInt8(Swift.max(0, Swift.min(100, fanOn ? fil.fanSpeed : 0)))
        let bridgeFan = UInt8(Swift.max(0, Swift.min(100, fanOn ? Swift.max(fil.fanSpeed, fil.bridgeFanSpeed) : 0)))
        var ctx = LayerCtx(z: lp.z, index: lp.index, fan: fan, bridgeFan: bridgeFan)

        if lp.spiral {
            planSpiral(lp, &moves, &ctx, edges)
        } else {
            var newHints: [Vec2] = []
            // Skirt / brim keep their generated order.
            for path in lp.prelude {
                printLoopOrLine(path, seam: .nearest, &moves, ctx, edges, sameIsland: false, hints: nil)
            }
            for group in lp.support {
                printGroup(group, &moves, ctx, edges, sameIsland: false)
            }
            // Islands, nearest first.
            var remaining = Array(lp.islands.indices)
            while !remaining.isEmpty {
                var bestK = 0
                var bestD = Double.infinity
                for (k, idx) in remaining.enumerated() {
                    let d = dist2(pos, lp.islands[idx].anchor)
                    if d < bestD {
                        bestD = d
                        bestK = k
                    }
                }
                let island = lp.islands[remaining.remove(at: bestK)]
                var first = true
                let wallSets: [[ExtPath]] = cfg.p.wallOrder == .innerOuter
                    ? [island.innerWalls, island.outerWalls] : [island.outerWalls, island.innerWalls]
                for set in wallSets where !set.isEmpty {
                    var index = NearestIndex(points: Self.indexPoints(set), pathCount: set.count)
                    while let (k, _) = index.popNearest(to: pos) {
                        let w = set[k]
                        let seam = printLoopOrLine(w, seam: cfg.p.seamPosition, &moves, ctx, edges, sameIsland: !first, hints: seamHints)
                        if w.feature == .outerWall, let seam { newHints.append(seam) }
                        first = false
                    }
                }
                for group in island.groups {
                    printGroup(group, &moves, ctx, edges, sameIsland: !first)
                    first = false
                }
            }
            if !newHints.isEmpty { seamHints = newHints }
        }
        guard !moves.isEmpty else { return nil }

        // Timing and cooling.
        var t = Self.estimate(&moves, start: start, cfg: cfg, layer: lp.index)
        if lp.index >= 1, fil.minLayerTime > 0, t < fil.minLayerTime {
            var extrusionTime = 0.0
            for m in moves where m.feature.isExtrusion { extrusionTime += Double(m.duration) }
            let other = t - extrusionTime
            let target = fil.minLayerTime - other
            if extrusionTime > 0, target > extrusionTime {
                let factor = extrusionTime / target
                let floorV = Float(Swift.max(1, fil.minPrintSpeed))
                for k in 0..<moves.count where moves[k].feature.isExtrusion {
                    let slowed = Swift.max(floorV, moves[k].feedrate * Float(factor))
                    moves[k].feedrate = Swift.min(moves[k].feedrate, slowed)
                }
                t = Self.estimate(&moves, start: start, cfg: cfg, layer: lp.index)
            }
        }
        return SlicedLayer(index: lp.index, z: Float(lp.z), height: Float(lp.height), start: start, moves: moves, duration: Float(t))
    }

    private struct LayerCtx {
        var z: Double
        var index: Int
        var fan: UInt8
        var bridgeFan: UInt8
    }

    // MARK: Groups

    private mutating func printGroup(_ group: PathGroup, _ moves: inout [ToolMove], _ ctx: LayerCtx, _ edges: EdgeSet, sameIsland: Bool) {
        if group.ordered {
            for path in group.paths {
                if path.closed {
                    printLoopOrLine(path, seam: .nearest, &moves, ctx, edges, sameIsland: sameIsland, hints: nil)
                } else {
                    printOpen(path.pts, path, &moves, ctx, edges, sameIsland: sameIsland)
                }
            }
            return
        }
        var index = NearestIndex(points: Self.indexPoints(group.paths), pathCount: group.paths.count)
        while let (k, tag) = index.popNearest(to: pos) {
            let path = group.paths[k]
            if path.closed {
                printLoopOrLine(path, seam: .nearest, &moves, ctx, edges, sameIsland: sameIsland, hints: nil)
            } else {
                printOpen(tag == 1 ? path.pts.reversed() : path.pts, path, &moves, ctx, edges, sameIsland: sameIsland)
            }
        }
    }

    /// End points of open paths and a sample of loop vertices, for nearest-neighbour ordering.
    private static func indexPoints(_ paths: [ExtPath]) -> [(Vec2, Int, UInt8)] {
        var out: [(Vec2, Int, UInt8)] = []
        out.reserveCapacity(paths.count * 2)
        for (k, path) in paths.enumerated() where !path.pts.isEmpty {
            if path.closed {
                let step = Swift.max(1, path.pts.count / 12)
                var i = 0
                while i < path.pts.count {
                    out.append((path.pts[i], k, 2))
                    i += step
                }
            } else {
                out.append((path.pts[0], k, 0))
                out.append((path.pts[path.pts.count - 1], k, 1))
            }
        }
        return out
    }

    /// Prints a path; for closed loops chooses the seam first. Returns the seam point for loops.
    @discardableResult
    private mutating func printLoopOrLine(_ path: ExtPath, seam: SeamPosition, _ moves: inout [ToolMove], _ ctx: LayerCtx,
                                          _ edges: EdgeSet, sameIsland: Bool, hints: [Vec2]?) -> Vec2? {
        guard path.pts.count >= 2 else { return nil }
        if !path.closed {
            printOpen(path.pts, path, &moves, ctx, edges, sameIsland: sameIsland)
            return nil
        }
        let k = seamIndex(path.pts, policy: seam, hints: hints, layer: ctx.index)
        var pts: [Vec2] = []
        pts.reserveCapacity(path.pts.count + 1)
        pts.append(contentsOf: path.pts[k...])
        pts.append(contentsOf: path.pts[..<k])
        pts.append(path.pts[k])
        printOpen(pts, path, &moves, ctx, edges, sameIsland: sameIsland)
        return path.pts[k]
    }

    private mutating func printOpen(_ pts: [Vec2], _ path: ExtPath, _ moves: inout [ToolMove], _ ctx: LayerCtx,
                                    _ edges: EdgeSet, sameIsland: Bool) {
        guard pts.count >= 2 else { return }
        travel(to: pts[0], &moves, ctx, edges, sameIsland: sameIsland)
        let fan = path.feature == .bridge ? ctx.bridgeFan : ctx.fan
        let zf = Float(ctx.z)
        let w = Float(path.width), h = Float(path.height), v = Float(path.speed)
        var prev = pts[0]
        for i in 1..<pts.count {
            let q = pts[i]
            let len = dist(prev, q)
            if len < 0.004 && i < pts.count - 1 { continue }
            if len < 1e-4 { continue }
            moves.append(ToolMove(x: Float(q.x), y: Float(q.y), z: zf, e: Float(len * path.ePerMM), feedrate: v,
                                  width: w, height: h, feature: path.feature, fan: fan))
            prev = q
        }
        pos = prev
        hasExtruded = true
    }

    // MARK: Travel

    private mutating func travel(to target: Vec2, _ moves: inout [ToolMove], _ ctx: LayerCtx, _ edges: EdgeSet, sameIsland: Bool) {
        let d = dist(pos, target)
        let zChange = abs(z - ctx.z) > 1e-6
        if d < 0.02 && !zChange { return }
        let pr = cfg.s.printer
        let retractLen = cfg.s.resolvedRetractLength
        var retract = hasExtruded && retractLen > 0 && d >= pr.minTravelForRetraction
        if retract && cfg.p.retractOnlyWhenCrossingWalls && sameIsland && !zChange {
            if !edges.segmentCrosses(pos, target) { retract = false }
        }
        let travelV = Float(cfg.speed(.travel, layer: ctx.index, width: 0, height: 0))
        if retract {
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: Float(-retractLen),
                                  feedrate: Float(Swift.max(1, pr.retractSpeed)), width: 0, height: 0, feature: .retract, fan: ctx.fan))
        }
        let hop = retract ? Swift.max(0, pr.zHop) : 0
        let travelZ = Swift.max(z, ctx.z) + hop
        if abs(travelZ - z) > 1e-6 {
            z = travelZ
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: 0, feedrate: Float(zSpeed),
                                  width: 0, height: 0, feature: .travel, fan: ctx.fan))
        }
        if d >= 0.02 {
            pos = target
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: 0, feedrate: travelV,
                                  width: 0, height: 0, feature: .travel, fan: ctx.fan))
        }
        if abs(z - ctx.z) > 1e-6 {
            z = ctx.z
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: 0, feedrate: Float(zSpeed),
                                  width: 0, height: 0, feature: .travel, fan: ctx.fan))
        }
        if retract {
            let dv = pr.deretractSpeed > 0 ? pr.deretractSpeed : pr.retractSpeed
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: Float(retractLen),
                                  feedrate: Float(Swift.max(1, dv)), width: 0, height: 0, feature: .unretract, fan: ctx.fan))
        }
    }

    // MARK: Spiral vase

    private mutating func planSpiral(_ lp: LayerPlan, _ moves: inout [ToolMove], _ ctx: inout LayerCtx, _ edges: EdgeSet) {
        var best: ExtPath?
        var bestLen = 0.0
        for isl in lp.islands {
            for w in isl.outerWalls {
                let l = closedLength(w.pts)
                if l > bestLen {
                    bestLen = l
                    best = w
                }
            }
        }
        guard let wall = best, bestLen > 1 else { return }
        let k = nearestVertex(wall.pts, to: pos).0
        var pts: [Vec2] = Array(wall.pts[k...])
        pts.append(contentsOf: wall.pts[..<k])
        pts.append(wall.pts[k])
        // Start at the bottom of this layer, then climb one layer height over the loop.
        var startCtx = ctx
        startCtx.z = lp.zBottom
        if abs(z - lp.zBottom) > 0.5 * lp.height + 1e-6 || dist(pos, pts[0]) > 2 {
            travel(to: pts[0], &moves, startCtx, edges, sameIsland: false)
        } else {
            z = lp.zBottom
            if dist(pos, pts[0]) > 0.02 {
                // Tiny hop between consecutive loops is extruded to keep the wall continuous.
                moves.append(ToolMove(x: Float(pts[0].x), y: Float(pts[0].y), z: Float(z),
                                      e: Float(dist(pos, pts[0]) * wall.ePerMM), feedrate: Float(wall.speed),
                                      width: Float(wall.width), height: Float(wall.height), feature: .outerWall, fan: ctx.fan))
                pos = pts[0]
            }
        }
        var run = 0.0
        var prev = pts[0]
        for i in 1..<pts.count {
            let q = pts[i]
            let len = dist(prev, q)
            if len < 1e-4 { continue }
            run += len
            let zz = lp.zBottom + (lp.z - lp.zBottom) * Swift.min(1, run / bestLen)
            moves.append(ToolMove(x: Float(q.x), y: Float(q.y), z: Float(zz), e: Float(len * wall.ePerMM),
                                  feedrate: Float(wall.speed), width: Float(wall.width), height: Float(wall.height),
                                  feature: .outerWall, fan: ctx.fan))
            prev = q
        }
        pos = prev
        z = lp.z
        hasExtruded = true
    }

    // MARK: Seams

    private func nearestVertex(_ pts: [Vec2], to p: Vec2) -> (Int, Double) {
        var bi = 0
        var bd = Double.infinity
        for (i, q) in pts.enumerated() {
            let d = dist2(p, q)
            if d < bd {
                bd = d
                bi = i
            }
        }
        return (bi, bd)
    }

    private func rearVertex(_ pts: [Vec2]) -> Int {
        var bi = 0
        for i in 1..<pts.count {
            if pts[i].y > pts[bi].y + 1e-9 || (abs(pts[i].y - pts[bi].y) <= 1e-9 && pts[i].x > pts[bi].x) { bi = i }
        }
        return bi
    }

    /// Index of the sharpest corner (concave corners preferred), or nil for smooth outlines.
    private func sharpestCorner(_ pts: [Vec2]) -> Int? {
        let n = pts.count
        guard n >= 3 else { return nil }
        let orient = signedArea(pts) >= 0 ? 1.0 : -1.0
        var best: Int?
        var bestScore = 0.45
        for i in 0..<n {
            let a = pts[(i + n - 1) % n], b = pts[i], c = pts[(i + 1) % n]
            let u = b - a, v = c - b
            let lu = (u.x * u.x + u.y * u.y).squareRoot(), lv = (v.x * v.x + v.y * v.y).squareRoot()
            if lu < 0.3 || lv < 0.3 { continue }
            let cr = cross2(u, v) / (lu * lv), dt = dot2(u, v) / (lu * lv)
            let ang = abs(atan2(cr, dt))
            let concave = cr * orient < 0
            let score = ang * (concave ? 1.6 : 1.0)
            if score > bestScore + 1e-6 {
                bestScore = score
                best = i
            }
        }
        return best
    }

    private mutating func seamIndex(_ pts: [Vec2], policy: SeamPosition, hints: [Vec2]?, layer: Int) -> Int {
        switch policy {
        case .nearest:
            return nearestVertex(pts, to: pos).0
        case .rear:
            return rearVertex(pts)
        case .random:
            return Int(rng.next() % UInt64(pts.count))
        case .sharpestCorner:
            return sharpestCorner(pts) ?? rearVertex(pts)
        case .aligned:
            if let hints, !hints.isEmpty {
                var bi = -1
                var bd = 36.0
                for h in hints {
                    let (i, d) = nearestVertex(pts, to: h)
                    if d < bd {
                        bd = d
                        bi = i
                    }
                }
                if bi >= 0 { return bi }
            }
            return sharpestCorner(pts) ?? rearVertex(pts)
        }
    }

    // MARK: Time estimation

    /// Fills in `duration` for every move using a trapezoidal velocity profile with cornering limits.
    /// Returns the layer total in seconds.
    static func estimate(_ moves: inout [ToolMove], start: Vec3, cfg: Cfg, layer: Int) -> Double {
        let n = moves.count
        guard n > 0 else { return 0 }
        var dirs = [SIMD3<Float>](repeating: .zero, count: n)
        var lens = [Float](repeating: 0, count: n)
        var prev = start
        for i in 0..<n {
            let m = moves[i]
            let p = Vec3(m.x, m.y, m.z)
            let d = p - prev
            let l = simd_length(d)
            lens[i] = l
            if l > 1e-6 { dirs[i] = d / l }
            prev = p
        }
        let minJunction: Float = 5
        func junction(_ i: Int) -> Float {
            // speed carried from move i-1 into move i
            guard i > 0, i < n, lens[i - 1] > 1e-6, lens[i] > 1e-6 else { return 0 }
            let c = simd_dot(dirs[i - 1], dirs[i])
            let vmin = Swift.min(moves[i - 1].feedrate, moves[i].feedrate)
            if c > 0.9995 { return vmin }
            let f = Swift.max(0, c)
            return Swift.min(vmin, Swift.max(Swift.min(minJunction, vmin), vmin * f * f))
        }
        var total = 0.0
        var vIn = Float(0)
        for i in 0..<n {
            let v = Swift.max(0.1, moves[i].feedrate)
            let l = lens[i]
            var t: Float
            if l <= 1e-6 {
                t = moves[i].e != 0 ? abs(moves[i].e) / v : 0
                vIn = 0
            } else {
                let a = Float(cfg.acceleration(moves[i].feature, layer: layer))
                let v0 = Swift.min(vIn, v)
                let v1 = Swift.min(junction(i + 1), v)
                let da = (v * v - v0 * v0) / (2 * a), dd = (v * v - v1 * v1) / (2 * a)
                if da + dd <= l {
                    t = (v - v0) / a + (v - v1) / a + (l - da - dd) / v
                } else {
                    let vp2 = (2 * a * l + v0 * v0 + v1 * v1) / 2
                    let vp = Swift.max(Swift.max(v0, v1), vp2.squareRoot())
                    t = (vp - v0) / a + (vp - v1) / a
                    if t <= 0 { t = 2 * l / Swift.max(0.1, v0 + v1) }
                }
                vIn = v1
            }
            moves[i].duration = t
            total += Double(t)
        }
        return total
    }

    // MARK: Statistics

    static func statistics(layers: [SlicedLayer], cfg: Cfg) -> PrintStats {
        var st = PrintStats()
        var lo = Vec2(.infinity, .infinity), hi = Vec2(-.infinity, -.infinity)
        var per = [FeatureStats](repeating: FeatureStats(), count: FeatureType.allCases.count)
        for layer in layers {
            var prev = layer.start
            for m in layer.moves {
                let p = Vec3(m.x, m.y, m.z)
                let len = Double(simd_length(p - prev))
                let k = Int(m.feature.rawValue)
                per[k].time += Double(m.duration)
                per[k].pathLength += len
                switch m.feature {
                case .travel:
                    st.travelDistance += len
                case .retract:
                    st.retractionCount += 1
                case .unretract:
                    break
                default:
                    per[k].filamentLength += Double(m.e)
                    st.filamentLength += Double(m.e)
                    lo = simd_min(lo, simd_min(Vec2(Double(prev.x), Double(prev.y)), Vec2(Double(p.x), Double(p.y))))
                    hi = simd_max(hi, simd_max(Vec2(Double(prev.x), Double(prev.y)), Vec2(Double(p.x), Double(p.y))))
                }
                st.totalTime += Double(m.duration)
                prev = p
            }
            st.maxZ = Swift.max(st.maxZ, Double(layer.z))
        }
        for f in FeatureType.allCases {
            let s = per[Int(f.rawValue)]
            if s.time > 0 || s.pathLength > 0 { st.perFeature[f] = s }
        }
        st.layerCount = layers.count
        st.filamentVolume = st.filamentLength * cfg.filamentArea
        st.filamentWeight = st.filamentVolume / 1000 * cfg.s.filament.density
        st.cost = st.filamentWeight / 1000 * cfg.s.filament.costPerKg
        if lo.x.isFinite {
            st.printMin = lo
            st.printMax = hi
        }
        return st
    }
}


/// Spatial hash over path end points for fast greedy nearest-neighbour ordering.
struct NearestIndex {
    private var cell = 1.0
    private var origin = Vec2(0, 0)
    private var nx = 1, ny = 1
    private var cells: [[Int32]] = []
    private var pts: [Vec2] = []
    private var owner: [Int32] = []
    private var tag: [UInt8] = []
    private var alive: [Bool]
    private(set) var remaining: Int

    /// - Parameter points: (position, path index, tag) — tag 0 = path start, 1 = path end, 2 = some vertex of a loop.
    init(points: [(Vec2, Int, UInt8)], pathCount: Int) {
        alive = [Bool](repeating: true, count: pathCount)
        remaining = pathCount
        guard !points.isEmpty else { return }
        var lo = Vec2(.infinity, .infinity), hi = Vec2(-.infinity, -.infinity)
        for (p, _, _) in points {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        let size = hi - lo
        let side = Swift.max(1.0, Double(points.count).squareRoot())
        cell = Swift.max(0.25, Swift.max(size.x, size.y) / side)
        origin = lo
        nx = Swift.max(1, Int(size.x / cell) + 1)
        ny = Swift.max(1, Int(size.y / cell) + 1)
        cells = [[Int32]](repeating: [], count: nx * ny)
        pts.reserveCapacity(points.count)
        for (i, (p, o, t)) in points.enumerated() {
            pts.append(p)
            owner.append(Int32(o))
            tag.append(t)
            let cx = Swift.min(nx - 1, Swift.max(0, Int((p.x - origin.x) / cell)))
            let cy = Swift.min(ny - 1, Swift.max(0, Int((p.y - origin.y) / cell)))
            cells[cy * nx + cx].append(Int32(i))
        }
    }

    /// Removes and returns the path with the closest registered point.
    mutating func popNearest(to p: Vec2) -> (path: Int, tag: UInt8)? {
        guard remaining > 0, !pts.isEmpty else { return nil }
        let cx = Swift.min(nx - 1, Swift.max(0, Int((p.x - origin.x) / cell)))
        let cy = Swift.min(ny - 1, Swift.max(0, Int((p.y - origin.y) / cell)))
        var best = -1
        var bestD = Double.infinity
        let maxRing = Swift.max(nx, ny)
        var r = 0
        while r <= maxRing {
            let x0 = cx - r, x1 = cx + r, y0 = cy - r, y1 = cy + r
            var y = Swift.max(0, y0)
            while y <= Swift.min(ny - 1, y1) {
                let edgeRow = y == y0 || y == y1
                var x = Swift.max(0, x0)
                let xEnd = Swift.min(nx - 1, x1)
                while x <= xEnd {
                    if edgeRow || x == x0 || x == x1 {
                        for i32 in cells[y * nx + x] {
                            let i = Int(i32)
                            if !alive[Int(owner[i])] { continue }
                            let d = dist2(p, pts[i])
                            if d < bestD {
                                bestD = d
                                best = i
                            }
                        }
                        x += 1
                    } else {
                        // interior of the ring was visited already: jump to the right edge
                        x = x1 > x ? x1 : x + 1
                    }
                }
                y += 1
            }
            if best >= 0 {
                let reach = Double(r) * cell
                if bestD <= reach * reach { break }
            }
            r += 1
        }
        guard best >= 0 else { return nil }
        let o = Int(owner[best])
        alive[o] = false
        remaining -= 1
        return (o, tag[best])
    }
}
