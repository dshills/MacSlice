import XCTest
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceMCP

/// End-to-end tests through the real SliceIO / SliceProfiles / SliceEngine modules.
/// They skip only while those modules are still contract stubs (empty catalogs).
final class MCPIntegrationTests: XCTestCase {
    private func requireProfiles() throws {
        try XCTSkipIf(ProfileLibrary.printers.isEmpty || ProfileLibrary.filaments.isEmpty || ProfileLibrary.processes.isEmpty,
                      "SliceProfiles is not implemented yet")
        try XCTSkipIf(SettingsSchema.all.isEmpty, "SettingsSchema is not implemented yet")
    }

    private func requirePrimitives() throws {
        try XCTSkipIf(Primitives.catalog.isEmpty, "SliceIO is not implemented yet")
    }

    func testPresetsListAndSelect() async throws {
        try requireProfiles()
        let server = MCPServer(host: HeadlessHost())

        let all = try await server.tool("list_presets")
        XCTAssertFalse(all.isError, all.text)
        let printers = try XCTUnwrap(all.json["printers"] as? [[String: Any]])
        XCTAssertEqual(printers.count, ProfileLibrary.printers.count)
        XCTAssertEqual(printers.filter { $0["active"] as? Bool == true }.count, 1)
        XCTAssertNotNil(all.json["filaments"])
        XCTAssertNotNil(all.json["processes"])

        let onlyFilaments = try await server.tool("list_presets", ["kind": "filament"])
        XCTAssertNil(onlyFilaments.json["printers"])
        XCTAssertEqual((onlyFilaments.json["filaments"] as? [[String: Any]])?.count, ProfileLibrary.filaments.count)

        let target = try XCTUnwrap(ProfileLibrary.printers.last)
        let selected = try await server.tool("select_preset", ["kind": "printer", "id": target.id])
        XCTAssertFalse(selected.isError, selected.text)
        let project = try await server.tool("get_project")
        XCTAssertEqual((project.json["printer"] as? [String: Any])?["id"] as? String, target.id)

        let process = try XCTUnwrap(ProfileLibrary.processes.last)
        let byName = try await server.tool("select_preset", ["kind": "process", "id": process.name.uppercased()])
        XCTAssertFalse(byName.isError, byName.text)

        let bogus = try await server.tool("select_preset", ["kind": "filament", "id": "unobtainium"])
        XCTAssertTrue(bogus.isError)
        let badKind = try await server.tool("select_preset", ["kind": "nozzle", "id": "x"])
        XCTAssertTrue(badKind.isError)
    }

    func testListAndGetSettings() async throws {
        try requireProfiles()
        let server = MCPServer(host: HeadlessHost())

        let everything = try await server.tool("list_settings", ["include_advanced": true])
        XCTAssertFalse(everything.isError, everything.text)
        let settings = try XCTUnwrap(everything.json["settings"] as? [[String: Any]])
        XCTAssertEqual(settings.count, SettingsSchema.all.count)
        for s in settings {
            XCTAssertNotNil(s["key"] as? String)
            XCTAssertNotNil(s["type"] as? String, "\(s["key"] ?? "?") has no type")
            XCTAssertNotNil(s["value"], "\(s["key"] ?? "?") has no current value")
        }

        let process = try await server.tool("list_settings", ["category": "process", "include_advanced": true])
        let processSettings = try XCTUnwrap(process.json["settings"] as? [[String: Any]])
        XCTAssertFalse(processSettings.isEmpty)
        XCTAssertTrue(processSettings.allSatisfy { ($0["key"] as? String)?.hasPrefix("process.") == true })

        let search = try await server.tool("list_settings", ["search": "layerHeight", "include_advanced": true])
        let found = try XCTUnwrap(search.json["settings"] as? [[String: Any]])
        XCTAssertTrue(found.contains { $0["key"] as? String == "process.layerHeight" })

        let values = try await server.tool("get_settings", ["keys": ["process.layerHeight", "process.noSuchThing"]])
        XCTAssertFalse(values.isError)
        let expected = ProfileLibrary.defaultSettings.process.layerHeight
        XCTAssertEqual(((values.json["values"] as? [String: Any])?["process.layerHeight"] as? Double) ?? -1, expected, accuracy: 1e-6)
        XCTAssertEqual(values.json["unknown_keys"] as? [String], ["process.noSuchThing"])

        let all = try await server.tool("get_settings")
        XCTAssertEqual((all.json["values"] as? [String: Any])?.count, SettingsSchema.all.count)
    }

