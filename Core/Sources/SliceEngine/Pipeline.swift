import Foundation
import simd
import SliceKit

// MARK: - Intermediate types

/// One continuous extrusion before planning.
struct ExtPath {
    var pts: [Vec2]
    var closed: Bool
    var feature: FeatureType
    var width: Double
    var height: Double
    /// Filament mm per mm of path.
    var ePerMM: Double
    /// Nominal speed, mm/s.
    var speed: Double
}

struct PathGroup {
    var paths: [ExtPath]
    /// Keep the generated order (monotonic fills); otherwise the planner sorts by nearest neighbour.
    var ordered: Bool
}

struct IslandPlan {
    var outerWalls: [ExtPath] = []
    var innerWalls: [ExtPath] = []
    var groups: [PathGroup] = []
    /// A point of the island that stands for it when the islands of a layer are put in order: the
    /// centre of its bounding box.
    var anchor: Vec2
    /// Filament slot that prints this island.
    var tool: Int = 0
    var seam: SeamPosition = .aligned
}

struct LayerPlan {
    var index: Int
    var z: Double
    var height: Double
    var prelude: [ExtPath] = []
    var support: [PathGroup] = []
    var islands: [IslandPlan] = []
    var outlinePolys: [Polygon] = []
    /// Spiral-vase layer: a single outer wall with continuously rising Z.
    var spiral = false
    var zBottom: Double = 0
    /// Painted seam hints for this layer: outer-wall seams snap to `seamEnforce` and avoid `seamBlock`.
    var seamEnforce: [Vec2] = []
    var seamBlock: [Vec2] = []
}

struct LayerGeom {
    var outline: Region = .empty
    var outlinePolys: [Polygon] = []
    var islands: [Island] = []
    /// walls[depth] = loops; depth 0 is the outer wall.
    var walls: [[Polygon]] = []
    /// Area to be filled (inside the innermost wall, including the overlap).
    var inner: Region = .empty
    /// Thin walls and gap fill: single lines of their own width, printed after the walls.
    var gapLines: [GapLine] = []
}

struct LayerSurfaces {
    var top: Region = .empty
    var bottom: Region = .empty
    var solid: Region = .empty
    /// Solid fill lying on the sparse infill of the layer below, printed as bridge infill.
    var bridge: Region = .empty
    /// A band one line wide along the wall, under the ends of the bridge infill of the layer above:
    /// printed as a solid line for the bridge threads to turn on.
    var ledge: Region = .empty
    var sparse: Region = .empty
    /// Interior left empty because its infill density is zero. Nothing is printed there, so the first
    /// solid layer above it is a bridge from wall to wall.
    var hollow: Region = .empty
    /// Interior areas inside modifier volumes, filled with their own density and pattern.
    var zones: [FillZone] = []
}

struct FillZone {
    var region: Region
    /// Percent 0–100.
    var density: Double
    var pattern: InfillPattern
}

/// A helper volume cut into one region per layer.
struct VolumeSlices {
    var overrides: ObjectOverrides
    var regions: [Region]
}

/// The XY bounding box of one model over its whole height. Sparse infill is laid out from its centre,
/// so the pattern belongs to the model and moves with it.
struct Footprint {
    var min: Vec2
    var max: Vec2

    var centre: Vec2 { (min + max) * 0.5 }

    init(min: Vec2, max: Vec2) {
        self.min = min
        self.max = max
    }

    init(_ mesh: Mesh) {
        let b = mesh.bounds
        min = Vec2(Double(b.min.x), Double(b.min.y))
        max = Vec2(Double(b.max.x), Double(b.max.y))
    }

    /// The footprint an island of a part belongs to, given the island's bounding box: the one that
    /// covers most of it, then the smaller one, then the earlier one. An island lies inside the
    /// footprint of the model it was cut from, so this only has to choose when models overlap or
    /// nest; the choice depends on nothing but how the models lie relative to one another.
    static func owner(of lo: Vec2, _ hi: Vec2, among footprints: [Footprint]) -> Int? {
        if footprints.count <= 1 { return footprints.isEmpty ? nil : 0 }
        var best = -1
        var bestCover = -1.0, bestArea = Double.infinity
        for (k, f) in footprints.enumerated() {
            let w = Swift.min(hi.x, f.max.x) - Swift.max(lo.x, f.min.x)
            let h = Swift.min(hi.y, f.max.y) - Swift.max(lo.y, f.min.y)
            // Whole hundredths of a mm², so that equal covers compare equal wherever the models stand.
            let cover = w > 0 && h > 0 ? (w * h * 100).rounded() : (Swift.min(w, h) < 0 ? -1 : 0)
            let area = ((f.max.x - f.min.x) * (f.max.y - f.min.y) * 100).rounded()
            if cover > bestCover || (cover == bestCover && area < bestArea) {
                best = k
                bestCover = cover
                bestArea = area
            }
        }
        return best
    }
}

/// Models that share a filament slot and the same overrides are sliced together as one part.
struct Part {
    var members: [Int]
    /// Where each member stands on the bed, in the order of `members`.
    var footprints: [Footprint]
    var tool: Int
    var overrides: ObjectOverrides
    var cfg: Cfg
}

/// Settings resolved into the numbers the pipeline needs.
struct Cfg {
    let s: PrintSettings
    /// Process profile with any per-object overrides applied.
    let p: ProcessProfile
    /// Filament slot and its filament.
    let tool: Int
    let fil: FilamentProfile
    /// Extrusion multiplier: the filament's flow ratio times any per-object flow multiplier.
    let flow: Double
    let nozzle: Double
    let filamentArea: Double
    let lineW: Double
    let outerW: Double
    let firstW: Double
    let infillW: Double

    init(_ s: PrintSettings, tool: Int = 0, overrides: ObjectOverrides = ObjectOverrides()) {
        self.s = s
        self.p = overrides.isEmpty ? s.process : overrides.applied(to: s.process)
        self.tool = tool
        fil = s.filament(slot: tool)
        flow = fil.flowRatio * Swift.max(0.1, overrides.flowMultiplier ?? 1)
        nozzle = s.printer.nozzleDiameter
        let r = fil.diameter / 2
        filamentArea = .pi * r * r
        lineW = s.resolvedLineWidth
        outerW = s.resolvedOuterWallLineWidth
        firstW = s.resolvedFirstLayerLineWidth
        infillW = s.resolvedInfillLineWidth
    }

