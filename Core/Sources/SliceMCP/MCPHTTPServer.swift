import Foundation
import Network

/// Minimal localhost-only HTTP transport (MCP "Streamable HTTP", JSON responses) for the running app.
/// Endpoint: `POST http://127.0.0.1:<port>/mcp`.
public final class MCPHTTPServer: @unchecked Sendable {
    public static let defaultPort: UInt16 = 47821

    public enum ServerError: Error, LocalizedError {
        case startFailed(String)
        public var errorDescription: String? {
            switch self {
            case .startFailed(let why): return "The MCP server could not start: \(why)"
            }
        }
    }

    private let server: MCPServer
    private let configuredPort: UInt16
    private let queue = DispatchQueue(label: "macslice.mcp.http")
    private let lock = NSLock()
    private var listener: NWListener?
    private var boundPort: UInt16?
    private var connections: [ObjectIdentifier: HTTPConnection] = [:]
    private var activity: (@Sendable (String) -> Void)?
    private let sessionID = UUID().uuidString

    /// - Parameter port: TCP port on 127.0.0.1; 0 picks a free port (read `port` after `start()`).
    public init(server: MCPServer, port: UInt16 = MCPHTTPServer.defaultPort) {
        self.server = server
        self.configuredPort = port
    }

    deinit {
        listener?.cancel()
    }

    /// The port being listened on (the configured port until started).
    public var port: UInt16 { lock.withLock { boundPort ?? configuredPort } }
    public var isRunning: Bool { lock.withLock { listener != nil } }
    /// `http://127.0.0.1:<port>/mcp`
    public var endpointURL: URL { URL(string: "http://127.0.0.1:\(port)/mcp")! }

    /// Called (on an arbitrary queue) with a short description each time a tool call is served.
    public var onActivity: (@Sendable (String) -> Void)? {
        get { lock.withLock { activity } }
        set { lock.withLock { activity = newValue } }
    }

