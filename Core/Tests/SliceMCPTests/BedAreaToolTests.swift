import XCTest
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceMCP

/// What the tools say about the parts of a bed that cannot be printed on.
final class BedAreaToolTests: XCTestCase {
    private func areas(_ printer: Any?) throws -> [[Double]] {
        let p = try XCTUnwrap(printer as? [String: Any])
        return try XCTUnwrap(p["unprintable_areas_mm"] as? [[Double]])
    }

    func testProjectAndPresetsReportTheAreas() async throws {
        let server = MCPServer(host: HeadlessHost())
        var r = try await server.tool("select_preset", ["kind": "printer", "id": "bambu-p1s"])
        XCTAssertFalse(r.isError, r.text)
        XCTAssertEqual(try areas(r.json["selected"]), [[0, 0, 18, 28]])
        r = try await server.tool("get_project")
        XCTAssertEqual(try areas(r.json["printer"]), [[0, 0, 18, 28]])

        // A printer without any says so with an empty list.
        _ = try await server.tool("select_preset", ["kind": "printer", "id": "prusa-mk3s"])
        r = try await server.tool("get_project")
        XCTAssertEqual(try areas(r.json["printer"]), [])

        // Every preset in the list carries the key.
        r = try await server.tool("list_presets", ["kind": "printer"])
        let printers = try XCTUnwrap(r.json["printers"] as? [[String: Any]])
        XCTAssertEqual(printers.count, 28)
        for p in printers { XCTAssertNotNil(p["unprintable_areas_mm"] as? [[Double]], "\(p["id"] ?? "")") }
        let qidi = try XCTUnwrap(printers.first { $0["id"] as? String == "qidi-x-plus-4" })
        XCTAssertEqual(try areas(qidi), [[0, 302, 35, 3], [293, 0, 12, 20]])
    }

    func testTheSettingIsListedReadAndSet() async throws {
        let server = MCPServer(host: HeadlessHost())
        _ = try await server.tool("select_preset", ["kind": "printer", "id": "bambu-p1s"])
        var r = try await server.tool("list_settings", ["include_advanced": true])
        let listed = try XCTUnwrap(r.json["settings"] as? [[String: Any]])
        let entry = try XCTUnwrap(listed.first { $0["key"] as? String == "printer.unprintableAreas" })
        XCTAssertEqual(entry["value"] as? String, "0,0,18,28")

        r = try await server.tool("set_settings", ["values": ["printer.unprintableAreas": "0,0,18,28; 100,100,20,20"]])
        XCTAssertFalse(r.isError, r.text)
        XCTAssertEqual((r.json["rejected"] as? [String: Any])?.count, 0, r.text)
        XCTAssertEqual((r.json["applied"] as? [String: Any])?["printer.unprintableAreas"] as? String, "0,0,18,28; 100,100,20,20")
        r = try await server.tool("get_project")
        XCTAssertEqual(try areas(r.json["printer"]), [[0, 0, 18, 28], [100, 100, 20, 20]])
        r = try await server.tool("get_settings", ["keys": ["printer.unprintableAreas"]])
        XCTAssertTrue(r.text.contains("0,0,18,28; 100,100,20,20"), r.text)
    }

    func testObjectsOnAnAreaAreFlaggedArrangedAndWarnedAbout() async throws {
        let server = MCPServer(host: HeadlessHost())
        _ = try await server.tool("select_preset", ["kind": "printer", "id": "bambu-p1s"])
        var r = try await server.tool("add_primitive", ["shape": "cube", "dimensions_mm": [20, 20, 2], "name": "Block"])
        XCTAssertFalse(r.isError, r.text)
        var added = try XCTUnwrap(r.json["added"] as? [String: Any])
        XCTAssertEqual(added["on_unprintable_area"] as? Bool, false)

        // Moved into the corner: the reply warns, the object is flagged, analysis says what to do.
        r = try await server.tool("transform_object", ["id": "Block", "position": [14, 30]])
        XCTAssertFalse(r.isError, r.text)
        XCTAssertEqual(r.json["warning"] as? String,
                       "The object now stands on a part of the bed this printer cannot print on (X0–18 Y0–28 mm).")
        added = try XCTUnwrap(r.json["object"] as? [String: Any])
        XCTAssertEqual(added["on_unprintable_area"] as? Bool, true)
        XCTAssertEqual(added["within_build_volume"] as? Bool, true)
        r = try await server.tool("analyze_object", ["id": "Block"])
        let advice = try XCTUnwrap(r.json["recommendations"] as? [String])
        XCTAssertTrue(advice.contains { $0.contains("cannot print on (X0–18 Y0–28 mm)") }, "\(advice)")

        // The slice report carries the engine's warning.
        r = try await server.tool("slice")
        XCTAssertFalse(r.isError, r.text)
        let warnings = try XCTUnwrap(r.json["warnings"] as? [String])
        XCTAssertEqual(warnings.filter { $0.contains("cannot print on") },
                       ["“Block” stands on a part of the bed this printer cannot print on (X0–18 Y0–28 mm)."])

        // Arranging moves it clear, and the next slice is quiet.
        r = try await server.tool("arrange_objects")
        XCTAssertEqual(r.json["all_fit"] as? Bool, true)
        let objects = try XCTUnwrap(r.json["objects"] as? [[String: Any]])
        XCTAssertEqual(objects.first?["on_unprintable_area"] as? Bool, false)
        r = try await server.tool("slice")
        XCTAssertEqual((r.json["warnings"] as? [String])?.filter { $0.contains("cannot print on") }, [])

        // Switching to a printer with an area under an object lists the object.
        _ = try await server.tool("select_preset", ["kind": "printer", "id": "prusa-mk3s"])
        r = try await server.tool("transform_object", ["id": "Block", "position": [14, 30]])
        XCTAssertNil(r.json["warning"])
        XCTAssertNil((r.json["object"] as? [String: Any])?["on_unprintable_area"], "only printers with areas report the flag")
        r = try await server.tool("select_preset", ["kind": "printer", "id": "bambu-x1c"])
        XCTAssertEqual(r.json["objects_on_unprintable_areas"] as? [String], ["Block"])
        XCTAssertNotNil(r.json["hint"])
    }
}
