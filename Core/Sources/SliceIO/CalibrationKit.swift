import Foundation
import simd
import SliceKit

/// One-click calibration prints. Each test replaces the plate with procedurally generated test
/// models and configures the process so the engine varies one parameter with height (towers) or
/// per object (flow tiles).
///
/// Tower semantics follow `ProcessProfile.calibrationValue(atZ:)`:
/// `value = calibrationStart + floor(z / calibrationBandHeight) · calibrationStep`.
/// Every tower carries a groove at each band boundary so the bands can be counted on the print.
public enum CalibrationKit {
    public enum Test: String, CaseIterable, Sendable {
        case temperatureTower, pressureAdvance, retraction, maxFlow, flowRate, firstLayer
    }

    public static func title(_ test: Test) -> String {
        switch test {
        case .temperatureTower: return "Temperature Tower"
        case .pressureAdvance: return "Pressure Advance Tower"
        case .retraction: return "Retraction Test"
        case .maxFlow: return "Max Flow Tower"
        case .flowRate: return "Flow Rate Tiles"
        case .firstLayer: return "First Layer Patches"
        }
    }

    public static func summary(_ test: Test) -> String {
        switch test {
        case .temperatureTower:
            return "A banded tower with a bridge and a 45° overhang in every band. The nozzle starts 15 °C above the filament's temperature and drops 5 °C per band; pick the band with the cleanest bridge, overhang and surface."
        case .pressureAdvance:
            return "A thin-walled tower with sharp corners. Pressure advance starts at 0 and rises with every band; pick the band whose corners are crisp without bulging or gaps."
        case .retraction:
            return "Two posts on a base plate, so the nozzle travels between them on every layer. Retraction length starts at 0 and grows with every band; pick the lowest band without strings."
        case .maxFlow:
            return "A tall single-wall loop printed faster band by band: volumetric flow starts at 4 mm³/s and rises 2 mm³/s per band. The last band that still looks solid and glossy is the filament's flow limit."
        case .flowRate:
            return "Five solid tiles printed at 90 %, 95 %, 100 %, 105 % and 110 % flow (the number of notches on the front edge counts the tile, 1 = 90 %). Pick the tile with the smoothest top that shows neither gaps nor ridges, then multiply the filament's flow ratio by its factor."
        case .firstLayer:
            return "One-layer squares spread across the bed. Use them to tune Z offset and bed levelling: lines should be fused into a smooth sheet, neither separate strands nor transparent and rough."
        }
    }

    /// Number of bands the tower of `test` gets (0 for the tests that are not towers).
    public static func bandCount(_ test: Test, maxHeight: Double = 250) -> Int {
        let spec: (bands: Int, height: Double)
        switch test {
        case .temperatureTower: spec = (8, temperatureBand)
        case .pressureAdvance: spec = (10, towerBand)
        case .retraction: spec = (8, towerBand)
        case .maxFlow: spec = (10, towerBand)
        case .flowRate, .firstLayer: return 0
        }
        return max(2, min(spec.bands, Int((maxHeight - 1) / spec.height)))
    }

    /// The meshes of a test (one for towers, five flow tiles, one patch for the first-layer test),
    /// centred on the origin like every other mesh.
    public static func meshes(_ test: Test, maxHeight: Double = 250, firstLayerHeight: Double = 0.2) -> [Mesh] {
        let bands = bandCount(test, maxHeight: maxHeight)
        switch test {
        case .temperatureTower: return [temperatureTower(bands: bands)]
        case .pressureAdvance: return [pressureAdvanceTower(bands: bands)]
        case .retraction: return [retractionPosts(bands: bands)]
        case .maxFlow: return [maxFlowTower(bands: bands)]
        case .flowRate: return flowFactors.indices.map { flowTile(notches: $0 + 1) }
        case .firstLayer:
            let h = Float(max(0.05, firstLayerHeight))
            return [Primitives.box(size: Vec3(patchSize, patchSize, h)).renamed("First Layer Patch")]
        }
    }