    public func start() throws {
        if isRunning { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback),
                                                 port: NWEndpoint.Port(rawValue: configuredPort) ?? .any)
        let l: NWListener
        do {
            l = try NWListener(using: params)
        } catch {
            throw ServerError.startFailed(error.localizedDescription)
        }
        let ready = DispatchSemaphore(value: 0)
        let failure = FailureBox()
        l.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ready.signal()
            case .failed(let error), .waiting(let error):
                failure.set(error.localizedDescription)
                ready.signal()
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        l.start(queue: queue)
        if ready.wait(timeout: .now() + 3) == .timedOut {
            l.cancel()
            throw ServerError.startFailed("timed out opening port \(configuredPort)")
        }
        if let why = failure.value {
            l.cancel()
            throw ServerError.startFailed("port \(configuredPort): \(why)")
        }
        l.stateUpdateHandler = nil
        server.onToolCall = { [weak self] tool, summary in
            self?.onActivity?(summary)
        }
        let raced: Bool = lock.withLock {
            if listener != nil { return true }
            listener = l
            boundPort = l.port?.rawValue
            return false
        }
        if raced { l.cancel() }
    }

    public func stop() {
        let (l, conns): (NWListener?, [HTTPConnection]) = lock.withLock {
            let out = (listener, Array(connections.values))
            listener = nil
            boundPort = nil
            connections.removeAll()
            return out
        }
        l?.cancel()
        for c in conns { c.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        // Belt and braces: the listener is bound to loopback, but refuse anything else anyway.
        if case .hostPort(let host, _) = connection.endpoint, !Self.isLoopback(host) {
            connection.cancel()
            return
        }
        let c = HTTPConnection(connection: connection, queue: queue, owner: self)
        lock.withLock { connections[ObjectIdentifier(c)] = c }
        c.start()
    }

    fileprivate func connectionClosed(_ c: HTTPConnection) {
        lock.withLock { connections[ObjectIdentifier(c)] = nil }
    }

    private static func isLoopback(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let a): return a.isLoopback
        case .ipv6(let a): return a.isLoopback
        case .name(let n, _): return n == "localhost"
        @unknown default: return false
        }
    }

    // MARK: - Request handling

    private static func isLoopbackHostName(_ raw: String) -> Bool {
        var h = raw.lowercased()
        if h.hasPrefix("[") {
            // [::1]:port
            if let end = h.firstIndex(of: "]") { h = String(h[h.index(after: h.startIndex)..<end]) }
        } else if let colon = h.lastIndex(of: ":"), h.filter({ $0 == ":" }).count == 1 {
            h = String(h[..<colon])
        }
        return h == "localhost" || h == "127.0.0.1" || h == "::1" || h.hasSuffix(".localhost")
    }

    private static func isLoopbackOrigin(_ origin: String) -> Bool {
        guard let comps = URLComponents(string: origin), let host = comps.host else { return false }
        return isLoopbackHostName(host)
    }

    fileprivate func respond(to request: HTTPRequest) async -> HTTPResponse {
        // DNS-rebinding protection: both Host and Origin (when present) must be loopback.
        if let hostHeader = request.headers["host"], !Self.isLoopbackHostName(hostHeader) {
            return .text(403, "Forbidden: this server only answers requests addressed to localhost.")
        }
        var cors: [(String, String)] = []
        if let origin = request.headers["origin"] {
            guard Self.isLoopbackOrigin(origin) else {
                return .text(403, "Forbidden: cross-origin requests are not allowed.")
            }
            cors = [("Access-Control-Allow-Origin", origin), ("Vary", "Origin")]
        }
        let path = request.path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? "/"

        if request.method == "OPTIONS" {
            return HTTPResponse(status: 204, headers: cors + [
                ("Access-Control-Allow-Methods", "POST, OPTIONS"),
                ("Access-Control-Allow-Headers", "Content-Type, Accept, Authorization, Mcp-Session-Id, Mcp-Protocol-Version, Last-Event-ID"),
                ("Access-Control-Max-Age", "600"),
            ], body: Data())
        }
        if path == "/health" && request.method == "GET" {
            return .json(200, JSON.data(["status": "ok", "name": server.name, "version": server.version]), extra: cors)
        }
        guard path == "/mcp" || path == "/mcp/" || path == "/" else {
            return .text(404, "Not found. The MCP endpoint is POST /mcp.", extra: cors)
        }
        guard request.method == "POST" else {
            // No server-initiated SSE stream and no client-terminated sessions.
            return .text(405, "Method not allowed. Use POST /mcp.", extra: cors + [("Allow", "POST, OPTIONS")])
        }
        guard !request.body.isEmpty else {
            return .text(400, "Empty request body; expected a JSON-RPC message.", extra: cors)
        }
        var headers = cors
        if let obj = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
           obj["method"] as? String == "initialize" {
            headers.append(("Mcp-Session-Id", sessionID))
        }
        guard let response = await server.handle(request.body) else {
            return HTTPResponse(status: 202, headers: headers, body: Data())
        }
        return .json(200, response, extra: headers)
    }
}

private final class FailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var message: String?
    var value: String? { lock.withLock { message } }
    func set(_ m: String) { lock.withLock { if message == nil { message = m } } }
}

// MARK: - HTTP plumbing

struct HTTPRequest {
    var method: String
    var path: String
    /// Lower-cased header names.
    var headers: [String: String]
    var body: Data

    var wantsClose: Bool { headers["connection"]?.lowercased().contains("close") ?? false }
}

struct HTTPResponse {
    var status: Int
    var headers: [(String, String)]
    var body: Data

    static func json(_ status: Int, _ body: Data, extra: [(String, String)] = []) -> HTTPResponse {
        HTTPResponse(status: status, headers: extra + [("Content-Type", "application/json")], body: body)
    }

    static func text(_ status: Int, _ message: String, extra: [(String, String)] = []) -> HTTPResponse {
        HTTPResponse(status: status, headers: extra + [("Content-Type", "text/plain; charset=utf-8")],
                     body: Data((message + "\n").utf8))
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        default: return "Error"
        }
    }

    func serialized(close: Bool) -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        if status != 204 { head += "Content-Length: \(body.count)\r\n" }
        head += "Connection: \(close ? "close" : "keep-alive")\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }
}

enum HTTPParseError: Error {
    case malformed
    case headerTooLarge
    case bodyTooLarge
}

enum HTTPParser {
    static let maxHeaderBytes = 64 * 1024
    static let maxBodyBytes = 64 * 1024 * 1024
    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let crlf = Data("\r\n".utf8)

