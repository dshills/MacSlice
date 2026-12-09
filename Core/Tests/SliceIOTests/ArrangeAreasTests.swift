import XCTest
import simd
import SliceKit
import SliceProfiles
@testable import SliceIO

/// Auto-arrange and automatic placement keep objects off the parts of the bed a printer cannot
/// print on, and behave as before on a printer that has none.
final class ArrangeAreasTests: XCTestCase {
    private func model(printer id: String) throws -> ProjectModel {
        var m = ProjectModel(settings: ProfileLibrary.defaultSettings)
        m.settings.printer = try XCTUnwrap(ProfileLibrary.printer(id: id))
        return m
    }

    private func overlap(_ a: BoundingBox, _ b: BoundingBox, gap: Float = 0) -> Bool {
        a.min.x < b.max.x + gap && b.min.x < a.max.x + gap && a.min.y < b.max.y + gap && b.min.y < a.max.y + gap
    }

    /// Checks a finished arrangement: everything on the bed, nothing closer than `spacing` to its
    /// neighbour, nothing closer than half the spacing to an unprintable area.
    private func assertClear(_ m: ProjectModel, spacing: Float = 6, file: StaticString = #filePath, line: UInt = #line) {
        let p = m.settings.printer
        let bounds = m.objects.map { $0.worldBounds() }
        for (i, b) in bounds.enumerated() {
            XCTAssertGreaterThanOrEqual(b.min.x, -0.01, "object \(i)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(b.min.y, -0.01, "object \(i)", file: file, line: line)
            XCTAssertLessThanOrEqual(b.max.x, Float(p.bedWidth) + 0.01, "object \(i)", file: file, line: line)
            XCTAssertLessThanOrEqual(b.max.y, Float(p.bedDepth) + 0.01, "object \(i)", file: file, line: line)
            for area in p.unprintableRects {
                let keepOut = area.grown(by: Double(spacing) / 2 - 0.05)
                XCTAssertFalse(keepOut.overlaps(minX: Double(b.min.x), minY: Double(b.min.y), maxX: Double(b.max.x), maxY: Double(b.max.y),
                                                tolerance: 0),
                               "object \(i) at \(b.min)…\(b.max) is on or too near \(area.label)", file: file, line: line)
            }
            XCTAssertNil(m.unprintableArea(under: m.objects[i]), "object \(i)", file: file, line: line)
        }
        for i in 0..<bounds.count {
            for j in (i + 1)..<bounds.count {
                XCTAssertFalse(overlap(bounds[i], bounds[j], gap: spacing - 0.1), "objects \(i) and \(j) too close", file: file, line: line)
            }
        }
    }

    // MARK: Unchanged where there are no areas

    /// Positions recorded from the build before unprintable areas existed (the arranger of commit
    /// a27fcae, run on this same scene).
    func testArrangeOnThePrusaMK3SIsUnchanged() throws {
        var m = try model(printer: "prusa-mk3s")
        XCTAssertEqual(m.settings.printer.unprintableRects, [])
        for i in 0..<30 {
            m.addMesh(Primitives.box(size: Vec3(Float(12 + (i % 5) * 4), Float(10 + (i % 3) * 6), 5)), name: "o\(i)")
        }
        let addedHead: [(Float, Float)] = [(125, 105), (125, 86), (125, 127), (101, 105), (153, 102), (105, 83), (101, 121), (151, 124),
                                           (151, 77), (95, 137), (125, 64), (85, 83), (125, 149), (153, 146), (69, 111), (107, 61),
                                           (175, 124), (183, 99), (149, 55), (95, 156)]
        for (i, want) in addedHead.enumerated() {
            XCTAssertEqual(m.objects[i].position.x, want.0, accuracy: 0.001, "added \(i)")
            XCTAssertEqual(m.objects[i].position.y, want.1, accuracy: 0.001, "added \(i)")
        }
        XCTAssertTrue(m.arrangeAll())
        let arranged: [(Float, Float)] = [
            (145, 174), (187, 105), (155, 130), (179, 64), (159, 105), (69, 105), (99, 39), (95, 58), (125, 133), (97, 155),
            (73, 58), (153, 58), (67, 143), (93, 80), (125, 105), (195, 124), (67, 80), (97, 133), (191, 86), (159, 83),
            (177, 130), (125, 33), (153, 155), (93, 105), (67, 127), (175, 155), (125, 161), (101, 171), (125, 52), (125, 77),
        ]
        XCTAssertEqual(m.objects.count, arranged.count)
        for (i, want) in arranged.enumerated() {
            XCTAssertEqual(m.objects[i].position.x, want.0, accuracy: 0.001, "arranged \(i)")
            XCTAssertEqual(m.objects[i].position.y, want.1, accuracy: 0.001, "arranged \(i)")
        }

        // A crowd that fills the bed: a 5 × 4 grid, as before.
        var crowd = (0..<20).map { SceneObject(name: "c\($0)", mesh: Primitives.box(size: Vec3(48, 48, 5))) }
        XCTAssertTrue(Arranger.arrange(&crowd, bedWidth: 250, bedDepth: 210, spacing: 2))
        for (i, o) in crowd.enumerated() {
            XCTAssertEqual(o.position.x, Float(25 + (i % 5) * 50), accuracy: 0.001, "crowd \(i)")
            XCTAssertEqual(o.position.y, Float(30 + (i / 5) * 50), accuracy: 0.001, "crowd \(i)")
        }
    }

    func testNoAreasIsTheSameAsNotPassingAny() {
        func scene() -> [SceneObject] {
            (0..<18).map { i in
                var o = SceneObject(name: "o\(i)", mesh: Primitives.box(size: Vec3(Float(20 + i * 3), Float(34 - i), 8)))
                if i % 3 == 1 { o.rotation = simd_quatf(angle: .pi / 5, axis: Vec3(0, 0, 1)) }
                return o
            }
        }
        var a = scene(), b = scene()
        XCTAssertEqual(Arranger.arrange(&a, bedWidth: 256, bedDepth: 256, spacing: 6),
                       Arranger.arrange(&b, bedWidth: 256, bedDepth: 256, spacing: 6, blocked: []))
        XCTAssertEqual(a.map(\.position), b.map(\.position))
    }

    // MARK: The Bambu Lab P1S corner

    func testArrangeLeavesTheP1SCornerEmptyAndUsesTheRest() throws {
        var m = try model(printer: "bambu-p1s")
        let corner = try XCTUnwrap(m.settings.printer.unprintableRects.first)
        XCTAssertEqual(corner, BedRect(x: 0, y: 0, width: 18, depth: 28))
        // Ninety 20 mm tiles at 6 mm spacing: a 256 mm bed holds a hundred, so the corners are needed.
        for i in 0..<90 { m.addMesh(Primitives.box(size: Vec3(20, 20, 4)), name: "tile\(i)") }
        XCTAssertTrue(m.arrangeAll(), "ninety tiles fit beside the corner")
        assertClear(m)
        // The rest of the plate is used: the tiles span it from edge to edge and sit right beside the area.
        let bounds = m.objects.map { $0.worldBounds() }
        XCTAssertLessThan(bounds.map(\.min.x).min() ?? 999, 26)
        XCTAssertLessThan(bounds.map(\.min.y).min() ?? 999, 26)
        XCTAssertGreaterThan(bounds.map(\.max.x).max() ?? 0, 230)
        XCTAssertGreaterThan(bounds.map(\.max.y).max() ?? 0, 230)
        XCTAssertTrue(bounds.contains { $0.min.x < 50 && $0.min.y < 60 }, "the space beside the corner is used")

        // A few small parts go to the middle, as on any printer.
        var few = try model(printer: "bambu-p1s")
        for i in 0..<4 { few.addMesh(Primitives.box(size: Vec3(20, 20, 4)), name: "tile\(i)") }
        XCTAssertTrue(few.arrangeAll())
        assertClear(few)
        for o in few.objects {
            XCTAssertEqual(o.position.x, 128, accuracy: 40)
            XCTAssertEqual(o.position.y, 128, accuracy: 40)
        }
    }

    func testObjectsAreArrangedOutOfTheCornerTheyWerePutIn() throws {
        var m = try model(printer: "bambu-p1s")
        for i in 0..<6 { m.addMesh(Primitives.box(size: Vec3(30, 30, 4)), name: "part\(i)") }
        for i in m.objects.indices { m.objects[i].position = Vec3(15 + Float(i), 15, 2) }
        XCTAssertNotNil(m.unprintableArea(under: m.objects[0]))
        XCTAssertTrue(m.arrangeAll())
        assertClear(m)
    }

    // MARK: Other shapes of area

    func testArrangeKeepsOffTheKobra3Border() throws {
        var m = try model(printer: "anycubic-kobra3")
        XCTAssertEqual(m.settings.printer.unprintableRects.count, 4)
        // The usable plate is 251 mm less the clearance: nine 20 mm tiles a row at 6 mm spacing.
        for i in 0..<81 { m.addMesh(Primitives.box(size: Vec3(20, 20, 4)), name: "tile\(i)") }
        XCTAssertTrue(m.arrangeAll())
        assertClear(m)
        for o in m.objects {
            let b = o.worldBounds()
            XCTAssertGreaterThanOrEqual(b.min.x, 4.9)
            XCTAssertGreaterThanOrEqual(b.min.y, 4.9)
            XCTAssertLessThanOrEqual(b.max.x, 250.1)
            XCTAssertLessThanOrEqual(b.max.y, 250.1)
        }
    }

    func testArrangeKeepsOffBothQidiStrips() throws {
        var m = try model(printer: "qidi-x-plus-4")
        XCTAssertEqual(m.settings.printer.unprintableRects.count, 2)
        for i in 0..<64 { m.addMesh(Primitives.box(size: Vec3(30, 30, 4)), name: "tile\(i)") }
        XCTAssertTrue(m.arrangeAll())
        assertClear(m)
    }

    func testANewObjectIsNotPutOnAnAreaInTheMiddleOfTheBed() throws {
        var m = try model(printer: "generic-marlin-220")
        m.settings.printer.unprintableAreas = "95,95,30,30"
        let id = m.addMesh(Primitives.box(size: Vec3(20, 20, 10)), name: "first")
        let first = try XCTUnwrap(m.object(id))
        XCTAssertNil(m.unprintableArea(under: first))
        assertClear(m)
        // As near the centre as the area allows.
        XCTAssertLessThan(simd_distance(SIMD2(first.position.x, first.position.y), SIMD2<Float>(110, 110)), 30)
        // Copies and further objects keep off it as well.
        let copy = try XCTUnwrap(m.duplicateObject(id))
        XCTAssertNil(m.unprintableArea(under: try XCTUnwrap(m.object(copy))))
        for i in 0..<8 { m.addMesh(Primitives.box(size: Vec3(20, 20, 10)), name: "more\(i)") }
        assertClear(m)
        XCTAssertTrue(m.arrangeAll())
        assertClear(m)
    }

    // MARK: The row layout

    func testRowLayoutStepsOverBlockedAreas() {
        let sizes = [Vec3](repeating: Vec3(48, 48, 5), count: 25)
        let order = Array(0..<25)
        // Free bed: five rows of five, centred.
        let free = Arranger.shelfPack(order: order, sizes: sizes, bedWidth: 256, bedDepth: 256, spacing: 2)
        XCTAssertEqual(free.count, 25)
        XCTAssertEqual(free[0], SIMD2<Float>(28, 28))
        // With the corner blocked the first row starts beside it and holds four.
        let corner = Footprint(BedRect(x: 0, y: 0, width: 18, depth: 28))
        let packed = Arranger.shelfPack(order: order, sizes: sizes, bedWidth: 256, bedDepth: 256, spacing: 2,
                                        blocked: [corner], blockGap: 1)
        XCTAssertEqual(packed.count, 24)
        for (i, c) in packed {
            let f = Footprint(centerX: c.x, centerY: c.y, width: sizes[i].x, depth: sizes[i].y)
            XCTAssertFalse(f.conflicts(with: corner, gap: 0.99), "tile \(i) at \(c)")
            XCTAssertGreaterThanOrEqual(f.minX, -0.01)
            XCTAssertLessThanOrEqual(f.maxX, 256.01)
            XCTAssertLessThanOrEqual(f.maxY, 256.01)
        }
        // A strip across the whole front: the rows start behind it.
        let strip = Footprint(BedRect(x: 0, y: 0, width: 256, depth: 10))
        let behind = Arranger.shelfPack(order: Array(0..<4), sizes: sizes, bedWidth: 256, bedDepth: 256, spacing: 2,
                                        blocked: [strip], blockGap: 3)
        XCTAssertEqual(behind.count, 4)
        for (_, c) in behind { XCTAssertGreaterThanOrEqual(c.y - 24, 12.99) }
    }
}
