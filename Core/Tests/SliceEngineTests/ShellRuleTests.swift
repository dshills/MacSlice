import XCTest
import simd
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceEngine

/// Solid fill inside a part that is not a top or a bottom: infill areas too small for a pattern, and
/// the shell behind sloping walls.
final class ShellRuleTests: XCTestCase {
    // MARK: Helpers

    /// Distance from a part's outline to the edge of its fill area with two 0.45 mm walls at 0.2 mm
    /// layers and 15 % overlap: half the outer wall, one wall spacing, half the inner wall, less the overlap.
    static let inset = 0.225 + 0.4071 + 0.225 - 0.0675

    func settings(_ configure: (inout PrintSettings) -> Void = { _ in }) -> PrintSettings {
        var s = ProfileLibrary.defaultSettings
        s.process.adhesionType = .none
        s.process.elephantFootCompensation = 0
        s.process.layerHeight = 0.2
        s.process.firstLayerHeight = 0.2
        s.process.wallCount = 2
        s.process.topLayers = 5
        s.process.bottomLayers = 4
        s.process.lineWidth = 0.45
        s.process.outerWallLineWidth = 0.45
        s.process.firstLayerLineWidth = 0.45
        s.process.infillLineWidth = 0.45
        s.process.infillOverlap = 15
        s.process.infillDensity = 15
        s.process.infillPattern = .grid
        s.process.solidInfillBelowArea = 0
        s.process.ensureVerticalShells = false
        s.filament.flowRatio = 1
        configure(&s)
        return s
    }

    func slice(_ soup: [Vec3], _ s: PrintSettings) throws -> SliceResult {
        var m = ProjectModel(settings: s)
        m.addMesh(Mesh.welded(triangleSoup: soup, name: "part"), name: "part")
        return try SliceEngine.slice(objects: m.objects, settings: m.settings)
    }

    /// A square frustum on the origin: side `base` at the bottom, `top` at `height`.
    static func frustum(base: Double, top: Double, height: Double) -> [Vec3] {
        func ring(_ side: Double, _ z: Double) -> [Vec3] {
            let h = Float(side / 2), zf = Float(z)
            return [Vec3(-h, -h, zf), Vec3(h, -h, zf), Vec3(h, h, zf), Vec3(-h, h, zf)]
        }
        let a = ring(base, 0), b = ring(top, height)
        var soup: [Vec3] = [a[0], a[2], a[1], a[0], a[3], a[2], b[0], b[1], b[2], b[0], b[2], b[3]]
        for i in 0..<4 {
            let j = (i + 1) % 4
            soup += [a[i], a[j], b[j], a[i], b[j], b[i]]
        }
        return soup
    }

    /// Filament (mm) and X range of one feature on one layer.
    func feature(_ f: FeatureType, in layer: SlicedLayer) -> (filament: Double, minX: Double, maxX: Double) {
        var e = 0.0, lo = Double.infinity, hi = -Double.infinity
        var prev = Double(layer.start.x)
        for mv in layer.moves {
            if mv.feature == f, mv.e > 0 {
                e += Double(mv.e)
                lo = Swift.min(lo, Swift.min(prev, Double(mv.x)))
                hi = Swift.max(hi, Swift.max(prev, Double(mv.x)))
            }
            prev = Double(mv.x)
        }
        return (e, lo, hi)
    }

    static func square(_ x: Double, _ y: Double, _ side: Double) -> [Vec2] {
        [Vec2(x, y), Vec2(x + side, y), Vec2(x + side, y + side), Vec2(x, y + side)]
    }

    // MARK: Small infill areas

    /// Pieces are measured one by one, holes taken off; a piece at or under the limit is solid.
    func testSmallAreasAreChosenPieceByPiece() {
        let hole = Array(Self.square(41.5, 1.5, 9).reversed())
        let interior = Region(polygons: [Self.square(0, 0, 8), Self.square(20, 0, 9), Self.square(40, 0, 12), hole])
        // 64 mm², 81 mm² and a 12 mm square with a 9 mm hole: 63 mm².
        XCTAssertEqual(SlicePipeline.smallInfillAreas(interior, below: 70).area(), 64 + 63, accuracy: 0.5)
        XCTAssertEqual(SlicePipeline.smallInfillAreas(interior, below: 62).area(), 0, accuracy: 1e-6)
        XCTAssertEqual(SlicePipeline.smallInfillAreas(interior, below: 100).area(), interior.area(), accuracy: 0.5)
        XCTAssertTrue(SlicePipeline.smallInfillAreas(interior, below: 0).isEmpty, "0 turns the rule off")
    }

