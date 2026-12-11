import Foundation
import SliceKit

public enum ProfileLibrary {
    /// Built-in machines, grouped by `vendor` in the UI. First entry is the default.
    public static let printers: [PrinterProfile] = buildPrinters()
    public static let filaments: [FilamentProfile] = buildFilaments()
    /// Process presets such as "0.20 mm Standard", "0.12 mm Fine", "0.28 mm Draft", "Strength", "Vase".
    public static let processes: [ProcessProfile] = buildProcesses()

    public static var defaultSettings: PrintSettings {
        PrintSettings(printer: printers[0], filament: filaments[0], process: processes[0])
    }

    /// A printer preset by id: a built-in one, or one the user saved (`userPresets`).
    public static func printer(id: String) -> PrinterProfile? {
        printers.first { $0.id == id } ?? userPresets.printers.first { $0.id == id }
    }

    /// A filament preset by id: a built-in one, or one the user saved (`userPresets`).
    public static func filament(id: String) -> FilamentProfile? {
        filaments.first { $0.id == id } ?? userPresets.filaments.first { $0.id == id }
    }

    /// A process preset by id: a built-in one, or one the user saved (`userPresets`).
    public static func process(id: String) -> ProcessProfile? {
        processes.first { $0.id == id } ?? userPresets.processes.first { $0.id == id }
    }

    /// Printers grouped by vendor, preserving library order (for menus).
    public static var printersByVendor: [(vendor: String, printers: [PrinterProfile])] {
        var order: [String] = []
        var groups: [String: [PrinterProfile]] = [:]
        for p in printers {
            if groups[p.vendor] == nil { order.append(p.vendor) }
            groups[p.vendor, default: []].append(p)
        }
        return order.map { (vendor: $0, printers: groups[$0] ?? []) }
    }
}
