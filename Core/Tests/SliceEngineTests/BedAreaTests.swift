import XCTest
import simd
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceEngine

/// Parts of the bed a printer cannot print on: what the slicer places itself keeps clear of them,
/// what the user placed gets a warning.
final class BedAreaTests: XCTestCase {
    private let p1sCorner = BedRect(x: 0, y: 0, width: 18, depth: 28)
    private let cornerText = "a part of the bed this printer cannot print on (X0–18 Y0–28 mm)"

    // MARK: Helpers

    private func settings(_ printer: String, configure: (inout PrintSettings) -> Void = { _ in }) throws -> PrintSettings {
        var s = PrintSettings(printer: try XCTUnwrap(ProfileLibrary.printer(id: printer)),
                              filament: try XCTUnwrap(ProfileLibrary.filament(id: "pla")),
                              process: try XCTUnwrap(ProfileLibrary.process(id: "std-020")))
        configure(&s)
        return s
    }

    /// A box with its footprint's front-left corner at (`x`, `y`), resting on the bed.
    private func box(_ name: String = "cube", x: Float, y: Float, size: Vec3 = Vec3(20, 20, 2)) -> SceneObject {
        SceneObject(name: name, mesh: Primitives.box(size: size),
                    position: Vec3(x + size.x / 2, y + size.y / 2, size.z / 2))
    }

    private func slice(_ objects: [SceneObject], _ s: PrintSettings) throws -> SliceResult {
        try SliceEngine.slice(objects: objects, settings: s)
    }

    private func areaWarnings(_ r: SliceResult) -> [String] {
        r.warnings.filter { $0.contains("cannot print on") }
    }

    /// Features with an extrusion whose line reaches into one of the printer's unprintable areas.
    private func featuresInAreas(_ r: SliceResult, only: Set<FeatureType>? = nil) -> Set<FeatureType> {
        let areas = r.settings.printer.unprintableRects
        var found: Set<FeatureType> = []
        for layer in r.layers {
            var prev = Vec2(Double(layer.start.x), Double(layer.start.y))
            for m in layer.moves {
                let next = Vec2(Double(m.x), Double(m.y))
                defer { prev = next }
                guard m.e > 0, m.feature.isExtrusion, only?.contains(m.feature) ?? true, prev != next else { continue }
                // The edge of the line, less a hair for rounding to Float.
                let grow = Swift.max(0, Double(m.width) / 2 - 0.06)
                if areas.contains(where: { $0.grown(by: grow).crosses(prev, next) }) { found.insert(m.feature) }
            }
        }
        return found
    }

    private func filament(_ r: SliceResult, _ f: FeatureType) -> Double { r.stats.perFeature[f]?.filamentLength ?? 0 }

    // MARK: Models

    func testCubeInTheP1SCornerWarnsAndOneBesideItDoesNot() throws {
        let s = try settings("bambu-p1s")
        XCTAssertEqual(s.printer.unprintableRects, [p1sCorner])

        // Standing on the corner area.
        let on = try slice([box(x: 4, y: 20)], s)
        XCTAssertEqual(areaWarnings(on), ["“cube” stands on \(cornerText)."])
        XCTAssertTrue(featuresInAreas(on).contains(.outerWall), "the part is printed where it was put")

        // Beside it: nothing to report, and nothing printed in the area.
        let beside = try slice([box(x: 30, y: 4)], s)
        XCTAssertEqual(areaWarnings(beside), [])
        XCTAssertEqual(featuresInAreas(beside), [])
        XCTAssertEqual(beside.warnings, [])

        // Touching its edge is not standing on it.
        let touching = try slice([box(x: 18, y: 0.5)], s)
        XCTAssertEqual(areaWarnings(touching), [])
        XCTAssertEqual(featuresInAreas(touching), [])

        // Two objects: the warning names the one that is in the way.
        let two = try slice([box("left", x: 2, y: 2), box("right", x: 120, y: 120)], s)
        XCTAssertEqual(areaWarnings(two), ["“left” stands on \(cornerText)."])

        // The same cube on a printer without areas: no such warning anywhere.
        let a1 = try slice([box(x: 4, y: 20)], try settings("bambu-a1"))
        XCTAssertEqual(a1.warnings, [])
    }

