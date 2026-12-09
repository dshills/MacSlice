import Foundation

/// Print servers MacSlice can send G-code to.
public enum PrintHostKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case octoPrint
    case prusaLink
    case moonraker

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .octoPrint: return "OctoPrint"
        case .prusaLink: return "PrusaLink"
        case .moonraker: return "Klipper (Moonraker)"
        }
    }

    /// Moonraker installations on a trusted network usually run without a key.
    public var requiresAPIKey: Bool { self != .moonraker }

    /// Where the user finds the key, for the settings pane.
    public var apiKeyHint: String {
        switch self {
        case .octoPrint: return "OctoPrint ▸ Settings ▸ Application Keys (or API)."
        case .prusaLink: return "Printer menu ▸ Settings ▸ Network ▸ PrusaLink, or the PrusaLink web page ▸ Settings ▸ API key."
        case .moonraker: return "Only needed when Moonraker requires authorisation; get it from /access/api_key."
        }
    }

    public var addressPlaceholder: String {
        switch self {
        case .octoPrint: return "octopi.local"
        case .prusaLink: return "prusalink.local or 192.168.1.50"
        case .moonraker: return "mainsailos.local or 192.168.1.60:7125"
        }
    }
}

/// Where the print server is. The API key is deliberately not part of this value: it lives in the Keychain
/// and is handed to `PrintHosts.make` at call time.
public struct PrintHostConfig: Codable, Hashable, Sendable {
    public var kind: PrintHostKind
    /// Host name or IP address, optionally with scheme, port and path prefix:
    /// `octopi.local`, `192.168.1.20:5000`, `https://printer.example.com/octoprint`.
    public var address: String
    /// Default for the "start printing after upload" switch.
    public var startPrintAfterUpload: Bool

    public init(kind: PrintHostKind = .octoPrint, address: String = "", startPrintAfterUpload: Bool = false) {
        self.kind = kind
        self.address = address
        self.startPrintAfterUpload = startPrintAfterUpload
    }

    public var isConfigured: Bool { baseURL != nil }

    /// The address as a URL: `http://` is assumed when no scheme is given, trailing slashes are dropped.
    public var baseURL: URL? {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "http://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let comps = URLComponents(string: text),
              let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = comps.host, !host.isEmpty,
              comps.user == nil, comps.password == nil, comps.query == nil, comps.fragment == nil,
              let url = comps.url else { return nil }
        return url
    }

    /// Keychain account name for this host's API key: one key per server kind and address.
    public var keychainAccount: String? {
        guard let url = baseURL, let host = url.host else { return nil }
        var account = "\(kind.rawValue)@\(host.lowercased())"
        if let port = url.port { account += ":\(port)" }
        return account
    }
}

/// What the server reported when asked who it is.
public struct PrintHostStatus: Sendable, Equatable {
    /// e.g. "OctoPrint 1.9.3", "PrusaLink 0.7.2", "Moonraker v0.8.0".
    public var serverName: String
    /// Printer state in the server's own words ("Operational", "IDLE", "standby"), when it could be read.
    public var printerState: String?
    /// True while a job is running or paused.
    public var isPrinting: Bool
    /// False when the server is up but has no working connection to the printer.
    public var isPrinterReady: Bool

    public init(serverName: String, printerState: String? = nil, isPrinting: Bool = false, isPrinterReady: Bool = true) {
        self.serverName = serverName
        self.printerState = printerState
        self.isPrinting = isPrinting
        self.isPrinterReady = isPrinterReady
    }

    /// One line for the UI.
    public var summary: String {
        if let printerState, !printerState.isEmpty { return "\(serverName) — printer \(printerState)" }
        return serverName
    }
}

public struct PrintUploadResult: Sendable, Equatable {
    /// Path of the file on the server, as the server reports it (or as it was sent).
    public var remotePath: String
    public var printStarted: Bool

    public init(remotePath: String, printStarted: Bool) {
        self.remotePath = remotePath
        self.printStarted = printStarted
    }
}