    /// Centre distance between adjacent lines so they fuse (Slic3r flow model).
    func spacing(_ w: Double, _ h: Double) -> Double {
        Swift.max(w * 0.5, w - h * (1 - .pi / 4))
    }

    func crossSection(_ w: Double, _ h: Double) -> Double {
        w > h ? (w - h) * h + .pi * h * h / 4 : w * h
    }

    func ePerMM(_ w: Double, _ h: Double) -> Double {
        crossSection(w, h) / filamentArea * flow
    }

    /// Bridges are extruded as free-hanging round threads the size of the nozzle.
    var bridgeEPerMM: Double {
        .pi * nozzle * nozzle / 4 / filamentArea * flow
    }

    func wallWidths(layer: Int) -> (outer: Double, inner: Double, infill: Double) {
        layer == 0 ? (firstW, firstW, firstW) : (outerW, lineW, infillW)
    }

    func speed(_ f: FeatureType, layer: Int, width: Double, height: Double) -> Double {
        var v: Double
        switch f {
        case .outerWall: v = p.outerWallSpeed
        case .innerWall: v = p.innerWallSpeed
        case .sparseInfill: v = p.sparseInfillSpeed
        case .solidInfill, .bottomSurface: v = p.solidInfillSpeed
        case .topSurface: v = p.topSurfaceSpeed
        case .bridge: v = p.bridgeSpeed
        case .support: v = p.supportSpeed
        case .supportInterface: v = p.supportSpeed * 0.6
        case .skirtBrim: v = p.firstLayerSpeed
        case .ironing: v = p.ironingSpeed
        case .gapFill: v = p.gapFillSpeed
        case .wipeTower: v = p.sparseInfillSpeed
        case .travel, .retract, .unretract: v = p.travelSpeed
        }
        if layer == 0 && f.isExtrusion { v = Swift.min(v, p.firstLayerSpeed) }
        if f.isExtrusion {
            v = Swift.min(v, s.printer.maxPrintSpeed)
            let area = f == .bridge ? .pi * nozzle * nozzle / 4 : crossSection(width, height)
            if area > 1e-9, fil.maxVolumetricSpeed > 0 {
                v = Swift.min(v, fil.maxVolumetricSpeed / area)
            }
        } else {
            v = Swift.min(v, s.printer.maxTravelSpeed)
        }
        return Swift.max(1, v)
    }

    func acceleration(_ f: FeatureType, layer: Int) -> Double {
        var a: Double
        if !f.isExtrusion {
            a = p.travelAcceleration
        } else if layer == 0 {
            a = p.firstLayerAcceleration
        } else if f == .outerWall || f == .topSurface || f == .ironing {
            a = p.outerWallAcceleration
        } else {
            a = p.defaultAcceleration
        }
        return Swift.max(50, Swift.min(a, s.printer.maxAcceleration))
    }
}

// MARK: - Pipeline

struct SlicePipeline {
    let objects: [SceneObject]
    let settings: PrintSettings
    let progress: @Sendable (SliceProgress) -> Void
    let isCancelled: @Sendable () -> Bool

    private func check() throws {
        if isCancelled() { throw SliceError.cancelled }
    }