    func testFootprintNotBoundingBoxDecides() throws {
        let s = try settings("bambu-p1s")
        // A 40 mm square turned 45°: its bounding box covers part of the corner area, the square does not.
        var diamond = box("diamond", x: 20, y: 30, size: Vec3(40, 40, 2))
        diamond.rotation = simd_quatf(angle: .pi / 4, axis: Vec3(0, 0, 1))
        let b = diamond.worldBounds()
        XCTAssertTrue(p1sCorner.overlaps(minX: Double(b.min.x), minY: Double(b.min.y), maxX: Double(b.max.x), maxY: Double(b.max.y)))
        XCTAssertNil(diamond.firstAreaUnderFootprint([p1sCorner]))
        let r = try slice([diamond], s)
        XCTAssertEqual(areaWarnings(r), [])
        XCTAssertEqual(featuresInAreas(r), [])
        // Moved until its tip is in the area: reported.
        diamond.position.x -= 14
        diamond.position.y -= 16
        XCTAssertEqual(diamond.firstAreaUnderFootprint([p1sCorner]), p1sCorner)
        XCTAssertEqual(areaWarnings(try slice([diamond], s)), ["“diamond” stands on \(cornerText)."])

        // A helper volume is never printed and never counts.
        var model = ProjectModel(settings: s)
        var helper = box("blocker", x: 2, y: 2)
        helper.role = .supportBlocker
        model.objects = [helper, box(x: 2, y: 2), box("far", x: 100, y: 100)]
        XCTAssertNil(model.unprintableArea(under: model.objects[0]))
        XCTAssertEqual(model.unprintableArea(under: model.objects[1]), p1sCorner)
        XCTAssertNil(model.unprintableArea(under: model.objects[2]))
    }

    // MARK: Skirt, brim, raft, supports

    func testSkirtIsLeftOutWhereItWouldCrossAnArea() throws {
        let s = try settings("bambu-p1s")
        XCTAssertEqual(s.process.adhesionType, .skirt)
        // 2 mm to the right of the area: the skirt, 3 mm out, would run through it.
        let near = try slice([box(x: 20, y: 4)], s)
        XCTAssertEqual(areaWarnings(near), [])
        XCTAssertEqual(featuresInAreas(near), [])
        let far = try slice([box(x: 120, y: 120)], s)
        XCTAssertGreaterThan(filament(near, .skirtBrim), filament(far, .skirtBrim) * 0.5, "most of the skirt is still printed")
        XCTAssertLessThan(filament(near, .skirtBrim), filament(far, .skirtBrim) * 0.95, "the stretch through the area is not")
        // The model itself is untouched.
        XCTAssertEqual(filament(near, .outerWall), filament(far, .outerWall), accuracy: 0.01)
    }

    func testClippingASkirtLoop() {
        let area = BedRect(x: 0, y: 0, width: 18, depth: 28)
        // A loop clear of the area comes back whole.
        let clear: [Vec2] = [Vec2(30, 5), Vec2(60, 5), Vec2(60, 35), Vec2(30, 35)]
        let same = BedAreaCheck.clipSkirt(clear, width: 0.45, areas: [area])
        XCTAssertEqual(same.count, 1)
        XCTAssertTrue(same[0].closed)
        XCTAssertEqual(same[0].pts, clear)
        // A loop through it comes back as one open piece that stays out, line width included.
        let through: [Vec2] = [Vec2(10, 5), Vec2(60, 5), Vec2(60, 35), Vec2(10, 35)]
        let cut = BedAreaCheck.clipSkirt(through, width: 0.45, areas: [area])
        XCTAssertEqual(cut.count, 1)
        XCTAssertFalse(cut[0].closed)
        let keepOut = area.grown(by: 0.45 / 2)
        for i in 1..<cut[0].pts.count {
            XCTAssertFalse(keepOut.crosses(cut[0].pts[i - 1], cut[0].pts[i]), "\(cut[0].pts[i - 1]) → \(cut[0].pts[i])")
        }
        var length = 0.0
        for i in 1..<cut[0].pts.count { length += simd_distance(cut[0].pts[i - 1], cut[0].pts[i]) }
        // 160 mm of loop, less the 8.3 mm along the front and 23.3 mm up the left side that lie in the area.
        XCTAssertEqual(length, 160 - (18 + 0.325 - 10) - (28 + 0.325 - 5), accuracy: 0.05)
        // A loop wholly inside an area disappears.
        let inside: [Vec2] = [Vec2(2, 2), Vec2(10, 2), Vec2(10, 10), Vec2(2, 10)]
        XCTAssertTrue(BedAreaCheck.clipSkirt(inside, width: 0.45, areas: [area]).isEmpty)
    }

