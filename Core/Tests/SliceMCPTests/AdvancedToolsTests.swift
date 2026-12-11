import XCTest
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceMCP

/// Roles, per-object overrides, filament slots, calibration prints and project files through the MCP tools.
final class AdvancedToolsTests: XCTestCase {
    private func makeServer(cubes: Int = 1) async throws -> MCPServer {
        let server = MCPServer(host: HeadlessHost())
        for _ in 0..<cubes {
            let r = try await server.tool("add_primitive", ["shape": "cube"])
            XCTAssertFalse(r.isError, r.text)
        }
        if cubes > 1 {
            let r = try await server.tool("arrange_objects")
            XCTAssertFalse(r.isError, r.text)
        }
        return server
    }

    private func objects(_ server: MCPServer) async throws -> [[String: Any]] {
        let p = try await server.tool("get_project")
        return try XCTUnwrap(p.json["objects"] as? [[String: Any]])
    }

    private func double(_ any: Any?) -> Double { (any as? NSNumber)?.doubleValue ?? .nan }

    private var tempDir: URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("macslice-a9-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Custom presets

    func testCustomPresetsAreListedAndCanBeSelectedByIDOrName() async throws {
        var presets = UserPresets()
        var source = try XCTUnwrap(ProfileLibrary.printer(id: "generic-klipper-235"))
        source.bedWidth = 300
        let printer = try presets.addPrinter(from: source, named: "Shop Voron")
        let filament = try presets.addFilament(from: try XCTUnwrap(ProfileLibrary.filament(id: "pla")), named: "Purple PLA")
        var strong = try XCTUnwrap(ProfileLibrary.process(id: "std-020"))
        strong.wallCount = 5
        let process = try presets.addProcess(from: strong, named: "Strong")
        ProfileLibrary.userPresets = presets
        defer { ProfileLibrary.userPresets = UserPresets() }

        let server = try await makeServer()
        let list = try await server.tool("list_presets")
        let printers = try XCTUnwrap(list.json["printers"] as? [[String: Any]])
        XCTAssertEqual(printers.count, ProfileLibrary.printers.count + 1)
        let custom = printers.filter { $0["custom"] as? Bool == true }
        XCTAssertEqual(custom.map { $0["id"] as? String }, [printer.id])
        let filaments = try XCTUnwrap(list.json["filaments"] as? [[String: Any]])
        XCTAssertEqual(filaments.filter { $0["custom"] as? Bool == true }.map { $0["id"] as? String }, [filament.id])

        var r = try await server.tool("select_preset", ["kind": "printer", "id": printer.id])
        XCTAssertFalse(r.isError, r.text)
        r = try await server.tool("select_preset", ["kind": "filament", "id": "purple pla"])
        XCTAssertFalse(r.isError, r.text)
        r = try await server.tool("set_filament_slots", ["filaments": ["pla", filament.id]])
        XCTAssertFalse(r.isError, r.text)

        let project = try await server.tool("get_project")
        XCTAssertEqual((project.json["printer"] as? [String: Any])?["id"] as? String, printer.id)
        let active = try await server.tool("list_presets", ["kind": "printer"])
        let activeIDs = (active.json["printers"] as? [[String: Any]] ?? []).filter { $0["active"] as? Bool == true }.map { $0["id"] as? String }
        XCTAssertEqual(activeIDs, [printer.id])

        let processes = try XCTUnwrap(list.json["processes"] as? [[String: Any]])
        XCTAssertEqual(processes.count, ProfileLibrary.processes.count + 1)
        XCTAssertEqual(processes.filter { $0["custom"] as? Bool == true }.map { $0["id"] as? String }, [process.id])
        r = try await server.tool("select_preset", ["kind": "process", "id": "strong"])
        XCTAssertFalse(r.isError, r.text)
        let settings = try await server.tool("get_settings", ["keys": ["process.wallCount"]])
        XCTAssertTrue(settings.text.contains("5"), settings.text)
        let after = try await server.tool("get_project")
        XCTAssertEqual((after.json["process"] as? [String: Any])?["id"] as? String, process.id)
    }

    // MARK: - set_object_properties

    func testObjectSummariesCarryRoleSlotAndOverrides() async throws {
        let server = try await makeServer()
        var list = try await objects(server)
        var o = try XCTUnwrap(list.first)
        XCTAssertEqual(o["role"] as? String, "model")
        XCTAssertEqual(o["filament_slot"] as? Int, 1)
        XCTAssertNil(o["overrides"], "no overrides key until one is set")

        let set = try await server.tool("set_object_properties", [
            "id": "1",
            "name": "Bracket",
            "overrides": ["wall_count": 5, "infillDensity": 60, "process.infillPattern": "gyroid", "flow_multiplier": 1.05],
        ])
        XCTAssertFalse(set.isError, set.text)
        XCTAssertNil(set.json["rejected"])
        list = try await objects(server)
        o = try XCTUnwrap(list.first)
        XCTAssertEqual(o["name"] as? String, "Bracket")
        let ov = try XCTUnwrap(o["overrides"] as? [String: Any])
        XCTAssertEqual(ov["wall_count"] as? Int, 5)
        XCTAssertEqual(double(ov["infill_density"]), 60, accuracy: 1e-9)
        XCTAssertEqual(ov["infill_pattern"] as? String, "gyroid")
        XCTAssertEqual(double(ov["flow_multiplier"]), 1.05, accuracy: 1e-9)

        // null removes one override; the others stay.
        let removed = try await server.tool("set_object_properties", ["id": "Bracket", "overrides": ["wall_count": NSNull()]])
        XCTAssertFalse(removed.isError, removed.text)
        let after = try XCTUnwrap((removed.json["object"] as? [String: Any])?["overrides"] as? [String: Any])
        XCTAssertNil(after["wall_count"])
        XCTAssertEqual(after.count, 3)

        // clear_overrides wipes the rest.
        let cleared = try await server.tool("set_object_properties", ["id": "1", "clear_overrides": true])
        XCTAssertFalse(cleared.isError, cleared.text)
        XCTAssertNil((cleared.json["object"] as? [String: Any])?["overrides"])

        let hidden = try await server.tool("set_object_properties", ["id": "1", "visible": false])
        XCTAssertEqual((hidden.json["object"] as? [String: Any])?["visible"] as? Bool, false)
        XCTAssertNotNil(hidden.json["notes"], "hiding the only model must be pointed out")
    }

    func testOverridesChangeTheSlice() async throws {
        let server = try await makeServer()
        let base = try await server.tool("slice")
        XCTAssertFalse(base.isError, base.text)
        let set = try await server.tool("set_object_properties", ["id": "1", "overrides": ["infill_density": 80, "wall_count": 5]])
        XCTAssertFalse(set.isError, set.text)
        let heavy = try await server.tool("slice")
        XCTAssertFalse(heavy.isError, heavy.text)
        XCTAssertGreaterThan(double(heavy.json["filament_m"]), double(base.json["filament_m"]) * 1.3)
    }

    func testSetObjectPropertiesErrors() async throws {
        let server = try await makeServer()

        let nothing = try await server.tool("set_object_properties", ["id": "1"])
        XCTAssertTrue(nothing.isError)
        XCTAssertTrue(nothing.text.contains("Nothing to change"), nothing.text)

        let missing = try await server.tool("set_object_properties", ["id": "nope", "role": "modifier"])
        XCTAssertTrue(missing.isError)

        let badRole = try await server.tool("set_object_properties", ["id": "1", "role": "decoration"])
        XCTAssertTrue(badRole.isError)
        XCTAssertTrue(badRole.text.contains("support_blocker"), badRole.text)

        let badSlot = try await server.tool("set_object_properties", ["id": "1", "filament_slot": 2])
        XCTAssertTrue(badSlot.isError)
        XCTAssertTrue(badSlot.text.contains("set_filament_slots"), badSlot.text)

        // Every override invalid → error, document untouched.
        let allBad = try await server.tool("set_object_properties", [
            "id": "1", "overrides": ["wall_count": 500, "layer_height": 0.1, "flow_multiplier": 9, "infill_pattern": "plaid"],
        ])
        XCTAssertTrue(allBad.isError, allBad.text)
        let untouched = try await objects(server)
        XCTAssertNil(untouched[0]["overrides"])

        // Mixed: valid ones apply, the rest are reported.
        let mixed = try await server.tool("set_object_properties", [
            "id": "1", "overrides": ["top_layers": 7, "wall_count": "many", "nonsense": 1],
        ])
        XCTAssertFalse(mixed.isError, mixed.text)
        let rejected = try XCTUnwrap(mixed.json["rejected"] as? [String: Any])
        XCTAssertEqual(Set(rejected.keys), ["wall_count", "nonsense"])
        let ov = try XCTUnwrap((mixed.json["object"] as? [String: Any])?["overrides"] as? [String: Any])
        XCTAssertEqual(ov["top_layers"] as? Int, 7)
        XCTAssertEqual(ov.count, 1)
    }

    // MARK: - Roles

    func testModifierPrimitiveChangesInfillInsideItsVolume() async throws {
        let server = try await makeServer()
        let base = try await server.tool("slice")
        XCTAssertFalse(base.isError, base.text)
        let placed = try await objects(server)
        let cube = try XCTUnwrap(placed.first)
        let centre = try XCTUnwrap(cube["position_mm"] as? [Double])

        let added = try await server.tool("add_primitive", ["shape": "cube", "role": "modifier", "size_mm": 10])
        XCTAssertFalse(added.isError, added.text)
        let mod = try XCTUnwrap(added.json["added"] as? [String: Any])
        XCTAssertEqual(mod["role"] as? String, "modifier")
        XCTAssertTrue((mod["name"] as? String ?? "").contains("Modifier"))

        // A modifier without infill overrides is flagged as doing nothing.
        let empty = try await server.tool("set_object_properties", ["id": "2", "overrides": ["wall_count": 6]])
        XCTAssertFalse(empty.isError, empty.text)
        XCTAssertEqual((empty.json["notes"] as? [String])?.count, 2)

        let moved = try await server.tool("transform_object", ["id": "2", "position": [centre[0], centre[1], 10], "drop_to_bed": false])
        XCTAssertFalse(moved.isError, moved.text)
        let set = try await server.tool("set_object_properties", [
            "id": "2", "clear_overrides": true, "overrides": ["infill_density": 100],
        ])
        XCTAssertFalse(set.isError, set.text)
        XCTAssertNil(set.json["notes"])

        let dense = try await server.tool("slice")
        XCTAssertFalse(dense.isError, dense.text)
        XCTAssertGreaterThan(double(dense.json["filament_m"]), double(base.json["filament_m"]) * 1.05,
                             "100 % infill inside the modifier must add material")
        XCTAssertEqual(double(dense.json["max_z_mm"]), double(base.json["max_z_mm"]), accuracy: 1e-6,
                       "the modifier itself is not printed")

        // Turning the only model into a helper leaves nothing to print.
        let orphan = try await server.tool("set_object_properties", ["id": "1", "role": "support_blocker"])
        XCTAssertFalse(orphan.isError, orphan.text)
        XCTAssertEqual((orphan.json["object"] as? [String: Any])?["role"] as? String, "support_blocker")
        XCTAssertNotNil(orphan.json["notes"])
        let nothing = try await server.tool("slice")
        XCTAssertTrue(nothing.isError)

        let badRole = try await server.tool("add_primitive", ["shape": "cube", "role": "ghost"])
        XCTAssertTrue(badRole.isError)
    }

    // MARK: - Filament slots

    func testFilamentSlotsAndPerSlotReport() async throws {
        let server = try await makeServer(cubes: 2)
        let single = try await server.tool("slice")
        XCTAssertFalse(single.isError, single.text)
        XCTAssertNil(single.json["per_slot"], "single-material reports stay as they were")
        XCTAssertNil(single.json["tool_change_count"])

        let slots = try await server.tool("set_filament_slots", ["filaments": ["pla", "petg"]])
        XCTAssertFalse(slots.isError, slots.text)
        XCTAssertEqual(slots.json["slot_count"] as? Int, 2)
        let listed = try XCTUnwrap(slots.json["filament_slots"] as? [[String: Any]])
        XCTAssertEqual(listed.map { $0["id"] as? String }, ["pla", "petg"])
        XCTAssertEqual(listed.map { $0["slot"] as? Int }, [1, 2])
        XCTAssertEqual(listed.map { $0["object_count"] as? Int }, [2, 0])

        let assign = try await server.tool("set_object_properties", ["id": "2", "filament_slot": 2])
        XCTAssertFalse(assign.isError, assign.text)
        XCTAssertEqual((assign.json["object"] as? [String: Any])?["filament_slot"] as? Int, 2)

        let project = try await server.tool("get_project")
        let projectSlots = try XCTUnwrap(project.json["filament_slots"] as? [[String: Any]])
        XCTAssertEqual(projectSlots.map { $0["object_count"] as? Int }, [1, 1])
        XCTAssertEqual((project.json["objects"] as? [[String: Any]])?.map { $0["filament_slot"] as? Int }, [1, 2])

        let presets = try await server.tool("list_presets", ["kind": "filament"])
        let filaments = try XCTUnwrap(presets.json["filaments"] as? [[String: Any]])
        XCTAssertEqual(filaments.first { $0["id"] as? String == "petg" }?["slots"] as? [Int], [2])
        XCTAssertEqual(filaments.first { $0["id"] as? String == "pla" }?["slots"] as? [Int], [1])
        XCTAssertEqual((presets.json["filament_slots"] as? [[String: Any]])?.count, 2)

        let report = try await server.tool("slice")
        XCTAssertFalse(report.isError, report.text)
        let perSlot = try XCTUnwrap(report.json["per_slot"] as? [[String: Any]])
        XCTAssertEqual(perSlot.count, 2)
        XCTAssertEqual(perSlot.map { $0["filament"] as? String }, ["Generic PLA", "Generic PETG"])
        for row in perSlot {
            XCTAssertGreaterThan(double(row["filament_m"]), 0.5, "\(row)")
            XCTAssertGreaterThan(double(row["filament_g"]), 1, "\(row)")
        }
        XCTAssertGreaterThan(report.json["tool_change_count"] as? Int ?? 0, 0)
        let total = perSlot.reduce(0.0) { $0 + double($1["filament_m"]) }
        XCTAssertEqual(total, double(report.json["filament_m"]), accuracy: 0.05)
        let stored = try await server.tool("get_slice_report")
        XCTAssertEqual((stored.json["per_slot"] as? [[String: Any]])?.count, 2)
        let layer = try await server.tool("get_layer", ["layer": 3])
        XCTAssertEqual(layer.json["filament_slots_used"] as? [Int], [1, 2])
        let excerpt = try await server.tool("get_gcode_excerpt", ["contains": "T1", "max_lines": 5])
        XCTAssertGreaterThan(excerpt.json["returned"] as? Int ?? 0, 0)

        // Dropping the second slot moves its object back to slot 1.
        let back = try await server.tool("set_filament_slots", ["filaments": ["pla"]])
        XCTAssertFalse(back.isError, back.text)
        XCTAssertEqual((back.json["reassigned_to_slot_1"] as? [String])?.count, 1)
        let reset = try await objects(server)
        XCTAssertEqual(reset.map { $0["filament_slot"] as? Int }, [1, 1])
    }

    func testFilamentSlotErrorsAndSlotAwareSettings() async throws {
        let server = try await makeServer()
        let unknown = try await server.tool("set_filament_slots", ["filaments": ["pla", "unobtainium"]])
        XCTAssertTrue(unknown.isError)
        XCTAssertTrue(unknown.text.contains("unobtainium"), unknown.text)
        let empty = try await server.tool("set_filament_slots", ["filaments": [String]()])
        XCTAssertTrue(empty.isError)
        let missing = try await server.tool("set_filament_slots")
        XCTAssertTrue(missing.isError)

        // select_preset can load or append a slot.
        let appended = try await server.tool("select_preset", ["kind": "filament", "id": "petg", "slot": 2])
        XCTAssertFalse(appended.isError, appended.text)
        XCTAssertEqual((appended.json["filament_slots"] as? [[String: Any]])?.count, 2)
        let gap = try await server.tool("select_preset", ["kind": "filament", "id": "abs", "slot": 4])
        XCTAssertTrue(gap.isError)
        let wrongKind = try await server.tool("select_preset", ["kind": "process", "id": ProfileLibrary.processes[0].id, "slot": 2])
        XCTAssertTrue(wrongKind.isError)

        // filament.* keys can address a slot; slot 1 is untouched.
        let before = try await server.tool("get_settings", ["keys": ["filament.nozzleTemp"]])
        let main = double((before.json["values"] as? [String: Any])?["filament.nozzleTemp"])
        let set = try await server.tool("set_settings", ["values": ["filament.nozzleTemp": 251], "filament_slot": 2])
        XCTAssertFalse(set.isError, set.text)
        let slot2 = try await server.tool("get_settings", ["keys": ["filament.nozzleTemp"], "filament_slot": 2])
        XCTAssertEqual(double((slot2.json["values"] as? [String: Any])?["filament.nozzleTemp"]), 251, accuracy: 1e-9)
        let slot1 = try await server.tool("get_settings", ["keys": ["filament.nozzleTemp"]])
        XCTAssertEqual(double((slot1.json["values"] as? [String: Any])?["filament.nozzleTemp"]), main, accuracy: 1e-9)
        let badSlot = try await server.tool("set_settings", ["values": ["filament.nozzleTemp": 240], "filament_slot": 5])
        XCTAssertTrue(badSlot.isError)

        // Re-listing the same presets keeps the tweak.
        let kept = try await server.tool("set_filament_slots", ["filaments": ["pla", "petg"]])
        XCTAssertFalse(kept.isError, kept.text)
        let still = try await server.tool("get_settings", ["keys": ["filament.nozzleTemp"], "filament_slot": 2])
        XCTAssertEqual(double((still.json["values"] as? [String: Any])?["filament.nozzleTemp"]), 251, accuracy: 1e-9)
    }

    // MARK: - Calibration

    func testListCalibrations() async throws {
        let server = MCPServer(host: HeadlessHost())
        let r = try await server.tool("list_calibrations")
        XCTAssertFalse(r.isError, r.text)
        let items = try XCTUnwrap(r.json["calibrations"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["id"] as? String },
                       ["temperature_tower", "pressure_advance", "retraction", "max_flow", "flow_rate", "first_layer"])
        for item in items {
            XCTAssertFalse((item["title"] as? String ?? "").isEmpty)
            XCTAssertFalse((item["summary"] as? String ?? "").isEmpty)
        }
    }

    func testRunCalibrationErrors() async throws {
        let server = try await makeServer()
        let unknown = try await server.tool("run_calibration", ["test": "vibration"])
        XCTAssertTrue(unknown.isError)
        XCTAssertTrue(unknown.text.contains("temperature_tower"), unknown.text)
        let missing = try await server.tool("run_calibration")
        XCTAssertTrue(missing.isError)
        let kept = try await objects(server)
        XCTAssertEqual(kept.count, 1, "a failed call must leave the plate alone")
    }

    func testTemperatureTowerSlicesWithBandTable() async throws {
        let server = try await makeServer(cubes: 2)
        _ = try await server.tool("select_preset", ["kind": "printer", "id": "prusa-mk3s"])
        let nozzle = ProfileLibrary.defaultSettings.filament.nozzleTemp
        let run = try await server.tool("run_calibration", ["test": "temperature_tower"])
        XCTAssertFalse(run.isError, run.text)
        XCTAssertEqual(run.json["removed_object_count"] as? Int, 2)
        XCTAssertEqual(run.json["object_count"] as? Int, 1)
        XCTAssertNil(run.json["warning"])
        let changed = try XCTUnwrap(run.json["settings_changed"] as? [String: Any])
        XCTAssertEqual(changed["process.calibration"] as? String, "temperatureTower")
        let cal = try XCTUnwrap(run.json["calibration"] as? [String: Any])
        XCTAssertEqual(cal["unit"] as? String, "°C")
        let bands = try XCTUnwrap(cal["bands"] as? [[String: Any]])
        XCTAssertEqual(bands.count, 8)
        XCTAssertEqual(double(bands[0]["value"]), nozzle + 15, accuracy: 1e-9)
        XCTAssertEqual(double(bands[7]["value"]), nozzle - 20, accuracy: 1e-9)
        XCTAssertEqual(double(bands[1]["z_from_mm"]), 10, accuracy: 1e-9)

        let project = try await server.tool("get_project")
        XCTAssertNotNil(project.json["calibration"])

        let report = try await server.tool("slice")
        XCTAssertFalse(report.isError, report.text)
        XCTAssertEqual(double(report.json["max_z_mm"]), 80, accuracy: 0.3)
        XCTAssertEqual(((report.json["calibration"] as? [String: Any])?["bands"] as? [[String: Any]])?.count, 8)
        let layer = try await server.tool("get_layer", ["z_mm": 25])
        XCTAssertEqual(double(layer.json["calibration_value"]), nozzle + 5, accuracy: 1e-9)
        // The engine really changes temperature once per band.
        let temps = try await server.tool("get_gcode_excerpt", ["contains": "M104 S\(Int(nozzle + 10))", "max_lines": 5])
        XCTAssertGreaterThan(temps.json["returned"] as? Int ?? 0, 0, "no temperature change for band 2 in the G-code")
    }

    func testEveryCalibrationSlicesCleanly() async throws {
        for id in ["pressure_advance", "retraction", "max_flow", "flow_rate", "first_layer"] {
            let server = try await makeServer()
            _ = try await server.tool("select_preset", ["kind": "printer", "id": "prusa-mk3s"])
            let run = try await server.tool("run_calibration", ["test": id])
            XCTAssertFalse(run.isError, "\(id): \(run.text)")
            XCTAssertNil(run.json["warning"], id)
            let listed = try XCTUnwrap(run.json["objects"] as? [[String: Any]])
            XCTAssertTrue(listed.allSatisfy { $0["within_build_volume"] as? Bool == true }, id)
            let towers = ["pressure_advance", "retraction", "max_flow"]
            XCTAssertEqual(run.json["calibration"] != nil, towers.contains(id), id)

            let report = try await server.tool("slice")
            XCTAssertFalse(report.isError, "\(id): \(report.text)")
            XCTAssertGreaterThan(report.json["layer_count"] as? Int ?? 0, 0, id)
            XCTAssertGreaterThan(double(report.json["filament_m"]), 0.2, id)
            let warnings = report.json["warnings"] as? [String] ?? []
            XCTAssertFalse(warnings.contains { $0.lowercased().contains("build volume") }, "\(id): \(warnings)")

            switch id {
            case "flow_rate":
                let tiles = try XCTUnwrap(run.json["tiles"] as? [[String: Any]])
                XCTAssertEqual(tiles.map { self.double($0["flow_multiplier"]) }, [0.9, 0.95, 1, 1.05, 1.1])
                XCTAssertEqual(listed.compactMap { ($0["overrides"] as? [String: Any])?["flow_multiplier"] }.count, 5)
            case "first_layer":
                XCTAssertEqual(report.json["layer_count"] as? Int, 1)
                XCTAssertEqual(listed.count, 9)
            case "pressure_advance":
                let k = try await server.tool("get_gcode_excerpt", ["contains": "M900 K0.03", "max_lines": 3])
                XCTAssertGreaterThan(k.json["returned"] as? Int ?? 0, 0, "pressure advance must change per band")
            default:
                break
            }
        }
    }

    // MARK: - Project files

    func testSaveAndOpenProjectRoundTrip() async throws {
        let dir = tempDir
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = try await makeServer(cubes: 2)
        _ = try await server.tool("set_filament_slots", ["filaments": ["pla", "petg"]])
        _ = try await server.tool("set_object_properties", [
            "id": "2", "name": "Insert", "filament_slot": 2, "overrides": ["wall_count": 6, "flow_multiplier": 0.97],
        ])
        _ = try await server.tool("add_primitive", ["shape": "cylinder", "role": "support_blocker", "name": "Keep clear"])
        _ = try await server.tool("set_settings", ["values": ["process.layerHeight": 0.16, "process.infillDensity": 35]])
        let before = try await objects(server)

        // Extension is added; a directory gets a file named after the first object.
        let saved = try await server.tool("save_project", ["path": dir.appendingPathComponent("plate").path])
        XCTAssertFalse(saved.isError, saved.text)
        let path = try XCTUnwrap(saved.json["path"] as? String)
        XCTAssertTrue(path.hasSuffix("plate.3mf"), path)
        XCTAssertEqual(saved.json["object_count"] as? Int, 3)
        XCTAssertEqual(saved.json["filament_slot_count"] as? Int, 2)
        XCTAssertGreaterThan(saved.json["bytes"] as? Int ?? 0, 500)
        let intoDir = try await server.tool("save_project", ["path": dir.path])
        XCTAssertFalse(intoDir.isError, intoDir.text)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(intoDir.json["path"] as? String)))