    /// Two square columns side by side, 60 mm² and 80 mm² inside their walls. With the limit at
    /// 70 mm² the first is solid all the way up and the second keeps its pattern; with the rule off
    /// both keep it. (PrusaSlicer 2.9.6 does the same with this part, and puts the change between
    /// 69 and 71 mm² when the columns are 66 to 74 mm².)
    func testColumnUnderTheLimitIsSolid() throws {
        let a = 60.0.squareRoot() + 2 * Self.inset, b = 80.0.squareRoot() + 2 * Self.inset
        let soup = GapFillTests.box(0, 0, a, a, z1: 8) + GapFillTests.box(20, 0, 20 + b, b, z1: 8)
        let on = try slice(soup, settings { $0.process.solidInfillBelowArea = 70 })
        let off = try slice(soup, settings())
        XCTAssertEqual(on.layers.count, 40)
        var checked = 0
        // Clear of the four bottom and five top layers, and of the layer under the top shell.
        for i in 8..<30 {
            let walls = feature(.outerWall, in: on.layers[i])
            let mid = (walls.minX + walls.maxX) / 2
            let solid = feature(.solidInfill, in: on.layers[i])
            let sparse = feature(.sparseInfill, in: on.layers[i])
            XCTAssertGreaterThan(solid.filament, 3.5, "layer \(i): the 60 mm² column is solid")
            XCTAssertLessThan(solid.maxX, mid, "layer \(i): solid fill only in the small column")
            XCTAssertGreaterThan(sparse.filament, 0.3, "layer \(i): the 80 mm² column keeps its pattern")
            XCTAssertGreaterThan(sparse.minX, mid, "layer \(i): no pattern in the small column")
            // The solid column holds its area: 60 mm² × 0.2 mm of plastic, give or take the overlap.
            let volume = solid.filament * Cfg(on.settings).filamentArea
            XCTAssertEqual(volume, 60 * 0.2, accuracy: 60 * 0.2 * 0.08, "layer \(i)")

            let plain = feature(.sparseInfill, in: off.layers[i])
            XCTAssertEqual(feature(.solidInfill, in: off.layers[i]).filament, 0, "layer \(i): rule off")
            XCTAssertLessThan(plain.minX, mid)
            XCTAssertGreaterThan(plain.maxX, mid)
            checked += 1
        }
        XCTAssertEqual(checked, 22)
    }

    /// The built-in profiles: PrusaSlicer's default of 70 mm² everywhere except the three Prusa MK3S
    /// presets, which follow Prusa's own profiles and turn the rule off. Vertical shells are on in all.
    func testProfileValues() {
        XCTAssertEqual(ProcessProfile(id: "x", name: "x").solidInfillBelowArea, 70)
        XCTAssertTrue(ProcessProfile(id: "x", name: "x").ensureVerticalShells)
        for p in ProfileLibrary.processes {
            XCTAssertTrue(p.ensureVerticalShells, p.id)
            XCTAssertEqual(p.solidInfillBelowArea, p.id.hasPrefix("mk3s-") ? 0 : 70, p.id)
        }
        XCTAssertEqual(ProfileLibrary.processes.filter { $0.id.hasPrefix("mk3s-") }.count, 3)
    }

    // MARK: Vertical shells

