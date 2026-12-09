import Foundation

/// OctoPrint REST API: https://docs.octoprint.org/en/master/api/
struct OctoPrintHost: PrintHost {
    let config: PrintHostConfig
    let client: HostClient

    func testConnection() async throws -> PrintHostStatus {
        let v = try await client.send(client.request("GET", "/api/version"))
        guard v.status == 200 else { throw HostClient.failure(v) }
        let info = v.object
        guard info["api"] != nil || info["server"] != nil else {
            throw PrintHostError.unexpectedServer("The device answered, but it does not look like OctoPrint.")
        }
        var name = (info["text"] as? String) ?? "OctoPrint"
        if info["text"] == nil, let server = info["server"] as? String { name += " " + server }
        var status = PrintHostStatus(serverName: name)
        try await Self.readPrinterState(client, into: &status)
        return status
    }

    /// OctoPrint-style `/api/printer`, also served by older PrusaLink versions.
    static func readPrinterState(_ client: HostClient, into status: inout PrintHostStatus) async throws {
        let p = try await client.send(client.request("GET", "/api/printer",
                                                     query: [URLQueryItem(name: "exclude", value: "temperature,sd")]))
        switch p.status {
        case 200:
            let state = p.object["state"] as? [String: Any] ?? [:]
            let flags = state["flags"] as? [String: Any] ?? [:]
            func flag(_ k: String) -> Bool { (flags[k] as? Bool) ?? false }
            status.printerState = state["text"] as? String
            status.isPrinting = flag("printing") || flag("paused") || flag("pausing") || flag("cancelling")
            status.isPrinterReady = flags.isEmpty ? true : (flag("operational") || flag("ready")) && !flag("error") && !flag("closedOrError")
        case 409:
            // The server is up but has no serial connection to the printer.
            status.printerState = "not connected"
            status.isPrinterReady = false
        case 401, 403:
            throw PrintHostError.authenticationFailed
        default:
            break   // state is a nicety; the version call already proved the connection
        }
    }

    func upload(gcode: Data, fileName: String, startPrint: Bool,
                progress: @escaping @Sendable (Double) -> Void) async throws -> PrintUploadResult {
        let name = PrintHosts.sanitizedFileName(fileName)
        if startPrint {
            let status = try await testConnection()
            if status.isPrinting { throw PrintHostError.printerBusy("The printer is already printing. Nothing was uploaded.") }
            if !status.isPrinterReady {
                throw PrintHostError.printerBusy("OctoPrint is not connected to the printer, so the print cannot start. Nothing was uploaded.")
            }
        }
        var form = MultipartForm()
        if startPrint {
            form.field("select", "true")
            form.field("print", "true")
        }
        form.file("file", fileName: name, data: gcode)
        let req = client.request("POST", "/api/files/local", headers: ["Content-Type": form.contentType])
        let r = try await client.upload(req, body: form.finished(), progress: progress)
        guard (200..<300).contains(r.status) else { throw HostClient.failure(r) }
        let local = (r.object["files"] as? [String: Any])?["local"] as? [String: Any]
        let path = (local?["path"] as? String) ?? (local?["name"] as? String) ?? name
        return PrintUploadResult(remotePath: path, printStarted: startPrint)
    }
}