    func run() throws -> SliceResult {
        let cfg = Cfg(settings)
        let p = cfg.p
        guard cfg.nozzle > 0.05 else { throw SliceError.invalidSettings("nozzle diameter must be positive") }
        guard p.layerHeight > 0.01, p.firstLayerHeight > 0.01 else { throw SliceError.invalidSettings("layer height must be positive") }
        guard settings.filament.diameter > 0.5 else { throw SliceError.invalidSettings("filament diameter is too small") }
        guard settings.printer.bedWidth > 1, settings.printer.bedDepth > 1, settings.printer.maxHeight > 1 else {
            throw SliceError.invalidSettings("the build volume is empty")
        }
        let visible = objects.filter { $0.isVisible && $0.mesh.triangleCount > 0 }
        let models = visible.filter { $0.role == .model }
        let helpers = visible.filter { $0.role != .model }
        guard !models.isEmpty else { throw SliceError.noObjects }

        var warnings: [String] = []
        progress(SliceProgress(stage: "Preparing models", fraction: 0))
        let meshes = parallelMap(models.count) { models[$0].worldMesh() }
        let pr = settings.printer
        for (i, m) in meshes.enumerated() {
            let b = m.bounds
            let tol: Float = 0.05
            if b.min.x < -tol || b.min.y < -tol || b.max.x > Float(pr.bedWidth) + tol || b.max.y > Float(pr.bedDepth) + tol {
                warnings.append("“\(models[i].name)” extends beyond the print bed.")
            }
            if b.max.z > Float(pr.maxHeight) + tol {
                warnings.append("“\(models[i].name)” is taller than the printer's maximum height; it will be cut off at \(Int(pr.maxHeight)) mm.")
            }
            if b.min.z > 0.05 {
                warnings.append("“\(models[i].name)” floats \(String(format: "%.2f", b.min.z)) mm above the bed.")
            }
        }
        // Parts of the bed the printer cannot print on (see BedAreaCheck).
        let areaHits = BedAreaCheck.modelWarnings(models, areas: pr.unprintableRects)
        warnings.append(contentsOf: areaHits.warnings)

        // Parts: models grouped by filament slot and overrides. A plain single-material project is one part.
        let slotCount = settings.filamentSlots.count
        var parts: [Part] = []
        var partOf = [Int](repeating: 0, count: models.count)
        for (mi, obj) in models.enumerated() {
            if obj.extruder >= slotCount || obj.extruder < 0 {
                warnings.append("“\(obj.name)” uses filament slot \(obj.extruder + 1), which is not set up; it prints with slot 1.")
            }
            let tool = obj.extruder >= 0 && obj.extruder < slotCount ? obj.extruder : 0
            if let k = parts.firstIndex(where: { $0.tool == tool && $0.overrides == obj.overrides }) {
                parts[k].members.append(mi)
                parts[k].footprints.append(Footprint(meshes[mi]))
                partOf[mi] = k
            } else {
                partOf[mi] = parts.count
                parts.append(Part(members: [mi], footprints: [Footprint(meshes[mi])], tool: tool, overrides: obj.overrides,
                                  cfg: Cfg(settings, tool: tool, overrides: obj.overrides)))
            }
        }
        let partCount = parts.count
        let cfgs = parts.map(\.cfg)
        let footprints = parts.map(\.footprints)

        let zs = LayerPlanner.plan(objects: meshes, settings: settings)
        guard !zs.isEmpty else { throw SliceError.nothingToPrint }
        let n = zs.count
        try check()

        // 1 — cut meshes into loops
        progress(SliceProgress(stage: "Slicing models", fraction: 0.02))
        var raw = [[[Polygon]]](repeating: [[Polygon]](repeating: [], count: n), count: partCount)   // [part][layer]
        let sliceZs = zs.map { $0.sliceZ }
        for (mi, m) in meshes.enumerated() {
            let loops = MeshSlicer.slice(mesh: m, zs: sliceZs, isCancelled: isCancelled)
            try check()
            let g = partOf[mi]
            for i in 0..<n where !loops[i].isEmpty { raw[g][i].append(contentsOf: loops[i]) }
            progress(SliceProgress(stage: "Slicing models", fraction: 0.02 + 0.10 * Double(mi + 1) / Double(meshes.count)))
        }

        // Helper volumes: modifiers, support blockers and enforcers.
        var modifiers: [VolumeSlices] = []
        var supportBlock: [Region]? = nil
        var supportEnforce: [Region]? = nil
        func merge(_ a: [Region]?, _ b: [Region]) -> [Region] {
            guard let a else { return b }
            return parallelMap(n) { a[$0].isEmpty ? b[$0] : (b[$0].isEmpty ? a[$0] : a[$0].union(b[$0])) }
        }
        for h in helpers {
            let loops = MeshSlicer.slice(mesh: h.worldMesh(), zs: sliceZs, isCancelled: isCancelled)
            try check()
            let regions: [Region] = parallelMap(n) { loops[$0].isEmpty ? Region.empty : Region(polygons: loops[$0]).normalized() }
            switch h.role {
            case .model: break
            case .modifier:
                if h.overrides.infillDensity != nil || h.overrides.infillPattern != nil {
                    modifiers.append(VolumeSlices(overrides: h.overrides, regions: regions))
                }
            case .supportBlocker: supportBlock = merge(supportBlock, regions)
            case .supportEnforcer: supportEnforce = merge(supportEnforce, regions)
            }
        }
        // Brush paint on the models adds to the blocker / enforcer regions and gives per-layer seam hints.
        let painted = PaintProjection.project(models: models, zs: zs, isCancelled: isCancelled)
        if let b = painted.supportBlock { supportBlock = merge(supportBlock, b) }
        if let e = painted.supportEnforce { supportEnforce = merge(supportEnforce, e) }
        try check()

        // 2 — outlines and walls, per part. Later parts give way where parts overlap.
        let spiral = p.spiralVase
        let wallCounter = ProgressCounter(stage: "Generating walls", total: n, range: 0.12...0.30, report: progress)
        let rawBox = UncheckedBox(value: raw)
        let cancel = isCancelled
        let layerGeoms: [[LayerGeom]] = parallelMap(n) { i in      // [layer][part]
            defer { wallCounter.tick() }
            if cancel() { return [LayerGeom](repeating: LayerGeom(), count: partCount) }
            var out: [LayerGeom] = []
            var taken = Region.empty
            for g in 0..<partCount {
                let geom = Self.buildGeom(loops: rawBox.value[g][i], layer: i, height: zs[i].height, cfg: cfgs[g],
                                          spiralLayer: spiral && i >= cfgs[g].p.bottomLayers,
                                          exclude: taken.isEmpty ? nil : taken)
                if partCount > 1, !geom.outline.isEmpty { taken = taken.isEmpty ? geom.outline : taken.union(geom.outline) }
                out.append(geom)
            }
            return out
        }
        try check()
        raw = []
        let geomsByPart: [[LayerGeom]] = (0..<partCount).map { g in layerGeoms.map { $0[g] } }
        // Everything printed on a layer, whatever part it belongs to: used for supports, adhesion,
        // travel planning and for deciding what is covered from above and below.
        let merged: [LayerGeom]
        if partCount == 1 {
            merged = geomsByPart[0]
        } else {
            let lgBox = UncheckedBox(value: layerGeoms)
            merged = parallelMap(n) { i in
                var u = Region.empty
                for g in lgBox.value[i] where !g.outline.isEmpty { u = u.isEmpty ? g.outline : u.union(g.outline) }
                var m = LayerGeom()
                let polys = u.isEmpty ? [] : u.polygons(minArea: 0.01)
                guard !polys.isEmpty else { return m }
                m.outline = Region(polygons: polys)
                m.outlinePolys = polys
                m.islands = buildIslands(polys)
                return m
            }
        }
        guard merged.contains(where: { !$0.outline.isEmpty }) else { throw SliceError.nothingToPrint }
        let cover = merged.map { $0.outline }

        // 3 — classify fill areas
        let surfCounter = ProgressCounter(stage: "Detecting surfaces", total: n * partCount, range: 0.30...0.45, report: progress)
        let coverBox = UncheckedBox(value: cover)
        let modBox = UncheckedBox(value: modifiers)
        var surfacesByPart: [[LayerSurfaces]] = []
        for g in 0..<partCount {
            let gb = UncheckedBox(value: geomsByPart[g])
            let pcfg = cfgs[g]
            // What each layer's fill area shares with its neighbours, for the vertical shells.
            let wantsShells = pcfg.p.ensureVerticalShells && !spiral
                && pcfg.p.infillDensity > 0.01 && pcfg.p.infillDensity < 99.9
            let commonBox = UncheckedBox(value: wantsShells ? Self.commonFill(geomsByPart[g], cfg: pcfg) : [])
            var surf: [LayerSurfaces] = parallelMap(n) { i in
                defer { surfCounter.tick() }
                if cancel() { return LayerSurfaces() }
                if spiral && i >= pcfg.p.bottomLayers { return LayerSurfaces() }
                return Self.classify(layer: i, geoms: gb.value, cover: coverBox.value, cfg: pcfg, modifiers: modBox.value,
                                     commonFill: commonBox.value)
            }
            // The first solid layer over sparse infill is laid across its lines, not onto a surface.
            let sb = UncheckedBox(value: surf)
            let bridged: [Region] = parallelMap(n) { i in
                cancel() ? .empty : Self.bridgeOverInfill(layer: i, surfaces: sb.value, cfg: pcfg)
            }
            for i in 0..<n where !bridged[i].isEmpty {
                surf[i].bridge = bridged[i]
                surf[i].solid = surf[i].solid.subtracting(bridged[i])
            }
            // The bridge threads turn round just inside the wall, where the infill layer below has
            // little to offer them, and a hollow interior nothing at all: that layer gets one solid line
            // along the wall to carry the turns.
            let ledges: [Region] = parallelMap(n) { i in
                guard i + 1 < n, !bridged[i + 1].isEmpty, !cancel() else { return .empty }
                let here = sb.value[i]
                let open = here.sparse.isEmpty ? here.hollow
                    : (here.hollow.isEmpty ? here.sparse : here.sparse.union(here.hollow))
                if open.isEmpty { return .empty }
                let line = pcfg.spacing(pcfg.wallWidths(layer: i).inner, zs[i].height)
                let ring = open.intersection(bridged[i + 1].offset(line))
                    .subtracting(gb.value[i].inner.offset(-line))
                return ring.isEmpty || ring.area() < line * 2 ? .empty : ring
            }
            for i in 0..<n where !ledges[i].isEmpty {
                surf[i].ledge = ledges[i]
                if !surf[i].sparse.isEmpty { surf[i].sparse = surf[i].sparse.subtracting(ledges[i]) }
                if !surf[i].hollow.isEmpty { surf[i].hollow = surf[i].hollow.subtracting(ledges[i]) }
            }
            surfacesByPart.append(surf)
        }
        try check()

        // 4 — supports
        var support = [Region](repeating: .empty, count: n)
        var interface = [Region](repeating: .empty, count: n)
        if (p.supportEnabled || supportEnforce != nil) && !spiral {
            progress(SliceProgress(stage: "Generating supports", fraction: 0.45))
            (support, interface) = try SupportGenerator.generate(geoms: merged, zs: zs, cfg: cfg,
                                                                 block: supportBlock, enforce: supportEnforce,
                                                                 enforcedOnly: !p.supportEnabled,
                                                                 isCancelled: isCancelled) { f in
                progress(SliceProgress(stage: "Generating supports", fraction: 0.45 + 0.10 * f))
            }
        } else if !spiral {
            // Cheap hint for the user: large unsupported areas well above the bed.
            var unsupported = 0.0
            for i in 1..<Swift.max(1, n) where surfacesByPart.contains(where: { !$0[i].bottom.isEmpty }) {
                unsupported += Self.steepOverhangArea(layer: i, geoms: merged, height: zs[i].height)
                if unsupported > 60 { break }
            }
            if unsupported > 60 {
                warnings.append("Large overhangs detected. Consider enabling supports.")
            }
        }
        try check()

        // 5 — tool paths per layer
        let prelude = Self.adhesionPaths(first: merged[0], support: support[0], height: zs[0].height, cfg: cfg)
        let fillCounter = ProgressCounter(stage: "Generating infill", total: n, range: 0.55...0.85, report: progress)
        let surfBox = UncheckedBox(value: surfacesByPart)
        let supBox = UncheckedBox(value: (support, interface))
        let mergedBox = UncheckedBox(value: merged)
        let partGeomBox = UncheckedBox(value: geomsByPart)
        let seamBox = UncheckedBox(value: painted)
        var plans: [LayerPlan] = parallelMap(n) { i in
            defer { fillCounter.tick() }
            var plan = LayerPlan(index: i, z: zs[i].top, height: zs[i].height)
            plan.zBottom = zs[i].bottom
            plan.outlinePolys = mergedBox.value[i].outlinePolys
            plan.spiral = spiral && i >= p.bottomLayers
            if cancel() { return plan }
            let sup = supBox.value.0[i]
            if !sup.isEmpty {
                plan.support = PathBuilder.supportPaths(layer: i, height: zs[i].height, support: sup,
                                                        interface: supBox.value.1[i], cfg: cfg)
            }
            let belowPolys = i > 0 ? mergedBox.value[i - 1].outlinePolys : []
            for g in 0..<partCount {
                plan.islands.append(contentsOf: PathBuilder.islands(layer: i, zs: zs, geom: partGeomBox.value[g][i],
                                                                    belowPolys: belowPolys, surfaces: surfBox.value[g][i],
                                                                    surfacesBelow: i > 0 ? surfBox.value[g][i - 1] : nil,
                                                                    cfg: cfgs[g], footprints: footprints[g]))
            }
            if let hints = seamBox.value.seamEnforce { plan.seamEnforce = hints[i] }
            if let hints = seamBox.value.seamBlock { plan.seamBlock = hints[i] }
            return plan
        }
        try check()
        plans[0].prelude = prelude

        // Raft: extra layers under the print; everything above moves up.
        if p.raftLayers > 0 && !spiral {
            plans = Raft.apply(to: plans, first: merged[0], support: support[0], cfg: cfg)
        }
        if !pr.unprintableRects.isEmpty {
            let placed = models.indices.map { (name: models[$0].name, bounds: meshes[$0].bounds) }
            warnings.append(contentsOf: BedAreaCheck.growthWarnings(plans: plans, raftLayers: plans.count - n, models: placed,
                                                                    modelHits: areaHits.hits, cfg: cfg))
        }

        // 6 — ordering, travel, retraction, cooling, statistics
        progress(SliceProgress(stage: "Planning tool paths", fraction: 0.85))
        var planner = ToolPlanner(cfg: cfg)
        // Multi-material: pick the starting slot and size the wipe tower from the finished plans.
        warnings.append(contentsOf: planner.prepare(plans))
        var layers: [SlicedLayer] = []
        let total = plans.count
        layers.reserveCapacity(total)
        for i in 0..<total {
            if i % 16 == 0 {
                try check()
                progress(SliceProgress(stage: "Planning tool paths", fraction: 0.85 + 0.13 * Double(i) / Double(total)))
            }
            if let layer = planner.plan(plans[i]) { layers.append(layer) }
            plans[i] = LayerPlan(index: i, z: 0, height: 0)
        }
        guard !layers.isEmpty else { throw SliceError.nothingToPrint }
        for i in 0..<layers.count { layers[i].index = i }
        let stats = ToolPlanner.statistics(layers: layers, cfg: cfg)
        warnings.append(contentsOf: MultiMaterial.warnings(layers: layers, stats: stats, settings: settings))
        warnings.append(contentsOf: BedAreaCheck.startGCodeWarnings(settings: settings, layers: layers, stats: stats))
        progress(SliceProgress(stage: "Done", fraction: 1))
        return SliceResult(layers: layers, stats: stats, settings: settings, warnings: warnings)
    }