    /// A frustum whose walls move in by 0.1 mm a layer. The four layers above a layer (one fewer than
    /// the top shell) have their walls up to 0.4 mm inside this layer's: that band of the infill is
    /// made solid, all the way round, and holds the band's volume though it is thinner than a
    /// zig-zag row. Without the rule those layers have no solid fill at all.
    func testSlopingWallsGetSolidFillBehindThem() throws {
        let soup = Self.frustum(base: 40, top: 20, height: 20)
        let on = try slice(soup, settings { $0.process.ensureVerticalShells = true })
        let off = try slice(soup, settings())
        XCTAssertEqual(on.layers.count, 100)
        let area = Cfg(on.settings).filamentArea
        for i in stride(from: 20, to: 80, by: 6) {
            let solid = feature(.solidInfill, in: on.layers[i])
            XCTAssertEqual(feature(.solidInfill, in: off.layers[i]).filament, 0, "layer \(i): rule off")
            // Side of the fill area at this layer's mid height, and four layers up.
            let side = 40 - (Double(i) + 0.5) * 0.2 - 2 * Self.inset
            let band = side * side - (side - 0.8) * (side - 0.8)
            // The band is grown by a fifth of a line spacing into the infill, so the two join.
            let grown = side * side - (side - 0.8 - 2 * 0.0855) * (side - 0.8 - 2 * 0.0855)
            let volume = solid.filament * area
            XCTAssertGreaterThan(volume, band * 0.2 * 0.93, "layer \(i): \(volume) mm³ for a band of \(band) mm²")
            XCTAssertLessThan(volume, grown * 0.2 * 1.07, "layer \(i): \(volume) mm³ for a band of \(grown) mm²")
            // The pattern gives way to the band.
            XCTAssertLessThan(feature(.sparseInfill, in: on.layers[i]).filament,
                              feature(.sparseInfill, in: off.layers[i]).filament, "layer \(i)")
        }
    }

    /// Walls that move by 0.02 mm a layer leave a band of 0.08 mm, too thin for a line (the limit is
    /// 0.65 of a line spacing, 0.28 mm): nothing is added. Nor on a box, whose walls do not move.
    func testGentleSlopesAndVerticalWallsAreLeftAlone() throws {
        for soup in [Self.frustum(base: 40, top: 36, height: 20), GapFillTests.box(0, 0, 30, 30, z1: 10)] {
            let on = try slice(soup, settings { $0.process.ensureVerticalShells = true })
            let off = try slice(soup, settings())
            XCTAssertEqual(on.layers.count, off.layers.count)
            for (a, b) in zip(on.layers, off.layers) {
                XCTAssertEqual(a.moves.count, b.moves.count, "layer \(a.index)")
                for f in [FeatureType.solidInfill, .sparseInfill, .bridge, .topSurface] {
                    XCTAssertEqual(feature(f, in: a).filament, feature(f, in: b).filament, accuracy: 1e-6, "layer \(a.index) \(f)")
                }
            }
        }
    }

    /// Short patches of shell inside the part are dropped, long ones and exposed ones are kept.
    ///
    /// The layers above have a notch in their fill area — their wall comes in by 0.8 mm over a
    /// stretch — 2 mm long in one place and 12 mm in another. The long one is filled solid. The short
    /// one is not, as long as the part continues above and below it; where the layer above does not
    /// cover it, it is.
    func testSmallPatchesInsideThePartAreDropped() {
        let s = settings { $0.process.ensureVerticalShells = true }
        let cfg = Cfg(s)
        let full = Region(polygons: [Self.square(0, 0, 40)])
        let short = Region(polygons: [[Vec2(5, 0), Vec2(7, 0), Vec2(7, 0.8), Vec2(5, 0.8)]])
        let long = Region(polygons: [[Vec2(20, 0), Vec2(32, 0), Vec2(32, 0.8), Vec2(20, 0.8)]])
        let notched = full.subtracting(short).subtracting(long)
        var geoms = [LayerGeom](repeating: LayerGeom(inner: full), count: 12)
        for i in 6..<12 { geoms[i].inner = notched }
        let outline = full.offset(Self.inset)
        var cover = [Region](repeating: outline, count: 12)
        let spacing = cfg.spacing(0.45, 0.2)

        let inside = SlicePipeline.verticalShell(layer: 5, common: SlicePipeline.commonFill(geoms, cfg: cfg)[5], cover: cover, interior: full, shell: .empty,
                                                 spacing: spacing)
        XCTAssertGreaterThan(inside.intersection(long).area(), long.area() * 0.9, "the long patch is solid")
        XCTAssertLessThan(inside.intersection(short).area(), 0.01, "the short patch is dropped")
        XCTAssertLessThan(inside.area(), long.area() * 1.5)

        // The layer above stops short of the patch: now it closes the part there and stays.
        cover[6] = outline.subtracting(short.offset(0.5))
        let exposed = SlicePipeline.verticalShell(layer: 5, common: SlicePipeline.commonFill(geoms, cfg: cfg)[5], cover: cover, interior: full, shell: .empty,
                                                  spacing: spacing)
        XCTAssertGreaterThan(exposed.intersection(short).area(), short.area() * 0.9, "the exposed patch is solid")

        // Layers that line up add nothing.
        XCTAssertTrue(SlicePipeline.verticalShell(layer: 1, common: SlicePipeline.commonFill(geoms, cfg: cfg)[1], cover: cover, interior: full, shell: .empty,
                                                  spacing: spacing).isEmpty)
        // A notch 0.2 mm deep is too thin to fill.
        let shallow = Region(polygons: [[Vec2(20, 0), Vec2(32, 0), Vec2(32, 0.2), Vec2(20, 0.2)]])
        for i in 6..<12 { geoms[i].inner = full.subtracting(shallow) }
        XCTAssertTrue(SlicePipeline.verticalShell(layer: 5, common: SlicePipeline.commonFill(geoms, cfg: cfg)[5], cover: cover, interior: full, shell: .empty,
                                                  spacing: spacing).isEmpty)
    }

