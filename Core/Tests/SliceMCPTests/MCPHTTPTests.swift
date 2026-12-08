import XCTest
import SliceKit
@testable import SliceMCP

final class MCPHTTPTests: XCTestCase {
    private func post(_ url: URL, _ object: Any, headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: object)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, try XCTUnwrap(response as? HTTPURLResponse))
    }

    func testHTTPRoundTrip() async throws {
        let (server, _) = makeTestServer()
        let http = MCPHTTPServer(server: server, port: 0)
        XCTAssertFalse(http.isRunning)
        try http.start()
        try http.start() // idempotent
        defer { http.stop() }
        XCTAssertTrue(http.isRunning)
        XCTAssertNotEqual(http.port, 0)
        let url = http.endpointURL

        let activity = Recorder()
        http.onActivity = { activity.add($0) }

        // initialize
        let (initData, initResponse) = try await post(url, [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": "2025-06-18", "capabilities": [:] as [String: Any],
                       "clientInfo": ["name": "xctest", "version": "1"]],
        ])
        XCTAssertEqual(initResponse.statusCode, 200)
        XCTAssertTrue((initResponse.value(forHTTPHeaderField: "Content-Type") ?? "").contains("application/json"))
        XCTAssertNotNil(initResponse.value(forHTTPHeaderField: "Mcp-Session-Id"))
        let initJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: initData) as? [String: Any])
        XCTAssertEqual(((initJSON["result"] as? [String: Any])?["serverInfo"] as? [String: Any])?["name"] as? String, "MacSlice")

        // notification → 202, empty body
        let (noteData, noteResponse) = try await post(url, ["jsonrpc": "2.0", "method": "notifications/initialized"])
        XCTAssertEqual(noteResponse.statusCode, 202)
        XCTAssertTrue(noteData.isEmpty)

        // tools/list and a tool call on the same (keep-alive) session
        let (listData, listResponse) = try await post(url, ["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        XCTAssertEqual(listResponse.statusCode, 200)
        let listJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: listData) as? [String: Any])
        let tools = try XCTUnwrap((listJSON["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertGreaterThan(tools.count, 15)

        let (callData, callResponse) = try await post(url, [
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": ["name": "get_project", "arguments": [:] as [String: Any]],
        ])
        XCTAssertEqual(callResponse.statusCode, 200)
        let callJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: callData) as? [String: Any])
        let structured = (callJSON["result"] as? [String: Any])?["structuredContent"] as? [String: Any]
        XCTAssertEqual(structured?["object_count"] as? Int, 0)
        XCTAssertEqual(activity.values.count, 1)
        XCTAssertTrue(activity.values.first?.hasPrefix("get_project") ?? false)

        // GET is not offered (no SSE stream)
        var get = URLRequest(url: url)
        get.httpMethod = "GET"
        let (_, getResponse) = try await URLSession.shared.data(for: get)
        XCTAssertEqual((getResponse as? HTTPURLResponse)?.statusCode, 405)

        // health check
        let (healthData, healthResponse) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(http.port)/health")!)
        XCTAssertEqual((healthResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: healthData, as: UTF8.self).contains("ok"))

        // unknown path
        let (_, missing) = try await post(URL(string: "http://127.0.0.1:\(http.port)/other")!, ["jsonrpc": "2.0", "id": 4, "method": "ping"])
        XCTAssertEqual(missing.statusCode, 404)

        // cross-origin browser request is refused, loopback origin is allowed
        let (_, evil) = try await post(url, ["jsonrpc": "2.0", "id": 5, "method": "ping"], headers: ["Origin": "https://evil.example"])
        XCTAssertEqual(evil.statusCode, 403)
        let (_, local) = try await post(url, ["jsonrpc": "2.0", "id": 6, "method": "ping"], headers: ["Origin": "http://localhost:3000"])
        XCTAssertEqual(local.statusCode, 200)
        XCTAssertEqual(local.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), "http://localhost:3000")

        // malformed JSON still gets a JSON-RPC parse error
        var bad = URLRequest(url: url)
        bad.httpMethod = "POST"
        bad.httpBody = Data("{oops".utf8)
        let (badData, badResponse) = try await URLSession.shared.data(for: bad)
        XCTAssertEqual((badResponse as? HTTPURLResponse)?.statusCode, 200)
        let badJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: badData) as? [String: Any])
        XCTAssertEqual((badJSON["error"] as? [String: Any])?["code"] as? Int, -32700)

        // stop / restart
        http.stop()
        http.stop()
        XCTAssertFalse(http.isRunning)
        try http.start()
        XCTAssertTrue(http.isRunning)
        let (_, again) = try await post(http.endpointURL, ["jsonrpc": "2.0", "id": 7, "method": "ping"])
        XCTAssertEqual(again.statusCode, 200)
    }

    func testPortConflictThrows() throws {
        let (server, _) = makeTestServer()
        let first = MCPHTTPServer(server: server, port: 0)
        try first.start()
        defer { first.stop() }
        let second = MCPHTTPServer(server: server, port: first.port)
        XCTAssertThrowsError(try second.start())
        XCTAssertFalse(second.isRunning)
    }

    func testParserHandlesSplitAndChunkedBodies() throws {
        var buffer = Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 11\r\n\r\nhello".utf8)
        XCTAssertNil(try HTTPParser.next(from: &buffer), "body incomplete")
        buffer.append(Data(" worldPOST /next HTTP/1.1\r\n".utf8))
        let first = try XCTUnwrap(try HTTPParser.next(from: &buffer))
        XCTAssertEqual(first.method, "POST")
        XCTAssertEqual(first.path, "/mcp")
        XCTAssertEqual(String(decoding: first.body, as: UTF8.self), "hello world")
        XCTAssertEqual(first.headers["host"], "127.0.0.1")
        XCTAssertNil(try HTTPParser.next(from: &buffer), "second request incomplete")

        var chunked = Data("POST /mcp HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n".utf8)
        let second = try XCTUnwrap(try HTTPParser.next(from: &chunked))
        XCTAssertEqual(String(decoding: second.body, as: UTF8.self), "hello world")
        XCTAssertTrue(chunked.isEmpty)

        var garbage = Data("nonsense\r\n\r\n".utf8)
        XCTAssertThrowsError(try HTTPParser.next(from: &garbage))
    }
}
