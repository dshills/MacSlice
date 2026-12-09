import XCTest
import SliceKit
@testable import SliceProfiles

/// Saved settings refer to built-in presets and keep only what the user changed.
final class SettingsArchiveTests: XCTestCase {
    private let library = ProfileLibrary.catalog

    private func settings(printer: String = "bambu-a1", filament: String = "pla", process: String = "std-020") throws -> PrintSettings {
        PrintSettings(printer: try XCTUnwrap(ProfileLibrary.printer(id: printer)),
                      filament: try XCTUnwrap(ProfileLibrary.filament(id: filament)),
                      process: try XCTUnwrap(ProfileLibrary.process(id: process)))
    }

    /// The complete settings as the builds before references wrote them.
    private func format1(_ s: PrintSettings) throws -> JSONValue {
        try XCTUnwrap(JSONValue(data: try JSONEncoder().encode(s)))
    }

    private func roundTrip(_ s: PrintSettings, presets: PresetCatalog, snapshot: Bool = false) throws -> PrintSettings {
        let refs = SettingsArchive.references(for: s, presets: presets)
        // Through text, as it is stored.
        let stored = try XCTUnwrap(JSONValue(data: try XCTUnwrap(refs.data())))
        return try XCTUnwrap(SettingsArchive.restore(references: stored,
                                                     snapshot: snapshot ? SettingsArchive.snapshot(of: s) : nil,
                                                     defaults: ProfileLibrary.defaultSettings, presets: presets))
    }

    // MARK: Reference form

    func testUnchangedProfilesStoreOnlyThePresetID() throws {
        let s = try settings(printer: "prusa-mk3s", filament: "prusament-pla", process: "mk3s-quality-020")
        let refs = try XCTUnwrap(SettingsArchive.references(for: s, presets: library).object)
        XCTAssertEqual(refs["format"], .number(2))
        XCTAssertEqual(refs["printer"], .object(["preset": .string("prusa-mk3s")]))
        XCTAssertEqual(refs["filament"], .object(["preset": .string("prusament-pla")]))
        XCTAssertEqual(refs["process"], .object(["preset": .string("mk3s-quality-020")]))
        XCTAssertNil(refs["extraFilaments"])
        XCTAssertEqual(try roundTrip(s, presets: library), s)
    }

    func testOneEditStoresOneDifference() throws {
        var s = try settings()
        s.process.infillDensity = 33
        let refs = try XCTUnwrap(SettingsArchive.references(for: s, presets: library).object)
        XCTAssertEqual(refs["process"], .object(["preset": .string("std-020"),
                                                 "changes": .object(["infillDensity": .number(33)])]))
        XCTAssertEqual(refs["printer"], .object(["preset": .string("bambu-a1")]))
        XCTAssertEqual(try roundTrip(s, presets: library), s)
    }

    func testStoredDifferencesAreWhatTheInspectorShowsAsEdited() throws {
        var s = try settings()
        try SettingsSchema.set("printer.retractLength", to: .number(1.3), in: &s)
        try SettingsSchema.set("process.wallCount", to: .integer(5), in: &s)
        try SettingsSchema.set("filament.nozzleTemp", to: .number(207), in: &s)
        let baseline = try settings()
        // What the inspector marks: schema values that differ from the library preset.
        let edited = Set(SettingsSchema.all.map(\.key).filter {
            SettingsSchema.value(for: $0, in: s) != SettingsSchema.value(for: $0, in: baseline)
        })
        XCTAssertEqual(edited, ["printer.retractLength", "process.wallCount", "filament.nozzleTemp"])
        XCTAssertEqual(SettingsArchive.changes(in: s.printer, id: s.printer.id, preset: library.printer),
                       ["retractLength": .number(1.3)])
        XCTAssertEqual(SettingsArchive.changes(in: s.process, id: s.process.id, preset: library.process),
                       ["wallCount": .number(5)])
        XCTAssertEqual(SettingsArchive.changes(in: s.filament, id: s.filament.id, preset: library.filament),
                       ["nozzleTemp": .number(207)])
        // Reset puts the preset's value back, and nothing is stored for it any more.
        try SettingsSchema.set("process.wallCount", to: try XCTUnwrap(SettingsSchema.value(for: "process.wallCount", in: baseline)), in: &s)
        XCTAssertEqual(SettingsArchive.changes(in: s.process, id: s.process.id, preset: library.process), [:])
    }

