import XCTest
import SliceKit
@testable import SliceMCP

/// Settings built directly from SliceKit so protocol tests do not depend on the profile library.
func makeTestSettings() -> PrintSettings {
    PrintSettings(printer: PrinterProfile(id: "test-printer", name: "Test Printer", vendor: "Test"),
                  filament: FilamentProfile(id: "test-pla", name: "Test PLA"),
                  process: ProcessProfile(id: "test-process", name: "Test Process"))
}

func makeTestServer() -> (MCPServer, HeadlessHost) {
    let host = HeadlessHost(model: ProjectModel(settings: makeTestSettings()))
    return (MCPServer(host: host), host)
}

func tetrahedron(size: Float = 10) -> Mesh {
    Mesh(name: "tetra",
         vertices: [Vec3(0, 0, 0), Vec3(size, 0, 0), Vec3(0, size, 0), Vec3(0, 0, size)],
         indices: [0, 2, 1, 0, 1, 3, 1, 2, 3, 0, 3, 2])
}

extension MCPServer {
    /// Sends one JSON-RPC request and returns the decoded response object.
    func rpc(_ method: String, _ params: [String: Any]? = nil, id: Any = 1,
             file: StaticString = #filePath, line: UInt = #line) async throws -> [String: Any] {
        var msg: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
        if let params { msg["params"] = params }
        let data = try JSONSerialization.data(withJSONObject: msg)
        let out = await handle(data)
        let response = try XCTUnwrap(out, "no response for \(method)", file: file, line: line)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any], file: file, line: line)
    }

    /// Calls a tool over JSON-RPC and returns (structured result or decoded text, isError, raw result).
    func tool(_ name: String, _ arguments: [String: Any] = [:],
              file: StaticString = #filePath, line: UInt = #line) async throws -> (json: [String: Any], isError: Bool, text: String) {
        let response = try await rpc("tools/call", ["name": name, "arguments": arguments], file: file, line: line)
        let result = try XCTUnwrap(response["result"] as? [String: Any],
                                   "tools/call returned a protocol error: \(response)", file: file, line: line)
        let content = try XCTUnwrap(result["content"] as? [[String: Any]], file: file, line: line)
        let text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
        let isError = result["isError"] as? Bool ?? false
        let json = result["structuredContent"] as? [String: Any] ?? [:]
        return (json, isError, text)
    }
}