    func testBrimReachingIntoAnAreaWarns() throws {
        let s = try settings("bambu-p1s") { $0.process.adhesionType = .brim; $0.process.brimWidth = 5 }
        let near = try slice([box(x: 20, y: 4)], s)
        XCTAssertEqual(areaWarnings(near), ["The brim of “cube” reaches into \(cornerText)."])
        XCTAssertEqual(featuresInAreas(near), [.skirtBrim], "the brim is the user's choice: it is printed and reported")
        // Far enough away: nothing.
        let far = try slice([box(x: 30, y: 4)], s)
        XCTAssertEqual(areaWarnings(far), [])
        // A part that stands on the area is reported once, not again for its brim.
        let on = try slice([box(x: 4, y: 20)], s)
        XCTAssertEqual(areaWarnings(on), ["“cube” stands on \(cornerText)."])
    }

    func testRaftReachingIntoAnAreaWarns() throws {
        let s = try settings("bambu-p1s") {
            $0.process.adhesionType = .none
            $0.process.raftLayers = 2
            $0.process.raftMargin = 4
        }
        let near = try slice([box(x: 20, y: 4)], s)
        XCTAssertEqual(areaWarnings(near), ["The raft under “cube” reaches into \(cornerText)."])
        let far = try slice([box(x: 30, y: 4)], s)
        XCTAssertEqual(areaWarnings(far), [])
        XCTAssertEqual(featuresInAreas(far), [])
    }

    func testSupportsReachingIntoAnAreaWarn() throws {
        let s = try settings("bambu-p1s") { $0.process.adhesionType = .none }
        let cfg = Cfg(s)
        func line(_ a: Vec2, _ b: Vec2, _ feature: FeatureType) -> ExtPath {
            ExtPath(pts: [a, b], closed: false, feature: feature, width: 0.45, height: 0.2, ePerMM: 0.03, speed: 40)
        }
        var first = LayerPlan(index: 0, z: 0.2, height: 0.2)
        first.support = [PathGroup(paths: [line(Vec2(10, 40), Vec2(40, 40), .support)], ordered: false)]
        var second = LayerPlan(index: 1, z: 0.4, height: 0.2)
        second.support = [PathGroup(paths: [line(Vec2(10, 20), Vec2(40, 20), .support)], ordered: false)]
        let arch = (name: "arch", bounds: BoundingBox(min: Vec3(19, 4, 0), max: Vec3(60, 44, 20)))
        let other = (name: "far", bounds: BoundingBox(min: Vec3(150, 150, 0), max: Vec3(170, 170, 20)))
        XCTAssertEqual(BedAreaCheck.growthWarnings(plans: [first], raftLayers: 0, models: [arch, other], modelHits: [], cfg: cfg), [])
        XCTAssertEqual(BedAreaCheck.growthWarnings(plans: [first, second], raftLayers: 0, models: [arch, other], modelHits: [], cfg: cfg),
                       ["Supports for “arch” reach into \(cornerText)."])
        // Already reported as standing on the area: not reported again for its supports.
        XCTAssertEqual(BedAreaCheck.growthWarnings(plans: [first, second], raftLayers: 0, models: [arch, other],
                                                   modelHits: [(model: 0, area: p1sCorner)], cfg: cfg), [])
        // The same path in a raft layer is the raft.
        XCTAssertEqual(BedAreaCheck.growthWarnings(plans: [second], raftLayers: 1, models: [arch, other], modelHits: [], cfg: cfg),
                       ["The raft under “arch” reaches into \(cornerText)."])
        // No areas, no work.
        let free = Cfg(try settings("bambu-a1"))
        XCTAssertEqual(BedAreaCheck.growthWarnings(plans: [first, second], raftLayers: 0, models: [arch], modelHits: [], cfg: free), [])
    }