    // MARK: Stage 2

    /// Shrinks the first layer by `d` to offset the squash against the bed, without erasing anything.
    ///
    /// A plain inward offset removes every feature narrower than `2·d` and leaves anything narrower than
    /// `minWidth + 2·d` thinner than a printable line; it also cuts a sharp tip back by far more than `d`.
    /// Those parts (fins, tabs, sharp points) are put back at their modelled size: a thin feature holds
    /// little plastic to squash out, and printing it is better than losing it.
    static func compensateElephantFoot(_ outline: Region, by d: Double, minWidth: Double) -> Region {
        let shrunk = outline.offset(-d)
        if shrunk.isEmpty || shrunk.area() < 1e-4 { return outline }
        // What is still at least a line wide after shrinking, grown back to the modelled boundary.
        let solid = shrunk.opened(minWidth / 2)
        if solid.isEmpty { return outline }
        let slack = 0.02
        let thin = outline.subtracting(solid.offset(d + slack))
        // Ordinary convex corners also lose a sliver to the opening; only real features are restored.
        let minArea = Swift.max(0.1, 2 * d * d)
        var restored: [Polygon] = []
        for isl in buildIslands(thin.polygons(tolerance: 0.005, minArea: 1e-4)) where isl.area >= minArea {
            restored.append(isl.outer)
            restored.append(contentsOf: isl.holes)
        }
        if restored.isEmpty { return shrunk }
        // Grow each restored part back through the shrunk band so it joins the body it belongs to.
        let patch = Region(polygons: restored).offset(d + slack).intersection(outline)
        return shrunk.union(patch).normalized()
    }