final class MCPProtocolTests: XCTestCase {
    func testInitializeHandshake() async throws {
        let (server, _) = makeTestServer()
        let response = try await server.rpc("initialize", [
            "protocolVersion": "2025-06-18",
            "capabilities": [:] as [String: Any],
            "clientInfo": ["name": "test", "version": "0"],
        ], id: "init-1")
        XCTAssertEqual(response["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(response["id"] as? String, "init-1")
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-06-18")
        let info = try XCTUnwrap(result["serverInfo"] as? [String: Any])
        XCTAssertEqual(info["name"] as? String, "MacSlice")
        XCTAssertEqual(info["version"] as? String, "1.0.0")
        let caps = try XCTUnwrap(result["capabilities"] as? [String: Any])
        XCTAssertNotNil(caps["tools"])
        XCTAssertNotNil(caps["resources"])
        XCTAssertNotNil(caps["prompts"])
        XCTAssertFalse((result["instructions"] as? String ?? "").isEmpty)
    }

    func testVersionNegotiation() async throws {
        let (server, _) = makeTestServer()
        let older = try await server.rpc("initialize", ["protocolVersion": "2024-11-05"])
        XCTAssertEqual((older["result"] as? [String: Any])?["protocolVersion"] as? String, "2024-11-05")
        let unknown = try await server.rpc("initialize", ["protocolVersion": "1999-01-01"])
        XCTAssertEqual((unknown["result"] as? [String: Any])?["protocolVersion"] as? String, MCPServer.protocolVersion)
    }

    func testNotificationsProduceNoResponse() async throws {
        let (server, _) = makeTestServer()
        let note = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": "notifications/initialized"])
        let out = await server.handle(note)
        XCTAssertNil(out)
        let cancelled = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 3],
        ])
        let out2 = await server.handle(cancelled)
        XCTAssertNil(out2)
    }

    func testPingAndNumericIDEcho() async throws {
        let (server, _) = makeTestServer()
        let response = try await server.rpc("ping", id: 42)
        XCTAssertEqual(response["id"] as? Int, 42)
        XCTAssertNotNil(response["result"] as? [String: Any])
        XCTAssertNil(response["error"])
    }

    func testToolsListSchemas() async throws {
        let (server, _) = makeTestServer()
        let response = try await server.rpc("tools/list")
        let tools = try XCTUnwrap((response["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let names = tools.compactMap { $0["name"] as? String }
        XCTAssertEqual(Set(names).count, names.count, "duplicate tool names")
        XCTAssertEqual(names, server.toolNames)
        let expected: Set<String> = [
            "get_project", "list_presets", "select_preset", "list_settings", "get_settings", "set_settings",
            "import_model", "list_primitives", "add_primitive", "transform_object", "duplicate_object",
            "remove_object", "clear_objects", "arrange_objects", "lay_flat", "analyze_object",
            "slice", "get_slice_report", "get_layer", "export_gcode", "get_gcode_excerpt", "render_view",
            "set_object_properties", "set_filament_slots", "list_calibrations", "run_calibration",
            "save_project", "open_project",
        ]
        XCTAssertEqual(Set(names), expected)
        for tool in tools {
            let name = tool["name"] as? String ?? "?"
            XCTAssertNotNil(name.range(of: "^[a-z][a-z0-9_]*$", options: .regularExpression), "\(name) is not snake_case")
            XCTAssertGreaterThan((tool["description"] as? String ?? "").count, 40, "\(name) needs a real description")
            XCTAssertFalse((tool["title"] as? String ?? "").isEmpty, "\(name) has no title")
            let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any], "\(name) has no schema")
            XCTAssertEqual(schema["type"] as? String, "object", name)
            let props = try XCTUnwrap(schema["properties"] as? [String: Any], "\(name) has no properties object")
            for (key, raw) in props {
                let prop = try XCTUnwrap(raw as? [String: Any], "\(name).\(key)")
                XCTAssertFalse((prop["description"] as? String ?? "").isEmpty, "\(name).\(key) has no description")
            }
            let required = schema["required"] as? [String] ?? []
            for key in required {
                XCTAssertNotNil(props[key], "\(name) requires undeclared property \(key)")
            }
            let annotations = try XCTUnwrap(tool["annotations"] as? [String: Any], "\(name) has no annotations")
            XCTAssertNotNil(annotations["readOnlyHint"] as? Bool, name)
            XCTAssertNotNil(annotations["destructiveHint"] as? Bool, name)
        }
        // The whole listing must survive a JSON round trip.
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: tools))
    }

    func testProtocolErrors() async throws {
        let (server, _) = makeTestServer()

        let unknownMethod = try await server.rpc("does/not/exist")
        XCTAssertEqual((unknownMethod["error"] as? [String: Any])?["code"] as? Int, -32601)

        let unknownTool = try await server.rpc("tools/call", ["name": "make_coffee", "arguments": [:] as [String: Any]])
        XCTAssertEqual((unknownTool["error"] as? [String: Any])?["code"] as? Int, -32602)

        let noName = try await server.rpc("tools/call", [:])
        XCTAssertEqual((noName["error"] as? [String: Any])?["code"] as? Int, -32602)

        let garbage = await server.handle(Data("{not json".utf8))
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(garbage)) as? [String: Any])
        XCTAssertEqual((parsed["error"] as? [String: Any])?["code"] as? Int, -32700)
        XCTAssertTrue(parsed["id"] is NSNull)

        let noMethod = await server.handle(try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 7]))
        let invalid = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(noMethod)) as? [String: Any])
        XCTAssertEqual((invalid["error"] as? [String: Any])?["code"] as? Int, -32600)
        XCTAssertEqual(invalid["id"] as? Int, 7)

        // A stray response from the client is ignored.
        let stray = await server.handle(try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 9, "result": [:] as [String: Any]]))
        XCTAssertNil(stray)
    }

    func testBatchRequests() async throws {
        let (server, _) = makeTestServer()
        let batch: [[String: Any]] = [
            ["jsonrpc": "2.0", "id": 1, "method": "ping"],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
        ]
        let out = await server.handle(try JSONSerialization.data(withJSONObject: batch))
        let responses = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(out)) as? [[String: Any]])
        XCTAssertEqual(responses.count, 2)
        XCTAssertEqual(responses.compactMap { $0["id"] as? Int }, [1, 2])
    }

    func testToolFailuresAreErrorResultsNotProtocolErrors() async throws {
        let (server, _) = makeTestServer()

        let report = try await server.tool("get_slice_report")
        XCTAssertTrue(report.isError)
        XCTAssertTrue(report.text.contains("slice"), report.text)

        let missing = try await server.tool("remove_object")
        XCTAssertTrue(missing.isError)
        XCTAssertTrue(missing.text.contains("id"), missing.text)

        let unknownArg = try await server.tool("get_project", ["bogus": 1])
        XCTAssertTrue(unknownArg.isError)
        XCTAssertTrue(unknownArg.text.contains("bogus"), unknownArg.text)

        let noSuchObject = try await server.tool("remove_object", ["id": "nope"])
        XCTAssertTrue(noSuchObject.isError)

        let emptySlice = try await server.tool("slice")
        XCTAssertTrue(emptySlice.isError)
        XCTAssertTrue(emptySlice.text.contains("nothing to slice"), emptySlice.text)

        let noFile = try await server.tool("import_model", ["path": "/definitely/not/here.stl"])
        XCTAssertTrue(noFile.isError)

        let render = try await server.tool("render_view")
        XCTAssertTrue(render.isError, "the headless host cannot render")
        XCTAssertTrue(render.text.contains("headless"), render.text)
    }

    func testGetProjectAndObjectReferences() async throws {
        let (server, host) = makeTestServer()
        let ids: [UUID] = try await host.update { model in
            model.objects.append(SceneObject(name: "Alpha", mesh: tetrahedron().centered(), position: Vec3(50, 50, 5)))
            model.objects.append(SceneObject(name: "Beta", mesh: tetrahedron(size: 20).centered(), position: Vec3(120, 80, 10)))
            return model.objects.map(\.id)
        }

        let project = try await server.tool("get_project")
        XCTAssertFalse(project.isError, project.text)
        XCTAssertEqual(project.json["object_count"] as? Int, 2)
        let objects = try XCTUnwrap(project.json["objects"] as? [[String: Any]])
        XCTAssertEqual(objects.map { $0["name"] as? String }, ["Alpha", "Beta"])
        XCTAssertEqual(objects[0]["id"] as? String, ids[0].uuidString)
        XCTAssertEqual(objects[0]["within_build_volume"] as? Bool, true)
        XCTAssertEqual(objects[1]["triangle_count"] as? Int, 4)
        let size = try XCTUnwrap(objects[1]["size_mm"] as? [Double])
        XCTAssertEqual(size, [20, 20, 20])
        XCTAssertEqual((project.json["printer"] as? [String: Any])?["id"] as? String, "test-printer")
        XCTAssertEqual((project.json["slice"] as? [String: Any])?["is_current"] as? Bool, false)
        // The text content is the same JSON.
        let textJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(project.text.utf8)) as? [String: Any])
        XCTAssertEqual(textJSON["object_count"] as? Int, 2)

        // By name: move and scale, resting on the bed.
        let moved = try await server.tool("transform_object", [
            "id": "Beta", "position": [100, 100], "scale": 0.5, "rotation_degrees": [0, 0, 90],
        ])
        XCTAssertFalse(moved.isError, moved.text)
        let beta = try XCTUnwrap(moved.json["object"] as? [String: Any])
        let pos = try XCTUnwrap(beta["position_mm"] as? [Double])
        XCTAssertEqual(pos[0], 100, accuracy: 1e-3)
        XCTAssertEqual(pos[1], 100, accuracy: 1e-3)
        let betaSize = try XCTUnwrap(beta["size_mm"] as? [Double])
        XCTAssertEqual(betaSize[2], 10, accuracy: 1e-3)
        let lo = try XCTUnwrap(beta["bounds_min_mm"] as? [Double])
        XCTAssertEqual(lo[2], 0, accuracy: 1e-3, "drop_to_bed defaults to true")
        let rot = try XCTUnwrap(beta["rotation_degrees"] as? [Double])
        XCTAssertEqual(rot[2], 90, accuracy: 0.01)

        // By 1-based index: explicit size, keep Z.
        let sized = try await server.tool("transform_object", [
            "id": "1", "size_mm": [30, 20, 10], "position": [60, 60, 40], "drop_to_bed": false,
        ])
        XCTAssertFalse(sized.isError, sized.text)
        let alpha = try XCTUnwrap(sized.json["object"] as? [String: Any])
        let alphaSize = try XCTUnwrap(alpha["size_mm"] as? [Double])
        XCTAssertEqual(alphaSize[0], 30, accuracy: 1e-3)
        XCTAssertEqual(alphaSize[1], 20, accuracy: 1e-3)
        XCTAssertEqual(alphaSize[2], 10, accuracy: 1e-3)
        XCTAssertEqual((alpha["position_mm"] as? [Double])?[2] ?? 0, 40, accuracy: 1e-3)

        // By UUID, pushing it off the bed produces a warning.
        let off = try await server.tool("transform_object", ["id": ids[0].uuidString, "translate": [-500, 0]])
        XCTAssertFalse(off.isError)
        XCTAssertNotNil(off.json["warning"])
        XCTAssertEqual((off.json["object"] as? [String: Any])?["within_build_volume"] as? Bool, false)

        let bad = try await server.tool("transform_object", ["id": "Beta", "scale": -1])
        XCTAssertTrue(bad.isError)
        let badIndex = try await server.tool("transform_object", ["id": "7", "scale": 2])
        XCTAssertTrue(badIndex.isError)

        let after = await host.model()
        XCTAssertEqual(after.objects.count, 2)
        XCTAssertEqual(after.objects[1].scale.x, 0.5, accuracy: 1e-6)
    }

    func testResourcesAndPrompts() async throws {
        let (server, _) = makeTestServer()
        let list = try await server.rpc("resources/list")
        let resources = try XCTUnwrap((list["result"] as? [String: Any])?["resources"] as? [[String: Any]])
        XCTAssertTrue(resources.contains { $0["uri"] as? String == "macslice://project" })

        let read = try await server.rpc("resources/read", ["uri": "macslice://project"])
        let contents = try XCTUnwrap((read["result"] as? [String: Any])?["contents"] as? [[String: Any]])
        let text = try XCTUnwrap(contents.first?["text"] as? String)
        XCTAssertTrue(text.contains("test-printer"))

        let missing = try await server.rpc("resources/read", ["uri": "macslice://nope"])
        XCTAssertEqual((missing["error"] as? [String: Any])?["code"] as? Int, -32002)

        let prompts = try await server.rpc("prompts/list")
        let promptList = try XCTUnwrap((prompts["result"] as? [String: Any])?["prompts"] as? [[String: Any]])
        XCTAssertTrue(promptList.contains { $0["name"] as? String == "prepare_print" })

        let prompt = try await server.rpc("prompts/get", ["name": "prepare_print", "arguments": ["goal": "fast draft"]])
        let messages = try XCTUnwrap((prompt["result"] as? [String: Any])?["messages"] as? [[String: Any]])
        let body = ((messages.first?["content"] as? [String: Any])?["text"] as? String) ?? ""
        XCTAssertTrue(body.contains("fast draft"))

        let unknownPrompt = try await server.rpc("prompts/get", ["name": "nope"])
        XCTAssertEqual((unknownPrompt["error"] as? [String: Any])?["code"] as? Int, -32602)
    }

    func testToolCallObserver() async throws {
        let (server, _) = makeTestServer()
        let seen = Recorder()
        server.onToolCall = { tool, summary in seen.add("\(tool)|\(summary)") }
        _ = try await server.tool("get_project")
        _ = try await server.tool("get_slice_report")
        XCTAssertEqual(seen.values.count, 2)
        XCTAssertTrue(seen.values[0].hasPrefix("get_project|get_project"))
        XCTAssertTrue(seen.values[1].contains("failed"))
    }

    func testHeadlessHostInvalidatesSliceOnChange() async throws {
        let host = HeadlessHost(model: ProjectModel(settings: makeTestSettings()))
        let none = await host.lastSliceResult()
        XCTAssertNil(none)
        let png = await host.renderPNG(width: 64, height: 64, preview: false)
        XCTAssertNil(png)
        let n: Int = try await host.update { model in
            model.settings.process.wallCount = 4
            return model.settings.process.wallCount
        }
        XCTAssertEqual(n, 4)
        let model = await host.model()
        XCTAssertEqual(model.settings.process.wallCount, 4)
        // A throwing update leaves the document untouched.
        struct Boom: Error {}
        do {
            try await host.update { model in
                model.settings.process.wallCount = 9
                throw Boom()
            }
            XCTFail("expected throw")
        } catch {}
        let unchanged = await host.model()
        XCTAssertEqual(unchanged.settings.process.wallCount, 4)
    }
}

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var values: [String] { lock.withLock { items } }
    func add(_ s: String) { lock.withLock { items.append(s) } }
}

