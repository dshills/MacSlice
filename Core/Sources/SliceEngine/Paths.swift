import Foundation
import simd
import SliceKit

// MARK: - Supports

enum SupportGenerator {
    /// Returns (support body + interface region, interface region) per layer.
    /// - Parameters:
    ///   - block: per layer, areas where no support may start (support blockers, painted or volumes).
    ///   - enforce: per layer, areas where any overhang is supported regardless of angle.
    ///   - enforcedOnly: supports are switched off in the profile; only enforced areas get support.
    static func generate(geoms: [LayerGeom], zs: [LayerPlanner.LayerZ], cfg: Cfg,
                         block: [Region]? = nil, enforce: [Region]? = nil, enforcedOnly: Bool = false,
                         isCancelled: @escaping @Sendable () -> Bool,
                         progress: (Double) -> Void) throws -> ([Region], [Region]) {
        let n = geoms.count
        let p = cfg.p
        let angle = Swift.max(5, Swift.min(85, p.supportOverhangAngle)) * Double.pi / 180
        let gap = p.supportZGap > 0.01 ? Swift.max(1, Int((p.supportZGap / Swift.max(0.05, p.layerHeight)).rounded())) : 0
        let w = cfg.lineW
        let xy = Swift.max(0.1, p.supportXYGap)
        let geomBox = UncheckedBox(value: geoms)

        // Overhang of each layer relative to the one below, grown a little so columns are printable.
        let contrib: [Region] = parallelMap(n) { i in
            let g = geomBox.value
            guard i >= 1, !g[i].outline.isEmpty, !isCancelled() else { return .empty }
            let below = g[i - 1].outline
            let allowed = zs[i].height * tan(angle)
            var oh = Region.empty
            var minArea = 0.3
            if !enforcedOnly {
                oh = below.isEmpty ? g[i].outline : g[i].outline.subtracting(below.offset(allowed))
            }
            if let enforce, !enforce[i].isEmpty {
                // Inside an enforcer anything that is not resting on the layer below counts.
                let any = below.isEmpty ? g[i].outline : g[i].outline.subtracting(below.offset(w * 0.05))
                let forced = any.intersection(enforce[i])
                if !forced.isEmpty {
                    oh = oh.isEmpty ? forced : oh.union(forced)
                    minArea = 0.05      // enforced slivers on gentle slopes still count
                }
            }
            if let block, !block[i].isEmpty, !oh.isEmpty { oh = oh.subtracting(block[i]) }
            if oh.isEmpty || oh.area() < minArea { return .empty }
            return oh.offset(w * 1.5)
        }
        if isCancelled() { throw SliceError.cancelled }
        progress(0.3)
        let modelGap: [Region] = parallelMap(n) { i in
            let o = geomBox.value[i].outline
            return o.isEmpty || isCancelled() ? .empty : o.offset(xy)
        }
        if isCancelled() { throw SliceError.cancelled }
        progress(0.5)

        if p.supportStyle == .tree {
            return try TreeSupport.generate(geoms: geoms, zs: zs, cfg: cfg, contrib: contrib, modelGap: modelGap,
                                            gap: gap, isCancelled: isCancelled, progress: progress)
        }

        var support = [Region](repeating: .empty, count: n)
        var acc = Region.empty
        var j = n - 1
        while j >= 0 {
            if j % 32 == 0 {
                if isCancelled() { throw SliceError.cancelled }
                progress(0.5 + 0.4 * Double(n - j) / Double(n))
            }
            let src = j + 1 + gap
            if src < n, !contrib[src].isEmpty { acc = acc.union(contrib[src]) }
            if !acc.isEmpty {
                acc = acc.subtracting(modelGap[j])
                let polys = acc.polygons(tolerance: 0.04, minArea: 0.4)
                acc = polys.isEmpty ? .empty : Region(polygons: polys)
                var here = acc
                // Leave the Z gap above model surfaces the support rests on.
                if gap > 0, j > 0, !here.isEmpty { here = here.subtracting(modelGap[j - 1]) }
                support[j] = here
            }
            j -= 1
        }

        if p.supportOnBuildPlateOnly {
            var blocked = Region.empty
            for j in 0..<n {
                if !support[j].isEmpty && !blocked.isEmpty {
                    let r = support[j].subtracting(blocked)
                    let polys = r.polygons(tolerance: 0.04, minArea: 0.4)
                    support[j] = polys.isEmpty ? .empty : Region(polygons: polys)
                }
                if !modelGap[j].isEmpty { blocked = blocked.union(modelGap[j]) }
            }
        }

        var interface = [Region](repeating: .empty, count: n)
        if p.supportInterfaceLayers > 0 {
            let supBox = UncheckedBox(value: support)
            let contribBox = UncheckedBox(value: contrib)
            interface = parallelMap(n) { j in
                let s = supBox.value[j]
                if s.isEmpty { return .empty }
                var roof = Region.empty
                for k in 0..<p.supportInterfaceLayers {
                    let src = j + k + 1 + gap
                    if src < n, !contribBox.value[src].isEmpty { roof = roof.union(contribBox.value[src]) }
                }
                return roof.isEmpty ? .empty : s.intersection(roof)
            }
        }
        progress(1)
        return (support, interface)
    }
}

