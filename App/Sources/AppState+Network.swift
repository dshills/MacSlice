import Foundation
import SliceEngine
import SliceKit
import SliceNet

private let printHostDefaultsKey = "network.printHost.v1"

enum PrinterSendError: LocalizedError {
    case nothingSliced

    var errorDescription: String? {
        switch self {
        case .nothingSliced: return "Slice the build plate first, then send it to the printer."
        }
    }
}

/// Sending G-code to a print server (OctoPrint, PrusaLink, Moonraker).
/// The server address lives in user defaults; the API key lives only in the Keychain.
extension AppState {
    // MARK: Configuration

    nonisolated static func storedPrintHost() -> PrintHostConfig {
        guard let data = UserDefaults.standard.data(forKey: printHostDefaultsKey),
              let config = try? JSONDecoder().decode(PrintHostConfig.self, from: data) else { return PrintHostConfig() }
        return config
    }

    func persistPrintHost() {
        guard let data = try? JSONEncoder().encode(printHost) else { return }
        UserDefaults.standard.set(data, forKey: printHostDefaultsKey)
    }

    /// True when there is an up-to-date slice and a print server to send it to.
    var canSendToPrinter: Bool { canExportGCode && printHost.isConfigured }

    var sendToPrinterHelp: String {
        if !printHost.isConfigured { return "Set up your printer in Settings ▸ Printer Connection to send G-code to it" }
        if !canExportGCode { return "Slice first to send G-code to the printer" }
        return "Send the G-code to \(printHostDisplayName)"
    }

    /// "OctoPrint at octopi.local"
    var printHostDisplayName: String {
        let host = printHost.baseURL?.host ?? printHost.address
        return "\(printHost.kind.displayName) at \(host)"
    }

    // MARK: API key (Keychain)

    /// The key stored for this server, or "" when there is none. Never logged, never written to defaults.
    func printHostAPIKey(for config: PrintHostConfig) async -> String {
        guard let account = config.keychainAccount else { return "" }
        return await Task.detached(priority: .userInitiated) { KeychainStore.printHosts.get(account) ?? "" }.value
    }

    /// Stores the key for this server; an empty key removes it.
    func setPrintHostAPIKey(_ key: String, for config: PrintHostConfig) async throws {
        guard let account = config.keychainAccount else { throw PrintHostError.invalidAddress }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try await Task.detached(priority: .userInitiated) {
            try KeychainStore.printHosts.set(trimmed, for: account)
        }.value
    }

    // MARK: Talking to the server

    func testPrintHost(_ config: PrintHostConfig, apiKey: String) async -> Result<PrintHostStatus, PrintHostError> {
        do {
            return .success(try await PrintHosts.make(config, apiKey: apiKey).testConnection())
        } catch let error as PrintHostError {
            return .failure(error)
        } catch {
            return .failure(.unreachable(error.localizedDescription))
        }
    }

    /// Generates the G-code for the current slice and uploads it to the configured print server.
    /// - Parameter progress: 0…1 as the file is sent; may be called on any thread.
    func sendSliceToPrinter(fileName: String, startPrint: Bool,
                            progress: @escaping @Sendable (Double) -> Void) async throws -> PrintUploadResult {
        guard canExportGCode, let result = sliceResult else { throw PrinterSendError.nothingSliced }
        let config = printHost
        guard let account = config.keychainAccount else { throw PrintHostError.invalidAddress }
        let prepared = await Task.detached(priority: .userInitiated) { () -> (gcode: Data, key: String?) in
            (Data(GCodeWriter.gcode(for: result).utf8), KeychainStore.printHosts.get(account))
        }.value
        if Task.isCancelled { throw PrintHostError.cancelled }
        let host = try PrintHosts.make(config, apiKey: prepared.key)
        return try await host.upload(gcode: prepared.gcode, fileName: fileName, startPrint: startPrint, progress: progress)
    }
}