    /// An overhang whose supports stand in the corner: the part hangs over the area, so it is the
    /// part that is reported, once.
    func testSupportedOverhangOverAnAreaIsReportedOnce() throws {
        let s = try settings("bambu-p1s") { $0.process.supportEnabled = true; $0.process.adhesionType = .none }
        var model = ProjectModel(settings: s)
        model.addMesh(try XCTUnwrap(Primitives.make(id: "overhang-test")), name: "overhang")
        let b = model.objects[0].worldBounds()
        model.objects[0].position.x -= b.min.x - 1
        model.objects[0].position.y -= b.min.y - 1
        let r = try slice(model.objects, s)
        XCTAssertEqual(areaWarnings(r), ["“overhang” stands on \(cornerText)."])
    }

    // MARK: Wipe tower

    private func twoColour(_ printer: String, configure: (inout PrintSettings) -> Void = { _ in }) throws -> ProjectModel {
        var s = try settings(printer)
        s.extraFilaments = [try XCTUnwrap(ProfileLibrary.filament(id: "petg"))]
        configure(&s)
        var model = ProjectModel(settings: s)
        model.addMesh(Primitives.box(size: Vec3(20, 20, 1.2)), name: "a")
        model.addMesh(Primitives.box(size: Vec3(20, 20, 1.2)), name: "b")
        model.arrangeAll()
        model.objects[1].extruder = 1
        return model
    }

    func testWipeTowerIsMovedOffAnArea() throws {
        let model = try twoColour("bambu-p1s") { $0.process.wipeTowerX = 4; $0.process.wipeTowerY = 6 }
        let r = try slice(model.objects, model.settings)
        XCTAssertGreaterThan(filament(r, .wipeTower), 0)
        XCTAssertEqual(featuresInAreas(r), [])
        let moved = areaWarnings(r)
        XCTAssertEqual(moved.count, 1, "\(r.warnings)")
        XCTAssertTrue(moved[0].hasPrefix("The wipe tower at X4 Y6 would stand on \(cornerText), so it was moved to X"), moved[0])
        // It went to the nearest clear spot: just right of the area, not across the bed.
        var lo = Vec2(.infinity, .infinity)
        for layer in r.layers {
            for m in layer.moves where m.feature == .wipeTower && m.e > 0 {
                lo = Vec2(Swift.min(lo.x, Double(m.x)), Swift.min(lo.y, Double(m.y)))
            }
        }
        XCTAssertGreaterThan(lo.x, 18)
        XCTAssertLessThan(lo.x, 26)
        XCTAssertLessThan(lo.y, 12)

        // Where it does not touch an area it stays where it was put, without a word.
        let free = try twoColour("bambu-p1s")
        let kept = try slice(free.objects, free.settings)
        XCTAssertEqual(areaWarnings(kept), [])
        XCTAssertFalse(kept.warnings.contains { $0.contains("wipe tower") }, "\(kept.warnings)")
    }