// MARK: - Path generation

enum PathBuilder {
    /// Walls and fills of one part on one layer, grouped by island.
    /// - Parameter belowPolys: outline of everything printed on the layer below (all parts), for bridge detection.
    static func islands(layer i: Int, zs: [LayerPlanner.LayerZ], geom g: LayerGeom, belowPolys: [Polygon],
                        surfaces s: LayerSurfaces, cfg: Cfg) -> [IslandPlan] {
        let h = zs[i].height
        let p = cfg.p
        let spiralLayer = p.spiralVase && i >= p.bottomLayers
        let w = cfg.wallWidths(layer: i)
        guard !g.outline.isEmpty else { return [] }

        let islands = g.islands
        var out = islands.map { IslandPlan(anchor: $0.outer[0], tool: cfg.tool, seam: p.seamPosition) }
        guard !islands.isEmpty else { return [] }

        func islandIndex(_ pt: Vec2) -> Int {
            var best = -1
            var bestArea = Double.infinity
            for (k, isl) in islands.enumerated() {
                if pt.x < isl.boundsMin.x || pt.x > isl.boundsMax.x || pt.y < isl.boundsMin.y || pt.y > isl.boundsMax.y { continue }
                let a = abs(signedArea(isl.outer))
                if a < bestArea, pointInPolygon(pt, isl.outer) {
                    best = k
                    bestArea = a
                }
            }
            if best >= 0 { return best }
            var bestD = Double.infinity
            for (k, isl) in islands.enumerated() {
                let c = (isl.boundsMin + isl.boundsMax) * 0.5
                let d = dist2(c, pt)
                if d < bestD {
                    bestD = d
                    best = k
                }
            }
            return Swift.max(0, best)
        }

        // Walls
        var rng = SplitMix(seed: UInt64(i) &* 0x9E3779B97F4A7C15 &+ 12345)
        for (depth, loops) in g.walls.enumerated() {
            let feature: FeatureType = depth == 0 ? .outerWall : .innerWall
            let width = depth == 0 ? w.outer : w.inner
            let e = cfg.ePerMM(width, h)
            let v = cfg.speed(feature, layer: i, width: width, height: h)
            for loop in loops {
                var pts = loop
                if depth == 0 && p.fuzzySkin && i > 0 && !spiralLayer {
                    pts = fuzzy(pts, thickness: p.fuzzySkinThickness, pointDistance: p.fuzzySkinPointDistance, rng: &rng)
                }
                let path = ExtPath(pts: pts, closed: true, feature: feature, width: width, height: h, ePerMM: e, speed: v)
                let k = islandIndex(loop[0])
                if depth == 0 {
                    out[k].outerWalls.append(path)
                } else {
                    out[k].innerWalls.append(path)
                }
            }
        }
        if spiralLayer { return out }

        func add(_ lines: [[Vec2]], closed: Bool = false, feature: FeatureType, width: Double, ePerMM: Double, ordered: Bool) {
            guard !lines.isEmpty else { return }
            let v = cfg.speed(feature, layer: i, width: width, height: h)
            var buckets = [[ExtPath]](repeating: [], count: islands.count)
            for l in lines where l.count >= 2 {
                let probe = closed ? l[0] : (l[0] + l[1]) * 0.5
                buckets[islands.count == 1 ? 0 : islandIndex(probe)].append(
                    ExtPath(pts: l, closed: closed, feature: feature, width: width, height: h, ePerMM: ePerMM, speed: v))
            }
            for k in 0..<islands.count where !buckets[k].isEmpty {
                out[k].groups.append(PathGroup(paths: buckets[k], ordered: ordered))
            }
        }

        // Thin walls and gap fill: after the walls, before any infill.
        if !g.gapLines.isEmpty {
            var buckets = [[ExtPath]](repeating: [], count: islands.count)
            for l in g.gapLines where l.pts.count >= 2 {
                let probe = l.closed ? l.pts[0] : (l.pts[0] + l.pts[1]) * 0.5
                buckets[islands.count == 1 ? 0 : islandIndex(probe)].append(
                    ExtPath(pts: l.pts, closed: l.closed, feature: .gapFill, width: l.width, height: h,
                            ePerMM: cfg.ePerMM(l.width, h),
                            speed: cfg.speed(.gapFill, layer: i, width: l.width, height: h)))
            }
            for k in 0..<islands.count where !buckets[k].isEmpty {
                out[k].groups.append(PathGroup(paths: buckets[k], ordered: false))
            }
        }

        let baseAngle = p.infillAngle * Double.pi / 180
        let solidAngle = baseAngle + (i % 2 == 1 ? Double.pi / 2 : 0)
        let solidW = w.inner
        let solidSpacing = cfg.spacing(solidW, h)
        let solidE = cfg.ePerMM(solidW, h)

        // A fill's lines are joined along its boundary — the zig-zag turns of solid fill, the anchors of
        // sparse infill — and those joints lay down plastic too. So the lines are clipped half a line
        // spacing inside the area to fill: the joints then run in a lane of their own next to the wall,
        // and lines plus joints add up to the area instead of exceeding it. Without this a strip a few
        // lines wide was over-filled by 15 % and more.
        func lanes(_ r: Region, _ spacing: Double, minArea: Double) -> [Polygon] {
            r.offset(-spacing / 2).polygons(minArea: minArea)
        }
        let infillLane = cfg.spacing(w.infill, h)
        func sparseLines(_ region: Region, density percent: Double, pattern: InfillPattern) -> [[Vec2]] {
            // Anchors run half a line spacing inside the area, moved out to their own overlap with the
            // wall when the profile's infill overlap is smaller.
            let overlap = Swift.max(0, Swift.min(0.5, p.infillOverlap / 100))
            let inset = infillLane / 2 - Swift.max(0, Fill.anchorWallOverlap - overlap) * w.infill
            let polys = region.offset(-Swift.max(0, inset)).polygons(minArea: 0.2)
            guard !polys.isEmpty else { return [] }
            let density = Swift.max(1, Swift.min(100, percent)) / 100
            // Density is counted in line spacings (how far apart fused lines sit), the convention other
            // slicers use, so 100 % is exactly solid. The gyroid's period is calibrated on the line width.
            let unit = pattern == .gyroid ? w.infill : infillLane
            return Fill.sparse(pattern: pattern, region: region, polygons: polys, edges: EdgeSet(polygons: polys),
                               lineSpacing: unit / density, baseAngle: baseAngle, layerIndex: i, z: zs[i].sliceZ,
                               anchorWidth: w.infill, lane: infillLane)
        }

        // Sparse infill first, then solid areas, visible top surface last.
        if !s.sparse.isEmpty {
            add(sparseLines(s.sparse, density: p.infillDensity, pattern: p.infillPattern),
                feature: .sparseInfill, width: w.infill, ePerMM: cfg.ePerMM(w.infill, h), ordered: false)
        }
        // Modifier volumes: same idea, their own density and pattern.
        for zone in s.zones {
            add(sparseLines(zone.region, density: zone.density, pattern: zone.pattern),
                feature: .sparseInfill, width: w.infill, ePerMM: cfg.ePerMM(w.infill, h), ordered: false)
        }
        if !s.solid.isEmpty {
            add(Fill.solid(polygons: s.solid.polygons(minArea: 0.05), lanes: lanes(s.solid, solidSpacing, minArea: 0.02),
                           angle: solidAngle, spacing: solidSpacing, monotonic: false),
                feature: .solidInfill, width: solidW, ePerMM: solidE, ordered: false)
        }
        if !s.bottom.isEmpty {
            let polys = s.bottom.polygons(minArea: 0.05)
            if i == 0 {
                if p.bottomSurfacePattern == .concentric {
                    add(Fill.concentric(region: s.bottom, spacing: solidSpacing), closed: true,
                        feature: .bottomSurface, width: solidW, ePerMM: solidE, ordered: true)
                } else {
                    add(Fill.solid(polygons: polys, lanes: lanes(s.bottom, solidSpacing, minArea: 0.02),
                                   angle: solidAngle, spacing: solidSpacing),
                        feature: .bottomSurface, width: solidW, ePerMM: solidE, ordered: true)
                }
            } else if !polys.isEmpty {
                let below = EdgeSet(polygons: belowPolys)
                let ang = bridgeAngle(polys: polys, below: below, fallback: solidAngle)
                let bw = cfg.nozzle
                add(Fill.solid(polygons: polys, angle: ang, spacing: bw * 1.05),
                    feature: .bridge, width: bw, ePerMM: cfg.bridgeEPerMM, ordered: true)
            }
        }
        if !s.top.isEmpty {
            if p.topSurfacePattern == .concentric {
                add(Fill.concentric(region: s.top, spacing: solidSpacing), closed: true,
                    feature: .topSurface, width: solidW, ePerMM: solidE, ordered: true)
            } else {
                add(Fill.solid(polygons: s.top.polygons(minArea: 0.05), lanes: lanes(s.top, solidSpacing, minArea: 0.02),
                               angle: solidAngle, spacing: solidSpacing),
                    feature: .topSurface, width: solidW, ePerMM: solidE, ordered: true)
            }
            if p.ironing {
                let sp = Swift.max(0.05, p.ironingSpacing)
                let region = s.top.offset(-cfg.nozzle * 0.5)
                let ipolys = region.polygons(minArea: 0.2)
                if !ipolys.isEmpty {
                    let e = Swift.max(0.01, Swift.min(0.5, p.ironingFlow)) * (sp * h) / cfg.filamentArea * cfg.flow
                    add(Fill.solid(polygons: ipolys, angle: solidAngle + Double.pi / 2, spacing: sp),
                        feature: .ironing, width: cfg.nozzle, ePerMM: e, ordered: true)
                }
            }
        }
        return out
    }

