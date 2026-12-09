import XCTest
import simd
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceEngine

/// Solid fill: bridge infill on the first solid layer over sparse infill, and rows fitted to the area
/// so that a strip turned on the bed gets the plastic its volume calls for.
final class SolidFillTests: XCTestCase {
    // MARK: Helpers

    func model(_ soup: [Vec3], name: String, configure: (inout PrintSettings) -> Void = { _ in }) -> ProjectModel {
        var settings = ProfileLibrary.defaultSettings
        settings.process.adhesionType = .none
        settings.process.elephantFootCompensation = 0
        settings.process.layerHeight = 0.2
        settings.process.firstLayerHeight = 0.2
        settings.process.wallCount = 2
        settings.process.lineWidth = 0.45
        settings.process.outerWallLineWidth = 0.45
        settings.process.firstLayerLineWidth = 0.45
        settings.process.infillLineWidth = 0.45
        settings.process.infillOverlap = 15
        settings.process.topLayers = 3
        settings.process.bottomLayers = 3
        settings.process.infillDensity = 20
        settings.process.infillPattern = .lines
        settings.filament.flowRatio = 1
        configure(&settings)
        var m = ProjectModel(settings: settings)
        m.addMesh(Mesh.welded(triangleSoup: soup, name: name), name: name)
        return m
    }

    struct Tally {
        /// Filament fed, mm.
        var e = 0.0
        /// Length of the extruding moves, mm.
        var length = 0.0
        /// Sum of the move vectors folded onto a half plane, for the prevailing direction.
        var cos2 = 0.0, sin2 = 0.0
        var maxSpeed = 0.0
        var minFan = 255, maxFan = 0
        /// Prevailing direction of the lines, radians in 0..<π.
        var direction: Double {
            let a = atan2(sin2, cos2) / 2
            return a < 0 ? a + .pi : a
        }
    }

    /// Extrusion of one feature on one layer.
    func tally(_ layer: SlicedLayer, _ feature: FeatureType) -> Tally {
        var t = Tally()
        var prev = SIMD2<Double>(Double(layer.start.x), Double(layer.start.y))
        for m in layer.moves {
            let p = SIMD2<Double>(Double(m.x), Double(m.y))
            defer { prev = p }
            guard m.feature == feature, m.e > 0 else { continue }
            let d = p - prev
            let len = simd_length(d)
            guard len > 1e-6 else { continue }
            t.e += Double(m.e)
            t.length += len
            let a = atan2(d.y, d.x)
            t.cos2 += len * cos(2 * a)
            t.sin2 += len * sin(2 * a)
            t.maxSpeed = Swift.max(t.maxSpeed, Double(m.feedrate))
            t.minFan = Swift.min(t.minFan, Int(m.fan))
            t.maxFan = Swift.max(t.maxFan, Int(m.fan))
        }
        return t
    }