    /// Every printer preset, two filaments: the skirt, the wipe tower and the purge line stay out of
    /// the printer's unprintable areas, with the tower where the process puts it and with the tower
    /// put on each area in turn.
    func testNothingTheSlicerPlacesTouchesAnAreaOnAnyPrinter() throws {
        var slices = 0, withAreas = 0
        for printer in ProfileLibrary.printers {
            var positions: [Vec2?] = [nil]
            positions += printer.unprintableRects.map { Vec2($0.minX + 1, $0.minY + 1) }
            if !printer.unprintableRects.isEmpty { withAreas += 1 }
            for position in positions {
                let model = try twoColour(printer.id) {
                    if let position {
                        $0.process.wipeTowerX = position.x
                        $0.process.wipeTowerY = position.y
                    }
                }
                let r = try slice(model.objects, model.settings)
                slices += 1
                let label = "\(printer.id) tower \(position.map { "at \($0.x), \($0.y)" } ?? "default")"
                XCTAssertGreaterThan(filament(r, .wipeTower), 0, label)
                XCTAssertGreaterThan(filament(r, .skirtBrim), 0, label)
                XCTAssertEqual(featuresInAreas(r), [], label)
                XCTAssertEqual(BedAreaCheck.startGCodeWarnings(settings: r.settings, layers: r.layers, stats: r.stats), [], label)
                let about = areaWarnings(r)
                if position == nil {
                    XCTAssertEqual(about, [], label)
                } else {
                    XCTAssertEqual(about.count, 1, "\(label): \(r.warnings)")
                    XCTAssertTrue(about.first?.contains("so it was moved to") ?? false, "\(label): \(about)")
                }
            }
        }
        XCTAssertEqual(slices, 28 + 1 + 1 + 1 + 4 + 2)
        XCTAssertEqual(withAreas, 5)
    }

    // MARK: Start G-code

    func testStartGCodeThatPurgesInAnAreaWarns() throws {
        // The built-in sequence of the P1S purges beside the corner.
        let builtIn = try slice([box(x: 120, y: 120)], try settings("bambu-p1s"))
        XCTAssertEqual(builtIn.warnings, [])

        // A sequence of the user's that purges up the left edge, through the corner.
        let custom = try settings("bambu-p1s") {
            $0.printer.startGCode = "G28\nG90\nM83\nG1 X5 Y5 Z0.3 F3000\nG1 X5 Y60 E6 F1200 ; purge\nG92 E0"
        }
        let r = try slice([box(x: 120, y: 120)], custom)
        XCTAssertEqual(areaWarnings(r).count, 1)
        XCTAssertTrue(areaWarnings(r)[0].hasPrefix("The start G-code prints (its purge line, usually) inside \(cornerText)."), "\(r.warnings)")

        // Travel over the area is fine; so is a retraction.
        let travel = try settings("bambu-p1s") {
            $0.printer.startGCode = "G28\nG90\nM83\nG1 X5 Y5 Z0.3 F3000\nG1 X5 Y60 F6000\nG1 E-1 F1800\nG1 X60 Y60 E4 F1200"
        }
        XCTAssertEqual(areaWarnings(try slice([box(x: 120, y: 120)], travel)), [])

        // Areas added to a printer whose purge line then lies in one. Its G-code origin is the bed
        // centre: the check works in bed coordinates.
        let flash = try settings("flashforge-adventurer-5m") { $0.printer.unprintableAreas = "0,0,110,12" }
        XCTAssertTrue(flash.printer.originAtCenter)
        let shifted = try slice([box(x: 100, y: 100)], flash)
        XCTAssertEqual(areaWarnings(shifted).count, 1, "\(shifted.warnings)")
        XCTAssertTrue(areaWarnings(shifted)[0].contains("X0–110 Y0–12 mm"))
        let elsewhere = try settings("flashforge-adventurer-5m") { $0.printer.unprintableAreas = "150,150,60,60" }
        XCTAssertEqual(areaWarnings(try slice([box(x: 100, y: 100)], elsewhere)), [])
    }

    // MARK: No areas, no difference

    func testAnAreaNothingComesNearChangesNoGCode() throws {
        for id in ["prusa-mk3s", "bambu-a1", "generic-klipper-235"] {
            let plain = try settings(id)
            let withArea = try settings(id) { $0.printer.unprintableAreas = "0,60,6,6" }
            let object = box(x: Float(plain.printer.bedWidth) / 2 - 10, y: Float(plain.printer.bedDepth) / 2 - 10, size: Vec3(20, 20, 3))
            let a = try slice([object], plain), b = try slice([object], withArea)
            XCTAssertEqual(a.warnings, b.warnings, id)
            XCTAssertEqual(GCodeWriter.gcode(for: a), GCodeWriter.gcode(for: b), id)
        }
    }
}
