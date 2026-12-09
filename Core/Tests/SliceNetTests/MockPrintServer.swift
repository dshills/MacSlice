import Foundation
import Network

/// A tiny HTTP/1.1 server bound to 127.0.0.1 on a free port. It records every request and answers
/// from a handler, so the tests exercise the real URLSession stack without leaving this machine.
final class MockPrintServer: @unchecked Sendable {
    struct Request: Sendable {
        var method: String
        /// Path as sent on the request line, without the query.
        var path: String
        var query: String
        /// Header names lower-cased.
        var headers: [String: String]
        var body: Data

        var bodyText: String { String(decoding: body, as: UTF8.self) }
    }

    struct Reply: Sendable {
        var status: Int
        var body: Data
        var headers: [String: String] = [:]
        /// Seconds to wait before answering.
        var delay: Double = 0

        static func json(_ status: Int = 200, _ text: String) -> Reply {
            Reply(status: status, body: Data(text.utf8), headers: ["Content-Type": "application/json"])
        }
        static func empty(_ status: Int) -> Reply { Reply(status: status, body: Data()) }
    }

    typealias Handler = @Sendable (Request) -> Reply

    private let queue = DispatchQueue(label: "mock.print.server")
    private let lock = NSLock()
    private var listener: NWListener?
    private var recorded: [Request] = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let handler: Handler
    private(set) var port: UInt16 = 0

    var baseAddress: String { "127.0.0.1:\(port)" }
    var requests: [Request] { lock.withLock { recorded } }
    func requests(_ method: String, _ path: String) -> [Request] {
        requests.filter { $0.method == method && $0.path == path }
    }

    init(handler: @escaping Handler) throws {
        self.handler = handler
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let l = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        guard let p = l.port?.rawValue, p != 0 else {
            l.cancel()
            throw NSError(domain: "MockPrintServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "listener did not start"])
        }
        port = p
        listener = l
    }

    func stop() {
        listener?.cancel()
        listener = nil
        let open = lock.withLock { () -> [NWConnection] in
            let c = Array(connections.values)
            connections.removeAll()
            return c
        }
        for c in open { c.cancel() }
    }

    deinit { stop() }

    private func accept(_ c: NWConnection) {
        lock.withLock { connections[ObjectIdentifier(c)] = c }
        c.start(queue: queue)
        read(c, buffer: Data())
    }

    private func read(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                self.lock.withLock { self.recorded.append(request) }
                let reply = self.handler(request)
                self.queue.asyncAfter(deadline: .now() + reply.delay) { self.write(c, reply) }
            } else if done || error != nil {
                self.close(c)
            } else {
                self.read(c, buffer: buffer)
            }
        }
    }

    private func close(_ c: NWConnection) {
        c.cancel()
        lock.withLock { connections[ObjectIdentifier(c)] = nil }
    }

    private func write(_ c: NWConnection, _ reply: Reply) {
        let reason = [200: "OK", 201: "Created", 204: "No Content", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
                      409: "Conflict", 413: "Payload Too Large", 500: "Internal Server Error", 507: "Insufficient Storage"][reply.status] ?? "Status"
        var head = "HTTP/1.1 \(reply.status) \(reason)\r\nContent-Length: \(reply.body.count)\r\nConnection: close\r\n"
        for (k, v) in reply.headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(reply.body)
        c.send(content: out, completion: .contentProcessed { [weak self] _ in self?.close(c) })
    }

    /// Returns the request once the header block and the whole `Content-Length` body have arrived.
    private static func parse(_ buffer: Data) -> Request? {
        guard let split = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[buffer.startIndex..<split.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = buffer[split.upperBound...]
        guard body.count >= length else { return nil }
        let target = String(first[1])
        let parts = target.split(separator: "?", maxSplits: 1)
        return Request(method: String(first[0]), path: String(parts.first ?? ""),
                       query: parts.count > 1 ? String(parts[1]) : "", headers: headers, body: Data(body.prefix(length)))
    }

    /// A loopback port with nothing listening on it.
    static func closedPort() throws -> UInt16 {
        let s = try MockPrintServer { _ in .empty(200) }
        let p = s.port
        s.stop()
        Thread.sleep(forTimeInterval: 0.1)
        return p
    }
}

/// Collects progress callbacks from any thread.
final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Double] = []
    var values: [Double] { lock.withLock { stored } }
    func add(_ v: Double) { lock.withLock { stored.append(v) } }
}