    static func rect(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> Region {
        Region(polygons: [[Vec2(x0, y0), Vec2(x1, y0), Vec2(x1, y1), Vec2(x0, y1)]])
    }

    static func length(_ paths: [[Vec2]]) -> Double {
        var sum = 0.0
        for p in paths where p.count >= 2 {
            for i in 1..<p.count { sum += simd_distance(p[i - 1], p[i]) }
        }
        return sum
    }

    // MARK: Bridge infill

    /// The first solid layer above sparse infill, and only that one, is printed as bridge infill: round
    /// threads a nozzle wide, at bridge speed, laid across the infill lines below.
    func testBridgeInfillOnTheFirstSolidLayerOverSparse() throws {
        let side = 30.0
        let m = model(GapFillTests.box(0, 0, side, side, z1: 6), name: "box")
        let s = m.settings
        let r = try SliceEngine.slice(objects: m.objects, settings: s)
        XCTAssertEqual(r.layers.count, 30)
        let first = r.layers.count - s.process.topLayers

        for layer in r.layers {
            let bridge = tally(layer, .bridge)
            if layer.index == first {
                XCTAssertGreaterThan(bridge.length, 100, "layer \(layer.index) is the first solid layer over the infill")
            } else {
                XCTAssertEqual(bridge.length, 0, accuracy: 1e-9, "layer \(layer.index) has nothing to bridge")
            }
        }
        // The layers below it hold sparse infill, the ones above ordinary solid fill.
        XCTAssertGreaterThan(tally(r.layers[first - 1], .sparseInfill).length, 50)
        XCTAssertEqual(tally(r.layers[first], .solidInfill).length, 0, accuracy: 1e-9, "the whole layer lies on sparse infill")
        XCTAssertEqual(tally(r.layers[first], .sparseInfill).length, 0, accuracy: 1e-9)
        XCTAssertGreaterThan(tally(r.layers[first + 1], .solidInfill).length, 100)
        // The bottom shell rests on solid all the way down: no bridge there (checked above), solid instead.
        XCTAssertGreaterThan(tally(r.layers[1], .solidInfill).length, 100)

        // Volume: threads of the nozzle's diameter, a nozzle width plus the gap apart, over the fill area.
        let w = 0.45, h = 0.2
        let nozzle = s.printer.nozzleDiameter
        let spacing = w - h * (1 - .pi / 4)
        let inset = w / 2 + spacing + w / 2 - s.process.infillOverlap / 100 * w
        let area = (side - 2 * inset) * (side - 2 * inset)
        let filamentArea = Double.pi * s.filament.diameter * s.filament.diameter / 4
        let thread = Double.pi * nozzle * nozzle / 4
        let bridge = tally(r.layers[first], .bridge)
        XCTAssertEqual(bridge.e / bridge.length, thread / filamentArea, accuracy: thread / filamentArea * 0.01, "bridge flow per mm")
        let expected = area * thread / (nozzle + PathBuilder.bridgeInfillGap)
        XCTAssertEqual(bridge.e * filamentArea, expected, accuracy: expected * 0.02, "bridge volume over the fill area")
        // … which is more than an ordinary solid layer puts down.
        let solid = tally(r.layers[first + 1], .solidInfill)
        XCTAssertEqual(solid.e * filamentArea, area * h, accuracy: area * h * 0.02, "ordinary solid layer")
        XCTAssertGreaterThan(bridge.e, solid.e * 1.2)

        // Speed and fan are the bridge's.
        XCTAssertLessThanOrEqual(bridge.maxSpeed, s.process.bridgeSpeed + 1e-3)
        XCTAssertGreaterThanOrEqual(bridge.minFan, Int(Swift.max(s.filament.fanSpeed, s.filament.bridgeFanSpeed)) - 1)

        // The layer below carries one solid line along the wall for the bridge threads to turn on,
        // and the layers below that none.
        let ledge = tally(r.layers[first - 1], .solidInfill)
        let ring = 4 * (side - 2 * inset - spacing)
        XCTAssertEqual(ledge.length, ring, accuracy: ring * 0.02, "ledge under the bridge ends")
        XCTAssertEqual(tally(r.layers[first - 2], .solidInfill).length, 0, accuracy: 1e-9)

        // Direction: across the infill lines of the layer below.
        let below = tally(r.layers[first - 1], .sparseInfill)
        var between = abs(bridge.direction - below.direction)
        if between > .pi / 2 { between = .pi - between }
        XCTAssertEqual(between, .pi / 2, accuracy: 0.2, "bridge lines cross the infill below")
        print(String(format: "bridge infill: layer %d, %.1f mm³ over %.1f mm² (ordinary solid layer %.1f mm³), %.0f° to the infill below",
                     first, bridge.e * filamentArea, area, solid.e * filamentArea, between * 180 / .pi))
    }

    /// With several line directions below, the bridge takes one that crosses them all.
    func testBridgeInfillCrossesAGrid() throws {
        let m = model(GapFillTests.box(0, 0, 30, 30, z1: 6), name: "box") { s in
            s.process.infillPattern = .grid
        }
        let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
        let first = r.layers.count - m.settings.process.topLayers
        let bridge = tally(r.layers[first], .bridge)
        XCTAssertGreaterThan(bridge.length, 100)
        // The grid runs along the two diagonals of the fill angle; the bridge runs between them.
        let base = m.settings.process.infillAngle * .pi / 180
        for k in 0..<2 {
            var between = abs(bridge.direction - (base + Double(k) * .pi / 2)).truncatingRemainder(dividingBy: .pi)
            if between > .pi / 2 { between = .pi - between }
            XCTAssertGreaterThan(between, .pi / 6, "the bridge would run along one set of grid lines")
        }
    }

    /// No sparse infill, no bridge infill: a fully solid part, and one that is all shell.
    func testNoBridgeInfillWithoutSparseInfill() throws {
        let solid = model(GapFillTests.box(0, 0, 30, 30, z1: 6), name: "solid") { s in
            s.process.infillDensity = 100
        }
        let shell = model(GapFillTests.box(0, 0, 30, 30, z1: 1), name: "shell")
        for m in [solid, shell] {
            let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
            for layer in r.layers {
                XCTAssertEqual(tally(layer, .bridge).length, 0, accuracy: 1e-9, "layer \(layer.index)")
            }
            XCTAssertGreaterThan(tally(r.layers[1], .solidInfill).length, 100)
        }
    }

    /// With no infill at all the first solid layer hangs over the hollow from wall to wall. It is
    /// bridge infill as well, laid the short way across, on a ledge line in the layer below.
    func testFirstSolidLayerOverAHollowIsBridged() throws {
        let m = model(GapFillTests.box(0, 0, 30, 20, z1: 6), name: "hollow") { s in
            s.process.infillDensity = 0
        }
        let s = m.settings
        let r = try SliceEngine.slice(objects: m.objects, settings: s)
        XCTAssertEqual(r.layers.count, 30)
        let first = r.layers.count - s.process.topLayers
        for layer in r.layers {
            XCTAssertEqual(tally(layer, .sparseInfill).length, 0, accuracy: 1e-9, "layer \(layer.index): infill at 0 %")
            let bridge = tally(layer, .bridge)
            if layer.index == first {
                XCTAssertGreaterThan(bridge.length, 100, "layer \(layer.index) is the first solid layer over the hollow")
            } else {
                XCTAssertEqual(bridge.length, 0, accuracy: 1e-9, "layer \(layer.index) has nothing to bridge")
            }
        }
        let bridge = tally(r.layers[first], .bridge)
        XCTAssertEqual(tally(r.layers[first], .solidInfill).length, 0, accuracy: 1e-9, "the whole layer hangs over the hollow")
        XCTAssertGreaterThan(tally(r.layers[first + 1], .solidInfill).length, 100)
        XCTAssertEqual(tally(r.layers[first - 2], .solidInfill).length, 0, accuracy: 1e-9, "the hollow stays empty")

        // Bridge threads, bridge speed, bridge fan.
        let nozzle = s.printer.nozzleDiameter
        let filamentArea = Double.pi * s.filament.diameter * s.filament.diameter / 4
        let thread = Double.pi * nozzle * nozzle / 4
        XCTAssertEqual(bridge.e / bridge.length, thread / filamentArea, accuracy: thread / filamentArea * 0.01, "bridge flow per mm")
        XCTAssertLessThanOrEqual(bridge.maxSpeed, s.process.bridgeSpeed + 1e-3)
        XCTAssertGreaterThanOrEqual(bridge.minFan, Int(Swift.max(s.filament.fanSpeed, s.filament.bridgeFanSpeed)) - 1)

        // The threads run the short way (along Y) and reach from wall to wall.
        XCTAssertEqual(bridge.direction, .pi / 2, accuracy: 0.1, "the bridge runs the long way across the hollow")
        var wallLo = SIMD2<Double>(.infinity, .infinity), wallHi = -wallLo
        var lo = wallLo, hi = wallHi
        var prev = SIMD2<Double>(Double(r.layers[first].start.x), Double(r.layers[first].start.y))
        for mv in r.layers[first].moves {
            let p = SIMD2<Double>(Double(mv.x), Double(mv.y))
            if mv.feature == .innerWall, mv.e > 0 {
                wallLo = simd_min(wallLo, p)
                wallHi = simd_max(wallHi, p)
            }
            if mv.feature == .bridge, mv.e > 0 {
                lo = simd_min(lo, simd_min(p, prev))
                hi = simd_max(hi, simd_max(p, prev))
            }
            prev = p
        }
        // Centre line of the innermost wall to the ends of the threads: under one line width.
        XCTAssertLessThan(lo.y - wallLo.y, 0.45)
        XCTAssertLessThan(wallHi.y - hi.y, 0.45)
        XCTAssertLessThan(lo.x - wallLo.x, 0.9)
        XCTAssertLessThan(wallHi.x - hi.x, 0.9)
        XCTAssertGreaterThan(lo.y, wallLo.y, "bridge threads on top of the wall")

        // The layer below carries the solid line along the wall that the thread ends rest on.
        let ledge = tally(r.layers[first - 1], .solidInfill)
        let w = 0.45, spacing = w - 0.2 * (1 - .pi / 4)
        let inset = w / 2 + spacing + w / 2 - s.process.infillOverlap / 100 * w
        let ring = 2 * (30 - 2 * inset - spacing) + 2 * (20 - 2 * inset - spacing)
        XCTAssertEqual(ledge.length, ring, accuracy: ring * 0.02, "ledge under the bridge ends")
    }

    /// Only the solid fill that lies over sparse infill becomes bridge infill, with a few lines' hold on
    /// the solid beside it. What rests on solid stays solid fill, and so does a visible top surface.
    func testBridgeInfillCoversOnlyTheSparseArea() {
        let cfg = Cfg(model(GapFillTests.box(0, 0, 10, 10, z1: 2), name: "any").settings)
        let w = cfg.wallWidths(layer: 1).infill

        var below = LayerSurfaces()
        below.sparse = Self.rect(0, 0, 20, 20)
        below.solid = Self.rect(20, 0, 40, 20)
        var above = LayerSurfaces()
        above.solid = Self.rect(0, 0, 40, 20)
        above.top = Self.rect(0, 20, 40, 30)

        let bridge = SlicePipeline.bridgeOverInfill(layer: 1, surfaces: [below, above], cfg: cfg)
        XCTAssertFalse(bridge.isEmpty)
        let corners = bridge.polygons(minArea: 0.01).flatMap { $0 }
        XCTAssertEqual(corners.map(\.x).min() ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(corners.map(\.x).max() ?? -1, 20 + 3 * w, accuracy: 0.05, "the bridge holds on to three lines of solid")
        XCTAssertEqual(corners.map(\.y).max() ?? -1, 20, accuracy: 0.01, "the top surface is left alone")
        XCTAssertEqual(bridge.area(), 20 * (20 + 3 * w), accuracy: 0.5)
        let rest = above.solid.subtracting(bridge)
        XCTAssertEqual(rest.area(), 20 * (20 - 3 * w), accuracy: 0.5, "what rests on solid stays solid fill")

        // Nothing below the first layer.
        XCTAssertTrue(SlicePipeline.bridgeOverInfill(layer: 0, surfaces: [below, above], cfg: cfg).isEmpty)

        // Solid all the way under it: nothing to bridge.
        var solidBelow = LayerSurfaces()
        solidBelow.solid = Self.rect(0, 0, 40, 20)
        XCTAssertTrue(SlicePipeline.bridgeOverInfill(layer: 1, surfaces: [solidBelow, above], cfg: cfg).isEmpty)

        // A strip of infill narrower than three lines is spanned by the solid on either side.
        var narrow = LayerSurfaces()
        narrow.sparse = Self.rect(10, 0, 10 + 2 * w, 20)
        XCTAssertTrue(SlicePipeline.bridgeOverInfill(layer: 1, surfaces: [narrow, above], cfg: cfg).isEmpty)

        // Infill inside a modifier volume counts like any other, unless it is solid.
        var zoned = LayerSurfaces()
        zoned.zones = [FillZone(region: Self.rect(0, 0, 20, 20), density: 30, pattern: .grid)]
        XCTAssertEqual(SlicePipeline.bridgeOverInfill(layer: 1, surfaces: [zoned, above], cfg: cfg).area(),
                       20 * (20 + 3 * w), accuracy: 0.5)
        zoned.zones = [FillZone(region: Self.rect(0, 0, 20, 20), density: 100, pattern: .grid)]
        XCTAssertTrue(SlicePipeline.bridgeOverInfill(layer: 1, surfaces: [zoned, above], cfg: cfg).isEmpty)

        // A sliver of solid left beside the bridge is taken along instead of being left unfilled.
        var almost = LayerSurfaces()
        almost.sparse = Self.rect(0, 0, 40 - 3 * w - 0.3, 20)
        let whole = SlicePipeline.bridgeOverInfill(layer: 1, surfaces: [almost, above], cfg: cfg)
        XCTAssertEqual(whole.area(), 40 * 20, accuracy: 0.5)
    }

    // MARK: Fitted rows

    /// Rows fitted to a strip: a whole number of them spans it exactly, at a spacing no more than a
    /// fifth off the nominal one, whichever way the strip is turned.
    func testFittedRowsSpanTheArea() {
        let spacing = 0.407
        for width in [1.05, 1.3, 1.7, 2.2, 2.5, 4.0, 10.0] {
            for degrees in [0.0, 20, 45, 90, 133] {
                let a = degrees * .pi / 180
                func turn(_ x: Double, _ y: Double) -> Vec2 { Vec2(x * cos(a) - y * sin(a), x * sin(a) + y * cos(a)) }
                // Lines along the strip, which is turned by `degrees`.
                let strip = [turn(0, 0), turn(40, 0), turn(40, width), turn(0, width)]
                let fit = Fill.fitRows([strip], angle: a, spacing: spacing)
                XCTAssertEqual(fit.spacing, spacing, accuracy: spacing * 0.2 + 1e-9)
                let rows = (width / fit.spacing).rounded()
                XCTAssertEqual(rows * fit.spacing, width, accuracy: 1e-6, "width \(width) at \(degrees)°: whole rows")

                let lanes = Region(polygons: [strip]).offset(-(fit.spacing / 2 - 0.004)).polygons(minArea: 0.02)
                let lines = Fill.solid(polygons: [strip], lanes: lanes, angle: a, spacing: fit.spacing, phase: fit.phase)
                let cover = Self.length(lines) * fit.spacing / (40 * width)
                XCTAssertEqual(cover, 1, accuracy: 0.015, "width \(width) at \(degrees)°: lines along the strip")
                // The same strip on the shared grid: off by up to half a row.
                let grid = Fill.solid(polygons: [strip], lanes: Region(polygons: [strip]).offset(-spacing / 2).polygons(minArea: 0.02),
                                      angle: a, spacing: spacing)
                XCTAssertLessThanOrEqual(abs(cover - 1), abs(Self.length(grid) * spacing / (40 * width) - 1) + 0.015)
            }
        }
        // Too thin to fit anything: left on the shared grid.
        let thin = [Vec2(0, 0), Vec2(40, 0), Vec2(40, 0.15), Vec2(0, 0.15)]
        let fit = Fill.fitRows([thin], angle: 0, spacing: spacing)
        XCTAssertEqual(fit.spacing, spacing, accuracy: 1e-12)
        // One row and a half: a single row, no more than a fifth wider.
        let one = [Vec2(0, 0), Vec2(40, 0), Vec2(40, 0.6), Vec2(0, 0.6)]
        XCTAssertEqual(Fill.fitRows([one], angle: 0, spacing: spacing).spacing, spacing * 1.2, accuracy: 1e-9)
    }

    /// Rows that cross a narrow strip at a slant are joined along its edges into a zig-zag. Joined by
    /// the shortest way they would all run the same way, with short cuts back across the strip, and
    /// leave a fifth of it unfilled.
    func testSlantedRowsZigZagAcrossAStrip() {
        let spacing = 0.407
        for width in [0.9, 1.3, 2.0] {
            for degrees in [20.0, 25, 35, 60] {
                let strip = [Vec2(0, 0), Vec2(40, 0), Vec2(40, width), Vec2(0, width)]
                let a = degrees * .pi / 180
                let lanes = Region(polygons: [strip]).offset(-spacing / 2).polygons(minArea: 0.02)
                let lines = Fill.solid(polygons: [strip], lanes: lanes, angle: a, spacing: spacing)
                let cover = Self.length(lines) * spacing / (40 * width)
                XCTAssertEqual(cover, 1, accuracy: 0.03, "width \(width), rows at \(degrees)° to the strip")
                for path in lines {
                    for p in path {
                        XCTAssertTrue(p.x > -1e-6 && p.x < 40 + 1e-6 && p.y > -1e-6 && p.y < width + 1e-6, "point \(p) outside")
                    }
                }
            }
        }
    }

    /// A solid strip turned so that every other layer's lines run along it: those layers get the same
    /// plastic as the layers whose lines cross it, and the whole strip the volume of the box.
    func testTurnedStripsConserveVolume() throws {
        var report = ""
        for width in [2.5, 3.0, 4.0, 6.0] {
            for degrees in [0.0, 20, 45] {
                let m = model(InfillAnchorTests.box(length: 40, width: width, height: 5, degrees: degrees), name: "strip") { s in
                    s.process.infillDensity = 100
                }
                let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
                let ratio = r.stats.filamentVolume / (40 * width * 5)
                // Two neighbouring layers in the middle: fill lines at right angles to each other.
                let even = tally(r.layers[10], .solidInfill).e, odd = tally(r.layers[11], .solidInfill).e
                report += String(format: "  %.1f mm at %2.0f°: %.3f, layers %.3f / %.3f mm\n", width, degrees, ratio, even, odd)
                XCTAssertEqual(ratio, 1, accuracy: 0.03, "strip \(width) mm wide at \(degrees)°")
                XCTAssertEqual(even, odd, accuracy: Swift.max(even, odd) * 0.05, "strip \(width) mm wide at \(degrees)°: layer to layer")
            }
        }
        print("solid strips (printed / solid volume, solid fill of two neighbouring layers):\n" + report)
    }

    /// Fitting the rows moves no plastic about on an ordinary surface: every solid layer of a cube holds
    /// the volume of its fill area, to within a percent.
    func testOrdinarySolidLayersKeepTheirVolume() throws {
        let side = 20.0
        let m = model(GapFillTests.box(0, 0, side, side, z1: 4), name: "cube") { s in
            s.process.infillDensity = 100
        }
        let s = m.settings
        let r = try SliceEngine.slice(objects: m.objects, settings: s)
        let w = 0.45, h = 0.2
        let spacing = w - h * (1 - .pi / 4)
        let inset = w / 2 + spacing + w / 2 - s.process.infillOverlap / 100 * w
        let volume = (side - 2 * inset) * (side - 2 * inset) * h
        let filamentArea = Double.pi * s.filament.diameter * s.filament.diameter / 4
        for layer in r.layers {
            let fill = tally(layer, .solidInfill).e + tally(layer, .topSurface).e + tally(layer, .bottomSurface).e
            XCTAssertEqual(fill * filamentArea, volume, accuracy: volume * 0.01, "layer \(layer.index)")
        }
    }
}
