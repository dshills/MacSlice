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
    var anchor: Vec2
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
}

struct LayerGeom {
    var outline: Region = .empty
    var outlinePolys: [Polygon] = []
    var islands: [Island] = []
    /// walls[depth] = loops; depth 0 is the outer wall.
    var walls: [[Polygon]] = []
    /// Area to be filled (inside the innermost wall, including the overlap).
    var inner: Region = .empty
}

struct LayerSurfaces {
    var top: Region = .empty
    var bottom: Region = .empty
    var solid: Region = .empty
    var sparse: Region = .empty
}

/// Settings resolved into the numbers the pipeline needs.
struct Cfg {
    let s: PrintSettings
    let p: ProcessProfile
    let nozzle: Double
    let filamentArea: Double
    let lineW: Double
    let outerW: Double
    let firstW: Double
    let infillW: Double

    init(_ s: PrintSettings) {
        self.s = s
        self.p = s.process
        nozzle = s.printer.nozzleDiameter
        let r = s.filament.diameter / 2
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
        crossSection(w, h) / filamentArea * s.filament.flowRatio
    }

    /// Bridges are extruded as free-hanging round threads the size of the nozzle.
    var bridgeEPerMM: Double {
        .pi * nozzle * nozzle / 4 / filamentArea * s.filament.flowRatio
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
        case .travel, .retract, .unretract: v = p.travelSpeed
        }
        if layer == 0 && f.isExtrusion { v = Swift.min(v, p.firstLayerSpeed) }
        if f.isExtrusion {
            v = Swift.min(v, s.printer.maxPrintSpeed)
            let area = f == .bridge ? .pi * nozzle * nozzle / 4 : crossSection(width, height)
            if area > 1e-9, s.filament.maxVolumetricSpeed > 0 {
                v = Swift.min(v, s.filament.maxVolumetricSpeed / area)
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
        guard !visible.isEmpty else { throw SliceError.noObjects }

        var warnings: [String] = []
        progress(SliceProgress(stage: "Preparing models", fraction: 0))
        let meshes = parallelMap(visible.count) { visible[$0].worldMesh() }
        let pr = settings.printer
        for (i, m) in meshes.enumerated() {
            let b = m.bounds
            let tol: Float = 0.05
            if b.min.x < -tol || b.min.y < -tol || b.max.x > Float(pr.bedWidth) + tol || b.max.y > Float(pr.bedDepth) + tol {
                warnings.append("“\(visible[i].name)” extends beyond the print bed.")
            }
            if b.max.z > Float(pr.maxHeight) + tol {
                warnings.append("“\(visible[i].name)” is taller than the printer's maximum height; it will be cut off at \(Int(pr.maxHeight)) mm.")
            }
            if b.min.z > 0.05 {
                warnings.append("“\(visible[i].name)” floats \(String(format: "%.2f", b.min.z)) mm above the bed.")
            }
        }

        let zs = LayerPlanner.plan(objects: meshes, settings: settings)
        guard !zs.isEmpty else { throw SliceError.nothingToPrint }
        let n = zs.count
        try check()

        // 1 — cut meshes into loops
        progress(SliceProgress(stage: "Slicing models", fraction: 0.02))
        var raw = [[Polygon]](repeating: [], count: n)
        let sliceZs = zs.map { $0.sliceZ }
        for (mi, m) in meshes.enumerated() {
            let loops = MeshSlicer.slice(mesh: m, zs: sliceZs, isCancelled: isCancelled)
            try check()
            for i in 0..<n where !loops[i].isEmpty { raw[i].append(contentsOf: loops[i]) }
            progress(SliceProgress(stage: "Slicing models", fraction: 0.02 + 0.10 * Double(mi + 1) / Double(meshes.count)))
        }

        // 2 — outlines and walls
        let spiral = p.spiralVase
        let wallCounter = ProgressCounter(stage: "Generating walls", total: n, range: 0.12...0.30, report: progress)
        let rawBox = UncheckedBox(value: raw)
        let cancel = isCancelled
        let geoms: [LayerGeom] = parallelMap(n) { i in
            defer { wallCounter.tick() }
            if cancel() { return LayerGeom() }
            return Self.buildGeom(loops: rawBox.value[i], layer: i, height: zs[i].height, cfg: cfg,
                                  spiralLayer: spiral && i >= p.bottomLayers)
        }
        try check()
        raw = []
        guard geoms.contains(where: { !$0.outline.isEmpty }) else { throw SliceError.nothingToPrint }

        // 3 — classify fill areas
        let surfCounter = ProgressCounter(stage: "Detecting surfaces", total: n, range: 0.30...0.45, report: progress)
        let geomBox = UncheckedBox(value: geoms)
        let surfaces: [LayerSurfaces] = parallelMap(n) { i in
            defer { surfCounter.tick() }
            if cancel() { return LayerSurfaces() }
            if spiral && i >= p.bottomLayers { return LayerSurfaces() }
            return Self.classify(layer: i, geoms: geomBox.value, cfg: cfg)
        }
        try check()

        // 4 — supports
        var support = [Region](repeating: .empty, count: n)
        var interface = [Region](repeating: .empty, count: n)
        if p.supportEnabled && !spiral {
            progress(SliceProgress(stage: "Generating supports", fraction: 0.45))
            (support, interface) = try SupportGenerator.generate(geoms: geoms, zs: zs, cfg: cfg, isCancelled: isCancelled) { f in
                progress(SliceProgress(stage: "Generating supports", fraction: 0.45 + 0.10 * f))
            }
        } else if !spiral {
            // Cheap hint for the user: large unsupported areas well above the bed.
            var unsupported = 0.0
            for i in 1..<Swift.max(1, n) where !surfaces[i].bottom.isEmpty {
                unsupported += Self.steepOverhangArea(layer: i, geoms: geoms, height: zs[i].height)
                if unsupported > 60 { break }
            }
            if unsupported > 60 {
                warnings.append("Large overhangs detected. Consider enabling supports.")
            }
        }
        try check()

        // 5 — tool paths per layer
        let prelude = Self.adhesionPaths(first: geoms[0], support: support[0], height: zs[0].height, cfg: cfg)
        let fillCounter = ProgressCounter(stage: "Generating infill", total: n, range: 0.55...0.85, report: progress)
        let surfBox = UncheckedBox(value: surfaces)
        let supBox = UncheckedBox(value: (support, interface))
        var plans: [LayerPlan] = parallelMap(n) { i in
            defer { fillCounter.tick() }
            if cancel() { return LayerPlan(index: i, z: zs[i].top, height: zs[i].height) }
            return PathBuilder.build(layer: i, zs: zs, geoms: geomBox.value, surfaces: surfBox.value[i],
                                     support: supBox.value.0[i], interface: supBox.value.1[i], cfg: cfg)
        }
        try check()
        plans[0].prelude = prelude

        // 6 — ordering, travel, retraction, cooling, statistics
        progress(SliceProgress(stage: "Planning tool paths", fraction: 0.85))
        var planner = ToolPlanner(cfg: cfg)
        var layers: [SlicedLayer] = []
        layers.reserveCapacity(n)
        for i in 0..<n {
            if i % 16 == 0 {
                try check()
                progress(SliceProgress(stage: "Planning tool paths", fraction: 0.85 + 0.13 * Double(i) / Double(n)))
            }
            if let layer = planner.plan(plans[i]) { layers.append(layer) }
            plans[i] = LayerPlan(index: i, z: 0, height: 0)
        }
        guard !layers.isEmpty else { throw SliceError.nothingToPrint }
        for i in 0..<layers.count { layers[i].index = i }
        let stats = ToolPlanner.statistics(layers: layers, cfg: cfg)
        progress(SliceProgress(stage: "Done", fraction: 1))
        return SliceResult(layers: layers, stats: stats, settings: settings, warnings: warnings)
    }

    // MARK: Stage 2

    static func buildGeom(loops: [Polygon], layer: Int, height: Double, cfg: Cfg, spiralLayer: Bool) -> LayerGeom {
        var g = LayerGeom()
        guard !loops.isEmpty else { return g }
        var outline = Region(polygons: loops).normalized()
        if layer == 0 && cfg.p.elephantFootCompensation > 0 {
            let shrunk = outline.offset(-cfg.p.elephantFootCompensation)
            if !shrunk.isEmpty { outline = shrunk }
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
        var region = outline.offset(-w.outer / 2)
        var lastW = w.outer
        for d in 0..<count {
            if d > 0 {
                let prevW = d == 1 ? w.outer : w.inner
                let step = (cfg.spacing(prevW, height) + cfg.spacing(w.inner, height)) / 2
                region = region.offset(-step)
                lastW = w.inner
            }
            if region.isEmpty { break }
            let loops = region.polygons(minArea: 0.02).filter { closedLength($0) > 1.0 }
            if loops.isEmpty { break }
            g.walls.append(loops)
        }
        if !spiralLayer && !region.isEmpty && g.walls.count == count {
            let overlap = Swift.max(0, Swift.min(0.5, cfg.p.infillOverlap / 100)) * w.infill
            g.inner = region.offset(-(lastW / 2 - overlap))
        }
        return g
    }

    // MARK: Stage 3

    static func classify(layer i: Int, geoms: [LayerGeom], cfg: Cfg) -> LayerSurfaces {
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
            out.bottom = i == 0 ? inner : cleaned(inner.subtracting(geoms[i - 1].outline), expand: w * 1.5)
        }
        // Exposed upward.
        if p.topLayers > 0 {
            let top = i + 1 < n ? cleaned(inner.subtracting(geoms[i + 1].outline), expand: w) : inner
            out.top = top.subtracting(out.bottom)
        }
        if density >= 99.9 {
            out.solid = inner.subtracting(out.top).subtracting(out.bottom)
            return out
        }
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
                c = c == nil ? geoms[i + k].outline : c!.intersection(geoms[i + k].outline)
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
                c = c == nil ? geoms[i - k].outline : c!.intersection(geoms[i - k].outline)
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
        if !shell.isEmpty {
            out.solid = shell.subtracting(out.top).subtracting(out.bottom)
        }
        if density > 0.01 {
            var sparse = inner
            if !shell.isEmpty { sparse = sparse.subtracting(shell) }
            if !out.top.isEmpty { sparse = sparse.subtracting(out.top) }
            if !out.bottom.isEmpty { sparse = sparse.subtracting(out.bottom) }
            out.sparse = sparse
        }
        return out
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
            for k in 0..<Swift.max(0, p.skirtLoops) {
                let r = base.offset(Swift.max(0.5, p.skirtDistance) + w / 2 + Double(k) * sp, round: true)
                for loop in outers(r) {
                    out.append(ExtPath(pts: loop, closed: true, feature: .skirtBrim, width: w, height: height, ePerMM: e, speed: v))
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