        // Wreck the project, then restore it.
        _ = try await server.tool("clear_objects")
        _ = try await server.tool("set_filament_slots", ["filaments": ["abs"]])
        _ = try await server.tool("set_settings", ["values": ["process.layerHeight": 0.28]])

        let opened = try await server.tool("open_project", ["path": path])
        XCTAssertFalse(opened.isError, opened.text)
        XCTAssertEqual(opened.json["is_macslice_project"] as? Bool, true)
        let after = try XCTUnwrap(opened.json["objects"] as? [[String: Any]])
        XCTAssertEqual(after.count, 3)
        for (a, b) in zip(before, after) {
            for key in ["id", "name", "role", "filament_slot", "triangle_count"] {
                XCTAssertEqual("\(a[key] ?? "nil")", "\(b[key] ?? "nil")", key)
            }
            XCTAssertEqual(a["position_mm"] as? [Double], b["position_mm"] as? [Double])
            XCTAssertEqual(a["size_mm"] as? [Double], b["size_mm"] as? [Double])
        }
        let ov = try XCTUnwrap(after[1]["overrides"] as? [String: Any])
        XCTAssertEqual(ov["wall_count"] as? Int, 6)
        XCTAssertEqual(double(ov["flow_multiplier"]), 0.97, accuracy: 1e-9)
        XCTAssertEqual(after[2]["role"] as? String, "support_blocker")
        XCTAssertEqual((opened.json["filament_slots"] as? [[String: Any]])?.map { $0["id"] as? String }, ["pla", "petg"])
        let values = try await server.tool("get_settings", ["keys": ["process.layerHeight", "process.infillDensity"]])
        let v = try XCTUnwrap(values.json["values"] as? [String: Any])
        XCTAssertEqual(double(v["process.layerHeight"]), 0.16, accuracy: 1e-9)
        XCTAssertEqual(double(v["process.infillDensity"]), 35, accuracy: 1e-9)