    /// Replaces the plate with the test's models and configures the process for it.
    public static func apply(_ test: Test, to project: inout ProjectModel) {
        let printer = project.settings.printer
        let bedW = Float(printer.bedWidth), bedD = Float(printer.bedDepth)
        let centre = SIMD2<Float>(bedW / 2, bedD / 2)
        let bowden = printer.retractLength > 2
        var process = project.settings.process
        let made = meshes(test, maxHeight: printer.maxHeight, firstLayerHeight: process.firstLayerHeight)

        // Common ground: a calibration print must not be distorted by features that change the walls.
        process.supportEnabled = false
        process.spiralVase = false
        process.fuzzySkin = false
        process.ironing = false
        process.adaptiveLayers = false
        process.raftLayers = 0
        process.calibration = .none
        process.calibrationStart = 0
        process.calibrationStep = 0

        var objects: [SceneObject] = []
        func place(_ mesh: Mesh, name: String, at xy: SIMD2<Float>) -> SceneObject {
            var o = SceneObject(name: name, mesh: mesh, position: Vec3(xy.x, xy.y, 0))
            o.dropToBed()
            return o
        }

        switch test {
        case .temperatureTower:
            objects.append(place(made[0], name: title(test), at: centre))
            process.calibration = .temperatureTower
            process.calibrationStart = project.settings.filament.nozzleTemp + 15
            process.calibrationStep = -5
            process.calibrationBandHeight = temperatureBand
            process.wallCount = 2
            process.infillDensity = 15
            process.adhesionType = .brim
            process.brimWidth = max(process.brimWidth, 5)

        case .pressureAdvance:
            objects.append(place(made[0], name: title(test), at: centre))
            process.calibration = .pressureAdvanceTower
            process.calibrationStart = 0
            process.calibrationStep = bowden ? 0.1 : 0.01
            process.calibrationBandHeight = towerBand
            process.wallCount = 2
            process.infillDensity = 0
            process.topLayers = 0
            process.bottomLayers = 3
            process.seamPosition = .rear
            process.adhesionType = .brim
            process.brimWidth = max(process.brimWidth, 5)

        case .retraction:
            objects.append(place(made[0], name: title(test), at: centre))
            process.calibration = .retractionTower
            process.calibrationStart = 0
            process.calibrationStep = bowden ? 1 : 0.2
            process.calibrationBandHeight = towerBand
            process.wallCount = 2
            process.infillDensity = 15
            process.retractOnlyWhenCrossingWalls = false

        case .maxFlow:
            objects.append(place(made[0], name: title(test), at: centre))
            process.calibration = .flowTower
            process.calibrationStart = 4
            process.calibrationStep = 2
            process.calibrationBandHeight = towerBand
            process.wallCount = 1
            process.infillDensity = 0
            process.topLayers = 0
            process.bottomLayers = 2
            process.seamPosition = .rear
            process.adhesionType = .brim
            process.brimWidth = max(process.brimWidth, 5)

        case .flowRate:
            let pitch = tileSize + tileGap
            let first = centre.x - pitch * Float(flowFactors.count - 1) / 2
            for (i, factor) in flowFactors.enumerated() {
                var o = place(made[i], name: flowTileName(factor), at: SIMD2(first + Float(i) * pitch, centre.y))
                o.overrides.flowMultiplier = factor
                objects.append(o)
            }
            process.wallCount = 2
            process.topLayers = max(process.topLayers, 5)
            process.bottomLayers = max(process.bottomLayers, 3)
            process.infillDensity = 100
            process.topSurfacePattern = .monotonic

        case .firstLayer:
            // 3 × 3 squares; on a round bed the outer ring is pulled in so every patch stays on the plate.
            let margin: Float = 12 + patchSize / 2
            var reach = SIMD2<Float>(max(0, bedW / 2 - margin), max(0, bedD / 2 - margin))
            if printer.bedShape == .circular {
                let r = max(0, min(bedW, bedD) / 2 - margin) * 0.70
                reach = SIMD2(r, r)
            }
            var n = 0
            for row in -1...1 {
                for col in -1...1 {
                    n += 1
                    let xy = centre + SIMD2(Float(col) * reach.x, Float(row) * reach.y)
                    objects.append(place(made[0], name: "First Layer \(n)", at: xy))
                }
            }
            process.bottomLayers = max(process.bottomLayers, 1)
            process.adhesionType = .skirt
            process.elephantFootCompensation = 0
        }

        project.objects = objects
        project.settings.process = process
    }

    // MARK: - Dimensions

    /// Band height of the temperature tower (tall enough for a bridge and an overhang per band).
    static let temperatureBand: Double = 10
    /// Band height of the other towers.
    static let towerBand: Double = 5
    static let flowFactors: [Double] = [0.90, 0.95, 1.00, 1.05, 1.10]
    static let tileSize: Float = 30
    static let tileGap: Float = 5
    static let tileHeight: Float = 1.6
    static let patchSize: Float = 28

    static func flowTileName(_ factor: Double) -> String {
        "Flow \(Int((factor * 100).rounded())) %"
    }

    // MARK: - Models