    func testSetSettingsValidation() async throws {
        try requireProfiles()
        let host = HeadlessHost()
        let server = MCPServer(host: host)

        let mixed = try await server.tool("set_settings", ["values": [
            "process.layerHeight": 0.16,
            "process.wallCount": 4,
            "process.supportEnabled": true,
            "process.infillPattern": "gyroid",
            "process.noSuchSetting": 1,
            "process.infillDensity": 5000,
            "process.topLayers": "many",
            "process.seamPosition": "sideways",
        ] as [String: Any]])
        XCTAssertFalse(mixed.isError, "partially applied calls are not errors: \(mixed.text)")
        let applied = try XCTUnwrap(mixed.json["applied"] as? [String: Any])
        let rejected = try XCTUnwrap(mixed.json["rejected"] as? [String: Any])
        XCTAssertEqual(Set(applied.keys), ["process.layerHeight", "process.wallCount", "process.supportEnabled", "process.infillPattern"])
        XCTAssertEqual(Set(rejected.keys), ["process.noSuchSetting", "process.infillDensity", "process.topLayers", "process.seamPosition"])
        XCTAssertEqual(applied["process.infillPattern"] as? String, "gyroid")

        let model = await host.model()
        XCTAssertEqual(model.settings.process.layerHeight, 0.16, accuracy: 1e-9)
        XCTAssertEqual(model.settings.process.wallCount, 4)
        XCTAssertTrue(model.settings.process.supportEnabled)
        XCTAssertEqual(model.settings.process.infillPattern, .gyroid)
        XCTAssertNotEqual(model.settings.process.infillDensity, 5000)

        // Numeric strings and string booleans are coerced (CLI --set path).
        let coerced = try await server.tool("set_settings", ["values": [
            "process.layerHeight": "0.2", "process.supportEnabled": "false",
        ]])
        XCTAssertFalse(coerced.isError, coerced.text)
        let after = await host.model()
        XCTAssertEqual(after.settings.process.layerHeight, 0.2, accuracy: 1e-9)
        XCTAssertFalse(after.settings.process.supportEnabled)

        let allBad = try await server.tool("set_settings", ["values": ["nope.nope": 1]])
        XCTAssertTrue(allBad.isError)
        let empty = try await server.tool("set_settings", ["values": [:] as [String: Any]])
        XCTAssertTrue(empty.isError)
    }