    /// The fill area a layer shares with its neighbours is the same whether the window of layers is
    /// intersected one by one or put together from the block-wise runs, at every layer of a part
    /// whose fill area changes with height — the first and last layers, where the window is cut
    /// short, included — and for shells of other thicknesses.
    func testCommonFillMatchesTheWindowTakenLayerByLayer() {
        var geoms: [LayerGeom] = []
        for i in 0..<23 {
            // A square that shrinks, shifts and has a notch on some layers.
            var r = Region(polygons: [Self.square(Double(i) * 0.3, Double(i % 5) * 0.4, 30 - Double(i) * 0.5)])
            if i % 7 == 3 { r = r.subtracting(Region(polygons: [Self.square(10, 5, 4)])) }
            geoms.append(LayerGeom(inner: r))
        }
        for (top, bottom) in [(5, 4), (1, 1), (3, 0), (0, 6), (9, 9), (30, 30)] {
            let cfg = Cfg(settings { $0.process.topLayers = top; $0.process.bottomLayers = bottom })
            let common = SlicePipeline.commonFill(geoms, cfg: cfg)
            XCTAssertEqual(common.count, geoms.count)
            for i in geoms.indices {
                var slow = geoms[i].inner
                for k in Swift.max(0, i - Swift.max(0, bottom - 1))...Swift.min(geoms.count - 1, i + Swift.max(0, top - 1)) {
                    slow = slow.intersection(geoms[k].inner)
                }
                // (Path arithmetic is in single precision: the two agree to a thousandth of a mm².)
                XCTAssertEqual(common[i].area(), slow.area(), accuracy: 1e-3, "layer \(i), shells \(top)/\(bottom)")
                XCTAssertLessThan(common[i].subtracting(slow).area() + slow.subtracting(common[i]).area(), 1e-3,
                                  "layer \(i), shells \(top)/\(bottom)")
            }
        }
        XCTAssertTrue(SlicePipeline.commonFill([], cfg: Cfg(settings())).isEmpty)
    }

    // MARK: Islands

