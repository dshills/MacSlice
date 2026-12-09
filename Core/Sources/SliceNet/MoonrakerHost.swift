import Foundation

/// Moonraker (Klipper) HTTP API: https://moonraker.readthedocs.io/en/latest/external_api/
struct MoonrakerHost: PrintHost {
    let config: PrintHostConfig
    let client: HostClient

    /// Moonraker wraps most replies in `{"result": …}`.
    private static func result(_ r: HostClient.Response) -> [String: Any] {
        let o = r.object
        return (o["result"] as? [String: Any]) ?? o
    }

    private static func failure(_ r: HostClient.Response) -> PrintHostError {
        switch r.status {
        case 401: return .authenticationFailed
        case 403: return .printerBusy(r.message.isEmpty ? "Moonraker refused the request because the printer is busy with that file." : r.message)
        default: return HostClient.failure(r)
        }
    }

    func testConnection() async throws -> PrintHostStatus {
        let i = try await client.send(client.request("GET", "/server/info"))
        guard i.status == 200 else { throw Self.failure(i) }
        let info = Self.result(i)
        guard info["klippy_state"] != nil || info["moonraker_version"] != nil else {
            throw PrintHostError.unexpectedServer("The device answered, but it does not look like Moonraker.")
        }
        var status = PrintHostStatus(serverName: "Moonraker " + ((info["moonraker_version"] as? String) ?? ""))
        status.serverName = status.serverName.trimmingCharacters(in: .whitespaces)
        let klippy = (info["klippy_state"] as? String) ?? "unknown"
        status.printerState = klippy
        status.isPrinterReady = klippy == "ready"
        guard status.isPrinterReady else { return status }

        let q = try await client.send(client.request("GET", "/printer/objects/query",
                                                     query: [URLQueryItem(name: "print_stats", value: nil)]))
        if q.status == 401 { throw PrintHostError.authenticationFailed }
        if q.status == 200,
           let stats = (Self.result(q)["status"] as? [String: Any])?["print_stats"] as? [String: Any],
           let state = stats["state"] as? String {
            status.printerState = state
            status.isPrinting = state == "printing" || state == "paused"
        }
        return status
    }

    func upload(gcode: Data, fileName: String, startPrint: Bool,
                progress: @escaping @Sendable (Double) -> Void) async throws -> PrintUploadResult {
        let name = PrintHosts.sanitizedFileName(fileName)
        if startPrint {
            let status = try await testConnection()
            if status.isPrinting { throw PrintHostError.printerBusy("The printer is already printing. Nothing was uploaded.") }
            if !status.isPrinterReady {
                let state = status.printerState.map { " (Klipper is \($0))" } ?? ""
                throw PrintHostError.printerBusy("The printer is not ready to start a print\(state). Nothing was uploaded.")
            }
        }
        var form = MultipartForm()
        form.field("root", "gcodes")
        if startPrint { form.field("print", "true") }
        form.file("file", fileName: name, data: gcode)
        let req = client.request("POST", "/server/files/upload", headers: ["Content-Type": form.contentType])
        let r = try await client.upload(req, body: form.finished(), progress: progress)
        guard (200..<300).contains(r.status) else { throw Self.failure(r) }
        let body = Self.result(r)
        let path = ((body["item"] as? [String: Any])?["path"] as? String) ?? name
        let started = (body["print_started"] as? Bool) ?? startPrint
        return PrintUploadResult(remotePath: path, printStarted: started)
    }
}
