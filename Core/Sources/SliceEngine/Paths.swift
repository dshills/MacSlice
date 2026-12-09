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
    /// Gap left between the threads of bridge infill, in mm, on top of the nozzle width.
    static let bridgeInfillGap = 0.05
    /// Internal solid bands up to this many line spacings wide are filled with a single line of their
    /// own width; wider ones take zig-zag rows.
    static let thinSolidWidths = 1.6

    /// Walls and fills of one part on one layer, grouped by island.
    /// - Parameters:
    ///   - belowPolys: outline of everything printed on the layer below (all parts), for bridge detection.
    ///   - surfacesBelow: this part's fill areas on the layer below; their sparse infill decides which
    ///     way bridge infill runs.
    ///   - footprints: where the models of this part stand. Sparse infill is laid out from the centre
    ///     of the model it fills; without footprints it is laid out from the bed origin.
    static func islands(layer i: Int, zs: [LayerPlanner.LayerZ], geom g: LayerGeom, belowPolys: [Polygon],
                        surfaces s: LayerSurfaces, surfacesBelow: LayerSurfaces? = nil, cfg: Cfg,
                        footprints: [Footprint] = []) -> [IslandPlan] {
        let h = zs[i].height
        let p = cfg.p
        let spiralLayer = p.spiralVase && i >= p.bottomLayers
        let w = cfg.wallWidths(layer: i)
        guard !g.outline.isEmpty else { return [] }

        let islands = g.islands
        var out = islands.map { IslandPlan(anchor: ($0.boundsMin + $0.boundsMax) * 0.5, tool: cfg.tool, seam: p.seamPosition) }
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

        /// One batch of lines sharing a width and a flow.
        struct Run {
            var lines: [[Vec2]]
            var width: Double
            var ePerMM: Double
            /// The lines are loops (first point not repeated): the planner picks where to start them.
            var closed = false
        }
        /// Adds the runs as one group per island, so the planner orders them together.
        func addRuns(_ runs: [Run], closed: Bool = false, feature: FeatureType, ordered: Bool) {
            var buckets = [[ExtPath]](repeating: [], count: islands.count)
            for run in runs {
                let v = cfg.speed(feature, layer: i, width: run.width, height: h)
                let loops = closed || run.closed
                for l in run.lines where l.count >= (loops ? 3 : 2) {
                    let probe = loops ? l[0] : (l[0] + l[1]) * 0.5
                    buckets[islands.count == 1 ? 0 : islandIndex(probe)].append(
                        ExtPath(pts: l, closed: loops, feature: feature, width: run.width, height: h,
                                ePerMM: run.ePerMM, speed: v))
                }
            }
            for k in 0..<islands.count where !buckets[k].isEmpty {
                out[k].groups.append(PathGroup(paths: buckets[k], ordered: ordered))
            }
        }
        func add(_ lines: [[Vec2]], closed: Bool = false, feature: FeatureType, width: Double, ePerMM: Double, ordered: Bool) {
            guard !lines.isEmpty else { return }
            addRuns([Run(lines: lines, width: width, ePerMM: ePerMM)], closed: closed, feature: feature, ordered: ordered)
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
        /// Solid zig-zag fill of `r`, one connected area at a time. Each area gets rows fitted to it
        /// (`Fill.fitRows`): a whole number of them, at a spacing a little off the nominal one, with the
        /// line made as much wider or narrower as the rows moved apart, so the volume stays the area's.
        func solidRuns(_ r: Region, angle: Double, monotonic: Bool = true) -> [Run] {
            var runs: [Run] = []
            for area in buildIslands(r.polygons(minArea: 0.05)) {
                let polys = [area.outer] + area.holes
                let fit = Fill.fitRows(polys, angle: angle, spacing: solidSpacing)
                // A row beside an edge it runs along lies exactly half a spacing in, on the lane's own
                // edge; the lane is drawn a hair wider so that such a row is safely inside it.
                let lanePolys = Region(polygons: polys).offset(-(fit.spacing / 2 - 0.004)).polygons(minArea: 0.02)
                let width = solidW + (fit.spacing - solidSpacing)
                runs.append(Run(lines: Fill.solid(polygons: polys, lanes: lanePolys, angle: angle, spacing: fit.spacing,
                                                  phase: fit.phase, monotonic: monotonic),
                                width: width, ePerMM: cfg.ePerMM(width, h)))
            }
            return runs
        }
        /// Internal solid fill. An area wide enough for zig-zag rows gets them. A band too thin for a
        /// row and its turns — the strip of solid that follows a sloping wall, mostly — would be left
        /// nearly empty by them, so it gets one line down its middle instead, as wide as the band is
        /// there and carrying exactly the band's volume.
        func internalSolidRuns(_ r: Region, angle: Double) -> [Run] {
            let thinLimit = Self.thinSolidWidths * solidSpacing
            var wide: [Polygon] = []
            var runs: [Run] = []
            for area in buildIslands(r.polygons(minArea: 0.05)) {
                let polys = [area.outer] + area.holes
                let perimeter = polys.reduce(0.0) { $0 + closedLength($1) }
                // Mean width of the area: twice its area over its outline. Compact areas are left alone.
                if 2 * area.area >= 3 * solidSpacing * perimeter {
                    wide.append(contentsOf: polys)
                    continue
                }
                let region = Region(polygons: polys)
                let found = GapFill.lines(band: GapFill.contours(of: region, halfBead: 0, halfSpacing: 0),
                                          widthAdd: solidW - solidSpacing, minFree: 0.12, maxFree: thinLimit,
                                          minWidth: 0, minLength: 1.0, trimOpenEnds: true, wantCover: true)
                if found.lines.isEmpty {
                    wide.append(contentsOf: polys)
                    continue
                }
                for l in found.lines where l.pts.count >= 2 {
                    // A band that runs all the way round is a loop: it can start wherever the nozzle is.
                    let loop = l.closed && l.pts.count >= 3
                    runs.append(Run(lines: [l.closed && !loop ? l.pts + [l.pts[0]] : l.pts], width: l.width,
                                    ePerMM: cfg.ePerMM(l.width, h), closed: loop))
                }
                let rest = found.cover.isEmpty ? region : region.subtracting(found.cover)
                if !rest.isEmpty, rest.area() > 0.05 { runs.append(contentsOf: solidRuns(rest, angle: angle, monotonic: false)) }
            }
            if !wide.isEmpty {
                runs.append(contentsOf: solidRuns(Region(polygons: wide), angle: angle, monotonic: false))
            }
            return runs
        }
        /// The point the sparse pattern of these polygons is laid out from: the centre of the model
        /// that covers most of them (see `sparseLines`).
        func patternOrigin(of polys: [Polygon]) -> Vec2 {
            guard footprints.count > 1 else { return footprints.first?.centre ?? Vec2(0, 0) }
            var lo = Vec2(.infinity, .infinity), hi = Vec2(-.infinity, -.infinity)
            for isl in buildIslands(polys) {
                lo = Vec2(Swift.min(lo.x, isl.boundsMin.x), Swift.min(lo.y, isl.boundsMin.y))
                hi = Vec2(Swift.max(hi.x, isl.boundsMax.x), Swift.max(hi.y, isl.boundsMax.y))
            }
            let k = Footprint.owner(of: lo, hi, among: footprints) ?? 0
            return footprints[k].centre
        }
        /// Direction for bridge infill over the sparse infill below: the one that crosses the most of
        /// its lines, so each thread spans the shortest gaps. The layer's own fill direction is kept
        /// when it does about as well.
        func bridgeInfillAngle(_ bridge: Region) -> Double {
            guard let below = surfacesBelow, i > 0 else { return solidAngle }
            var segments: [(dir: Vec2, len: Double)] = []
            func collect(_ region: Region, density percent: Double, pattern: InfillPattern) {
                let under = region.intersection(bridge)
                let polys = under.polygons(minArea: 0.2)
                guard !polys.isEmpty else { return }
                let wb = cfg.wallWidths(layer: i - 1).infill
                let density = Swift.max(1, Swift.min(100, percent)) / 100
                let unit = pattern == .gyroid ? wb : cfg.spacing(wb, zs[i - 1].height)
                let lines = Fill.sparse(pattern: pattern, region: under, polygons: polys, edges: EdgeSet(polygons: polys),
                                        lineSpacing: unit / density, baseAngle: baseAngle, layerIndex: i - 1,
                                        z: zs[i - 1].top, origin: patternOrigin(of: polys))
                // Only the lines themselves count, not the joints that follow the edge of the area
                // (plain line patterns come back linked into zig-zags; the others have no joints).
                let linked = pattern == .lines || pattern == .grid
                let interior = EdgeSet(polygons: linked ? under.offset(-0.3).polygons(minArea: 0.1) : [])
                for l in lines where l.count >= 2 {
                    for k in 1..<l.count {
                        let d = l[k] - l[k - 1]
                        let len = (d.x * d.x + d.y * d.y).squareRoot()
                        if len > 1e-6, interior.isEmpty || interior.contains((l[k] + l[k - 1]) * 0.5) {
                            segments.append((d / len, len))
                        }
                    }
                }
            }
            collect(below.sparse, density: p.infillDensity, pattern: p.infillPattern)
            for zone in below.zones where zone.density < 99.9 {
                collect(zone.region, density: zone.density, pattern: zone.pattern)
            }
            if segments.isEmpty {
                // Nothing printed underneath (0 % infill): a real bridge, which runs the way that lets
                // its threads rest on the walls and the ledge line at both ends over the shortest span.
                guard !below.hollow.isEmpty else { return solidAngle }
                let printed = Region(polygons: belowPolys).subtracting(below.hollow).polygons(minArea: 0.05)
                return bridgeAngle(polys: bridge.polygons(minArea: 0.05), below: EdgeSet(polygons: printed),
                                   fallback: solidAngle, shortestLongest: true)
            }
            // Lines crossed per millimetre of thread ∝ Σ length · |sin(angle between)|.
            func crossings(_ angle: Double) -> Double {
                let u = Vec2(cos(angle), sin(angle))
                var sum = 0.0
                for s in segments { sum += s.len * abs(u.x * s.dir.y - u.y * s.dir.x) }
                return sum
            }
            var best = solidAngle
            var bestScore = crossings(solidAngle) * 1.05
            for k in 1..<12 {
                let a = solidAngle + Double(k) * Double.pi / 12
                let score = crossings(a)
                if score > bestScore {
                    bestScore = score
                    best = a
                }
            }
            return best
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
            // 3D patterns take the height of the layer's top, so that every layer of every model cuts
            // the same solid pattern and the cuts line up from one layer to the next.
            func fill(_ polys: [Polygon], from origin: Vec2) -> [[Vec2]] {
                Fill.sparse(pattern: pattern, region: region, polygons: polys, edges: EdgeSet(polygons: polys),
                            lineSpacing: unit / density, baseAngle: baseAngle, layerIndex: i, z: zs[i].top,
                            anchorWidth: w.infill, lane: infillLane, origin: origin)
            }
            // The pattern belongs to the model it fills. A part usually is one model; where it is
            // several, each island is filled from the centre of the model it lies in.
            guard footprints.count > 1 else { return fill(polys, from: footprints.first?.centre ?? Vec2(0, 0)) }
            var groups = [[Polygon]](repeating: [], count: footprints.count)
            for island in buildIslands(polys) {
                let k = Footprint.owner(of: island.boundsMin, island.boundsMax, among: footprints) ?? 0
                groups[k].append(island.outer)
                groups[k].append(contentsOf: island.holes)
            }
            var out: [[Vec2]] = []
            for (k, group) in groups.enumerated() where !group.isEmpty {
                out.append(contentsOf: fill(group, from: footprints[k].centre))
            }
            return out
        }

        // The ledge for the bridge infill of the next layer: one line along the inside of the wall.
        if !s.ledge.isEmpty {
            let within = EdgeSet(polygons: s.ledge.offset(solidSpacing * 0.25).polygons(minArea: 0.05))
            var pieces: [[Vec2]] = []
            for loop in g.inner.offset(-solidSpacing / 2).polygons(minArea: 0.1) {
                for piece in within.clip(polyline: loop + [loop[0]]) where openLength(piece) > solidSpacing * 2 {
                    pieces.append(piece)
                }
            }
            add(pieces, feature: .solidInfill, width: solidW, ePerMM: solidE, ordered: false)
        }
        // Sparse infill first, then solid areas, visible top surface last.
        /// Concentric infill is handed over as closed loops, so that the planner can start each one
        /// at the point nearest the nozzle; the other patterns are open lines.
        func addSparse(_ lines: [[Vec2]], pattern: InfillPattern) {
            let loops = pattern == .concentric
            add(loops ? lines.map { $0.count > 3 && dist2($0[0], $0[$0.count - 1]) < 1e-10 ? Array($0.dropLast()) : $0 } : lines,
                closed: loops, feature: .sparseInfill, width: w.infill, ePerMM: cfg.ePerMM(w.infill, h), ordered: false)
        }
        if !s.sparse.isEmpty {
            addSparse(sparseLines(s.sparse, density: p.infillDensity, pattern: p.infillPattern), pattern: p.infillPattern)
        }
        // Modifier volumes: same idea, their own density and pattern.
        for zone in s.zones {
            addSparse(sparseLines(zone.region, density: zone.density, pattern: zone.pattern), pattern: zone.pattern)
        }
        if !s.solid.isEmpty {
            addRuns(internalSolidRuns(s.solid, angle: solidAngle), feature: .solidInfill, ordered: false)
        }
        if !s.bridge.isEmpty {
            // Solid fill over sparse infill: free-hanging threads, like a bridge over air, laid at the
            // spacing other slicers use for it (a nozzle width plus a small gap).
            let bw = cfg.nozzle
            let spacing = bw + Self.bridgeInfillGap
            add(Fill.solid(polygons: s.bridge.polygons(minArea: 0.05), lanes: lanes(s.bridge, spacing, minArea: 0.02),
                           angle: bridgeInfillAngle(s.bridge), spacing: spacing, monotonic: false),
                feature: .bridge, width: bw, ePerMM: cfg.bridgeEPerMM, ordered: false)
        }
        if !s.bottom.isEmpty {
            let polys = s.bottom.polygons(minArea: 0.05)
            if i == 0 {
                if p.bottomSurfacePattern == .concentric {
                    add(Fill.concentric(region: s.bottom, spacing: solidSpacing), closed: true,
                        feature: .bottomSurface, width: solidW, ePerMM: solidE, ordered: true)
                } else {
                    addRuns(solidRuns(s.bottom, angle: solidAngle), feature: .bottomSurface, ordered: true)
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
                addRuns(solidRuns(s.top, angle: solidAngle), feature: .topSurface, ordered: true)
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
    /// Between directions that do equally well the one with the shorter lines wins: shorter on
    /// average, or with `shortestLongest` the one whose longest line is shortest. The latter is for an
    /// area held all the way round (a lid over a hollow interior), where every direction is anchored
    /// and the average favours the diagonal, which has the longest span of all.
    static func bridgeAngle(polys: [Polygon], below: EdgeSet, fallback: Double, shortestLongest: Bool = false) -> Double {
        guard !below.isEmpty else { return fallback }
        var bestAngle = fallback
        var bestScore = 0.0
        var bestSpan = Double.infinity
        for k in 0..<12 {
            let ang = Double(k) * Double.pi / 12
            let rows = Fill.scan(polygons: polys, angle: ang, spacing: 1.2, phase: 0.37, minLength: 0.3)
            var anchored = 0.0
            var total = 0.0
            var longest = 0.0
            var count = 0
            for r in 0..<rows.xs.count {
                let row = rows.xs[r]
                var x = 0
                while x + 1 < row.count {
                    let len = row[x + 1] - row[x]
                    let a = rows.toWorld(row[x] + 0.05, rows.ys[r]), b = rows.toWorld(row[x + 1] - 0.05, rows.ys[r])
                    let ia = below.contains(a), ib = below.contains(b)
                    total += len
                    longest = Swift.max(longest, len)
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
            let span = shortestLongest ? longest : total / Double(count)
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
