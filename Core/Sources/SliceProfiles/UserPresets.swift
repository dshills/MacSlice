import Foundation
import SliceKit

/// Printers, filaments and process presets the user saved under their own names, next to the built-in ones.
///
/// A custom preset is a complete profile with an id of its own (`custom-…`). Everything that looks a
/// preset up — the menus, saved settings, project files, the MCP tools — finds it through
/// `ProfileLibrary`, so it behaves like a built-in one: settings are saved as "this preset plus what
/// was changed", and a changed value can be reset to it.
public struct UserPresets: Equatable, Sendable {
    public var printers: [PrinterProfile]
    public var filaments: [FilamentProfile]
    public var processes: [ProcessProfile]

    public init(printers: [PrinterProfile] = [], filaments: [FilamentProfile] = [], processes: [ProcessProfile] = []) {
        self.printers = printers
        self.filaments = filaments
        self.processes = processes
    }

    public var isEmpty: Bool { printers.isEmpty && filaments.isEmpty && processes.isEmpty }

    /// Vendor every custom printer is filed under in the printer menu.
    public static let vendor = "Custom"
    public static let idPrefix = "custom-"

    public enum NameProblem: Error, Equatable, LocalizedError {
        case empty
        case taken

        public var errorDescription: String? {
            switch self {
            case .empty: return "Give the preset a name."
            case .taken: return "Another preset already has this name."
            }
        }
    }

    // MARK: Names

    /// What is wrong with `name` for a printer preset, if anything. Names are compared without regard
    /// to case, against the built-in printers and the custom ones; `id` is the preset being renamed.
    public func problem(withPrinterName name: String, ignoring id: String? = nil) -> NameProblem? {
        Self.problem(with: name, taken: ProfileLibrary.printers.map(\.name) + printers.filter { $0.id != id }.map(\.name))
    }

    public func problem(withFilamentName name: String, ignoring id: String? = nil) -> NameProblem? {
        Self.problem(with: name, taken: ProfileLibrary.filaments.map(\.name) + filaments.filter { $0.id != id }.map(\.name))
    }

    public func problem(withProcessName name: String, ignoring id: String? = nil) -> NameProblem? {
        Self.problem(with: name, taken: ProfileLibrary.processes.map(\.name) + processes.filter { $0.id != id }.map(\.name))
    }