    func testProfileWithoutABuiltInPresetIsStoredInFull() throws {
        var s = try settings()
        s.printer.id = "my-printer"
        s.printer.name = "Workshop printer"
        s.printer.bedWidth = 301
        let refs = try XCTUnwrap(SettingsArchive.references(for: s, presets: library).object)
        let stored = try XCTUnwrap(refs["printer"]?.object)
        XCTAssertNil(stored["preset"])
        XCTAssertEqual(stored["values"], JSONValue(encoding: s.printer))
        XCTAssertEqual(try roundTrip(s, presets: library), s)
    }

    func testEveryBuiltInPresetRoundTrips() throws {
        for printer in ProfileLibrary.printers {
            var s = ProfileLibrary.defaultSettings
            s.printer = printer
            XCTAssertEqual(try roundTrip(s, presets: library), s, printer.id)
        }
        for filament in ProfileLibrary.filaments {
            var s = ProfileLibrary.defaultSettings
            s.filament = filament
            s.extraFilaments = [filament]
            XCTAssertEqual(try roundTrip(s, presets: library), s, filament.id)
        }
        for process in ProfileLibrary.processes {
            var s = ProfileLibrary.defaultSettings
            s.process = process
            XCTAssertEqual(try roundTrip(s, presets: library), s, process.id)
        }
    }

    func testExtraFilamentSlotsRoundTrip() throws {
        var s = try settings()
        var petg = try XCTUnwrap(ProfileLibrary.filament(id: "petg"))
        petg.nozzleTemp = 251
        var custom = FilamentProfile(id: "house-blend", name: "House blend")
        custom.colorHex = "#123456"
        s.extraFilaments = [petg, try XCTUnwrap(ProfileLibrary.filament(id: "pla")), custom]
        let refs = try XCTUnwrap(SettingsArchive.references(for: s, presets: library).object)
        let slots = try XCTUnwrap(refs["extraFilaments"]?.array)
        XCTAssertEqual(slots[0], .object(["preset": .string("petg"), "changes": .object(["nozzleTemp": .number(251)])]))
        XCTAssertEqual(slots[1], .object(["preset": .string("pla")]))
        XCTAssertNotNil(slots[2].object?["values"])
        XCTAssertEqual(try roundTrip(s, presets: library), s)
    }

    func testAClearedOptionalIsADifference() throws {
        var preset = FilamentProfile(id: "flex", name: "Flex")
        preset.retractLengthOverride = 0.8
        let catalog = PresetCatalog(printers: ProfileLibrary.printers, filaments: [preset], processes: ProfileLibrary.processes)
        var s = try settings()
        s.filament = preset
        s.filament.retractLengthOverride = nil
        XCTAssertEqual(SettingsArchive.changes(in: s.filament, id: "flex", preset: catalog.filament), ["retractLengthOverride": .null])
        XCTAssertNil(try roundTrip(s, presets: catalog).filament.retractLengthOverride)
        s.filament.retractLengthOverride = 0.8
        XCTAssertEqual(try roundTrip(s, presets: catalog).filament.retractLengthOverride, 0.8)
    }

    // MARK: A preset corrected after saving

