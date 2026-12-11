import SliceProfiles
import XCTest

/// Which settings a ledger tab lists: the Advanced switch and the search field.
final class SettingsSectionTests: XCTestCase {
    private let tabs: [SettingCategory] = [.process, .filament, .printer]

    private func keys(_ sections: [SettingsSection]) -> [String] {
        sections.flatMap { $0.descriptors.map(\.key) }
    }

    func testEveryTabListsOnlyItsOwnBasicSettings() {
        for tab in tabs {
            let sections = SettingsSection.visible(in: tab, search: "", showAdvanced: false)
            XCTAssertFalse(sections.isEmpty, "\(tab) lists nothing")
            for section in sections {
                XCTAssertFalse(section.descriptors.isEmpty, "\(section.id) is an empty section")
                XCTAssertTrue(section.descriptors.allSatisfy { $0.category == tab && !$0.isAdvanced }, section.id)
            }
            XCTAssertEqual(Set(sections.map(\.id)).count, sections.count, "\(tab) repeats a section")
        }
    }

    func testAdvancedSwitchAddsTheExpertSettings() throws {
        for tab in tabs {
            let basic = keys(SettingsSection.visible(in: tab, search: "", showAdvanced: false))
            let all = keys(SettingsSection.visible(in: tab, search: "", showAdvanced: true))
            let expected = SettingsSchema.all.filter { $0.category == tab }
            XCTAssertEqual(Set(all), Set(expected.map(\.key)), "\(tab) with Advanced on should list every setting")
            XCTAssertEqual(Set(all).subtracting(basic), Set(expected.filter(\.isAdvanced).map(\.key)))
            XCTAssertEqual(all.count, Set(all).count, "\(tab) lists a setting twice")
        }
        XCTAssertTrue(SettingsSchema.all.contains(where: \.isAdvanced), "the schema has no advanced settings to hide")
    }

    func testSearchLooksThroughEveryTab() {
        let sections = SettingsSection.visible(in: .printer, search: "infill", showAdvanced: true)
        XCTAssertFalse(sections.isEmpty)
        XCTAssertTrue(sections.contains { $0.descriptors.contains { $0.category == .process } },
                      "a search from the Printer tab should still find process settings")
        for d in sections.flatMap(\.descriptors) {
            let haystack = [d.label, d.key, d.group, d.help].joined(separator: "\n").lowercased()
            XCTAssertTrue(haystack.contains("infill"), "\(d.key) does not mention infill")
        }
    }

    func testSearchResultsAreTitledWithTheirTab() throws {
        let sections = SettingsSection.visible(in: .process, search: "infill density", showAdvanced: false)
        let section = try XCTUnwrap(sections.first { $0.descriptors.contains { $0.key == "process.infillDensity" } })
        XCTAssertEqual(section.title, "Process · \(try XCTUnwrap(section.descriptors.first).group)")
    }

    func testSearchIgnoresCaseAndSurroundingSpaces() {
        let plain = keys(SettingsSection.visible(in: .process, search: "infill", showAdvanced: true))
        XCTAssertEqual(keys(SettingsSection.visible(in: .process, search: "  INFILL ", showAdvanced: true)), plain)
    }

    func testSpacesAloneAreNotASearch() {
        XCTAssertEqual(keys(SettingsSection.visible(in: .filament, search: "   ", showAdvanced: false)),
                       keys(SettingsSection.visible(in: .filament, search: "", showAdvanced: false)))
    }

    func testSearchLeavesOutAdvancedSettingsUntilTheSwitchIsOn() throws {
        let advanced = try XCTUnwrap(SettingsSchema.all.first(where: \.isAdvanced))
        let needle = advanced.label
        let off = SettingsSection.visible(in: .process, search: needle, showAdvanced: false)
        XCTAssertFalse(keys(off).contains(advanced.key))
        XCTAssertTrue(off.flatMap(\.descriptors).allSatisfy { !$0.isAdvanced })
        XCTAssertTrue(keys(SettingsSection.visible(in: .process, search: needle, showAdvanced: true)).contains(advanced.key))
    }

    func testSearchWithNoMatchListsNothing() {
        XCTAssertTrue(SettingsSection.visible(in: .process, search: "zzqqxx", showAdvanced: true).isEmpty)
    }
}