    static func supportPaths(layer i: Int, height h: Double, support: Region, interface: Region, cfg: Cfg) -> [PathGroup] {
        let p = cfg.p
        let w = i == 0 ? cfg.firstW : cfg.lineW
        let e = cfg.ePerMM(w, h)
        var groups: [PathGroup] = []
        let body = interface.isEmpty ? support : support.subtracting(interface)

        func make(_ lines: [[Vec2]], closed: Bool = false, _ feature: FeatureType) -> [ExtPath] {
            let v = cfg.speed(feature, layer: i, width: w, height: h)
            return lines.filter { $0.count >= 2 }.map {
                ExtPath(pts: $0, closed: closed, feature: feature, width: w, height: h, ePerMM: e, speed: v)
            }
        }

        if p.supportStyle == .tree {
            // Tree branches are hollow tubes: two concentric walls, no fill.
            var loops: [Polygon] = []
            let r1 = body.offset(-w * 0.5)
            loops.append(contentsOf: r1.polygons(minArea: 0.3))
            if i < 2 {
                // Wider foot on the first layers for adhesion.
                loops.append(contentsOf: Fill.concentric(region: r1.offset(-cfg.spacing(w, h) * 0.5), spacing: cfg.spacing(w, h), maxLoops: 4))
            } else {
                loops.append(contentsOf: r1.offset(-cfg.spacing(w, h)).polygons(minArea: 0.3))
            }
            let paths = make(loops, closed: true, .support)
            if !paths.isEmpty { groups.append(PathGroup(paths: paths, ordered: false)) }
        } else {
            let polys = body.polygons(tolerance: 0.03, minArea: 0.3)
            if !polys.isEmpty {
                let density = Swift.max(3, Swift.min(100, i == 0 ? Swift.max(p.supportDensity, 40) : p.supportDensity)) / 100
                let spacing = w / density
                let edges = EdgeSet(polygons: polys)
                let connect = Fill.boundaryConnector(edges)
                var lines: [[Vec2]] = []
                switch p.supportPattern {
                case .lines:
                    lines = Fill.lines(Fill.scan(polygons: polys, angle: 0, spacing: spacing, minLength: 0.5))
                case .zigzag:
                    lines = Fill.link(Fill.scan(polygons: polys, angle: 0, spacing: spacing, minLength: 0.5),
                                      maxConnect: spacing * 2.2, monotonic: false, canConnect: connect)
                case .grid:
                    for a in [0.0, Double.pi / 2] {
                        lines.append(contentsOf: Fill.link(Fill.scan(polygons: polys, angle: a, spacing: spacing * 2, minLength: 0.5),
                                                           maxConnect: spacing * 4.2, monotonic: false, canConnect: connect))
                    }
                }
                let paths = make(lines, .support)
                if !paths.isEmpty { groups.append(PathGroup(paths: paths, ordered: false)) }
            }
        }
        if !interface.isEmpty {
            let polys = interface.polygons(tolerance: 0.03, minArea: 0.2)
            if !polys.isEmpty {
                let lines = Fill.link(Fill.scan(polygons: polys, angle: Double.pi / 2, spacing: w * 1.8, minLength: 0.4),
                                      maxConnect: w * 4, monotonic: false)
                let paths = make(lines, .supportInterface)
                if !paths.isEmpty { groups.append(PathGroup(paths: paths, ordered: false)) }
            }
        }
        return groups
    }