        let report = try await server.tool("slice")
        XCTAssertFalse(report.isError, report.text)
        XCTAssertEqual((report.json["per_slot"] as? [[String: Any]])?.count, 2)
    }

    func testProjectFileErrors() async throws {
        let dir = tempDir
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = try await makeServer()

        let wrongExt = try await server.tool("save_project", ["path": dir.appendingPathComponent("plate.stl").path])
        XCTAssertTrue(wrongExt.isError)
        let noPath = try await server.tool("save_project")
        XCTAssertTrue(noPath.isError)

        let missing = try await server.tool("open_project", ["path": dir.appendingPathComponent("nope.3mf").path])
        XCTAssertTrue(missing.isError)
        XCTAssertTrue(missing.text.contains("No file"), missing.text)

        let stl = dir.appendingPathComponent("model.stl")
        try Data("solid x\nendsolid x\n".utf8).write(to: stl)
        let notProject = try await server.tool("open_project", ["path": stl.path])
        XCTAssertTrue(notProject.isError)
        XCTAssertTrue(notProject.text.contains("import_model"), notProject.text)

        let junk = dir.appendingPathComponent("junk.3mf")
        try Data("this is not a zip archive".utf8).write(to: junk)
        let damaged = try await server.tool("open_project", ["path": junk.path])
        XCTAssertTrue(damaged.isError)
        let kept = try await objects(server)
        XCTAssertEqual(kept.count, 1, "a failed open must leave the project alone")
    }
}