    func testPresetCorrectionReachesSavedSettingsAndEditsSurvive() throws {
        var s = try settings()
        s.printer.retractLength = 1.3          // the user's edit
        s.process.infillDensity = 27
        let saved = SettingsArchive.references(for: s, presets: library)
        let snapshot = SettingsArchive.snapshot(of: s)

        // A later build corrects the presets.
        var printers = ProfileLibrary.printers
        let a1 = try XCTUnwrap(printers.firstIndex { $0.id == "bambu-a1" })
        printers[a1].jerk = 6.5
        printers[a1].bedWidth = 257
        var processes = ProfileLibrary.processes
        let std = try XCTUnwrap(processes.firstIndex { $0.id == "std-020" })
        processes[std].outerWallSpeed += 11
        let later = PresetCatalog(printers: printers, filaments: ProfileLibrary.filaments, processes: processes)

        for snap in [nil, snapshot] {
            let loaded = try XCTUnwrap(SettingsArchive.restore(references: saved, snapshot: snap,
                                                               defaults: ProfileLibrary.defaultSettings, presets: later))
            XCTAssertEqual(loaded.printer.jerk, 6.5)
            XCTAssertEqual(loaded.printer.bedWidth, 257)
            XCTAssertEqual(loaded.printer.retractLength, 1.3)
            XCTAssertEqual(loaded.process.outerWallSpeed, processes[std].outerWallSpeed)
            XCTAssertEqual(loaded.process.infillDensity, 27)
            var expected = printers[a1]
            expected.retractLength = 1.3
            XCTAssertEqual(loaded.printer, expected)
        }
    }

    func testPresetThisBuildDoesNotKnowUsesTheSavedValues() throws {
        var newer = try XCTUnwrap(ProfileLibrary.printer(id: "prusa-mk3s"))
        newer.id = "prusa-mk5"
        newer.name = "Prusa MK5"
        newer.bedWidth = 333
        let newerCatalog = PresetCatalog(printers: ProfileLibrary.printers + [newer], filaments: ProfileLibrary.filaments,
                                         processes: ProfileLibrary.processes)
        var s = try settings()
        s.printer = newer
        s.printer.retractLength = 0.9
        let saved = SettingsArchive.references(for: s, presets: newerCatalog)
        XCTAssertEqual(saved.object?["printer"]?.object?["preset"], .string("prusa-mk5"))
        // With the snapshot: exactly what was saved.
        let withSnapshot = try XCTUnwrap(SettingsArchive.restore(references: saved, snapshot: SettingsArchive.snapshot(of: s),
                                                                 defaults: ProfileLibrary.defaultSettings, presets: library))
        XCTAssertEqual(withSnapshot, s)
        // Without it only the changes are known; they go on the default printer.
        let without = try XCTUnwrap(SettingsArchive.restore(references: saved, snapshot: nil,
                                                            defaults: ProfileLibrary.defaultSettings, presets: library))
        XCTAssertEqual(without.printer.id, ProfileLibrary.defaultSettings.printer.id)
        XCTAssertEqual(without.printer.retractLength, 0.9)
        XCTAssertEqual(without.process, s.process)
    }

    func testReferencesFromALaterFormatAreNotGuessedAt() throws {
        var s = try settings(printer: "prusa-mk3s")
        s.process.wallCount = 6
        var refs = try XCTUnwrap(SettingsArchive.references(for: s, presets: library).object)
        refs["format"] = .number(3)
        refs["printer"] = .object(["preset": .string("bambu-a1")])   // would be wrong to follow
        let loaded = try XCTUnwrap(SettingsArchive.restore(references: .object(refs), snapshot: SettingsArchive.snapshot(of: s),
                                                           defaults: ProfileLibrary.defaultSettings, presets: library))
        XCTAssertEqual(loaded, s)
        XCTAssertNil(SettingsArchive.restore(references: .object(refs), snapshot: nil,
                                             defaults: ProfileLibrary.defaultSettings, presets: library))
    }

    func testDamagedReferenceFallsBackToTheSnapshotForThatProfile() throws {
        var s = try settings(printer: "prusa-mk3s")
        s.printer.retractLength = 0.7
        s.process.wallCount = 4
        var refs = try XCTUnwrap(SettingsArchive.references(for: s, presets: library).object)
        refs["printer"] = .string("nonsense")
        let loaded = try XCTUnwrap(SettingsArchive.restore(references: .object(refs), snapshot: SettingsArchive.snapshot(of: s),
                                                           defaults: ProfileLibrary.defaultSettings, presets: library))
        XCTAssertEqual(loaded, s)
    }

