import XCTest
import simd
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceEngine

/// Parts (filament slots, per-object overrides), modifier volumes and support blockers / enforcers.
final class PartsTests: XCTestCase {
    func cubeProject(count: Int = 1) -> ProjectModel {
        var model = ProjectModel(settings: ProfileLibrary.defaultSettings)
        for i in 0..<count { model.addMesh(Primitives.make(id: "cube")!, name: "cube\(i)") }
        if count > 1 { model.arrangeAll() }
        return model
    }

    func filament(_ r: SliceResult, _ f: FeatureType) -> Double { r.stats.perFeature[f]?.filamentLength ?? 0 }

    func testTwoFilamentSlots() throws {
        var model = cubeProject(count: 2)
        model.settings.extraFilaments = [ProfileLibrary.filaments.first { $0.id == "petg" }!]
        model.objects[1].extruder = 1
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let tools = Set(r.layers.flatMap { $0.moves.map(\.tool) })
        XCTAssertEqual(tools, [0, 1])
        XCTAssertEqual(r.stats.filamentLengthByTool.count, 2)
        XCTAssertGreaterThan(r.stats.filamentLengthByTool[0], 500)
        XCTAssertGreaterThan(r.stats.filamentLengthByTool[1], 500)
        // One change per layer at most: the loaded slot always goes first.
        XCTAssertLessThanOrEqual(r.stats.toolChangeCount, r.layers.count)
        XCTAssertGreaterThanOrEqual(r.stats.toolChangeCount, r.layers.count - 1)
        let gcode = GCodeWriter.gcode(for: r)
        XCTAssertTrue(gcode.contains("\nT1\n"))
        XCTAssertTrue(gcode.contains("\nT0"))
        try gcode.write(to: EngineTests.outDir.appendingPathComponent("two-slots.gcode"), atomically: true, encoding: .utf8)
    }

    func testPerObjectOverrides() throws {
        var model = cubeProject(count: 2)
        let base = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        model.objects[1].overrides.infillDensity = 60
        model.objects[1].overrides.wallCount = 5
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        XCTAssertGreaterThan(filament(r, .sparseInfill), filament(base, .sparseInfill) * 1.3)
        XCTAssertGreaterThan(filament(r, .innerWall), filament(base, .innerWall) * 1.3)
        XCTAssertEqual(filament(r, .outerWall), filament(base, .outerWall), accuracy: filament(base, .outerWall) * 0.02)
        // Flow multiplier scales one object's extrusion only.
        var flow = cubeProject(count: 2)
        flow.objects[0].overrides.flowMultiplier = 1.2
        let rf = try SliceEngine.slice(objects: flow.objects, settings: flow.settings)
        XCTAssertEqual(rf.stats.filamentLength, base.stats.filamentLength * 1.1, accuracy: base.stats.filamentLength * 0.02)
    }

    func testModifierVolume() throws {
        var model = cubeProject()
        let base = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        // A 10 mm cube modifier in the middle of the 20 mm cube, 100 % infill inside.
        var mod = SceneObject(name: "mod", mesh: Primitives.make(id: "cube")!.centered(), position: model.objects[0].position)
        mod.scale = Vec3(repeating: 0.5)
        mod.role = .modifier
        mod.overrides.infillDensity = 100
        model.objects.append(mod)
        let solid = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        XCTAssertGreaterThan(filament(solid, .solidInfill), filament(base, .solidInfill) * 1.5)
        XCTAssertEqual(filament(solid, .outerWall), filament(base, .outerWall), accuracy: 1)
        // 50 % gyroid inside the modifier instead.
        model.objects[1].overrides.infillDensity = 50
        model.objects[1].overrides.infillPattern = .gyroid
        let dense = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        XCTAssertGreaterThan(filament(dense, .sparseInfill), filament(base, .sparseInfill) * 1.2)
        // A modifier alone prints nothing.
        XCTAssertThrowsError(try SliceEngine.slice(objects: [model.objects[1]], settings: model.settings))
    }

    func testSupportBlockerAndEnforcer() throws {
        var model = ProjectModel(settings: ProfileLibrary.defaultSettings)
        model.addMesh(Primitives.make(id: "overhang-test")!, name: "overhang")
        model.settings.process.supportEnabled = true
        let full = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        XCTAssertGreaterThan(filament(full, .support), 50)

        // A blocker swallowing the whole model removes every support.
        let b = model.objects[0].worldBounds()
        var blocker = SceneObject(name: "blocker", mesh: Primitives.make(id: "cube")!.centered(),
                                  position: Vec3(b.center.x, b.center.y, b.center.z))
        blocker.scale = Vec3(b.size.x / 20 + 1, b.size.y / 20 + 1, b.size.z / 20 + 1)
        blocker.role = .supportBlocker
        let blocked = try SliceEngine.slice(objects: model.objects + [blocker], settings: model.settings)
        XCTAssertEqual(filament(blocked, .support), 0, accuracy: 0.01)

        // Supports off + the same volume as an enforcer brings them back.
        model.settings.process.supportEnabled = false
        let none = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        XCTAssertEqual(filament(none, .support), 0, accuracy: 0.01)
        var enforcer = blocker
        enforcer.role = .supportEnforcer
        let enforced = try SliceEngine.slice(objects: model.objects + [enforcer], settings: model.settings)
        XCTAssertGreaterThan(filament(enforced, .support), 50)
    }
}