    /// Per band: a main column, a bridge slab to a side pillar, and a 45° overhang on the other side.
    static func temperatureTower(bands: Int) -> Mesh {
        let H = Float(temperatureBand)
        let pillar: Float = 4, gap: Float = 16, column: Float = 10, reach: Float = 6, depth: Float = 14
        let slab: Float = 1.2, groove: Float = 0.6, tip: Float = 0.6
        let x1 = pillar, x2 = pillar + gap, x3 = x2 + column, x4 = x3 + reach
        var zs: [Float] = [0]
        for k in 0..<bands {
            let top = Float(k + 1) * H
            zs += [top - reach - tip, top - slab, top - groove, top]
        }
        var g = CellGrid(xs: [0, x1, x2, x3, x4], ys: [0, groove, depth], zs: zs)
        g.filled = { c in
            let band = floor(c.z / H)
            let top = (band + 1) * H
            if c.y < groove && c.z > top - groove { return false }      // band marker across the front
            if c.x < x1 || (c.x > x2 && c.x < x3) { return true }       // pillar and column
            if c.x < x2 { return c.z > top - slab }                     // bridge slab
            return c.z > top - reach - tip                              // overhang wedge
        }
        // Pull the outer edge of the wedge up so its underside rises at 45°.
        g.warp = { p in
            guard p.x > x3 + 0.01 else { return p }
            let band = min(Float(bands - 1), floor((p.z - 0.001) / H))
            let bottom = max(0, band) * H, top = bottom + H
            let knee = top - reach - tip
            var q = p
            if p.z <= knee {
                q.z = bottom + (p.z - bottom) * (top - tip - bottom) / (knee - bottom)
            } else {
                q.z = top - tip * (top - p.z) / (top - knee)
            }
            return q
        }
        return g.mesh(name: "Temperature Tower")
    }

    /// A hollow-printing prism with 90° corners and a sharp 80° nose.
    static func pressureAdvanceTower(bands: Int) -> Mesh {
        let outline: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(40, 0), SIMD2(55, 12.5), SIMD2(40, 25), SIMD2(0, 25)]
        return bandedPrism(outline, bands: bands, band: Float(towerBand), name: "Pressure Advance Tower")
    }

    /// A long stadium: straight runs let the head reach the commanded speed.
    static func maxFlowTower(bands: Int) -> Mesh {
        let r: Float = 12, straight: Float = 66, n = 16
        var outline: [SIMD2<Float>] = []
        for i in 0...n {
            let a = -Float.pi / 2 + Float.pi * Float(i) / Float(n)
            outline.append(SIMD2(straight / 2 + r * cos(a), r * sin(a)))
        }
        for i in 0...n {
            let a = Float.pi / 2 + Float.pi * Float(i) / Float(n)
            outline.append(SIMD2(-straight / 2 + r * cos(a), r * sin(a)))
        }
        return bandedPrism(outline, bands: bands, band: Float(towerBand), name: "Max Flow Tower")
    }

    /// Two 6 mm posts 18 mm apart on a 1 mm base, with a groove on the front of each post per band.
    static func retractionPosts(bands: Int) -> Mesh {
        let B = Float(towerBand), base: Float = 1, groove: Float = 0.5
        var zs: [Float] = [0, base]
        for k in 1..<bands { zs += [Float(k) * B - groove, Float(k) * B] }
        zs.append(Float(bands) * B)
        var g = CellGrid(xs: [0, 5, 11, 29, 35, 40], ys: [0, 3, 3 + groove, 9, 12], zs: zs)
        g.filled = { c in
            if c.z < base { return true }
            let inPost = ((c.x > 5 && c.x < 11) || (c.x > 29 && c.x < 35)) && c.y > 3 && c.y < 9
            guard inPost else { return false }
            if c.y < 3 + groove {
                let above = c.z - floor(c.z / B) * B
                if above > B - groove && c.z < Float(bands - 1) * B + 0.01 { return false }
            }
            return true
        }
        return g.mesh(name: "Retraction Test")
    }

    /// A solid tile with `notches` identification notches on its front edge.
    static func flowTile(notches: Int) -> Mesh {
        let notch: Float = 2, pitch: Float = 4, start: Float = 3
        var xs: [Float] = [0]
        for i in 0..<notches { xs += [start + Float(i) * pitch, start + Float(i) * pitch + notch] }
        xs.append(tileSize)
        var g = CellGrid(xs: xs, ys: [0, notch, tileSize], zs: [0, tileHeight])
        g.filled = { c in
            guard c.y < notch else { return true }
            let u = c.x - start
            guard u > 0, u < Float(notches) * pitch else { return true }
            return u - floor(u / pitch) * pitch > notch
        }
        return g.mesh(name: "Flow Tile")
    }

    /// Extrudes a convex counter-clockwise outline along Z with a V-groove around it at every band boundary.
    static func bandedPrism(_ outline: [SIMD2<Float>], bands: Int, band: Float, name: String) -> Mesh {
        var ring = outline
        if TestParts.signedArea(ring) < 0 { ring.reverse() }
        let inner = inset(ring, by: 0.3)
        let half: Float = 0.4
        var levels: [(z: Float, ring: [SIMD2<Float>])] = [(0, ring)]
        for k in 1..<max(1, bands) {
            let z = Float(k) * band
            levels += [(z - half, ring), (z, inner), (z + half, ring)]
        }
        levels.append((Float(bands) * band, ring))

        let n = ring.count
        var b = SoupBuilder()
        func p(_ l: Int, _ i: Int) -> Vec3 { Vec3(levels[l].ring[i % n].x, levels[l].ring[i % n].y, levels[l].z) }
        for l in 0..<(levels.count - 1) {
            for i in 0..<n { b.quad(p(l, i), p(l, i + 1), p(l + 1, i + 1), p(l + 1, i)) }
        }
        let top = levels.count - 1
        for i in 1..<(n - 1) {
            b.tri(p(0, 0), p(0, i + 1), p(0, i))
            b.tri(p(top, 0), p(top, i), p(top, i + 1))
        }
        return b.mesh(name: name)
    }

    /// Moves every vertex of a convex counter-clockwise polygon inwards so each edge shifts by `d`.
    static func inset(_ ring: [SIMD2<Float>], by d: Float) -> [SIMD2<Float>] {
        let n = ring.count
        func normal(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> SIMD2<Float> {
            let t = simd_normalize(b - a)
            return SIMD2(t.y, -t.x)
        }
        return (0..<n).map { i in
            let prev = ring[(i + n - 1) % n], cur = ring[i], next = ring[(i + 1) % n]
            let n1 = normal(prev, cur), n2 = normal(cur, next)
            let k = max(0.2, 1 + simd_dot(n1, n2))
            return cur - (n1 + n2) * (d / k)
        }
    }
}