    func testAChangeOfTheWrongTypeIsLeftOutAndTheRestKept() throws {
        let refs = JSONValue.object([
            "format": .number(2),
            "printer": .object(["preset": .string("bambu-a1"),
                                "changes": .object(["jerk": .string("fast"), "retractLength": .number(1.2)])]),
            "filament": .object(["preset": .string("pla")]),
            "process": .object(["preset": .string("std-020"), "changes": .object(["noSuchField": .number(1)])]),
        ])
        let loaded = try XCTUnwrap(SettingsArchive.restore(references: refs, snapshot: nil,
                                                           defaults: ProfileLibrary.defaultSettings, presets: library))
        var expected = try settings()
        expected.printer.retractLength = 1.2
        XCTAssertEqual(loaded, expected)
    }

    // MARK: Data from builds that stored every value (format 1)

    /// The case seen in the app: the Bambu A1 saved while its preset still said jerk 12.
    func testFormat1DataWithASupersededBuiltInValueFollowsThePreset() throws {
        let preset = try XCTUnwrap(ProfileLibrary.printer(id: "bambu-a1"))
        var s = try settings()
        s.printer.jerk = 12
        XCTAssertNotEqual(preset.jerk, 12, "the preset was corrected after the builds that shipped 12")
        let loaded = try XCTUnwrap(SettingsArchive.restore(references: nil, snapshot: try format1(s),
                                                           defaults: ProfileLibrary.defaultSettings, presets: library))
        XCTAssertEqual(loaded.printer.jerk, preset.jerk)
        XCTAssertEqual(loaded, try settings())
        // And nothing is stored as a difference afterwards.
        XCTAssertEqual(SettingsArchive.references(for: loaded, presets: library).object?["printer"],
                       .object(["preset": .string("bambu-a1")]))
    }

    func testFormat1DataKeepsARealEdit() throws {
        var s = try settings()
        s.printer.jerk = 12                  // what the preset said then
        s.printer.retractLength = 1.1        // the user's
        s.process.infillDensity = 33
        s.filament.nozzleTemp = 203
        let loaded = try XCTUnwrap(SettingsArchive.restore(references: nil, snapshot: try format1(s),
                                                           defaults: ProfileLibrary.defaultSettings, presets: library))
        var expected = try settings()
        expected.printer.retractLength = 1.1
        expected.process.infillDensity = 33
        expected.filament.nozzleTemp = 203
        XCTAssertEqual(loaded, expected)
        // A value that no build ever shipped for this preset is an edit, also for a corrected field.
        s.printer.jerk = 11.5
        let again = try XCTUnwrap(SettingsArchive.restore(references: nil, snapshot: try format1(s),
                                                          defaults: ProfileLibrary.defaultSettings, presets: library))
        XCTAssertEqual(again.printer.jerk, 11.5)
    }

    /// Whatever a format-1 build saved for an untouched preset loads as the preset is now. This holds
    /// for every later change to a preset too, because the table lists what those builds shipped and
    /// not what has changed since.
    func testEveryValueAFormat1BuildShippedFollowsThePresetNow() throws {
        let table = ProfileLibrary.supersededPresetValues
        XCTAssertEqual(Set(table.keys), ["printer", "filament", "process"])
        var checked = 0
        func check<T: Codable & Equatable>(kind: String, presets: [T], id: (T) -> String,
                                           place: (inout PrintSettings, T) -> Void, read: (PrintSettings) -> T) throws {
            for preset in presets {
                guard let shipped = table[kind]?[id(preset)] else { continue }
                let fields = try XCTUnwrap(JSONValue(encoding: preset)?.object)
                let generations = shipped.values.map(\.count).max() ?? 0
                for n in 0..<generations {
                    var old = fields
                    for (key, values) in shipped where !values.isEmpty { old[key] = values[min(n, values.count - 1)] }
                    var s = ProfileLibrary.defaultSettings
                    place(&s, preset)
                    var snapshot = try XCTUnwrap(try format1(s).object)
                    snapshot[kind] = .object(old)
                    let loaded = try XCTUnwrap(SettingsArchive.restore(references: nil, snapshot: .object(snapshot),
                                                                       defaults: ProfileLibrary.defaultSettings, presets: library))
                    XCTAssertEqual(read(loaded), preset, "\(kind) \(id(preset)), generation \(n)")
                    checked += 1
                }
            }
        }
        try check(kind: "printer", presets: ProfileLibrary.printers, id: \.id, place: { $0.printer = $1 }, read: \.printer)
        try check(kind: "filament", presets: ProfileLibrary.filaments, id: \.id, place: { $0.filament = $1 }, read: \.filament)
        try check(kind: "process", presets: ProfileLibrary.processes, id: \.id, place: { $0.process = $1 }, read: \.process)
        XCTAssertGreaterThan(checked, 60)
        // The table covers every preset those builds had.
        XCTAssertEqual(table["printer"]?.count, 28)
        XCTAssertEqual(table["printer"]?["bambu-a1"]?["jerk"], [.number(12), .number(9)])
    }

