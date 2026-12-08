import AppKit
import Combine
import Foundation
import SliceKit
import SliceMCP

/// Bridges MCP tool calls onto the live document so AI edits appear on screen (and are undoable).
final class AppProjectHost: ProjectHost, @unchecked Sendable {
    private let state: AppState

    init(state: AppState) {
        self.state = state
    }

    func model() async -> ProjectModel {
        await MainActor.run { state.project }
    }

    func update<T: Sendable>(_ body: @Sendable (inout ProjectModel) throws -> T) async throws -> T {
        try await MainActor.run { try state.applyExternalUpdate(body) }
    }

    func slice() async throws -> SliceResult {
        try await state.sliceAndWait()
    }

    func lastSliceResult() async -> SliceResult? {
        await MainActor.run { state.isSliceCurrent ? state.sliceResult : nil }
    }

    func renderPNG(width: Int, height: Int, preview: Bool) async -> Data? {
        await MainActor.run {
            state.renderSnapshot(width: max(64, min(width, 4096)), height: max(64, min(height, 4096)), preview: preview)
        }
    }
}

/// Owns the in-app MCP server and its localhost HTTP transport.
@MainActor
final class MCPController: ObservableObject {
    static let shared = MCPController(state: .shared)

    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Keys.enabled)
            if isEnabled { start() } else { stop() }
        }
    }
    @Published private(set) var port: Int
    @Published private(set) var isRunning = false
    @Published private(set) var lastError: String?
    @Published private(set) var lastActivity: String = ""
    @Published private(set) var lastActivityDate: Date?
    /// Bumps on every served tool call — views animate a pulse off it.
    @Published private(set) var activityCount = 0

    let server: MCPServer
    private let host: AppProjectHost
    private var http: MCPHTTPServer?
    private let defaults = UserDefaults.standard

    private enum Keys {
        static let enabled = "mcp.enabled"
        static let port = "mcp.port"
    }

    private init(state: AppState) {
        defaults.register(defaults: [Keys.enabled: true, Keys.port: Int(MCPHTTPServer.defaultPort)])
        host = AppProjectHost(state: state)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        server = MCPServer(host: host, name: "MacSlice", version: version)
        isEnabled = defaults.bool(forKey: Keys.enabled)
        let saved = defaults.integer(forKey: Keys.port)
        port = (1024...65535).contains(saved) ? saved : Int(MCPHTTPServer.defaultPort)
    }

    var endpointURL: String { "http://127.0.0.1:\(port)/mcp" }

    var toolNames: [String] { server.toolNames }

    /// Path of the bundled command-line tool. It lives in Contents/Helpers because "macslice" would
    /// collide with the app executable "MacSlice" in Contents/MacOS on case-insensitive volumes.
    var bundledCLIPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/macslice").path
    }

    var hasBundledCLI: Bool {
        FileManager.default.isExecutableFile(atPath: bundledCLIPath)
    }

    var claudeCodeCommand: String {
        "claude mcp add --transport http macslice \(endpointURL)"
    }

    var stdioConfigJSON: String {
        let escaped = bundledCLIPath.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return """
        {
          "mcpServers": {
            "macslice": {
              "command": "\(escaped)",
              "args": ["mcp"]
            }
          }
        }
        """
    }

    func startIfEnabled() {
        if isEnabled && http == nil { start() }
    }

    func setPort(_ newPort: Int) {
        guard (1024...65535).contains(newPort) else {
            lastError = "Choose a port between 1024 and 65535."
            return
        }
        guard newPort != port else { return }
        port = newPort
        defaults.set(newPort, forKey: Keys.port)
        if isEnabled { start() }
    }

    func start() {
        stop()
        let transport = MCPHTTPServer(server: server, port: UInt16(port))
        transport.onActivity = { [weak self] text in
            Task { @MainActor in self?.noteActivity(text) }
        }
        do {
            try transport.start()
            http = transport
            isRunning = true
            lastError = nil
            // The listener comes up asynchronously; confirm shortly after.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard let self, self.http === transport else { return }
                self.isRunning = transport.isRunning
                if !transport.isRunning {
                    self.lastError = "Could not listen on port \(self.port). It may be in use by another app."
                }
            }
        } catch {
            http = nil
            isRunning = false
            lastError = error.localizedDescription
        }
    }

    func stop() {
        http?.onActivity = nil
        http?.stop()
        http = nil
        isRunning = false
    }

    private func noteActivity(_ text: String) {
        lastActivity = text
        lastActivityDate = Date()
        activityCount &+= 1
    }
}
