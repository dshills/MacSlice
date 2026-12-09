import Foundation

/// PrusaLink: the v1 API (https://github.com/prusa3d/Prusa-Link-Web, `spec/openapi.yaml`) with a fall-back
/// to the OctoPrint-style endpoints that older PrusaLink versions serve.
struct PrusaLinkHost: PrintHost {
    let config: PrintHostConfig
    let client: HostClient

    func testConnection() async throws -> PrintHostStatus {
        let v = try await client.send(client.request("GET", "/api/version"))
        guard v.status == 200 else { throw HostClient.failure(v) }
        let info = v.object
        guard info["api"] != nil || info["server"] != nil || info["text"] != nil else {
            throw PrintHostError.unexpectedServer("The device answered, but it does not look like PrusaLink.")
        }
        var name = (info["text"] as? String) ?? "PrusaLink"
        if let server = info["server"] as? String, !name.contains(server) { name += " " + server }
        var status = PrintHostStatus(serverName: name)

        let s = try await client.send(client.request("GET", "/api/v1/status"))
        switch s.status {
        case 200:
            let printer = s.object["printer"] as? [String: Any] ?? [:]
            if let state = (printer["state"] as? String)?.uppercased() {
                status.printerState = state.lowercased()
                status.isPrinting = state == "PRINTING" || state == "PAUSED"
                status.isPrinterReady = ["IDLE", "READY", "FINISHED", "STOPPED"].contains(state)
            }
        case 401, 403:
            throw PrintHostError.authenticationFailed
        case 404, 405, 501:
            try await OctoPrintHost.readPrinterState(client, into: &status)
        default:
            break
        }
        return status
    }

    /// Name of the storage to upload to (`usb`, `local`, …), or nil when the server has no v1 API.
    private func storageName() async throws -> String? {
        let r = try await client.send(client.request("GET", "/api/v1/storage"))
        switch r.status {
        case 200:
            let list = r.object["storage_list"] as? [[String: Any]] ?? []
            func usable(_ s: [String: Any]) -> Bool {
                (s["read_only"] as? Bool) != true && (s["available"] as? Bool) != false
            }
            func name(_ s: [String: Any]) -> String? {
                let raw = (s["path"] as? String) ?? (s["name"] as? String) ?? ""
                let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                return trimmed.isEmpty ? nil : trimmed
            }
            let candidates = list.filter(usable)
            let pick = candidates.first { ($0["type"] as? String)?.uppercased() == "USB" } ?? candidates.first
            return pick.flatMap(name) ?? "usb"
        case 401, 403:
            throw PrintHostError.authenticationFailed
        case 404, 405, 501:
            return nil
        default:
            throw HostClient.failure(r)
        }
    }

    func upload(gcode: Data, fileName: String, startPrint: Bool,
                progress: @escaping @Sendable (Double) -> Void) async throws -> PrintUploadResult {
        let name = PrintHosts.sanitizedFileName(fileName)
        if startPrint {
            let status = try await testConnection()
            if status.isPrinting { throw PrintHostError.printerBusy("The printer is already printing. Nothing was uploaded.") }
            if !status.isPrinterReady {
                let state = status.printerState.map { " (\($0))" } ?? ""
                throw PrintHostError.printerBusy("The printer is not ready to start a print\(state). Nothing was uploaded.")
            }
        }
        guard let storage = try await storageName() else {
            return try await legacyUpload(gcode: gcode, name: name, startPrint: startPrint, progress: progress)
        }
        // Booleans are HTTP structured-field values: ?1 / ?0.
        let req = client.request("PUT", "/api/v1/files/\(storage)/\(name)", headers: [
            "Content-Type": "text/x.gcode",
            "Overwrite": "?1",
            "Print-After-Upload": startPrint ? "?1" : "?0",
        ])
        let r = try await client.upload(req, body: gcode, progress: progress)
        if r.status == 404 || r.status == 405 {
            return try await legacyUpload(gcode: gcode, name: name, startPrint: startPrint, progress: progress)
        }
        guard (200..<300).contains(r.status) else { throw HostClient.failure(r) }
        return PrintUploadResult(remotePath: "/\(storage)/\(name)", printStarted: startPrint)
    }

    private func legacyUpload(gcode: Data, name: String, startPrint: Bool,
                              progress: @escaping @Sendable (Double) -> Void) async throws -> PrintUploadResult {
        var form = MultipartForm()
        form.field("path", "")
        form.field("print", startPrint ? "true" : "false")
        form.file("file", fileName: name, data: gcode)
        let req = client.request("POST", "/api/files/local", headers: ["Content-Type": form.contentType])
        let r = try await client.upload(req, body: form.finished(), progress: progress)
        guard (200..<300).contains(r.status) else { throw HostClient.failure(r) }
        return PrintUploadResult(remotePath: name, printStarted: startPrint)
    }
}
