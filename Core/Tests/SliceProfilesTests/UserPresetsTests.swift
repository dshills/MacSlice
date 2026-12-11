import XCTest
import SliceKit
@testable import SliceProfiles

/// Custom printer and filament presets: naming, ids, storage, and how the rest of the core finds them.
final class UserPresetsTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = MemoryDefaults()
        ProfileLibrary.userPresets = UserPresets()
    }

    override func tearDown() {
        ProfileLibrary.userPresets = UserPresets()
        defaults = nil
        super.tearDown()
    }

    private var klipper: PrinterProfile { ProfileLibrary.printer(id: "generic-klipper-235")! }
    private var pla: FilamentProfile { ProfileLibrary.filament(id: "pla")! }
    private var standard: ProcessProfile { ProfileLibrary.process(id: "std-020")! }

    // MARK: Adding

    func testAddedPrinterKeepsItsValuesUnderANewNameAndID() throws {
        var source = klipper
        source.bedWidth = 300
        source.nozzleDiameter = 0.6
        var presets = UserPresets()
        let added = try presets.addPrinter(from: source, named: "  My Voron  ")

        XCTAssertEqual(added.name, "My Voron")
        XCTAssertEqual(added.id, "custom-my-voron")
        XCTAssertEqual(added.vendor, UserPresets.vendor)
        XCTAssertEqual(added.bedWidth, 300)
        XCTAssertEqual(added.nozzleDiameter, 0.6)
        XCTAssertEqual(presets.printers, [added])

        var expected = source
        expected.id = added.id; expected.name = added.name; expected.vendor = added.vendor
        XCTAssertEqual(added, expected, "nothing but the id, name and vendor should change")
    }

    func testAddedFilamentKeepsItsColourAndValues() throws {
        var source = pla
        source.colorHex = "#AA00FF"
        source.nozzleTemp = 207
        var presets = UserPresets()
        let added = try presets.addFilament(from: source, named: "Purple PLA")
        XCTAssertEqual(added.id, "custom-purple-pla")
        XCTAssertEqual(added.colorHex, "#AA00FF")
        XCTAssertEqual(added.nozzleTemp, 207)
        XCTAssertEqual(added.type, pla.type)
    }

    func testIDsAreReadableUniqueAndNeverABuiltInOnes() throws {
        XCTAssertEqual(UserPresets.freeID(for: "Ender 3 — 0.6 mm (silent)", taken: []), "custom-ender-3-0-6-mm-silent")
        XCTAssertEqual(UserPresets.freeID(for: "Ünïcödé ✨", taken: []), "custom-n-c-d")
        XCTAssertEqual(UserPresets.freeID(for: "✨", taken: []), "custom-preset")
        XCTAssertEqual(UserPresets.freeID(for: "A", taken: ["custom-a", "custom-a-2"]), "custom-a-3")

        var presets = UserPresets()
        let first = try presets.addPrinter(from: klipper, named: "Shop / Voron")
        let second = try presets.addPrinter(from: klipper, named: "Shop Voron")
        XCTAssertEqual(first.id, "custom-shop-voron")
        XCTAssertEqual(second.id, "custom-shop-voron-2")
        XCTAssertTrue(presets.printers.allSatisfy { id in !ProfileLibrary.printers.contains { $0.id == id.id } })
    }

    // MARK: Names

    func testAnEmptyOrTakenNameIsRefused() throws {
        var presets = UserPresets()
        XCTAssertThrowsError(try presets.addPrinter(from: klipper, named: "   ")) {
            XCTAssertEqual($0 as? UserPresets.NameProblem, .empty)
        }
        XCTAssertThrowsError(try presets.addPrinter(from: klipper, named: klipper.name.uppercased())) {
            XCTAssertEqual($0 as? UserPresets.NameProblem, .taken, "a built-in printer's name is taken, whatever its case")
        }
        try presets.addPrinter(from: klipper, named: "Mine")
        XCTAssertThrowsError(try presets.addPrinter(from: klipper, named: "mine "))
        XCTAssertEqual(presets.printers.count, 1)

        XCTAssertNil(presets.problem(withFilamentName: "Mine"), "printers and filaments are named apart")
        XCTAssertEqual(presets.problem(withFilamentName: pla.name), .taken)
    }

    func testSuggestedNamesAreFree() throws {
        var presets = UserPresets()
        XCTAssertEqual(presets.suggestedPrinterName(from: klipper.name), "\(klipper.name) Copy")
        try presets.addPrinter(from: klipper, named: "\(klipper.name) Copy")
        XCTAssertEqual(presets.suggestedPrinterName(from: klipper.name), "\(klipper.name) Copy 2")
        XCTAssertEqual(presets.suggestedFilamentName(from: ""), "Custom")
    }

    // MARK: Changing

    func testRenameKeepsTheIDAndAllowsTheSameNameInAnotherCase() throws {
        var presets = UserPresets()
        let added = try presets.addPrinter(from: klipper, named: "Mine")
        try presets.addPrinter(from: klipper, named: "Other")

        XCTAssertEqual(try presets.renamePrinter(id: added.id, to: "MINE")?.name, "MINE")
        XCTAssertEqual(presets.printers.first?.id, added.id)
        XCTAssertThrowsError(try presets.renamePrinter(id: added.id, to: "other"))
        XCTAssertNil(try presets.renamePrinter(id: "custom-nothing", to: "X"))
    }

    func testUpdateTakesTheValuesButNotTheName() throws {
        var presets = UserPresets()
        var edited = try presets.addFilament(from: pla, named: "Mine")
        edited.nozzleTemp = 199
        edited.name = "Something else"
        XCTAssertTrue(presets.updateFilament(edited))
        XCTAssertEqual(presets.filaments.first?.nozzleTemp, 199)
        XCTAssertEqual(presets.filaments.first?.name, "Mine")
        XCTAssertFalse(presets.updateFilament(pla), "a built-in preset cannot be overwritten")
    }

    func testRemove() throws {
        var presets = UserPresets()
        let added = try presets.addPrinter(from: klipper, named: "Mine")
        XCTAssertEqual(presets.removePrinter(id: added.id), added)
        XCTAssertNil(presets.removePrinter(id: added.id))
        XCTAssertTrue(presets.isEmpty)
    }

    // MARK: Processes

    func testAddedProcessKeepsItsValuesUnderANewNameAndID() throws {
        var source = standard
        source.layerHeight = 0.16
        source.wallCount = 4
        var presets = UserPresets()
        let added = try presets.addProcess(from: source, named: " Strong 0.16 ")

        XCTAssertEqual(added.id, "custom-strong-0-16")
        XCTAssertEqual(added.name, "Strong 0.16")
        var expected = source
        expected.id = added.id; expected.name = added.name
        XCTAssertEqual(added, expected, "nothing but the id and name should change")
        XCTAssertEqual(presets.processes, [added])
        XCTAssertFalse(presets.isEmpty)
    }

    func testProcessNamesAreCheckedAgainstProcessesOnly() throws {
        var presets = UserPresets()
        XCTAssertEqual(presets.problem(withProcessName: standard.name.uppercased()), .taken)
        XCTAssertEqual(presets.problem(withProcessName: " "), .empty)
        XCTAssertNil(presets.problem(withProcessName: pla.name), "a filament's name is free for a process")
        try presets.addProcess(from: standard, named: "Mine")
        XCTAssertThrowsError(try presets.addProcess(from: standard, named: "MINE"))
        XCTAssertEqual(presets.suggestedProcessName(from: standard.name), "\(standard.name) Copy")
    }

    func testProcessUpdateRenameAndRemove() throws {
        var presets = UserPresets()
        var edited = try presets.addProcess(from: standard, named: "Mine")
        edited.infillDensity = 42
        edited.name = "Something else"
        XCTAssertTrue(presets.updateProcess(edited))
        XCTAssertEqual(presets.processes.first?.infillDensity, 42)
        XCTAssertEqual(presets.processes.first?.name, "Mine")
        XCTAssertFalse(presets.updateProcess(standard), "a built-in preset cannot be overwritten")

        XCTAssertEqual(try presets.renameProcess(id: edited.id, to: "Draft")?.name, "Draft")
        XCTAssertThrowsError(try presets.renameProcess(id: edited.id, to: standard.name))
        XCTAssertEqual(presets.removeProcess(id: edited.id)?.id, edited.id)
        XCTAssertTrue(presets.isEmpty)
    }

    func testLibraryFindsCustomProcessesAndTheyCannotShadowBuiltInOnes() throws {
        var presets = UserPresets()
        let process = try presets.addProcess(from: standard, named: "Mine")
        var impostor = standard
        impostor.layerHeight = 0.9
        presets.processes.append(impostor)
        ProfileLibrary.userPresets = presets

        XCTAssertEqual(ProfileLibrary.process(id: process.id), process)
        XCTAssertEqual(ProfileLibrary.process(id: standard.id)?.layerHeight, standard.layerHeight)
        XCTAssertTrue(ProfileLibrary.isCustomProcess(id: process.id))
        XCTAssertEqual(ProfileLibrary.allProcesses.count, ProfileLibrary.processes.count + 2)
        XCTAssertEqual(ProfileLibrary.processes.count, 14, "the built-in list itself does not grow")
    }

    func testProcessesAreStoredAndASettingsSaveRefersToThem() throws {
        var presets = UserPresets()
        var source = standard
        source.layerHeight = 0.16
        let process = try presets.addProcess(from: source, named: "Mine")
        let store = UserPresetStore(defaults: defaults)
        store.save(presets)
        XCTAssertEqual(store.load(), presets)
        XCTAssertEqual(UserPresetStore.decode(try XCTUnwrap(UserPresetStore.encode(UserPresets(processes: [standard])))).processes, [],
                       "an entry carrying a built-in id is left out")

        ProfileLibrary.userPresets = presets
        var settings = ProfileLibrary.defaultSettings
        settings.process = process
        settings.process.wallCount = 5
        let references = SettingsArchive.references(for: settings, presets: ProfileLibrary.catalog)
        XCTAssertEqual(references.object?["process"]?.object?["preset"]?.string, process.id)
        XCTAssertEqual(references.object?["process"]?.object?["changes"]?.object?.keys.sorted(), ["wallCount"])

        SettingsStore(defaults: defaults).save(settings)
        ProfileLibrary.userPresets = UserPresets()
        XCTAssertEqual(SettingsStore(defaults: defaults).load().process, settings.process,
                       "a deleted preset leaves the profile as it was saved")
    }

    func testPresetsSavedBeforeProcessesExistedStillLoad() throws {
        var presets = UserPresets()
        try presets.addPrinter(from: klipper, named: "Mine")
        var root = try XCTUnwrap(JSONValue(data: try XCTUnwrap(UserPresetStore.encode(presets)))?.object)
        root["processes"] = nil
        let loaded = UserPresetStore.decode(try XCTUnwrap(JSONValue.object(root).data(pretty: false)))
        XCTAssertEqual(loaded, presets)
    }

    // MARK: Library

    func testLibraryFindsCustomPresetsAfterTheBuiltInOnes() throws {
        var presets = UserPresets()
        let printer = try presets.addPrinter(from: klipper, named: "Mine")
        let filament = try presets.addFilament(from: pla, named: "Mine")
        XCTAssertNil(ProfileLibrary.printer(id: printer.id))

        ProfileLibrary.userPresets = presets
        XCTAssertEqual(ProfileLibrary.printer(id: printer.id), printer)
        XCTAssertEqual(ProfileLibrary.filament(id: filament.id), filament)
        XCTAssertEqual(ProfileLibrary.allPrinters.count, ProfileLibrary.printers.count + 1)
        XCTAssertEqual(ProfileLibrary.allFilaments.last, filament)
        XCTAssertTrue(ProfileLibrary.isCustomPrinter(id: printer.id))
        XCTAssertFalse(ProfileLibrary.isCustomPrinter(id: klipper.id))
        XCTAssertEqual(ProfileLibrary.printers.count, 28, "the built-in list itself does not grow")
    }

    func testACustomPresetCannotShadowABuiltInOne() {
        var impostor = klipper
        impostor.bedWidth = 999
        ProfileLibrary.userPresets = UserPresets(printers: [impostor])
        XCTAssertEqual(ProfileLibrary.printer(id: klipper.id)?.bedWidth, klipper.bedWidth)
    }

    // MARK: Storage

    func testPresetsSurviveARelaunch() throws {
        var presets = UserPresets()
        var source = klipper
        source.startGCode = "G28\nM117 hello ✨"
        try presets.addPrinter(from: source, named: "Mine")
        try presets.addFilament(from: pla, named: "Purple PLA")

        let store = UserPresetStore(defaults: defaults)
        XCTAssertTrue(store.load().isEmpty)
        store.save(presets)
        XCTAssertEqual(UserPresetStore(defaults: defaults).load(), presets)

        store.save(UserPresets())
        XCTAssertNil(defaults.object(forKey: UserPresetStore.key), "nothing is kept once the last preset is deleted")
    }

    func testAPresetFromABuildWithFewerSettingsStillLoads() throws {
        var presets = UserPresets()
        let printer = try presets.addPrinter(from: klipper, named: "Mine")
        var root = try XCTUnwrap(JSONValue(data: try XCTUnwrap(UserPresetStore.encode(presets)))?.object)
        var fields = try XCTUnwrap(root["printers"]?.array?.first?.object)
        fields["zHop"] = nil
        fields["retractLength"] = nil
        root["printers"] = .array([.object(fields)])

        let loaded = UserPresetStore.decode(try XCTUnwrap(JSONValue.object(root).data(pretty: false)))
        let plain = PrinterProfile(id: "", name: "", vendor: "")
        XCTAssertEqual(loaded.printers.count, 1)
        XCTAssertEqual(loaded.printers.first?.id, printer.id)
        XCTAssertEqual(loaded.printers.first?.bedWidth, printer.bedWidth)
        XCTAssertEqual(loaded.printers.first?.zHop, plain.zHop, "a setting the file lacks takes its default")
    }

    func testDamagedAndCollidingEntriesAreLeftOut() throws {
        var presets = UserPresets()
        let good = try presets.addFilament(from: pla, named: "Good")
        let goodJSON = try XCTUnwrap(JSONValue(encoding: good))
        var nameless = try XCTUnwrap(goodJSON.object)
        nameless["id"] = .string("custom-nameless"); nameless["name"] = .string("")
        var wrongType = try XCTUnwrap(goodJSON.object)
        wrongType["id"] = .string("custom-wrong"); wrongType["nozzleTemp"] = .string("hot")
        let builtIn = try XCTUnwrap(JSONValue(encoding: pla))

        let data = try XCTUnwrap(JSONValue.object([
            "format": .number(1),
            "filaments": .array([.string("junk"), .object(nameless), .object(wrongType), builtIn, goodJSON, goodJSON]),
        ]).data(pretty: false))
        XCTAssertEqual(UserPresetStore.decode(data).filaments, [good])
        XCTAssertTrue(UserPresetStore.decode(Data("not json".utf8)).isEmpty)
    }

    // MARK: Saved settings

    func testSettingsBasedOnACustomPresetAreSavedAsThatPresetPlusChanges() throws {
        var presets = UserPresets()
        var source = klipper
        source.bedWidth = 300
        let printer = try presets.addPrinter(from: source, named: "Mine")
        ProfileLibrary.userPresets = presets

        var settings = ProfileLibrary.defaultSettings
        settings.printer = printer
        settings.printer.zHop = 0.9
        let references = SettingsArchive.references(for: settings, presets: ProfileLibrary.catalog)
        XCTAssertEqual(references.object?["printer"]?.object?["preset"]?.string, printer.id)
        XCTAssertEqual(references.object?["printer"]?.object?["changes"]?.object?.keys.sorted(), ["zHop"])

        let store = SettingsStore(defaults: defaults)
        store.save(settings)
        XCTAssertEqual(store.load(), settings)
    }

    func testSettingsKeepTheirValuesWhenTheCustomPresetIsGone() throws {
        var presets = UserPresets()
        var source = klipper
        source.bedWidth = 300
        let printer = try presets.addPrinter(from: source, named: "Mine")
        ProfileLibrary.userPresets = presets
        var settings = ProfileLibrary.defaultSettings
        settings.printer = printer
        SettingsStore(defaults: defaults).save(settings)

        ProfileLibrary.userPresets = UserPresets()
        let restored = SettingsStore(defaults: defaults).load()
        XCTAssertEqual(restored.printer, printer, "a deleted preset leaves the profile as it was saved")
    }
}