    private static func problem(with name: String, taken: [String]) -> NameProblem? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .empty }
        if taken.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) { return .taken }
        return nil
    }

    /// A name close to `base` that no preset of that kind has yet ("Generic PLA Copy", "… Copy 2").
    public func suggestedPrinterName(from base: String) -> String {
        Self.suggestion(from: base) { problem(withPrinterName: $0) == nil }
    }

    public func suggestedFilamentName(from base: String) -> String {
        Self.suggestion(from: base) { problem(withFilamentName: $0) == nil }
    }

    public func suggestedProcessName(from base: String) -> String {
        Self.suggestion(from: base) { problem(withProcessName: $0) == nil }
    }

    private static func suggestion(from base: String, isFree: (String) -> Bool) -> String {
        let stem = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = stem.isEmpty ? "Custom" : "\(stem) Copy"
        if isFree(root) { return root }
        var n = 2
        while !isFree("\(root) \(n)") { n += 1 }
        return "\(root) \(n)"
    }

    // MARK: Printers

    /// Saves `profile` as a new printer preset called `name` and returns it with its new id.
    @discardableResult
    public mutating func addPrinter(from profile: PrinterProfile, named name: String) throws -> PrinterProfile {
        if let problem = problem(withPrinterName: name) { throw problem }
        var new = profile
        new.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        new.vendor = Self.vendor
        new.id = Self.freeID(for: new.name, taken: Set(ProfileLibrary.printers.map(\.id) + printers.map(\.id)))
        printers.append(new)
        return new
    }

    /// Replaces the values of the custom printer `profile.id` with `profile`'s, keeping its name.
    /// - Returns: false when there is no such custom printer.
    @discardableResult
    public mutating func updatePrinter(_ profile: PrinterProfile) -> Bool {
        guard let i = printers.firstIndex(where: { $0.id == profile.id }) else { return false }
        var new = profile
        new.name = printers[i].name
        new.vendor = Self.vendor
        printers[i] = new
        return true
    }

    @discardableResult
    public mutating func renamePrinter(id: String, to name: String) throws -> PrinterProfile? {
        guard let i = printers.firstIndex(where: { $0.id == id }) else { return nil }
        if let problem = problem(withPrinterName: name, ignoring: id) { throw problem }
        printers[i].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return printers[i]
    }

    @discardableResult
    public mutating func removePrinter(id: String) -> PrinterProfile? {
        guard let i = printers.firstIndex(where: { $0.id == id }) else { return nil }
        return printers.remove(at: i)
    }

    // MARK: Filaments

    @discardableResult
    public mutating func addFilament(from profile: FilamentProfile, named name: String) throws -> FilamentProfile {
        if let problem = problem(withFilamentName: name) { throw problem }
        var new = profile
        new.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        new.id = Self.freeID(for: new.name, taken: Set(ProfileLibrary.filaments.map(\.id) + filaments.map(\.id)))
        filaments.append(new)
        return new
    }

    @discardableResult
    public mutating func updateFilament(_ profile: FilamentProfile) -> Bool {
        guard let i = filaments.firstIndex(where: { $0.id == profile.id }) else { return false }
        var new = profile
        new.name = filaments[i].name
        filaments[i] = new
        return true
    }

    @discardableResult
    public mutating func renameFilament(id: String, to name: String) throws -> FilamentProfile? {
        guard let i = filaments.firstIndex(where: { $0.id == id }) else { return nil }
        if let problem = problem(withFilamentName: name, ignoring: id) { throw problem }
        filaments[i].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return filaments[i]
    }

    @discardableResult
    public mutating func removeFilament(id: String) -> FilamentProfile? {
        guard let i = filaments.firstIndex(where: { $0.id == id }) else { return nil }
        return filaments.remove(at: i)
    }

    // MARK: Processes

    @discardableResult
    public mutating func addProcess(from profile: ProcessProfile, named name: String) throws -> ProcessProfile {
        if let problem = problem(withProcessName: name) { throw problem }
        var new = profile
        new.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        new.id = Self.freeID(for: new.name, taken: Set(ProfileLibrary.processes.map(\.id) + processes.map(\.id)))
        processes.append(new)
        return new
    }

    @discardableResult
    public mutating func updateProcess(_ profile: ProcessProfile) -> Bool {
        guard let i = processes.firstIndex(where: { $0.id == profile.id }) else { return false }
        var new = profile
        new.name = processes[i].name
        processes[i] = new
        return true
    }

    @discardableResult
    public mutating func renameProcess(id: String, to name: String) throws -> ProcessProfile? {
        guard let i = processes.firstIndex(where: { $0.id == id }) else { return nil }
        if let problem = problem(withProcessName: name, ignoring: id) { throw problem }
        processes[i].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return processes[i]
    }

    @discardableResult
    public mutating func removeProcess(id: String) -> ProcessProfile? {
        guard let i = processes.firstIndex(where: { $0.id == id }) else { return nil }
        return processes.remove(at: i)
    }

    // MARK: Ids

    /// "custom-my-voron", then "custom-my-voron-2" … — readable, so the id works on the command line
    /// and in MCP calls, and never one a built-in preset uses.
    static func freeID(for name: String, taken: Set<String>) -> String {
        var slug = ""
        for scalar in name.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                slug.unicodeScalars.append(scalar)
            } else if !slug.hasSuffix("-") {
                slug.append("-")
            }
        }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let root = idPrefix + (slug.isEmpty ? "preset" : slug)
        if !taken.contains(root) { return root }
        var n = 2
        while taken.contains("\(root)-\(n)") { n += 1 }
        return "\(root)-\(n)"
    }
}

// MARK: - Library

private final class UserPresetBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = UserPresets()

    func get() -> UserPresets {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func set(_ new: UserPresets) {
        lock.lock(); defer { lock.unlock() }
        value = new
    }
}

public extension ProfileLibrary {
    private static let userBox = UserPresetBox()

    /// The custom presets in force. The app sets this at launch and whenever the user saves, renames
    /// or deletes one; `printer(id:)`, `filament(id:)` and `process(id:)` look here after the built-in presets.
    static var userPresets: UserPresets {
        get { userBox.get() }
        set { userBox.set(newValue) }
    }