/// Builds a watertight mesh from the filled cells of a rectilinear grid. Faces are emitted only
/// between a filled and an empty cell and all of them share the grid's nodes, so the result has no
/// T-junctions. `warp` may move nodes (to shear a cell into a slope) as long as cells stay convex.
struct CellGrid {
    var xs: [Float]
    var ys: [Float]
    var zs: [Float]
    /// Whether the cell with this centre (in unwarped coordinates) is solid.
    var filled: (Vec3) -> Bool = { _ in true }
    var warp: (Vec3) -> Vec3 = { $0 }

    func mesh(name: String) -> Mesh {
        let nx = xs.count - 1, ny = ys.count - 1, nz = zs.count - 1
        guard nx > 0, ny > 0, nz > 0 else { return Mesh(name: name, vertices: [], indices: []) }
        var solid = [Bool](repeating: false, count: nx * ny * nz)
        func at(_ i: Int, _ j: Int, _ k: Int) -> Bool {
            guard i >= 0, j >= 0, k >= 0, i < nx, j < ny, k < nz else { return false }
            return solid[(k * ny + j) * nx + i]
        }
        for k in 0..<nz {
            for j in 0..<ny {
                for i in 0..<nx {
                    let c = Vec3((xs[i] + xs[i + 1]) / 2, (ys[j] + ys[j + 1]) / 2, (zs[k] + zs[k + 1]) / 2)
                    solid[(k * ny + j) * nx + i] = filled(c)
                }
            }
        }
        func node(_ i: Int, _ j: Int, _ k: Int) -> Vec3 { warp(Vec3(xs[i], ys[j], zs[k])) }
        var b = SoupBuilder()
        for k in 0..<nz {
            for j in 0..<ny {
                for i in 0..<nx where at(i, j, k) {
                    if !at(i + 1, j, k) {
                        b.quad(node(i + 1, j, k), node(i + 1, j + 1, k), node(i + 1, j + 1, k + 1), node(i + 1, j, k + 1))
                    }
                    if !at(i - 1, j, k) {
                        b.quad(node(i, j, k), node(i, j, k + 1), node(i, j + 1, k + 1), node(i, j + 1, k))
                    }
                    if !at(i, j + 1, k) {
                        b.quad(node(i, j + 1, k), node(i, j + 1, k + 1), node(i + 1, j + 1, k + 1), node(i + 1, j + 1, k))
                    }
                    if !at(i, j - 1, k) {
                        b.quad(node(i, j, k), node(i + 1, j, k), node(i + 1, j, k + 1), node(i, j, k + 1))
                    }
                    if !at(i, j, k + 1) {
                        b.quad(node(i, j, k + 1), node(i + 1, j, k + 1), node(i + 1, j + 1, k + 1), node(i, j + 1, k + 1))
                    }
                    if !at(i, j, k - 1) {
                        b.quad(node(i, j, k), node(i, j + 1, k), node(i + 1, j + 1, k), node(i + 1, j, k))
                    }
                }
            }
        }
        return b.mesh(name: name)
    }
}