    /// Nearest-first alone strands an island it walks away from; the tour goes back for it while it
    /// is still close. A grid is walked in a snake, whatever corner the nozzle starts near.
    func testIslandTourDoesNotStrandIslands() {
        let row = [Vec2(0, 0), Vec2(10, 0), Vec2(20, 0), Vec2(30, 0)]
        // From x = 12 the nearest is 10, then 20 and 30, leaving 0 for a 30 mm trip back: 52 mm.
        XCTAssertEqual(ToolPlanner.islandOrder(row, from: Vec2(12, 0)), [1, 0, 2, 3])
        XCTAssertEqual(ToolPlanner.islandOrder(row, from: Vec2(-5, 0)), [0, 1, 2, 3])
        XCTAssertEqual(ToolPlanner.islandOrder([], from: Vec2(0, 0)), [])
        XCTAssertEqual(ToolPlanner.islandOrder([Vec2(3, 3)], from: Vec2(0, 0)), [0])

        var grid: [Vec2] = []
        for i in 0..<5 { for j in 0..<5 { grid.append(Vec2(Double(i) * 15, Double(j) * 15)) } }
        for start in [Vec2(-3, -2), Vec2(62, 61), Vec2(31, 29), Vec2(-4, 33), Vec2(14, 61)] {
            let order = ToolPlanner.islandOrder(grid, from: start)
            XCTAssertEqual(Set(order).count, 25)
            var length = 0.0
            for k in 1..<order.count { length += dist(grid[order[k - 1]], grid[order[k]]) }
            // 24 steps of 15 mm is the shortest there is; allow two diagonal steps.
            XCTAssertLessThan(length, 24 * 15 + 2 * 6.3, "from \(start): \(order)")
        }
    }

    /// Nine pillars on one plate: each is printed whole before the next (walls, infill and all), so a
    /// layer enters every pillar once and retracts once per pillar, and the way round the plate is
    /// not much longer than the eight steps between neighbours.
    func testEachPillarIsEnteredOncePerLayer() throws {
        var soup: [Vec3] = []
        var centres: [SIMD2<Double>] = []
        for i in 0..<3 {
            for j in 0..<3 {
                let c = SIMD2(Double(i) * 15, Double(j) * 15)
                centres.append(c)
                var ring: [SIMD2<Double>] = []
                for k in 0..<32 {
                    let a = Double(k) / 32 * 2 * .pi
                    ring.append(c + SIMD2(4 * cos(a), 4 * sin(a)))
                }
                soup += GapFillTests.prism(ring, z0: 0, z1: 6)
            }
        }
        for pattern in [InfillPattern.gyroid, .concentric] {
            let r = try slice(soup, settings { $0.process.infillPattern = pattern })
            XCTAssertEqual(r.layers.count, 30)
            // Where the plate was put on the bed: the centre of all outer walls.
            var lo = SIMD2<Double>(.infinity, .infinity), hi = -lo
            for mv in r.layers[10].moves where mv.feature == .outerWall {
                lo = simd_min(lo, SIMD2(Double(mv.x), Double(mv.y)))
                hi = simd_max(hi, SIMD2(Double(mv.x), Double(mv.y)))
            }
            let shift = (lo + hi) / 2 - SIMD2(15, 15)
            func pillar(_ mv: ToolMove) -> Int {
                let p = SIMD2(Double(mv.x), Double(mv.y)) - shift
                return centres.indices.min { simd_distance_squared(centres[$0], p) < simd_distance_squared(centres[$1], p) }!
            }
            for layer in r.layers {
                var visits: [Int] = []
                var retractions = 0
                var between = 0.0
                var pending = 0.0
                var prev = SIMD2(Double(layer.start.x), Double(layer.start.y))
                for mv in layer.moves {
                    let p = SIMD2(Double(mv.x), Double(mv.y))
                    if mv.feature == .retract { retractions += 1 }
                    if mv.e > 0, mv.feature != .unretract {
                        let k = pillar(mv)
                        if visits.last != k {
                            // The way from the last pillar to this one (not the way to the first).
                            if !visits.isEmpty { between += pending }
                            visits.append(k)
                        }
                        pending = 0
                    } else if mv.feature == .travel {
                        pending += simd_distance(prev, p)
                    }
                    prev = p
                }
                XCTAssertEqual(visits.count, 9, "\(pattern) layer \(layer.index): pillars in the order \(visits)")
                XCTAssertEqual(Set(visits).count, 9, "\(pattern) layer \(layer.index)")
                XCTAssertLessThanOrEqual(retractions, 9, "\(pattern) layer \(layer.index)")
                // Eight steps of 15 mm between neighbours, less the pillars' own width, plus slack for
                // where a pillar is left and the next one entered.
                XCTAssertLessThan(between, 8 * 15 * 1.35, "\(pattern) layer \(layer.index)")
            }
        }
    }
}
