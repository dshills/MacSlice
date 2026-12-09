import Foundation
import SliceKit

/// Outcome of running one tool directly (see `MCPServer.callTool`).
public struct MCPToolResult: @unchecked Sendable {
    public let isError: Bool
    /// The text content returned to the model (JSON for successful calls, a message for failures).
    public let text: String
    /// Structured result, when the tool produced one.
    public let json: [String: Any]?
    /// PNG bytes for image-producing tools.
    public let imagePNG: Data?
}

/// Transport-independent MCP server: feed it one JSON-RPC message, get the response (nil for notifications).
public final class MCPServer: @unchecked Sendable {
    public static let protocolVersion = "2025-06-18"
    static let supportedVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    let host: any ProjectHost
    public let name: String
    public let version: String
    let tools: [MCPTool]
    private let toolIndex: [String: MCPTool]

    private let stateLock = NSLock()
    private var toolCallObserver: (@Sendable (String, String) -> Void)?
    private var gcodeCache: (key: String, text: String, lines: [Substring])?

    public init(host: any ProjectHost, name: String = "MacSlice", version: String = "1.0.0") {
        self.host = host
        self.name = name
        self.version = version
        let tools = ToolCatalog.all()
        self.tools = tools
        self.toolIndex = Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) })
    }

    /// Serialises a JSON object (dictionaries, arrays, strings, numbers, booleans) with sorted keys and
    /// compact numbers — the same encoder the tool results use.
    public static func jsonString(_ object: Any, pretty: Bool = false) -> String {
        JSON.string(object, pretty: pretty)
    }

    /// Names of the registered tools (for display in the app's settings).
    public var toolNames: [String] { tools.map(\.name) }

    /// Called after every tool call with the tool name and a one-line summary (arbitrary thread).
    public var onToolCall: (@Sendable (_ tool: String, _ summary: String) -> Void)? {
        get { stateLock.withLock { toolCallObserver } }
        set { stateLock.withLock { toolCallObserver = newValue } }
    }

    // MARK: - JSON-RPC

    public func handle(_ message: Data) async -> Data? {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: message, options: [.fragmentsAllowed])
        } catch {
            return JSON.data(Self.errorResponse(id: NSNull(), code: -32700, message: "Parse error: body is not valid JSON."))
        }
        if let batch = parsed as? [Any] {
            guard !batch.isEmpty else {
                return JSON.data(Self.errorResponse(id: NSNull(), code: -32600, message: "Invalid request: empty batch."))
            }
            var responses: [Any] = []
            for item in batch {
                if let r = await handleOne(item) { responses.append(r) }
            }
            return responses.isEmpty ? nil : JSON.data(responses)
        }
        guard let response = await handleOne(parsed) else { return nil }
        return JSON.data(response)
    }

    private static func errorResponse(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message] as [String: Any]]
    }

    private enum Outcome {
        case result([String: Any])
        case error(code: Int, message: String)
    }

    private func handleOne(_ raw: Any) async -> [String: Any]? {
        guard let msg = raw as? [String: Any] else {
            return Self.errorResponse(id: NSNull(), code: -32600, message: "Invalid request: expected a JSON object.")
        }
        let id = msg["id"]
        guard let method = msg["method"] as? String else {
            // A response to a request we never sent — ignore; anything else is malformed.
            if msg["result"] != nil || msg["error"] != nil { return nil }
            return Self.errorResponse(id: id ?? NSNull(), code: -32600, message: "Invalid request: missing 'method'.")
        }
        guard let id, !(id is NSNull) else {
            // Notification (notifications/initialized, notifications/cancelled, …): nothing to answer.
            return nil
        }
        let params = msg["params"] as? [String: Any] ?? [:]
        switch await dispatch(method: method, params: params) {
        case .result(let r):
            return ["jsonrpc": "2.0", "id": id, "result": r]
        case .error(let code, let message):
            return Self.errorResponse(id: id, code: code, message: message)
        }
    }

    private func dispatch(method: String, params: [String: Any]) async -> Outcome {
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String
            let negotiated = requested.flatMap { Self.supportedVersions.contains($0) ? $0 : nil } ?? Self.protocolVersion
            return .result([
                "protocolVersion": negotiated,
                "capabilities": [
                    "tools": ["listChanged": false],
                    "resources": ["listChanged": false, "subscribe": false],
                    "prompts": ["listChanged": false],
                ] as [String: Any],
                "serverInfo": ["name": name, "title": "MacSlice 3D-print slicer", "version": version],
                "instructions": Self.instructions,
            ])
        case "ping":
            return .result([:])
        case "tools/list":
            return .result(["tools": tools.map { $0.listing }])
        case "tools/call":
            guard let toolName = params["name"] as? String else {
                return .error(code: -32602, message: "Invalid params: 'name' is required.")
            }
            guard toolIndex[toolName] != nil else {
                return .error(code: -32602, message: "Unknown tool: \(toolName)")
            }
            let rawArgs = params["arguments"]
            let args: [String: Any]
            if rawArgs == nil || rawArgs is NSNull {
                args = [:]
            } else if let a = rawArgs as? [String: Any] {
                args = a
            } else {
                return .error(code: -32602, message: "Invalid params: 'arguments' must be an object.")
            }
            return .result(await runTool(toolName, arguments: args).payload)
        case "resources/list":
            return .result(["resources": Resources.list])
        case "resources/templates/list":
            return .result(["resourceTemplates": [Any]()])
        case "resources/read":
            guard let uri = params["uri"] as? String else {
                return .error(code: -32602, message: "Invalid params: 'uri' is required.")
            }
            do {
                guard let contents = try await Resources.read(uri: uri, server: self) else {
                    return .error(code: -32002, message: "Resource not found: \(uri)")
                }
                return .result(["contents": [contents]])
            } catch {
                return .error(code: -32603, message: error.localizedDescription)
            }
        case "prompts/list":
            return .result(["prompts": Prompts.list])
        case "prompts/get":
            guard let promptName = params["name"] as? String else {
                return .error(code: -32602, message: "Invalid params: 'name' is required.")
            }
            let promptArgs = params["arguments"] as? [String: Any] ?? [:]
            guard let prompt = Prompts.get(name: promptName, arguments: promptArgs) else {
                return .error(code: -32602, message: "Unknown prompt: \(promptName)")
            }
            return .result(prompt)
        case "logging/setLevel":
            return .result([:])
        default:
            return .error(code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: - Tools

    struct ToolRun {
        let payload: [String: Any]
        let result: MCPToolResult
    }

    /// Runs a tool without going through JSON-RPC (used by the CLI and tests).
    public func callTool(_ name: String, arguments: [String: Any] = [:]) async -> MCPToolResult {
        guard toolIndex[name] != nil else {
            return MCPToolResult(isError: true, text: "Unknown tool: \(name)", json: nil, imagePNG: nil)
        }
        return await runTool(name, arguments: arguments).result
    }

    private func runTool(_ name: String, arguments: [String: Any]) async -> ToolRun {
        guard let tool = toolIndex[name] else {
            return Self.failure("Unknown tool: \(name)")
        }
        let run: ToolRun
        do {
            if let required = tool.inputSchema["required"] as? [String] {
                let missing = required.filter { arguments[$0] == nil || arguments[$0] is NSNull }
                if !missing.isEmpty {
                    throw ToolError("Missing required argument(s): \(missing.joined(separator: ", ")).")
                }
            }
            if let known = tool.inputSchema["properties"] as? [String: Any] {
                let unknown = arguments.keys.filter { known[$0] == nil }.sorted()
                if !unknown.isEmpty {
                    throw ToolError("Unknown argument(s) for \(name): \(unknown.joined(separator: ", ")). "
                        + "Allowed: \(known.keys.sorted().joined(separator: ", ")).")
                }
            }
            let output = try await tool.handler(self, ToolArguments(dict: arguments))
            run = Self.success(output)
        } catch is CancellationError {
            run = Self.failure("The operation was cancelled.")
        } catch {
            run = Self.failure(error.localizedDescription)
        }
        if let observer = onToolCall {
            observer(name, Self.summary(tool: name, arguments: arguments, failed: run.result.isError))
        }
        return run
    }

    private static func success(_ output: ToolOutput) -> ToolRun {
        switch output {
        case .json(let dict, let isError):
            let text = JSON.string(dict)
            var payload: [String: Any] = [
                "content": [["type": "text", "text": text]],
                "structuredContent": dict,
            ]
            if isError { payload["isError"] = true }
            return ToolRun(payload: payload,
                           result: MCPToolResult(isError: isError, text: text, json: dict, imagePNG: nil))
        case .image(let png, let info):
            let text = JSON.string(info)
            let payload: [String: Any] = [
                "content": [
                    ["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"],
                    ["type": "text", "text": text],
                ]
            ]
            return ToolRun(payload: payload,
                           result: MCPToolResult(isError: false, text: text, json: info, imagePNG: png))
        }
    }

    private static func failure(_ message: String) -> ToolRun {
        ToolRun(payload: ["content": [["type": "text", "text": message]], "isError": true],
                result: MCPToolResult(isError: true, text: message, json: nil, imagePNG: nil))
    }

    private static func summary(tool: String, arguments: [String: Any], failed: Bool) -> String {
        var s = tool
        if !arguments.isEmpty {
            var a = JSON.string(arguments)
            if a.count > 90 { a = String(a.prefix(90)) + "…" }
            s += " " + a
        }
        if failed { s += " — failed" }
        return s
    }

    // MARK: - G-code cache

    /// G-code for a slice, generated once per distinct result.
    func gcode(for result: SliceResult, generate: (SliceResult) -> String) -> (text: String, lines: [Substring]) {
        let key = "\(result.layers.count)|\(result.moveCount)|\(result.stats.totalTime)|\(result.stats.filamentLength)|\(result.settings.hashValue)"
        if let c = stateLock.withLock({ gcodeCache }), c.key == key {
            return (c.text, c.lines)
        }
        let text = generate(result)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        stateLock.withLock { gcodeCache = (key, text, lines) }
        return (text, lines)
    }

    // MARK: - stdio transport

    /// Blocks reading newline-delimited JSON-RPC from stdin and writing responses to stdout until EOF.
    public func runStdio() async {
        let out = FileHandle.standardOutput
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard var response = await handle(Data(trimmed.utf8)) else { continue }
            response.append(0x0A)
            do {
                try out.write(contentsOf: response)
            } catch {
                FileHandle.standardError.write(Data("macslice: stdout closed (\(error.localizedDescription))\n".utf8))
                return
            }
        }
    }

    static let instructions = """
    MacSlice is a 3D-print slicer. Typical flow: get_project → import_model or add_primitive → \
    (lay_flat / transform_object / arrange_objects) → analyze_object to check overhangs and fit → \
    select_preset and set_settings (discover keys with list_settings) → slice → get_slice_report → export_gcode. \
    All lengths are millimetres. Bed coordinates: origin at the front-left corner, X right, Y back, Z up. \
    Objects can be referenced by UUID, exact name, or 1-based index. Changing objects or settings invalidates \
    the previous slice; call slice again before exporting. \
    Advanced: set_object_properties gives one object its own settings (overrides), a filament slot, or a helper \
    role (modifier = different infill inside its volume, support_blocker, support_enforcer; add helpers with \
    add_primitive role=…). Multi-material: set_filament_slots loads the filaments, filament slots are 1-based, \
    and the slice report then lists per_slot usage and tool_change_count. Calibration: list_calibrations / \
    run_calibration replace the plate with a test print (temperature, pressure advance, retraction, max flow, \
    flow rate, first layer). save_project / open_project store and restore the whole project as a .3mf file.
    """
}
