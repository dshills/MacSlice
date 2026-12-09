import Foundation

// MARK: - JSON values

/// A JSON value. Used to compare and store profile fields without knowing their types.
public enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let v = try? c.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? c.decode(Double.self) {
            self = .number(v)
        } else if let v = try? c.decode(String.self) {
            self = .string(v)
        } else if let v = try? c.decode([JSONValue].self) {
            self = .array(v)
        } else {
            self = .object(try c.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v):
            // Whole numbers are written without a fraction so that integer fields read back as integers.
            if v == v.rounded(), abs(v) < 1e15 { try c.encode(Int64(v)) } else { try c.encode(v) }
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    public var object: [String: JSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }

    public var array: [JSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var string: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var number: Double? {
        if case .number(let v) = self { return v }
        return nil
    }

    /// The JSON form of an encodable value.
    public init?<T: Encodable>(encoding value: T) {
        guard let data = try? JSONEncoder().encode(value),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        self = json
    }

    /// Parses JSON text.
    public init?(data: Data) {
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        self = json
    }

    public func decoded<T: Decodable>(as type: T.Type) -> T? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// Readable JSON text with sorted keys, so the same value always gives the same bytes.
    public func data(pretty: Bool = true) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try? encoder.encode(self)
    }
}

// MARK: - Preset catalog

/// The built-in presets saved settings refer to, and what those presets used to contain.
public struct PresetCatalog: Sendable {
    /// kind ("printer", "filament", "process") → preset id → profile field → values.
    public typealias Superseded = [String: [String: [String: [JSONValue]]]]

    public var printer: @Sendable (String) -> PrinterProfile?
    public var filament: @Sendable (String) -> FilamentProfile?
    public var process: @Sendable (String) -> ProcessProfile?
    /// Per profile field, the values a preset (kind, id) had in the builds that saved every value of
    /// a profile (format 1). In their data one of these means "the preset's value at the time", not
    /// an edit. Not consulted for data saved by reference.
    public var superseded: @Sendable (_ kind: String, _ id: String) -> [String: [JSONValue]]

    public init(printer: @escaping @Sendable (String) -> PrinterProfile?,
                filament: @escaping @Sendable (String) -> FilamentProfile?,
                process: @escaping @Sendable (String) -> ProcessProfile?,
                superseded: @escaping @Sendable (_ kind: String, _ id: String) -> [String: [JSONValue]] = { _, _ in [:] }) {
        self.printer = printer
        self.filament = filament
        self.process = process
        self.superseded = superseded
    }

    /// A catalog without presets: every profile is stored and read in full.
    public static let empty = PresetCatalog(printer: { _ in nil }, filament: { _ in nil }, process: { _ in nil })

    public init(printers: [PrinterProfile], filaments: [FilamentProfile], processes: [ProcessProfile],
                superseded: Superseded = [:]) {
        self.init(printer: { id in printers.first { $0.id == id } },
                  filament: { id in filaments.first { $0.id == id } },
                  process: { id in processes.first { $0.id == id } },
                  superseded: { kind, id in superseded[kind]?[id] ?? [:] })
    }

    /// Parses a table written as JSON (see `Superseded`). Anything malformed is left out.
    public static func supersededTable(json: String) -> Superseded {
        guard let root = JSONValue(data: Data(json.utf8))?.object else { return [:] }
        var out: Superseded = [:]
        for (kind, presets) in root {
            for (id, keys) in presets.object ?? [:] {
                for (key, values) in keys.object ?? [:] {
                    out[kind, default: [:]][id, default: [:]][key] = values.array ?? []
                }
            }
        }
        return out
    }
}

// MARK: - Saved settings

/// How print settings are saved.
///
/// A profile is saved as a reference: the id of the built-in preset it is based on plus only the
/// fields that differ from that preset when saving.
///
///     { "format": 2,
///       "printer":  { "preset": "bambu-a1", "changes": { "retractLength": 1.0 } },
///       "filament": { "preset": "pla" },
///       "process":  { "preset": "std-020", "changes": { "infillDensity": 20 } } }
///
/// Loading builds the profile from the preset as it is in the running build and applies the
/// changes, so a correction to a built-in preset reaches every saved project and what the user
/// changed stays changed. A profile that is not based on a built-in preset is saved in full, as
/// `{ "values": { … } }`.
///
/// Next to the references a snapshot is kept: the complete settings in the form earlier builds
/// wrote and read. Earlier builds read only the snapshot. This build uses it for a profile whose
/// preset it does not know, and for data that has no references at all (saved by an earlier build);
/// in that last case every value is in the data, and a value is taken as unchanged when it equals the
/// preset's value now or a value the preset had in one of those builds (`PresetCatalog.superseded`).
public enum SettingsArchive {
    public static let formatVersion = 2

    // MARK: Writing

    /// The reference form of `settings`.
    public static func references(for settings: PrintSettings, presets: PresetCatalog) -> JSONValue {
        var root: [String: JSONValue] = [
            "format": .number(Double(formatVersion)),
            "printer": reference(settings.printer, id: settings.printer.id, preset: presets.printer),
            "filament": reference(settings.filament, id: settings.filament.id, preset: presets.filament),
            "process": reference(settings.process, id: settings.process.id, preset: presets.process),
        ]
        if !settings.extraFilaments.isEmpty {
            root["extraFilaments"] = .array(settings.extraFilaments.map {
                reference($0, id: $0.id, preset: presets.filament)
            })
        }
        return .object(root)
    }

    /// The complete settings, in the form earlier builds read.
    public static func snapshot(of settings: PrintSettings) -> JSONValue {
        JSONValue(encoding: settings) ?? .object([:])
    }