    func testObjectLifecycle() async throws {
        try requireProfiles()
        try requirePrimitives()
        let server = MCPServer(host: HeadlessHost())

        let primitives = try await server.tool("list_primitives")
        let ids = (primitives.json["primitives"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
        XCTAssertTrue(ids.contains("cube"), "\(ids)")

        let cube = try await server.tool("add_primitive", ["shape": "cube", "dimensions_mm": [30, 20, 10], "name": "Block"])
        XCTAssertFalse(cube.isError, cube.text)
        let added = try XCTUnwrap(cube.json["added"] as? [String: Any])
        let size = try XCTUnwrap(added["size_mm"] as? [Double])
        XCTAssertEqual(size[0], 30, accuracy: 0.01)
        XCTAssertEqual(size[1], 20, accuracy: 0.01)
        XCTAssertEqual(size[2], 10, accuracy: 0.01)
        XCTAssertEqual((added["bounds_min_mm"] as? [Double])?[2] ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(added["within_build_volume"] as? Bool, true)

        let sphere = try await server.tool("add_primitive", ["shape": "sphere", "size_mm": 25])
        XCTAssertFalse(sphere.isError, sphere.text)
        let sphereSize = try XCTUnwrap((sphere.json["added"] as? [String: Any])?["size_mm"] as? [Double])
        XCTAssertEqual(sphereSize.max() ?? 0, 25, accuracy: 0.2)

        let unknown = try await server.tool("add_primitive", ["shape": "tesseract"])
        XCTAssertTrue(unknown.isError)

        let dup = try await server.tool("duplicate_object", ["id": "Block", "copies": 2])
        XCTAssertFalse(dup.isError, dup.text)
        XCTAssertEqual(dup.json["object_count"] as? Int, 4)

        let arranged = try await server.tool("arrange_objects", ["spacing": 8])
        XCTAssertFalse(arranged.isError, arranged.text)
        XCTAssertEqual(arranged.json["all_fit"] as? Bool, true)
        let objects = try XCTUnwrap(arranged.json["objects"] as? [[String: Any]])
        XCTAssertTrue(objects.allSatisfy { $0["within_build_volume"] as? Bool == true })
        // No two bounding boxes overlap in XY after arranging.
        for i in 0..<objects.count {
            for j in (i + 1)..<objects.count {
                let a0 = objects[i]["bounds_min_mm"] as! [Double], a1 = objects[i]["bounds_max_mm"] as! [Double]
                let b0 = objects[j]["bounds_min_mm"] as! [Double], b1 = objects[j]["bounds_max_mm"] as! [Double]
                let overlapX = min(a1[0], b1[0]) - max(a0[0], b0[0])
                let overlapY = min(a1[1], b1[1]) - max(a0[1], b0[1])
                XCTAssertFalse(overlapX > 0.01 && overlapY > 0.01, "objects \(i) and \(j) overlap")
            }
        }

        let tilted = try await server.tool("transform_object", ["id": "1", "rotation_degrees": [35, 20, 0]])
        XCTAssertFalse(tilted.isError, tilted.text)
        let flat = try await server.tool("lay_flat", ["id": "1"])
        XCTAssertFalse(flat.isError, flat.text)
        let flatObject = try XCTUnwrap(flat.json["object"] as? [String: Any])
        XCTAssertEqual((flatObject["bounds_min_mm"] as? [Double])?[2] ?? -1, 0, accuracy: 0.01)
        let flatSize = try XCTUnwrap(flatObject["size_mm"] as? [Double])
        XCTAssertEqual(flatSize.sorted()[0], 10, accuracy: 0.05, "a box laid flat is axis-aligned again")

        let analysis = try await server.tool("analyze_object", ["id": "1"])
        XCTAssertFalse(analysis.isError, analysis.text)
        XCTAssertEqual(analysis.json["is_watertight"] as? Bool, true)
        XCTAssertEqual((analysis.json["volume_cm3"] as? Double) ?? 0, 6.0, accuracy: 0.05)
        XCTAssertFalse((analysis.json["recommendations"] as? [String] ?? []).isEmpty)

        let removed = try await server.tool("remove_object", ["id": "2"])
        XCTAssertFalse(removed.isError, removed.text)
        XCTAssertEqual(removed.json["object_count"] as? Int, 3)

        let cleared = try await server.tool("clear_objects")
        XCTAssertEqual(cleared.json["removed_count"] as? Int, 3)
        let project = try await server.tool("get_project")
        XCTAssertEqual(project.json["object_count"] as? Int, 0)
    }

    func testImportSliceExportFlow() async throws {
        try requireProfiles()
        try requirePrimitives()
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("macslice-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let host = HeadlessHost()
        let server = MCPServer(host: host)

        // Round-trip a model through STL on disk.
        let stl = tmp.appendingPathComponent("block.stl")
        try MeshIO.stlData(for: [Primitives.box(size: Vec3(20, 20, 10))]).write(to: stl)
        let imported = try await server.tool("import_model", ["path": stl.path])
        XCTAssertFalse(imported.isError, imported.text)
        let added = try XCTUnwrap(imported.json["added"] as? [[String: Any]])
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(added[0]["name"] as? String, "block")
        XCTAssertEqual(added[0]["within_build_volume"] as? Bool, true)

        let project = try await server.tool("get_project")
        XCTAssertEqual(project.json["object_count"] as? Int, 1)
        XCTAssertEqual((project.json["slice"] as? [String: Any])?["is_current"] as? Bool, false)

        let moved = try await server.tool("transform_object", ["id": "block", "rotation_degrees": [0, 0, 45], "translate": [10, 5]])
        XCTAssertFalse(moved.isError, moved.text)

        let layer = ProfileLibrary.defaultSettings.process.layerHeight
        let sliced = try await server.tool("slice")
        XCTAssertFalse(sliced.isError, sliced.text)
        let layers = try XCTUnwrap(sliced.json["layer_count"] as? Int)
        XCTAssertEqual(Double(layers), 10 / layer, accuracy: 2, "a 10 mm part at \(layer) mm layers")
        XCTAssertGreaterThan((sliced.json["time_seconds"] as? Double) ?? 0, 0)
        XCTAssertGreaterThan((sliced.json["filament_g"] as? Double) ?? 0, 0)
        XCTAssertFalse((sliced.json["per_feature"] as? [[String: Any]] ?? []).isEmpty)
        XCTAssertFalse((sliced.json["time_formatted"] as? String ?? "").isEmpty)

        let report = try await server.tool("get_slice_report")
        XCTAssertFalse(report.isError, report.text)
        XCTAssertEqual(report.json["layer_count"] as? Int, layers)
        let current = try await server.tool("get_project")
        XCTAssertEqual((current.json["slice"] as? [String: Any])?["is_current"] as? Bool, true)

        let first = try await server.tool("get_layer", ["layer": 0])
        XCTAssertFalse(first.isError, first.text)
        XCTAssertGreaterThan((first.json["move_count"] as? Int) ?? 0, 0)
        XCTAssertFalse((first.json["features"] as? [[String: Any]] ?? []).isEmpty)
        let byZ = try await server.tool("get_layer", ["z_mm": 5])
        XCTAssertEqual((byZ.json["z_mm"] as? Double) ?? 0, 5, accuracy: layer)
        let outOfRange = try await server.tool("get_layer", ["layer": layers + 10])
        XCTAssertTrue(outOfRange.isError)

        let excerpt = try await server.tool("get_gcode_excerpt", ["max_lines": 30])
        XCTAssertFalse(excerpt.isError, excerpt.text)
        XCTAssertEqual(excerpt.json["returned"] as? Int, 30)
        XCTAssertTrue((excerpt.json["text"] as? String ?? "").hasPrefix("1: "))
        let g1 = try await server.tool("get_gcode_excerpt", ["contains": "G1", "max_lines": 5])
        XCTAssertEqual(g1.json["returned"] as? Int, 5)
        XCTAssertNotNil(g1.json["next_start_line"])

        // Export to an explicit file and to a directory.
        let out = tmp.appendingPathComponent("nested/out.gcode")
        let exported = try await server.tool("export_gcode", ["path": out.path])
        XCTAssertFalse(exported.isError, exported.text)
        XCTAssertEqual(exported.json["path"] as? String, out.path)
        let text = try String(contentsOf: out, encoding: .utf8)
        XCTAssertEqual(exported.json["bytes"] as? Int, text.utf8.count)
        XCTAssertTrue(text.contains("G1 "), "G-code should contain linear moves")
        XCTAssertTrue(text.contains("M104") || text.contains("M109"), "G-code should set the nozzle temperature")

        let dirExport = try await server.tool("export_gcode", ["path": tmp.path])
        XCTAssertFalse(dirExport.isError, dirExport.text)
        XCTAssertEqual(dirExport.json["path"] as? String, tmp.appendingPathComponent("block.gcode").path)

        // Any change invalidates the slice; export re-slices on demand.
        let changed = try await server.tool("set_settings", ["values": ["process.wallCount": 2]])
        XCTAssertFalse(changed.isError, changed.text)
        let stale = try await server.tool("get_slice_report")
        XCTAssertTrue(stale.isError)
        let reExport = try await server.tool("export_gcode", ["path": out.path])
        XCTAssertFalse(reExport.isError, reExport.text)
        let fresh = try await server.tool("get_slice_report")
        XCTAssertFalse(fresh.isError)

        let resource = try await server.rpc("resources/read", ["uri": "macslice://gcode"])
        let contents = try XCTUnwrap((resource["result"] as? [String: Any])?["contents"] as? [[String: Any]])
        XCTAssertTrue((contents.first?["text"] as? String ?? "").contains("G1 "))
    }
}