    func testFormat1DataWithMissingAndUnknownFieldsLoads() throws {
        let s = try settings(printer: "prusa-mk3s", filament: "prusament-pla", process: "mk3s-quality-020")
        var snapshot = try XCTUnwrap(try format1(s).object)
        var printer = try XCTUnwrap(snapshot["printer"]?.object)
        // Saved before these fields existed, and with one this build no longer has.
        printer["zJerk"] = nil
        printer["eJerk"] = nil
        printer["maxExtruderSpeed"] = nil
        printer["nozzleWiperPosition"] = .number(42)
        snapshot["printer"] = .object(printer)
        var process = try XCTUnwrap(snapshot["process"]?.object)
        process["manualPurgeVolume"] = nil
        process["wallCount"] = .number(7)
        snapshot["process"] = .object(process)
        snapshot["extraFilaments"] = nil
        let loaded = try XCTUnwrap(SettingsArchive.restore(references: nil, snapshot: .object(snapshot),
                                                           defaults: ProfileLibrary.defaultSettings, presets: library))
        // Missing fields come from the profile's own preset, not from the default printer.
        XCTAssertEqual(loaded.printer, s.printer)
        XCTAssertNotEqual(s.printer.zJerk, ProfileLibrary.defaultSettings.printer.zJerk)
        var expected = s.process
        expected.wallCount = 7
        XCTAssertEqual(loaded.process, expected)
        XCTAssertEqual(loaded.filament, s.filament)
        XCTAssertEqual(loaded.extraFilaments, [])
    }

    func testFormat1DataWithAValueOfTheWrongTypeStillLoads() throws {
        var s = try settings()
        s.printer.retractLength = 1.4
        var snapshot = try XCTUnwrap(try format1(s).object)
        var printer = try XCTUnwrap(snapshot["printer"]?.object)
        printer["bedWidth"] = .string("wide")
        snapshot["printer"] = .object(printer)
        snapshot["filament"] = .string("PLA")
        let loaded = try XCTUnwrap(SettingsArchive.restore(references: nil, snapshot: .object(snapshot),
                                                           defaults: ProfileLibrary.defaultSettings, presets: library))
        XCTAssertEqual(loaded, s)
    }

    func testFormat1DataForAProfileThatIsNotBuiltInKeepsItsValues() throws {
        var s = try settings()
        s.printer.id = "garage"
        s.printer.jerk = 12
        s.printer.bedDepth = 199
        var custom = FilamentProfile(id: "mystery", name: "Mystery spool")
        custom.nozzleTemp = 231
        s.extraFilaments = [custom]
        let loaded = try XCTUnwrap(SettingsArchive.restore(references: nil, snapshot: try format1(s),
                                                           defaults: ProfileLibrary.defaultSettings, presets: library))
        XCTAssertEqual(loaded, s)
    }

    func testNothingUsableGivesNil() {
        XCTAssertNil(SettingsArchive.restore(references: nil, snapshot: nil, defaults: ProfileLibrary.defaultSettings, presets: library))
        XCTAssertNil(SettingsArchive.restore(references: .string("x"), snapshot: .array([]),
                                             defaults: ProfileLibrary.defaultSettings, presets: library))
    }

    // MARK: The app's saved settings

    private func withSuite(_ body: (UserDefaults) throws -> Void) throws {
        let name = "macslice-tests-\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        try body(suite)
    }

