import XCTest
import SliceKit
import SliceProfiles
@testable import SliceIO

/// Project files and custom presets.
final class CustomPresetProjectTests: XCTestCase {
    override func tearDown() {
        ProfileLibrary.userPresets = UserPresets()
        super.tearDown()
    }

    private func settingsOnCustomFilament() throws -> (PrintSettings, FilamentProfile) {
        var presets = UserPresets()
        var source = try XCTUnwrap(ProfileLibrary.filament(id: "pla"))
        source.nozzleTemp = 203
        let filament = try presets.addFilament(from: source, named: "Mine")
        ProfileLibrary.userPresets = presets
        var settings = ProfileLibrary.defaultSettings
        settings.filament = filament
        return (settings, filament)
    }

    func testAProjectCarriesACustomPresetToAMachineThatLacksIt() throws {
        let (settings, filament) = try settingsOnCustomFilament()
        let data = try ProjectFile.data(for: ProjectModel(objects: [], settings: settings))

        ProfileLibrary.userPresets = UserPresets()
        let opened = try ProjectFile.load(data, defaults: ProfileLibrary.defaultSettings)
        XCTAssertEqual(opened.settings.filament, filament)
    }

    func testAProjectFollowsItsCustomPresetWhenThePresetIsUpdated() throws {
        var (settings, filament) = try settingsOnCustomFilament()
        settings.filament.bedTemp = 71
        let data = try ProjectFile.data(for: ProjectModel(objects: [], settings: settings))

        var updated = filament
        updated.nozzleTemp = 211
        ProfileLibrary.userPresets = UserPresets(filaments: [updated])
        let opened = try ProjectFile.load(data, defaults: ProfileLibrary.defaultSettings)
        XCTAssertEqual(opened.settings.filament.nozzleTemp, 211, "the preset's new value is picked up")
        XCTAssertEqual(opened.settings.filament.bedTemp, 71, "what the project changed stays changed")
    }
}