    static func buildGeom(loops: [Polygon], layer: Int, height: Double, cfg: Cfg, spiralLayer: Bool,
                          exclude: Region? = nil) -> LayerGeom {
        var g = LayerGeom()
        guard !loops.isEmpty else { return g }
        var outline = Region(polygons: loops).normalized()
        if let exclude { outline = outline.subtracting(exclude) }
        if outline.isEmpty { return g }
        // On a raft the first object layer is not squashed against the bed, so there is nothing to compensate.
        if layer == 0 && cfg.p.elephantFootCompensation > 0 && !(cfg.p.raftLayers > 0 && !cfg.p.spiralVase) {
            outline = compensateElephantFoot(outline, by: cfg.p.elephantFootCompensation, minWidth: cfg.nozzle)
        }
        let polys = outline.polygons(minArea: 0.01)
        guard !polys.isEmpty else { return g }
        outline = Region(polygons: polys)
        g.outline = outline
        g.outlinePolys = polys
        g.islands = buildIslands(polys)

        let w = cfg.wallWidths(layer: layer)
        let count = spiralLayer ? 1 : Swift.max(0, cfg.p.wallCount)
        if count == 0 {
            g.inner = outline
            return g
        }
        // Thin walls and gap fill. With either on, a wall loop is only laid where its two sides would be
        // at least `2 * minGap` apart (the region is opened by `minGap`); anything tighter is left to a
        // single line of matching width instead of two overlapping passes. The switch is made where that
        // single line would be about two nozzles wide, or two beads' worth if that is less.
        let thin = cfg.p.thinWalls && !spiralLayer
        let gaps = cfg.p.gapFill && !spiralLayer
        let innerSpacing = cfg.spacing(w.inner, height)
        let narrowW = Swift.min(w.outer, w.inner)
        let narrowSpacing = cfg.spacing(narrowW, height)
        let minGap = Swift.max(0.3 * narrowSpacing, (Swift.min(2 * cfg.nozzle, narrowW + narrowSpacing) - narrowW) / 2)
        let gapWidthAdd = w.inner - innerSpacing
        let gapMinFree = Swift.max(0.02, 0.2 * cfg.nozzle)
        let gapMaxFree = innerSpacing + 2 * minGap
        func grown(_ c: Region) -> Region { (c.isEmpty || c.area() < 1e-4) ? .empty : GapFill.grow(c, by: minGap) }
        func wallContours(_ r: Region, _ width: Double) -> [GapFill.Contour] {
            GapFill.contours(of: r, halfBead: width / 2, halfSpacing: cfg.spacing(width, height) / 2)
        }
        /// The current region shrunk by `minGap`, when it was made by opening.
        var core: Region? = nil
        var region: Region
        if thin {
            let c = outline.offset(-(w.outer / 2 + minGap))
            core = c
            region = grown(c)
        } else {
            region = outline.offset(-w.outer / 2)
        }
        /// Contours of the previous wall's region.
        var prevContours: [GapFill.Contour] = (thin || gaps) ? wallContours(region, w.outer) : []
        if thin {
            var band: [GapFill.Contour] = []
            for isl in g.islands {
                band.append(GapFill.Contour(poly: isl.outer, sign: 1, halfBead: 0, halfSpacing: 0))
                for hole in isl.holes { band.append(GapFill.Contour(poly: hole, sign: 1, halfBead: 0, halfSpacing: 0)) }
            }
            g.gapLines += GapFill.lines(band: band, stops: GapFill.flipped(prevContours), widthAdd: 0,
                                        minFree: 0.35 * cfg.nozzle, maxFree: w.outer + 2 * minGap,
                                        minWidth: 0.5 * cfg.nozzle, minLength: 0.6).lines
        }
        var lastW = w.outer
        for d in 0..<count {
            if d > 0 {
                let prevW = d == 1 ? w.outer : w.inner
                let step = (cfg.spacing(prevW, height) + innerSpacing) / 2
                if gaps {
                    let c = core?.offset(-step) ?? region.offset(-(step + minGap))
                    core = c
                    region = grown(c)
                    // Slivers between the previous wall and this one (or between the previous wall's own
                    // sides, where this one does not fit).
                    let cur = wallContours(region, w.inner)
                    g.gapLines += GapFill.lines(band: prevContours + GapFill.flipped(cur), widthAdd: gapWidthAdd,
                                                minFree: gapMinFree, maxFree: gapMaxFree,
                                                minWidth: 0, minLength: 1.0).lines
                    prevContours = cur
                } else {
                    region = region.offset(-step)
                    core = nil
                }
                lastW = w.inner
            }
            if region.isEmpty { break }
            let loops = region.polygons(minArea: 0.02).filter { closedLength($0) > 1.0 }
            if loops.isEmpty { break }
            g.walls.append(loops)
        }
        if !spiralLayer && !region.isEmpty && g.walls.count == count {
            let overlap = Swift.max(0, Swift.min(0.5, cfg.p.infillOverlap / 100)) * w.infill
            var fillBase = region
            if gaps {
                // Channels inside the innermost wall that are too narrow for another loop: one line each,
                // and no infill there.
                // Tighter channels still get no infill: the strip left for it is thinner than a line.
                let r = GapFill.lines(band: prevContours, widthAdd: gapWidthAdd, minFree: gapMinFree, maxFree: gapMaxFree,
                                      minWidth: 0, minLength: 1.0, trimOpenEnds: true, wantCover: true,
                                      coverMinFree: 2 * (lastW / 2 - overlap) - cfg.spacing(lastW, height))
                g.gapLines += r.lines
                if !r.cover.isEmpty { fillBase = region.subtracting(r.cover) }
            }
            g.inner = fillBase.offset(-(lastW / 2 - overlap))
        }
        return g
    }