    /// Picks the direction that lets the most bridge lines rest on the layer below at both ends.
    static func bridgeAngle(polys: [Polygon], below: EdgeSet, fallback: Double) -> Double {
        guard !below.isEmpty else { return fallback }
        var bestAngle = fallback
        var bestScore = 0.0
        var bestSpan = Double.infinity
        for k in 0..<12 {
            let ang = Double(k) * Double.pi / 12
            let rows = Fill.scan(polygons: polys, angle: ang, spacing: 1.2, phase: 0.37, minLength: 0.3)
            var anchored = 0.0
            var total = 0.0
            var count = 0
            for r in 0..<rows.xs.count {
                let row = rows.xs[r]
                var x = 0
                while x + 1 < row.count {
                    let len = row[x + 1] - row[x]
                    let a = rows.toWorld(row[x] + 0.05, rows.ys[r]), b = rows.toWorld(row[x + 1] - 0.05, rows.ys[r])
                    let ia = below.contains(a), ib = below.contains(b)
                    total += len
                    count += 1
                    if ia && ib {
                        anchored += len
                    } else if ia || ib {
                        anchored += len * 0.25
                    }
                    x += 2
                }
            }
            guard count > 0, total > 0 else { continue }
            let score = anchored / total
            let span = total / Double(count)
            if score > bestScore + 0.02 || (abs(score - bestScore) <= 0.02 && span < bestSpan - 0.01) {
                bestScore = score
                bestSpan = span
                bestAngle = ang
            }
        }
        return bestAngle
    }

    /// Randomly displaces resampled outline points to produce a rough texture.
    static func fuzzy(_ poly: Polygon, thickness: Double, pointDistance: Double, rng: inout SplitMix) -> Polygon {
        guard poly.count >= 3, thickness > 0.01 else { return poly }
        let step = Swift.max(0.2, pointDistance)
        var out: Polygon = []
        var prev = poly[poly.count - 1]
        var carry = rng.unit() * step
        for q in poly {
            let d = q - prev
            let len = (d.x * d.x + d.y * d.y).squareRoot()
            if len > 1e-9 {
                let dir = d / len
                let normal = Vec2(dir.y, -dir.x)
                var t = carry
                while t < len {
                    let jitter = (rng.unit() - 0.5) * thickness
                    out.append(prev + dir * t + normal * jitter)
                    t += step * (0.75 + rng.unit() * 0.5)
                }
                carry = t - len
            }
            prev = q
        }
        return out.count >= 3 ? out : poly
    }
}

/// Small deterministic RNG so slices are reproducible.
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    /// Uniform in [0, 1).
    mutating func unit() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }
}