    func testStoreRoundTripAndEmptyStore() throws {
        try withSuite { suite in
            let store = SettingsStore(defaults: suite)
            XCTAssertEqual(store.load(), ProfileLibrary.defaultSettings)
            var s = try settings(printer: "prusa-mk3s", filament: "prusament-pla", process: "mk3s-quality-020")
            s.process.infillDensity = 22
            s.extraFilaments = [try XCTUnwrap(ProfileLibrary.filament(id: "petg"))]
            store.save(s)
            XCTAssertEqual(store.load(), s)
            // References: readable, and only the one difference.
            let stored = try XCTUnwrap(JSONValue(data: try XCTUnwrap(suite.data(forKey: SettingsStore.referencesKey)))?.object)
            XCTAssertEqual(stored["profiles"]?.object?["process"],
                           .object(["preset": .string("mk3s-quality-020"), "changes": .object(["infillDensity": .number(22)])]))
            // Snapshot: what a build that only knows format 1 reads.
            let snapshot = try XCTUnwrap(suite.data(forKey: SettingsStore.snapshotKey))
            XCTAssertEqual(PrintSettings.decodeLenient(snapshot, defaults: ProfileLibrary.defaultSettings), s)
        }
    }

    /// Settings left by a build that stored every value: the A1 with the jerk its preset had then.
    func testStoreMigratesSettingsSavedByAnEarlierBuild() throws {
        try withSuite { suite in
            var old = try settings()
            old.printer.jerk = 12
            old.process.wallCount = 4
            suite.set(try JSONEncoder().encode(old), forKey: SettingsStore.snapshotKey)
            let store = SettingsStore(defaults: suite)
            let loaded = store.load()
            var expected = try settings()
            expected.process.wallCount = 4
            XCTAssertEqual(loaded, expected)
            XCTAssertEqual(loaded.printer.jerk, try XCTUnwrap(ProfileLibrary.printer(id: "bambu-a1")).jerk)
            XCTAssertNil(suite.data(forKey: SettingsStore.referencesKey), "loading does not write")
            store.save(loaded)
            XCTAssertNotNil(suite.data(forKey: SettingsStore.referencesKey))
            XCTAssertEqual(store.load(), expected)
        }
    }

    func testStoreFollowsAPresetCorrectedByALaterBuild() throws {
        try withSuite { suite in
            var s = try settings()
            s.printer.retractLength = 1.3
            SettingsStore(defaults: suite).save(s)
            var printers = ProfileLibrary.printers
            printers[0].maxZSpeed += 7
            let later = PresetCatalog(printers: printers, filaments: ProfileLibrary.filaments, processes: ProfileLibrary.processes)
            let loaded = SettingsStore(defaults: suite, presets: later).load()
            XCTAssertEqual(loaded.printer.maxZSpeed, printers[0].maxZSpeed)
            XCTAssertEqual(loaded.printer.retractLength, 1.3)
        }
    }

    /// An earlier build run afterwards writes only the snapshot; its state is the newer one.
    func testStoreNoticesThatAnEarlierBuildSavedLater() throws {
        try withSuite { suite in
            let store = SettingsStore(defaults: suite)
            store.save(try settings(printer: "prusa-mk3s", filament: "prusament-pla", process: "mk3s-quality-020"))
            var fromOldBuild = try settings(printer: "voron-24-350")
            fromOldBuild.process.wallCount = 2
            suite.set(try JSONEncoder().encode(fromOldBuild), forKey: SettingsStore.snapshotKey)
            XCTAssertEqual(store.load(), fromOldBuild)
            // Saving again brings the two back in step.
            store.save(fromOldBuild)
            XCTAssertEqual(store.load(), fromOldBuild)
        }
    }

    func testStoreSurvivesDamagedEntries() throws {
        try withSuite { suite in
            let store = SettingsStore(defaults: suite)
            suite.set(Data("not json".utf8), forKey: SettingsStore.referencesKey)
            suite.set(Data([0xff, 0x00]), forKey: SettingsStore.snapshotKey)
            XCTAssertEqual(store.load(), ProfileLibrary.defaultSettings)
            let s = try settings(printer: "prusa-mini")
            store.save(s)
            suite.removeObject(forKey: SettingsStore.snapshotKey)
            XCTAssertEqual(store.load(), s, "the references alone are enough")
        }
    }
}