    // MARK: Stage 3

    /// - Parameters:
    ///   - geoms: this part's geometry per layer.
    ///   - cover: outline of everything printed per layer (all parts), which decides what is exposed.
    static func classify(layer i: Int, geoms: [LayerGeom], cover: [Region], cfg: Cfg,
                         modifiers: [VolumeSlices] = [], commonFill: [Region] = []) -> LayerSurfaces {
        var out = LayerSurfaces()
        let inner = geoms[i].inner
        if inner.isEmpty { return out }
        let p = cfg.p
        let n = geoms.count
        let w = cfg.wallWidths(layer: i).infill
        let density = p.infillDensity
        let eps = 0.02

        func cleaned(_ raw: Region, expand: Double) -> Region {
            if raw.isEmpty || raw.area() < eps { return .empty }
            let opened = raw.opened(w * 0.3)
            if opened.isEmpty { return .empty }
            return opened.offset(expand).intersection(inner)
        }

        // Exposed downward (first layer, bridges, overhang undersides).
        if p.bottomLayers > 0 {
            out.bottom = i == 0 ? inner : cleaned(inner.subtracting(cover[i - 1]), expand: w * 1.5)
        }
        // Exposed upward.
        if p.topLayers > 0 {
            let top = i + 1 < n ? cleaned(inner.subtracting(cover[i + 1]), expand: w) : inner
            out.top = top.subtracting(out.bottom)
        }
        // `core` is the interior left once the skins are taken out.
        var core: Region
        if density >= 99.9 {
            core = inner.subtracting(out.top).subtracting(out.bottom)
        } else {
            // Shell: anything not covered by `topLayers` layers above and `bottomLayers` layers below.
            // `nil` stands for "fully covered".
            var capUp: Region? = nil
            if p.topLayers > 0 {
                var c: Region? = nil
                for k in 1...p.topLayers {
                    if i + k >= n {
                        c = .empty
                        break
                    }
                    c = c == nil ? cover[i + k] : c!.intersection(cover[i + k])
                    if c!.isEmpty { break }
                }
                capUp = c
            }
            var capDown: Region? = nil
            if p.bottomLayers > 0 {
                var c: Region? = nil
                for k in 1...p.bottomLayers {
                    if i - k < 0 {
                        c = .empty
                        break
                    }
                    c = c == nil ? cover[i - k] : c!.intersection(cover[i - k])
                    if c!.isEmpty { break }
                }
                capDown = c
            }
            let covered: Region?
            switch (capUp, capDown) {
            case (nil, nil): covered = nil
            case (let a?, nil): covered = a
            case (nil, let b?): covered = b
            case (let a?, let b?): covered = a.intersection(b)
            }
            var shell = Region.empty
            if let covered {
                shell = cleaned(inner.subtracting(covered), expand: w)
            }
            if density > 0.01 {
                // The interior before any shell is taken out of it.
                var interior = inner
                if !out.top.isEmpty { interior = interior.subtracting(out.top) }
                if !out.bottom.isEmpty { interior = interior.subtracting(out.bottom) }
                let small = smallInfillAreas(interior, below: p.solidInfillBelowArea)
                if !small.isEmpty { shell = shell.isEmpty ? small : shell.union(small) }
                if p.ensureVerticalShells, i < commonFill.count {
                    let grown = verticalShell(layer: i, common: commonFill[i], cover: cover, interior: interior, shell: shell,
                                              spacing: cfg.spacing(w, p.layerHeight))
                    if !grown.isEmpty { shell = grown }
                }
            }
            if !shell.isEmpty {
                out.solid = shell.subtracting(out.top).subtracting(out.bottom)
            }
            core = inner
            if !shell.isEmpty { core = core.subtracting(shell) }
            if !out.top.isEmpty { core = core.subtracting(out.top) }
            if !out.bottom.isEmpty { core = core.subtracting(out.bottom) }
        }

        // Modifier volumes take their share of the interior, first one listed wins.
        for m in modifiers where i < m.regions.count && !m.regions[i].isEmpty && !core.isEmpty {
            let zone = core.intersection(m.regions[i])
            if zone.isEmpty || zone.area() < 0.2 { continue }
            core = core.subtracting(zone)
            let d = m.overrides.infillDensity ?? density
            if d >= 99.9 {
                out.solid = out.solid.isEmpty ? zone : out.solid.union(zone)
            } else if d > 0.01 {
                out.zones.append(FillZone(region: zone, density: d, pattern: m.overrides.infillPattern ?? p.infillPattern))
            } else {
                out.hollow = out.hollow.isEmpty ? zone : out.hollow.union(zone)
            }
        }

        if density >= 99.9 {
            out.solid = out.solid.isEmpty ? core : out.solid.union(core)
        } else if density > 0.01 {
            out.sparse = core
        } else if !core.isEmpty {
            out.hollow = out.hollow.isEmpty ? core : out.hollow.union(core)
        }
        return out
    }

