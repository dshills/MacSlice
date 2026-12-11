import Foundation
import SliceKit

public extension ProfileLibrary {
    /// The presets as saved settings refer to them (see `SettingsArchive`): the built-in ones and the
    /// custom ones in force.
    static let catalog = PresetCatalog(
        printer: { ProfileLibrary.printer(id: $0) },
        filament: { ProfileLibrary.filament(id: $0) },
        process: { ProfileLibrary.process(id: $0) },
        superseded: { kind, id in ProfileLibrary.supersededPresetValues[kind]?[id] ?? [:] })

    /// What the built-in presets contained in the builds that saved every value of a profile
    /// (`SupersededPresetValues.swift`). Only read when data from such a build is opened.
    static let supersededPresetValues: PresetCatalog.Superseded =
        PresetCatalog.supersededTable(json: supersededPresetValuesJSON)
}

/// The settings the app keeps between launches, in a `UserDefaults` domain.
///
/// Two entries are written. `referencesKey` holds the settings as references to built-in presets
/// plus the user's changes (`SettingsArchive`). `snapshotKey` holds the complete settings in the form
/// earlier builds wrote; an earlier build reads and writes only that one. The references remember a
/// digest of the snapshot they were saved with: when the snapshot no longer matches, an earlier build
/// has saved since, and its snapshot is the newer state.
public struct SettingsStore {
    public static let snapshotKey = "document.settings.v1"
    public static let referencesKey = "document.settings.v2"

    public let defaults: UserDefaults
    public var presets: PresetCatalog

    public init(defaults: UserDefaults = .standard, presets: PresetCatalog = ProfileLibrary.catalog) {
        self.defaults = defaults
        self.presets = presets
    }

    /// The saved settings, or `fallback` when nothing usable is saved.
    public func load(fallback: PrintSettings = ProfileLibrary.defaultSettings) -> PrintSettings {
        let snapshotData = defaults.data(forKey: Self.snapshotKey)
        let snapshot = snapshotData.flatMap { JSONValue(data: $0) }
        var references: JSONValue?
        if let data = defaults.data(forKey: Self.referencesKey), let stored = JSONValue(data: data)?.object {
            let digest = stored["snapshotDigest"]?.string
            if snapshotData == nil || digest == snapshotData.map(Self.digest) {
                references = stored["profiles"]
            }
        }
        return SettingsArchive.restore(references: references, snapshot: snapshot, defaults: fallback,
                                       presets: presets) ?? fallback
    }

    public func save(_ settings: PrintSettings) {
        guard let snapshot = SettingsArchive.snapshot(of: settings).data(pretty: false) else { return }
        let stored = JSONValue.object([
            "profiles": SettingsArchive.references(for: settings, presets: presets),
            "snapshotDigest": .string(Self.digest(snapshot)),
        ])
        guard let references = stored.data(pretty: false) else { return }
        defaults.set(snapshot, forKey: Self.snapshotKey)
        defaults.set(references, forKey: Self.referencesKey)
    }

    /// FNV-1a, 64 bit, as hex. Only tells whether the snapshot is the one saved with the references.
    static func digest(_ data: Data) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}
