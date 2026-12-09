import XCTest
import SliceKit
import SliceProfiles
@testable import SliceIO

/// Project files store profiles as references to built-in presets (format 2) and still open the
/// files of the builds that stored every value (format 1).
final class ProjectSettingsFormatTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "3mf", subdirectory: "Fixtures"),
                                "missing fixture \(name)")
        return try Data(contentsOf: url)
    }

    private func manifest(_ data: Data) throws -> [String: JSONValue] {
        let zip = try ZipArchive(data: data)
        let entry = try XCTUnwrap(zip.entry(named: ProjectFile.metadataPath))
        return try XCTUnwrap(JSONValue(data: try zip.extract(entry))?.object)
    }

    private func settings(printer: String, filament: String, process: String) throws -> PrintSettings {
        PrintSettings(printer: try XCTUnwrap(ProfileLibrary.printer(id: printer)),
                      filament: try XCTUnwrap(ProfileLibrary.filament(id: filament)),
                      process: try XCTUnwrap(ProfileLibrary.process(id: process)))
    }

    private func project(_ s: PrintSettings) -> ProjectModel {
        var p = ProjectModel(objects: [], settings: s)
        p.addMesh(Primitives.box(size: Vec3(10, 10, 10)), name: "Box")
        return p
    }

    // MARK: Files written by earlier builds (made with their command-line tool)

    /// `--printer bambu-a1 --set process.infillDensity=33 --set printer.retractLength=1.1`, saved
    /// when the A1 preset still had jerk 12, Z speed 12 and no Z or extruder jerk.
    func testFormat1FileFromTheFirstPublicBuildFollowsThePresetAndKeepsItsEdits() throws {
        let data = try fixture("format1-2d62569-a1-edited")
        let saved = try manifest(data)
        XCTAssertEqual(saved["version"], .number(1))
        XCTAssertNil(saved["profiles"])
        XCTAssertEqual(saved["settings"]?.object?["printer"]?.object?["jerk"], .number(12))
        XCTAssertNil(saved["settings"]?.object?["printer"]?.object?["zJerk"], "that build had no Z jerk setting yet")
        XCTAssertNotEqual(ProfileLibrary.printer(id: "bambu-a1")?.jerk, 12)
        XCTAssertEqual(saved["settings"]?.object?["printer"]?.object?["maxZSpeed"], .number(12))

        let loaded = try ProjectFile.load(data, defaults: ProfileLibrary.defaultSettings)
        var expected = try settings(printer: "bambu-a1", filament: "pla", process: "std-020")
        expected.printer.retractLength = 1.1
        expected.process.infillDensity = 33
        XCTAssertEqual(loaded.settings, expected)
        XCTAssertEqual(loaded.objects.count, 1)
    }

    /// `--printer prusa-mk4s --filament prusament-petg --process strength-020`, nothing edited. That
    /// build's MK4S preset differs from today's in several motion values.
    func testFormat1FileWithNothingEditedOpensAsThePresetsAreNow() throws {
        let data = try fixture("format1-2d62569-mk4s")
        let then = try XCTUnwrap(try manifest(data)["settings"]?.object?["printer"]?.object)
        let now = try XCTUnwrap(JSONValue(encoding: try XCTUnwrap(ProfileLibrary.printer(id: "prusa-mk4s")))?.object)
        XCTAssertFalse(then.filter { now[$0.key] != nil && now[$0.key] != $0.value }.isEmpty,
                       "the fixture is only a test if the preset has changed since")
        let loaded = try ProjectFile.load(data, defaults: ProfileLibrary.defaultSettings)
        XCTAssertEqual(loaded.settings, try settings(printer: "prusa-mk4s", filament: "prusament-petg", process: "strength-020"))
        // Opened with another printer active, the result is the same: nothing comes from `defaults`.
        let other = try settings(printer: "voron-24-350", filament: "abs", process: "draft-024")
        XCTAssertEqual(try ProjectFile.load(data, defaults: other).settings, loaded.settings)
    }

    /// The previous build: `--printer prusa-mk3s --filament prusament-pla --process mk3s-quality-020`.
    func testFormat1FileFromThePreviousBuild() throws {
        let loaded = try ProjectFile.load(try fixture("format1-353848d-mk3s"), defaults: ProfileLibrary.defaultSettings)
        XCTAssertEqual(loaded.settings, try settings(printer: "prusa-mk3s", filament: "prusament-pla", process: "mk3s-quality-020"))
    }

    /// The previous build with `--printer prusa-core-one --set printer.maxAcceleration=6500
    /// --set process.wallCount=4 --set filament.nozzleTemp=222`.
    func testFormat1FileFromThePreviousBuildKeepsItsEdits() throws {
        let loaded = try ProjectFile.load(try fixture("format1-353848d-core-one-edited"), defaults: ProfileLibrary.defaultSettings)
        var expected = try settings(printer: "prusa-core-one", filament: "pla", process: "std-020")
        expected.printer.maxAcceleration = 6500
        expected.process.wallCount = 4
        expected.filament.nozzleTemp = 222
        XCTAssertEqual(loaded.settings, expected)
        // Saved again it is a format-2 file with exactly those three differences.
        let resaved = try manifest(try ProjectFile.data(for: loaded))
        XCTAssertEqual(resaved["version"], .number(2))
        XCTAssertEqual(resaved["profiles"], .object([
            "format": .number(2),
            "printer": .object(["preset": .string("prusa-core-one"), "changes": .object(["maxAcceleration": .number(6500)])]),
            "filament": .object(["preset": .string("pla"), "changes": .object(["nozzleTemp": .number(222)])]),
            "process": .object(["preset": .string("std-020"), "changes": .object(["wallCount": .number(4)])]),
        ]))
    }

    // MARK: Files written now

    func testProjectStoresReferencesAndACompleteSnapshot() throws {
        var s = try settings(printer: "prusa-mk3s", filament: "prusament-pla", process: "mk3s-quality-020")
        s.process.infillDensity = 40
        s.extraFilaments = [try XCTUnwrap(ProfileLibrary.filament(id: "petg"))]
        let data = try ProjectFile.data(for: project(s))
        let saved = try manifest(data)
        XCTAssertEqual(saved["version"], .number(2))
        let profiles = try XCTUnwrap(saved["profiles"]?.object)
        XCTAssertEqual(profiles["printer"], .object(["preset": .string("prusa-mk3s")]))
        XCTAssertEqual(profiles["process"], .object(["preset": .string("mk3s-quality-020"),
                                                     "changes": .object(["infillDensity": .number(40)])]))
        XCTAssertEqual(profiles["extraFilaments"], .array([.object(["preset": .string("petg")])]))
        XCTAssertEqual(try ProjectFile.load(data, defaults: ProfileLibrary.defaultSettings).settings, s)

        // A build that only knows format 1 reads `settings` the way it always did, and gets the
        // same values (it ignores `profiles`).
        let snapshot = try XCTUnwrap(try XCTUnwrap(saved["settings"]).data())
        XCTAssertEqual(PrintSettings.decodeLenient(snapshot, defaults: ProfileLibrary.defaultSettings), s)
    }

    func testProjectFollowsAPresetCorrectedAfterItWasSaved() throws {
        var s = try settings(printer: "bambu-a1", filament: "pla", process: "std-020")
        s.printer.retractLength = 1.3
        let data = try ProjectFile.data(for: project(s))

        var printers = ProfileLibrary.printers
        let a1 = try XCTUnwrap(printers.firstIndex { $0.id == "bambu-a1" })
        printers[a1].bedWidth = 258
        printers[a1].jerk = 7.5
        let later = PresetCatalog(printers: printers, filaments: ProfileLibrary.filaments, processes: ProfileLibrary.processes)
        let loaded = try ProjectFile.load(data, defaults: ProfileLibrary.defaultSettings, presets: later)
        var expected = printers[a1]
        expected.retractLength = 1.3
        XCTAssertEqual(loaded.settings.printer, expected)
        XCTAssertEqual(loaded.settings.process, s.process)
    }

    func testProjectWithAPresetThisBuildLacksOpensWithTheSavedValues() throws {
        var s = try settings(printer: "prusa-mk3s", filament: "pla", process: "std-020")
        s.printer.retractLength = 0.6
        let data = try ProjectFile.data(for: project(s))
        // A build without the MK3S preset.
        let fewer = PresetCatalog(printers: ProfileLibrary.printers.filter { $0.id != "prusa-mk3s" },
                                  filaments: ProfileLibrary.filaments, processes: ProfileLibrary.processes)
        XCTAssertEqual(try ProjectFile.load(data, defaults: ProfileLibrary.defaultSettings, presets: fewer).settings, s)
    }

    func testProjectWithProfilesThatAreNotBuiltInRoundTrips() throws {
        var printer = PrinterProfile(id: "bench", name: "Bench printer", vendor: "Me")
        printer.bedWidth = 180
        var s = PrintSettings(printer: printer, filament: FilamentProfile(id: "spool-7", name: "Spool 7"),
                              process: ProcessProfile(id: "mine", name: "Mine"))
        s.process.layerHeight = 0.17
        let data = try ProjectFile.data(for: project(s))
        XCTAssertNotNil(try manifest(data)["profiles"]?.object?["printer"]?.object?["values"])
        XCTAssertEqual(try ProjectFile.load(data, defaults: ProfileLibrary.defaultSettings).settings, s)
    }
}