    /// The fields of `profile` that differ from its preset; `nil` when it has no built-in preset.
    /// A field the preset has and the profile lacks (an optional that was cleared) is `.null`.
    public static func changes<T: Codable>(in profile: T, id: String, preset: (String) -> T?) -> [String: JSONValue]? {
        guard let base = preset(id).flatMap({ JSONValue(encoding: $0)?.object }),
              let mine = JSONValue(encoding: profile)?.object else { return nil }
        var out: [String: JSONValue] = [:]
        for (key, value) in mine where base[key] != value { out[key] = value }
        for key in base.keys where mine[key] == nil { out[key] = .null }
        return out
    }

    private static func reference<T: Codable>(_ profile: T, id: String, preset: (String) -> T?) -> JSONValue {
        guard let changes = changes(in: profile, id: id, preset: preset) else {
            return .object(["values": JSONValue(encoding: profile) ?? .object([:])])
        }
        var out: [String: JSONValue] = ["preset": .string(id)]
        if !changes.isEmpty { out["changes"] = .object(changes) }
        return .object(out)
    }

    // MARK: Reading

    /// Rebuilds settings from their saved form.
    /// - Parameters:
    ///   - references: the reference form, or `nil` for data saved by an earlier build.
    ///   - snapshot: the complete settings saved next to it (or all there is, for earlier builds).
    ///   - defaults: used for whatever the saved data cannot supply.
    /// - Returns: `nil` when neither part is usable.
    public static func restore(references: JSONValue?, snapshot: JSONValue?, defaults: PrintSettings,
                               presets: PresetCatalog) -> PrintSettings? {
        var refs = references?.object
        // References written by a later build in a form this one does not know are not guessed at.
        if let format = refs?["format"]?.number, format > Double(formatVersion) { refs = nil }
        let hasReferences = refs != nil
        let snap = snapshot?.object
        guard hasReferences || snap != nil else { return nil }

        var out = defaults
        out.printer = profile(kind: "printer", reference: refs?["printer"], snapshot: snap?["printer"],
                              hasReferences: hasReferences, fallback: defaults.printer,
                              preset: presets.printer, presets: presets)
        out.filament = profile(kind: "filament", reference: refs?["filament"], snapshot: snap?["filament"],
                               hasReferences: hasReferences, fallback: defaults.filament,
                               preset: presets.filament, presets: presets)
        out.process = profile(kind: "process", reference: refs?["process"], snapshot: snap?["process"],
                              hasReferences: hasReferences, fallback: defaults.process,
                              preset: presets.process, presets: presets)
        let extraRefs = refs?["extraFilaments"]?.array
        let extraSnaps = snap?["extraFilaments"]?.array
        let count = hasReferences ? (extraRefs?.count ?? 0) : (extraSnaps?.count ?? 0)
        out.extraFilaments = (0..<count).map { i in
            profile(kind: "filament", reference: extraRefs.flatMap { i < $0.count ? $0[i] : nil },
                    snapshot: extraSnaps.flatMap { i < $0.count ? $0[i] : nil },
                    hasReferences: hasReferences, fallback: defaults.filament,
                    preset: presets.filament, presets: presets)
        }
        return out
    }

    private static func profile<T: Codable>(kind: String, reference: JSONValue?, snapshot: JSONValue?,
                                            hasReferences: Bool, fallback: T,
                                            preset: (String) -> T?, presets: PresetCatalog) -> T {
        let fallbackFields = JSONValue(encoding: fallback)?.object ?? [:]
        let saved = snapshot?.object

        if hasReferences, let ref = reference?.object {
            if let id = ref["preset"]?.string {
                if let base = preset(id), let baseFields = JSONValue(encoding: base)?.object {
                    return apply(ref["changes"]?.object ?? [:], to: baseFields, or: base)
                }
                // A preset this build does not have: the values as they were saved.
                if let saved { return apply(saved, to: fallbackFields, or: fallback) }
                return apply(ref["changes"]?.object ?? [:], to: fallbackFields, or: fallback)
            }
            if let values = ref["values"]?.object {
                return apply(values, to: fallbackFields, or: fallback)
            }
        }
        guard let saved else { return fallback }
        if hasReferences {
            // The reference for this profile is missing or damaged; the snapshot was saved with it.
            return apply(saved, to: fallbackFields, or: fallback)
        }

        // Saved by an earlier build: every value is here, edited or not.
        guard let id = saved["id"]?.string, let base = preset(id),
              let baseFields = JSONValue(encoding: base)?.object else {
            return apply(saved, to: fallbackFields, or: fallback)
        }
        let old = presets.superseded(kind, id)
        var edits: [String: JSONValue] = [:]
        for (key, value) in saved where baseFields[key] != value {
            if old[key]?.contains(value) == true { continue }
            edits[key] = value
        }
        return apply(edits, to: baseFields, or: base)
    }

    /// `base` with `changes` laid over it. A change the profile cannot take (a value of the wrong
    /// type, say) is left out instead of spoiling the rest.
    private static func apply<T: Codable>(_ changes: [String: JSONValue], to base: [String: JSONValue], or fallback: T) -> T {
        func overlay(_ fields: inout [String: JSONValue], _ key: String, _ value: JSONValue) {
            if value == .null { fields[key] = nil } else { fields[key] = value }
        }
        var fields = base
        for (key, value) in changes { overlay(&fields, key, value) }
        if let all = JSONValue.object(fields).decoded(as: T.self) { return all }
        fields = base
        for key in changes.keys.sorted() {
            guard let value = changes[key] else { continue }
            var trial = fields
            overlay(&trial, key, value)
            if JSONValue.object(trial).decoded(as: T.self) != nil { fields = trial }
        }
        return JSONValue.object(fields).decoded(as: T.self) ?? fallback
    }
}