final class JSONEncodingTests: XCTestCase {
    func testCompactNumbersAndEscaping() throws {
        let object: [String: Any] = [
            "b": true, "a": 9.9, "c": 20.0, "d": 3, "e": "line\n\"quoted\" / slash \u{01}",
            "f": [1.5, 2, 3] as [Any], "g": NSNull(), "h": [:] as [String: Any], "i": [Any](),
            "j": Double.nan, "k": JSON.round(Float(0.2)), "l": -0.0,
        ]
        let text = MCPServer.jsonString(object)
        XCTAssertEqual(text, #"{"a":9.9,"b":true,"c":20,"d":3,"e":"line\n\"quoted\" / slash \u0001","f":[1.5,2,3],"g":null,"h":{},"i":[],"j":null,"k":0.2,"l":0}"#)
        // Output is valid JSON that round-trips.
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(parsed["a"] as? Double, 9.9)
        XCTAssertEqual(parsed["e"] as? String, "line\n\"quoted\" / slash \u{01}")
        let pretty = MCPServer.jsonString(["x": [1, 2], "y": ["z": "w"]] as [String: Any], pretty: true)
        XCTAssertEqual(pretty, "{\n  \"x\": [1, 2],\n  \"y\": {\n    \"z\": \"w\"\n  }\n}")
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(pretty.utf8)))
    }

    func testResponseEchoesStringAndNumericIDs() async throws {
        let (server, _) = makeTestServer()
        let a = try await server.rpc("ping", id: "abc-1")
        XCTAssertEqual(a["id"] as? String, "abc-1")
        let b = try await server.rpc("ping", id: 9_007_199_254_740_993)
        XCTAssertEqual(b["id"] as? Int, 9_007_199_254_740_993)
    }
}