    /// Connected pieces of the interior smaller than `limit` mm²: a sparse pattern has no room to form
    /// in them, so they are filled solid. The area is that of the fill region inside the walls, taken
    /// before the top and bottom shells are grown into it, piece by piece.
    static func smallInfillAreas(_ interior: Region, below limit: Double) -> Region {
        guard limit > 0, !interior.isEmpty else { return .empty }
        let islands = buildIslands(interior.polygons(tolerance: 0.005, minArea: 1e-3))
        if islands.isEmpty { return .empty }
        var small: [Polygon] = []
        var kept = 0
        for isl in islands {
            if isl.area <= limit {
                small.append(isl.outer)
                small.append(contentsOf: isl.holes)
            } else {
                kept += 1
            }
        }
        if small.isEmpty { return .empty }
        return kept == 0 ? interior : Region(polygons: small).intersection(interior)
    }

    /// For every layer, the fill area it has in common with the layers whose walls count towards its
    /// shell: one fewer than the top shell's layers above it and one fewer than the bottom shell's
    /// below. Whatever of a layer's fill area lies outside this has a wall of a neighbour over or
    /// under it.
    ///
    /// Every layer needs the intersection of a window of layers around it. The windows are all the
    /// same length, so they are put together from intersections running forward and backward
    /// through blocks of that length: three intersections a layer whatever the shell's thickness,
    /// and none where the fill area does not change from layer to layer.
    static func commonFill(_ geoms: [LayerGeom], cfg: Cfg) -> [Region] {
        let n = geoms.count
        let above = Swift.max(0, cfg.p.topLayers - 1), below = Swift.max(0, cfg.p.bottomLayers - 1)
        let w = above + below + 1
        if n == 0 { return [] }
        if w == 1 { return geoms.map(\.inner) }
        func both(_ a: Region, _ b: Region) -> Region {
            if a.isEmpty || b.isEmpty { return .empty }
            return a.path == b.path ? a : a.intersection(b)
        }
        let gb = UncheckedBox(value: geoms)
        let blocks = (n + w - 1) / w
        // Per block: the intersection from its first layer up to each layer, and from each layer to its last.
        let runs: [(up: [Region], down: [Region])] = parallelMap(blocks) { k in
            let lo = k * w, hi = Swift.min(n, lo + w)
            var up = [Region](repeating: .empty, count: hi - lo)
            var down = up
            up[0] = gb.value[lo].inner
            for j in 1..<Swift.max(1, hi - lo) { up[j] = both(up[j - 1], gb.value[lo + j].inner) }
            down[hi - lo - 1] = gb.value[hi - 1].inner
            for j in stride(from: hi - lo - 2, through: 0, by: -1) { down[j] = both(gb.value[lo + j].inner, down[j + 1]) }
            return (up, down)
        }
        let rb = UncheckedBox(value: runs)
        return parallelMap(n) { i in
            let a = Swift.max(0, i - below), b = Swift.min(n - 1, i + above)
            let ka = a / w, kb = b / w
            let runs = rb.value
            if ka == kb {
                // A window cut short by the bottom or the top of the part, or one that is a whole block.
                return a == ka * w ? runs[kb].up[b - kb * w] : runs[ka].down[a - ka * w]
            }
            return both(runs[ka].down[a - ka * w], runs[kb].up[b - kb * w])
        }
    }

    /// Smallest patch of vertical-shell fill kept inside a part, in line spacings × 1 mm of area.
    /// PrusaSlicer's own limit is 8, on an outline of the patch that comes out about a fifth larger
    /// than the one measured here; where its patches start and stop on a twisted, tapering vase puts
    /// the equivalent between 6.6 and 6.75.
    static let verticalShellPatch = 6.7

    /// Solid fill that keeps the shell its thickness where the walls slope.
    ///
    /// On a slope the walls of one layer do not sit on the walls of the next: within the top shell's
    /// reach above (and the bottom shell's reach below) some layer has its walls over this layer's
    /// infill. That part of the interior is made solid, so the stack of walls and solid fill is as
    /// thick as the shell everywhere. Bands too thin to fill are dropped, gaps too thin for sparse
    /// infill are closed, and so are small patches well inside the part, which a gentle slope scatters
    /// along a wall. Returns the whole shell of the layer (`shell` included), or `.empty` when there
    /// is nothing to add.
    static func verticalShell(layer i: Int, common: Region, cover: [Region], interior: Region, shell: Region,
                              spacing: Double) -> Region {
        if interior.isEmpty { return .empty }
        let n = cover.count
        let raw = common.isEmpty ? interior : interior.subtracting(common)
        if raw.isEmpty || raw.area() < 0.02 { return .empty }
        let unit = spacing * 1.05
        // Bands narrower than this are not worth a line.
        let thin = 0.5 * 0.65 * unit
        // Gaps narrower than this cannot take sparse infill and join the solid.
        let gap = 0.5 * 1.2 * unit
        let overlap = 0.2 * unit
        let all = shell.isEmpty ? raw : raw.union(shell)
        let opened = all.offset(-thin)
        if opened.isEmpty || opened.area() < 1e-4 { return .empty }
        let regular = opened.offset(thin + gap).offset(-(gap - overlap))
        if regular.isEmpty { return .empty }
        // Patch by patch: specks go, and so do patches under a few lines' worth of area that have the
        // part both under and over them — they are not holding up or closing anything.
        let speck = unit * 1.5
        let patch = unit * Self.verticalShellPatch
        var inside: Region?
        var keep: [Polygon] = []
        var dropped = false
        for isl in buildIslands(regular.polygons(tolerance: 0.005, minArea: 1e-3)) {
            var drop = isl.area < speck
            if !drop, isl.area < patch, i > 0, i + 1 < n {
                if inside == nil { inside = cover[i - 1].intersection(cover[i + 1]) }
                let piece = Region(polygons: [isl.outer] + isl.holes)
                // A patch that is part of the shell the layer already has stays.
                let isShell = !shell.isEmpty && piece.intersection(shell).area() > 0.5 * isl.area
                if !isShell, let inside {
                    let outside = piece.subtracting(inside)
                    drop = outside.isEmpty || outside.area() < 1e-3
                }
            }
            if drop {
                dropped = true
            } else {
                keep.append(isl.outer)
                keep.append(contentsOf: isl.holes)
            }
        }
        if keep.isEmpty { return .empty }
        let kept = (dropped ? Region(polygons: keep).intersection(regular) : regular).intersection(interior)
        if kept.isEmpty { return .empty }
        if shell.isEmpty { return kept }
        // Nothing beyond the shell the layer already has: leave that shell exactly as it is.
        let added = kept.subtracting(shell.offset(overlap + 0.01))
        if added.isEmpty || added.area() < 0.02 { return .empty }
        return shell.union(kept)
    }