    /// Extracts one complete request from the front of `buffer`, or returns nil when more bytes are needed.
    static func next(from buffer: inout Data) throws -> HTTPRequest? {
        guard let headRange = buffer.range(of: headerEnd) else {
            if buffer.count > maxHeaderBytes { throw HTTPParseError.headerTooLarge }
            return nil
        }
        let headData = buffer.subdata(in: buffer.startIndex..<headRange.lowerBound)
        guard headData.count <= maxHeaderBytes, let head = String(data: headData, encoding: .utf8) else {
            throw HTTPParseError.headerTooLarge
        }
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { throw HTTPParseError.malformed }
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count >= 2 else { throw HTTPParseError.malformed }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        let bodyStart = headRange.upperBound
        var body = Data()
        var consumedEnd: Data.Index

        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            var cursor = bodyStart
            while true {
                guard let lineEnd = buffer.range(of: crlf, in: cursor..<buffer.endIndex) else { return nil }
                let sizeText = String(decoding: buffer[cursor..<lineEnd.lowerBound], as: UTF8.self)
                    .split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
                guard let size = Int(sizeText, radix: 16), size >= 0 else { throw HTTPParseError.malformed }
                let chunkStart = lineEnd.upperBound
                if size == 0 {
                    // Skip optional trailers up to the terminating blank line.
                    if buffer.distance(from: chunkStart, to: buffer.endIndex) >= 2,
                       buffer[chunkStart..<buffer.index(chunkStart, offsetBy: 2)] == crlf {
                        consumedEnd = buffer.index(chunkStart, offsetBy: 2)
                    } else if let trailerEnd = buffer.range(of: headerEnd, in: chunkStart..<buffer.endIndex) {
                        consumedEnd = trailerEnd.upperBound
                    } else {
                        return nil
                    }
                    break
                }
                guard body.count + size <= maxBodyBytes else { throw HTTPParseError.bodyTooLarge }
                guard buffer.distance(from: chunkStart, to: buffer.endIndex) >= size + 2 else { return nil }
                let chunkEnd = buffer.index(chunkStart, offsetBy: size)
                body.append(buffer[chunkStart..<chunkEnd])
                cursor = buffer.index(chunkEnd, offsetBy: 2)
            }
        } else {
            let length = Int(headers["content-length"] ?? "0") ?? -1
            guard length >= 0 else { throw HTTPParseError.malformed }
            guard length <= maxBodyBytes else { throw HTTPParseError.bodyTooLarge }
            guard buffer.distance(from: bodyStart, to: buffer.endIndex) >= length else { return nil }
            consumedEnd = buffer.index(bodyStart, offsetBy: length)
            body = buffer.subdata(in: bodyStart..<consumedEnd)
        }
        buffer = Data(buffer[consumedEnd...])
        return HTTPRequest(method: String(requestLine[0]).uppercased(), path: String(requestLine[1]),
                           headers: headers, body: body)
    }
}

/// One TCP connection; all state is confined to the server's serial queue.
private final class HTTPConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private weak var owner: MCPHTTPServer?
    private var buffer = Data()
    private var busy = false
    private var closed = false
    private var peerFinished = false

    init(connection: NWConnection, queue: DispatchQueue, owner: MCPHTTPServer) {
        self.connection = connection
        self.queue = queue
        self.owner = owner
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.finish()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    func cancel() {
        queue.async { self.close() }
    }

    private func receive() {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.buffer.append(data) }
            if isComplete || error != nil { self.peerFinished = true }
            self.pump()
        }
    }

    /// Parses and serves the next buffered request, or waits for more bytes.
    private func pump() {
        guard !closed, !busy else { return }
        let request: HTTPRequest?
        do {
            request = try HTTPParser.next(from: &buffer)
        } catch HTTPParseError.headerTooLarge {
            send(.text(431, "Request headers too large."), close: true)
            return
        } catch HTTPParseError.bodyTooLarge {
            send(.text(413, "Request body too large."), close: true)
            return
        } catch {
            send(.text(400, "Malformed HTTP request."), close: true)
            return
        }
        guard let request else {
            if peerFinished { close() } else { receive() }
            return
        }
        guard let owner else {
            close()
            return
        }
        busy = true
        Task {
            let response = await owner.respond(to: request)
            self.queue.async {
                self.busy = false
                self.send(response, close: request.wantsClose || self.peerFinished)
            }
        }
    }

    private func send(_ response: HTTPResponse, close shouldClose: Bool) {
        guard !closed else { return }
        connection.send(content: response.serialized(close: shouldClose), completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if shouldClose || error != nil {
                self.close()
            } else {
                self.pump()
            }
        })
    }

    private func close() {
        guard !closed else { return }
        connection.cancel()
        finish()
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        owner?.connectionClosed(self)
    }
}