public enum PrintHostError: Error, LocalizedError, Equatable, Sendable {
    case invalidAddress
    /// The host did not answer: wrong address, powered off, or blocked. Carries the system's reason.
    case unreachable(String)
    /// Plain HTTP to a public host name is blocked by macOS.
    case insecureConnectionBlocked
    case authenticationFailed
    case missingAPIKey
    /// The server (or a proxy in front of it) refused the upload because of its size, or storage is full.
    case fileTooLarge(String)
    /// A job is running, or the printer is not ready to start one.
    case printerBusy(String)
    /// The server answered, but not like the selected kind of print server.
    case unexpectedServer(String)
    case server(status: Int, message: String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "The printer address is not valid. Use a host name or IP address, for example octopi.local or 192.168.1.20."
        case .unreachable(let why):
            return "The print server could not be reached. \(why)"
        case .insecureConnectionBlocked:
            return "macOS blocks unencrypted connections to public host names. Use the printer's IP address or .local name, or an https:// address."
        case .authenticationFailed:
            return "The print server rejected the API key."
        case .missingAPIKey:
            return "This print server needs an API key. Add it in Settings ▸ Printer Connection."
        case .fileTooLarge(let why):
            return why.isEmpty ? "The print server refused the file because it is too large." : why
        case .printerBusy(let why):
            return why.isEmpty ? "The printer is busy." : why
        case .unexpectedServer(let why):
            return why
        case .server(let status, let message):
            return message.isEmpty ? "The print server returned an error (HTTP \(status))." : "The print server returned an error (HTTP \(status)): \(message)"
        case .cancelled:
            return "The upload was cancelled."
        }
    }
}

/// A print server that accepts G-code uploads.
public protocol PrintHost: Sendable {
    var config: PrintHostConfig { get }

    /// Asks the server who it is and what the printer is doing. Throws `PrintHostError`.
    func testConnection() async throws -> PrintHostStatus

    /// Uploads `gcode` as `fileName`, optionally starting the print.
    /// - Parameter progress: called with 0…1 as the body is sent; may be called on any thread.
    /// Throws `PrintHostError`. When `startPrint` is set and a job is already running, nothing is uploaded
    /// and `.printerBusy` is thrown.
    func upload(gcode: Data, fileName: String, startPrint: Bool,
                progress: @escaping @Sendable (Double) -> Void) async throws -> PrintUploadResult
}

public enum PrintHosts {
    /// Creates the client for a configuration.
    /// - Parameters:
    ///   - apiKey: the key from the Keychain; nil or empty when the server needs none.
    ///   - session: injected by tests; nil uses a private ephemeral session.
    public static func make(_ config: PrintHostConfig, apiKey: String?, session: URLSession? = nil) throws -> any PrintHost {
        guard let base = config.baseURL else { throw PrintHostError.invalidAddress }
        let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let usable = (key?.isEmpty ?? true) ? nil : key
        if config.kind.requiresAPIKey && usable == nil { throw PrintHostError.missingAPIKey }
        let client = HostClient(baseURL: base, apiKey: usable, session: session)
        switch config.kind {
        case .octoPrint: return OctoPrintHost(config: config, client: client)
        case .prusaLink: return PrusaLinkHost(config: config, client: client)
        case .moonraker: return MoonrakerHost(config: config, client: client)
        }
    }

    /// A file name every supported server accepts: no path separators or control characters, `.gcode` extension.
    public static func sanitizedFileName(_ name: String) -> String {
        var base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = base.lowercased()
        for ext in [".gcode", ".gco", ".g"] where lower.hasSuffix(ext) {
            base.removeLast(ext.count)
            break
        }
        let banned = CharacterSet(charactersIn: "/\\:*?\"<>|#%&{}$!'@+`=").union(.controlCharacters).union(.newlines)
        var cleaned = String(base.unicodeScalars.map { banned.contains($0) ? "_" : Character($0) })
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if cleaned.isEmpty { cleaned = "print" }
        if cleaned.count > 120 { cleaned = String(cleaned.prefix(120)) }
        return cleaned + ".gcode"
    }
}