    /// The part of layer `i`'s internal solid fill that has only sparse infill under it, or nothing at
    /// all where the interior is hollow (0 % infill).
    ///
    /// Lines laid there hang between the infill lines below, so they are printed as bridges: round
    /// threads at bridge speed with the bridge fan, which is also what other slicers do and why this
    /// one layer takes about 40 % more plastic than an ordinary solid layer. A visible top surface is
    /// left alone, and so is a strip too narrow to span anything: it rests on the solid beside it.
    static func bridgeOverInfill(layer i: Int, surfaces: [LayerSurfaces], cfg: Cfg) -> Region {
        guard i > 0, i < surfaces.count else { return .empty }
        let solid = surfaces[i].solid
        if solid.isEmpty { return .empty }
        let below = surfaces[i - 1]
        var open = below.sparse
        for zone in below.zones where zone.density < 99.9 {
            open = open.isEmpty ? zone.region : open.union(zone.region)
        }
        if !below.hollow.isEmpty { open = open.isEmpty ? below.hollow : open.union(below.hollow) }
        if open.isEmpty { return .empty }
        let w = cfg.wallWidths(layer: i).infill
        let raw = solid.intersection(open)
        if raw.isEmpty || raw.area() < w * w * 4 { return .empty }
        let span = raw.opened(w * 1.5)
        if span.isEmpty { return .empty }
        // Carry the bridge a few lines onto the solid around it, so its threads have something to hold.
        var bridge = span.offset(w * 3).intersection(solid)
        // What is left over must still be wide enough for a fill of its own; slivers go with the bridge.
        let rest = solid.subtracting(bridge)
        if !rest.isEmpty {
            let keep = rest.opened(w)
            if keep.isEmpty { return solid }
            // (`keep` is grown a hair first, or the edges it shares with `rest` would count as slivers)
            let slivers = rest.subtracting(keep.offset(0.02))
            if !slivers.isEmpty, slivers.area() > 0.01 { bridge = bridge.union(slivers) }
        }
        return bridge
    }

    /// Area of layer `i` that overhangs the layer below by more than 60° — a hint that supports may be needed.
    static func steepOverhangArea(layer i: Int, geoms: [LayerGeom], height: Double) -> Double {
        guard i > 0, !geoms[i].outline.isEmpty else { return 0 }
        let allowed = height * tan(60 * Double.pi / 180)
        let below = geoms[i - 1].outline
        if below.isEmpty { return geoms[i].outline.area() }
        let oh = geoms[i].outline.subtracting(below.offset(allowed))
        return oh.isEmpty ? 0 : oh.area()
    }

    // MARK: Adhesion

    static func adhesionPaths(first: LayerGeom, support: Region, height: Double, cfg: Cfg) -> [ExtPath] {
        let p = cfg.p
        guard p.adhesionType != .none, !first.outline.isEmpty else { return [] }
        let w = cfg.firstW
        let sp = cfg.spacing(w, height)
        let e = cfg.ePerMM(w, height)
        let v = cfg.speed(.skirtBrim, layer: 0, width: w, height: height)
        var out: [ExtPath] = []
        func outers(_ r: Region) -> [Polygon] {
            buildIslands(r.polygons(tolerance: 0.03)).map { $0.outer }.filter { closedLength($0) > 2 }
        }
        switch p.adhesionType {
        case .none:
            break
        case .skirt:
            let base = first.outline.union(support)
            // The skirt is the slicer's own: where it would cross a part of the bed the printer cannot
            // print on, that stretch is left out.
            let areas = cfg.s.printer.unprintableRects
            for k in 0..<Swift.max(0, p.skirtLoops) {
                let r = base.offset(Swift.max(0.5, p.skirtDistance) + w / 2 + Double(k) * sp, round: true)
                for loop in outers(r) {
                    if areas.isEmpty {
                        out.append(ExtPath(pts: loop, closed: true, feature: .skirtBrim, width: w, height: height, ePerMM: e, speed: v))
                    } else {
                        for piece in BedAreaCheck.clipSkirt(loop, width: w, areas: areas) {
                            out.append(ExtPath(pts: piece.pts, closed: piece.closed, feature: .skirtBrim, width: w, height: height,
                                               ePerMM: e, speed: v))
                        }
                    }
                }
            }
        case .brim:
            let loops = Swift.max(1, Int((p.brimWidth / sp).rounded(.up)))
            // Outside-in so the brim finishes against the part.
            for k in (0..<Swift.min(loops, 200)).reversed() {
                let r = first.outline.offset(w * 0.45 + Double(k) * sp, round: true)
                for loop in outers(r) {
                    out.append(ExtPath(pts: loop, closed: true, feature: .skirtBrim, width: w, height: height, ePerMM: e, speed: v))
                }
            }
        }
        return out
    }
}