    /// Built-in printers followed by the custom ones.
    static var allPrinters: [PrinterProfile] { printers + userPresets.printers }
    /// Built-in filaments followed by the custom ones.
    static var allFilaments: [FilamentProfile] { filaments + userPresets.filaments }

    /// Built-in process presets followed by the custom ones.
    static var allProcesses: [ProcessProfile] { processes + userPresets.processes }

    static func isCustomProcess(id: String) -> Bool {
        userPresets.processes.contains { $0.id == id }
    }

    static func isCustomPrinter(id: String) -> Bool {
        userPresets.printers.contains { $0.id == id }
    }

    static func isCustomFilament(id: String) -> Bool {
        userPresets.filaments.contains { $0.id == id }
    }
}

// MARK: - Storage

/// The custom presets as the app keeps them between launches, in a `UserDefaults` domain.
///
///     { "format": 1, "printers": [ { …every field… } ], "filaments": [ … ], "processes": [ … ] }
///
/// Each preset is saved in full. Loading lays the saved fields over a plain profile, so a preset
/// saved by a build with fewer settings still loads, with the newer settings at their defaults.
public struct UserPresetStore {
    public static let key = "presets.user.v1"
    public static let formatVersion = 1

    public let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> UserPresets {
        guard let data = defaults.data(forKey: Self.key) else { return UserPresets() }
        return Self.decode(data)
    }

    public func save(_ presets: UserPresets) {
        if presets.isEmpty {
            defaults.removeObject(forKey: Self.key)
        } else if let data = Self.encode(presets) {
            defaults.set(data, forKey: Self.key)
        }
    }

    public static func encode(_ presets: UserPresets) -> Data? {
        JSONValue.object([
            "format": .number(Double(formatVersion)),
            "printers": .array(presets.printers.compactMap { JSONValue(encoding: $0) }),
            "filaments": .array(presets.filaments.compactMap { JSONValue(encoding: $0) }),
            "processes": .array(presets.processes.compactMap { JSONValue(encoding: $0) }),
        ]).data(pretty: false)
    }

    /// Whatever in `data` can be read. A preset that is damaged, has no name, or carries the id of a
    /// built-in preset or of one already read is left out instead of spoiling the rest.
    public static func decode(_ data: Data) -> UserPresets {
        guard let root = JSONValue(data: data)?.object else { return UserPresets() }
        var out = UserPresets()

        var printerIDs = Set(ProfileLibrary.printers.map(\.id))
        let plainPrinter = JSONValue(encoding: PrinterProfile(id: "", name: "", vendor: UserPresets.vendor))?.object ?? [:]
        for entry in root["printers"]?.array ?? [] {
            guard var printer = profile(entry, over: plainPrinter, as: PrinterProfile.self),
                  !printer.id.isEmpty, !printer.name.isEmpty, printerIDs.insert(printer.id).inserted else { continue }
            printer.vendor = UserPresets.vendor
            out.printers.append(printer)
        }

        var filamentIDs = Set(ProfileLibrary.filaments.map(\.id))
        let plainFilament = JSONValue(encoding: FilamentProfile(id: "", name: ""))?.object ?? [:]
        for entry in root["filaments"]?.array ?? [] {
            guard let filament = profile(entry, over: plainFilament, as: FilamentProfile.self),
                  !filament.id.isEmpty, !filament.name.isEmpty, filamentIDs.insert(filament.id).inserted else { continue }
            out.filaments.append(filament)
        }

        var processIDs = Set(ProfileLibrary.processes.map(\.id))
        let plainProcess = JSONValue(encoding: ProcessProfile(id: "", name: ""))?.object ?? [:]
        for entry in root["processes"]?.array ?? [] {
            guard let process = profile(entry, over: plainProcess, as: ProcessProfile.self),
                  !process.id.isEmpty, !process.name.isEmpty, processIDs.insert(process.id).inserted else { continue }
            out.processes.append(process)
        }
        return out
    }

    private static func profile<T: Decodable>(_ entry: JSONValue, over plain: [String: JSONValue], as type: T.Type) -> T? {
        guard let saved = entry.object else { return nil }
        if let exact = entry.decoded(as: T.self) { return exact }
        return JSONValue.object(plain.merging(saved) { _, new in new }).decoded(as: T.self)
    }
}
