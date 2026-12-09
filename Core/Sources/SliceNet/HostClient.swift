import Foundation

/// Thin HTTP layer shared by the print hosts: base URL, API-key header, error mapping, upload progress.
struct HostClient: Sendable {
    let baseURL: URL
    let apiKey: String?
    let session: URLSession

    init(baseURL: URL, apiKey: String?, session: URLSession?) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.session = session ?? Self.sharedSession
    }

    /// One private session for all print hosts: no cookies, no cache, nothing written to disk.
    private static let sharedSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 60 * 60
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    struct Response {
        var status: Int
        var data: Data
        var headers: [String: String]

        var json: Any? { try? JSONSerialization.jsonObject(with: data) }
        var object: [String: Any] { (json as? [String: Any]) ?? [:] }

        /// The server's own error text, if the body carries one.
        var message: String {
            let o = object
            for key in ["error", "message", "title", "text"] {
                if let s = o[key] as? String, !s.isEmpty { return s }
                if let inner = o[key] as? [String: Any], let s = inner["message"] as? String, !s.isEmpty { return s }
            }
            guard data.count < 400, let text = String(data: data, encoding: .utf8) else { return "" }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.hasPrefix("<") ? "" : trimmed
        }
    }

    /// `path` is appended to the base URL; each component is percent-encoded.
    func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        var url = baseURL
        for part in path.split(separator: "/") { url.appendPathComponent(String(part)) }
        guard !query.isEmpty, var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        comps.queryItems = query
        return comps.url ?? url
    }

    func request(_ method: String, _ path: String, query: [URLQueryItem] = [], headers: [String: String] = [:],
                 timeout: TimeInterval = 10) -> URLRequest {
        var req = URLRequest(url: url(path, query: query))
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("MacSlice", forHTTPHeaderField: "User-Agent")
        if let apiKey { req.setValue(apiKey, forHTTPHeaderField: "X-Api-Key") }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        return req
    }

    func send(_ req: URLRequest) async throws -> Response {
        do {
            let (data, response) = try await session.data(for: req, delegate: TaskGuard(host: baseURL.host, progress: nil))
            return try Self.wrap(data, response)
        } catch {
            throw Self.map(error)
        }
    }

    func upload(_ req: URLRequest, body: Data, progress: @escaping @Sendable (Double) -> Void) async throws -> Response {
        var req = req
        // Uploads can stall for a long time while a slow SD card writes; only give up when nothing moves.
        req.timeoutInterval = 120
        progress(0)
        do {
            let (data, response) = try await session.upload(for: req, from: body,
                                                            delegate: TaskGuard(host: baseURL.host, progress: progress))
            let out = try Self.wrap(data, response)
            if (200..<300).contains(out.status) { progress(1) }
            return out
        } catch {
            throw Self.map(error)
        }
    }

    private static func wrap(_ data: Data, _ response: URLResponse) throws -> Response {
        guard let http = response as? HTTPURLResponse else {
            throw PrintHostError.unexpectedServer("The print server sent a reply MacSlice does not understand.")
        }
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields { headers[String(describing: k).lowercased()] = String(describing: v) }
        return Response(status: http.statusCode, data: data, headers: headers)
    }

    static func map(_ error: Error) -> PrintHostError {
        if let e = error as? PrintHostError { return e }
        if error is CancellationError { return .cancelled }
        guard let e = error as? URLError else { return .unreachable(error.localizedDescription) }
        switch e.code {
        case .cancelled:
            return .cancelled
        case .appTransportSecurityRequiresSecureConnection:
            return .insecureConnectionBlocked
        case .timedOut:
            return .unreachable("It did not answer in time.")
        case .cannotFindHost, .dnsLookupFailed:
            return .unreachable("No device with that name was found on the network.")
        case .cannotConnectToHost:
            return .unreachable("Nothing is accepting connections at that address and port.")
        case .notConnectedToInternet, .networkConnectionLost:
            return .unreachable("The network connection was lost.")
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            return .unreachable("Its HTTPS certificate is not trusted by this Mac.")
        default:
            return .unreachable(e.localizedDescription)
        }
    }

    /// Errors every host reports the same way. Call for any non-2xx response the host did not handle itself.
    static func failure(_ r: Response) -> PrintHostError {
        switch r.status {
        case 401, 403:
            return .authenticationFailed
        case 409:
            return .printerBusy(r.message.isEmpty ? "The printer is busy or not ready, so the server refused the request." : r.message)
        case 413:
            return .fileTooLarge("The print server refused the file because it is too large.")
        case 507:
            return .fileTooLarge("The print server has no room left for the file.")
        default:
            return .server(status: r.status, message: r.message)
        }
    }
}

/// Per-task delegate: reports upload progress and refuses to follow a redirect to another host,
/// so the API key header is never handed to a server the user did not name.
private final class TaskGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let host: String?
    private let progress: (@Sendable (Double) -> Void)?

    init(host: String?, progress: (@Sendable (Double) -> Void)?) {
        self.host = host?.lowercased()
        self.progress = progress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard let progress, totalBytesExpectedToSend > 0 else { return }
        // Hold a little back: the server still has to store the file after the last byte arrives.
        progress(Swift.min(0.99, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.host?.lowercased() == host ? request : nil)
    }
}

/// multipart/form-data body builder.
struct MultipartForm {
    let boundary = "MacSlice-" + UUID().uuidString
    private var body = Data()

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    mutating func field(_ name: String, _ value: String) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
    }

    mutating func file(_ name: String, fileName: String, contentType: String = "application/octet-stream", data: Data) {
        let safe = fileName.replacingOccurrences(of: "\"", with: "_")
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(safe)\"\r\nContent-Type: \(contentType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n".utf8))
    }

    func finished() -> Data {
        var out = body
        out.append(Data("--\(boundary)--\r\n".utf8))
        return out
    }
}
