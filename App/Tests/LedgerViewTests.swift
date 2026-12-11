import AppKit
import SliceKit
import SliceProfiles
import SwiftUI
import XCTest

/// The ledger laid out off screen: what it draws, what it tells assistive technology, and what its
/// controls do when pressed.
final class LedgerViewTests: AppTestCase {
    /// The narrowest the ledger pane is allowed to be (see the style guide).
    private let minimumLedgerWidth: CGFloat = 300

    private func rgb(_ color: Color, dark: Bool) throws -> [Int] {
        let appearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance { resolved = NSColor(color).usingColorSpace(.deviceRGB) }
        let c = try XCTUnwrap(resolved)
        return [c.redComponent, c.greenComponent, c.blueComponent].map { Int(($0 * 255).rounded()) }
    }

    /// True when some pixel in the rows `rows` (from the top) is this colour, give or take rounding.
    private func contains(_ colour: [Int], in bitmap: NSBitmapImageRep, rows: Range<Int>) -> Bool {
        for y in rows {
            for x in 0..<bitmap.pixelsWide {
                let p = bitmap.rgb(x: x, y: y)
                if p.count == 3, zip(p, colour).allSatisfy({ abs($0 - $1) <= 2 }) { return true }
            }
        }
        return false
    }

    private func sliced(_ shapes: [String] = ["cube"]) async throws -> AppState {
        let state = makeState()
        for shape in shapes { try addShape(shape, to: state) }
        _ = try await state.sliceAndWait()
        return state
    }

    // MARK: Drawing

    func testLedgerDrawsOnItsOwnSurfaceInBothAppearances() throws {
        let state = makeState()
        try addShape("cube", to: state)
        for dark in [true, false] {
            let bitmap = try host(LedgerView(), state: state, dark: dark).bitmap()
            XCTAssertEqual(bitmap.rgb(x: 2, y: 330), try rgb(Lathe.ledger, dark: dark), dark ? "dark" : "light")
            XCTAssertGreaterThan(bitmap.distinctColours(), 100, "the \(dark ? "dark" : "light") ledger drew next to nothing")
        }
    }

    func testHealthCardDotTakesTheColourOfTheStatus() async throws {
        let empty = makeState()
        let unsliced = makeState()
        try addShape("cube", to: unsliced)
        let failed = makeState()
        try addShape("cube", to: failed)
        failed.sliceError = "boom"
        let ready = try await sliced()

        for dark in [true, false] {
            for (state, expected, others) in [(empty, Lathe.secondary, [Lathe.angular, Lathe.safe, Lathe.removed]),
                                              (unsliced, Lathe.angular, [Lathe.safe, Lathe.removed]),
                                              (failed, Lathe.removed, [Lathe.safe, Lathe.angular]),
                                              (ready, Lathe.safe, [Lathe.angular, Lathe.removed])] {
                let view = host(HealthCard(), state: state, width: 320, height: 70, dark: dark)
                let bitmap = try view.bitmap()
                let what = "\(state.healthStatus.text), \(dark ? "dark" : "light")"
                XCTAssertTrue(contains(try rgb(expected, dark: dark), in: bitmap, rows: 0..<70), what)
                for other in others {
                    XCTAssertFalse(contains(try rgb(other, dark: dark), in: bitmap, rows: 0..<70), "\(what) shows another status colour")
                }
            }
        }
    }

    // MARK: Layout

    /// Lays the whole ledger out at its minimum width, on a crowded plate, in every tab and both modes,
    /// and checks that nothing reaches past either edge.
    func testNothingSpillsOutOfTheLedgerAtItsMinimumWidth() async throws {
        let state = try await sliced(["cube", "torus"])
        state.addFilamentSlot()
        state.addFilamentSlot()
        try state.setSetting("process.wallCount", to: .integer(4))
        state.showAdvancedSettings = true
        let object = try XCTUnwrap(state.project.objects.first)
        state.rename(object.id, to: "A very long object name that would never fit on one ledger line at all")
        state.selection = [object.id]
        state.addOverride(try XCTUnwrap(OverrideField.available(for: object.role).first), ids: [object.id])

        // Each layout is checked as soon as it is made: a hosted view follows later changes to the state.
        func check(_ name: String) {
            let view = host(LedgerView(), state: state, width: minimumLedgerWidth, height: 1400)
            // The system's own scroll bar overlays the edge by a point and is not the ledger's to place.
            let elements = view.accessibilityElements().filter {
                $0.frame.width > 0 && $0.parentRole != "" && $0.role != "AXScrollBar" && $0.parentRole != "AXScrollBar"
            }
            XCTAssertGreaterThan(elements.count, 15, "\(name) laid out next to nothing")
            for element in elements where element.frame.minX < -0.5 || element.frame.maxX > minimumLedgerWidth + 0.5 {
                XCTFail("\(name): \(element.role) “\(element.name)” spans \(Int(element.frame.minX))…\(Int(element.frame.maxX)) pt in a \(Int(minimumLedgerWidth)) pt ledger")
            }
        }
        for tab in LedgerTab.allCases {
            defaults.set(tab.rawValue, forKey: "ui.ledgerTab")
            check("Prepare, \(tab.rawValue) tab")
        }
        state.mode = .preview
        for tab in LedgerTab.allCases {
            defaults.set(tab.rawValue, forKey: "ui.ledgerTab")
            check("Preview, \(tab.rawValue) tab")
        }
    }

    func testProfileMenusEndOnOneLine() throws {
        let state = makeState()
        let view = host(ProfileSection(), state: state, width: 320, height: 200)
        let menus = try ["Printer", "Filament", "Process"].map { try view.element("AXMenuButton", named: $0) }
        let trailing = menus.map(\.frame.maxX)
        for edge in trailing {
            XCTAssertEqual(edge, trailing[0], accuracy: 1, "the profile menus are not the same width: \(menus.map(\.frame))")
        }
        XCTAssertGreaterThan(menus[0].frame.width, 200, "the menus should fill the ledger, not hug their text")
    }

    // MARK: What the ledger says

    func testProfileMenusAreOneElementEachAndReadTheirChoice() throws {
        let state = makeState()
        let elements = host(ProfileSection(), state: state, width: 320, height: 200).accessibilityElements()
        let settings = state.project.settings
        for (title, choice) in [("Printer", settings.printer.name), ("Filament", settings.filament.name), ("Process", settings.process.name)] {
            let matches = elements.filter { $0.role == "AXMenuButton" && $0.title == title }
            XCTAssertEqual(matches.count, 1, "\(title) should be a single menu")
            XCTAssertEqual(matches.first?.value, choice)
        }
    }

    func testExtraFilamentsAreNumberedAndCanBeRemoved() throws {
        let state = makeState()
        state.addFilamentSlot()
        let view = host(ProfileSection(), state: state, width: 320, height: 240)
        let elements = view.accessibilityElements()
        let menus = elements.filter { $0.role == "AXMenuButton" }.map(\.title)
        XCTAssertTrue(menus.contains("Filament 1") && menus.contains("Filament 2"), "\(menus)")
        XCTAssertFalse(menus.contains("Filament"))
        try view.element("AXButton", named: "Remove filament 2").press()
        XCTAssertEqual(state.filamentSlots.count, 1)
    }

    func testPlateLedgerListsEveryObjectWithItsSize() throws {
        let state = makeState()
        try addShape("cube", to: state)
        try addShape("torus", to: state)
        let view = host(ObjectsLedger(maxHeight: 300), state: state, width: 320, height: 300)
        let lines = view.accessibilityElements().filter { $0.role == "AXButton" }.map(\.label)
        XCTAssertEqual(lines.filter { $0.hasPrefix("Cube") }, ["Cube, Model, 20 × 20 × 20 mm"])
        XCTAssertEqual(lines.filter { $0.hasPrefix("Torus") }.count, 1)
    }

    func testPlateLedgerCountsAMultipleSelection() throws {
        let state = makeState()
        try addShape("cube", to: state)
        try addShape("torus", to: state)
        let view = host(ObjectsLedger(maxHeight: 300), state: state, width: 320, height: 300)
        XCTAssertFalse(view.accessibleText().contains("2 selected"))
        state.selectAll()
        view.settle()
        XCTAssertTrue(view.accessibleText().contains("2 selected"))
    }

    func testHeadingsAreTheSectionTitlesAndNothingElse() async throws {
        let state = try await sliced()
        state.selection = []
        let prepare = host(LedgerView(), state: state, height: 900)
        let headings = prepare.accessibilityElements().filter { $0.role == "AXHeading" }.map(\.label)
        XCTAssertEqual(headings, ["PLATE LEDGER"], "a decorative symbol is being read out as a heading")

        state.mode = .preview
        let preview = host(LedgerView(), state: state, height: 900)
        let previewHeadings = preview.accessibilityElements().filter { $0.role == "AXHeading" }.map(\.label)
        XCTAssertEqual(previewHeadings, ["TOOLPATH LEDGER"], "\(previewHeadings)")
    }

    func testEveryControlHasAName() async throws {
        let state = try await sliced(["cube", "torus"])
        state.addFilamentSlot()
        state.showAdvancedSettings = true
        let controls: Set<String> = ["AXButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton", "AXRadioButton", "AXTextField", "AXSlider"]
        func check(_ name: String) {
            let unnamed = host(LedgerView(), state: state, height: 1400).accessibilityElements().filter {
                controls.contains($0.role) && $0.parentRole != "AXScrollBar" && $0.names.isEmpty
            }
            XCTAssertTrue(unnamed.isEmpty, "\(name): \(unnamed.count) control(s) with no name: \(unnamed.map { "\($0.role) at \($0.frame)" })")
        }
        for tab in LedgerTab.allCases {
            defaults.set(tab.rawValue, forKey: "ui.ledgerTab")
            check("Prepare, \(tab.rawValue) tab")
        }
        state.mode = .preview
        for tab in LedgerTab.allCases {
            defaults.set(tab.rawValue, forKey: "ui.ledgerTab")
            check("Preview, \(tab.rawValue) tab")
        }
    }

    func testHealthCardReadsOutItsStatus() async throws {
        let state = makeState()
        let view = host(HealthCard(), state: state, width: 320, height: 70)
        XCTAssertNoThrow(try view.element("AXButton", named: "Empty plate"))
        try addShape("cube", to: state)
        view.settle()
        XCTAssertNoThrow(try view.element("AXButton", named: "Not sliced"))
        state.sliceError = "boom"
        view.settle()
        XCTAssertNoThrow(try view.element("AXButton", named: "Slice failed"))
        state.sliceError = nil
        _ = try await state.sliceAndWait()
        view.settle()
        let status = state.healthStatus
        XCTAssertNoThrow(try view.element("AXButton", named: "\(try XCTUnwrap(status.headline)). \(status.text)"))
    }

    func testPrintSummaryPutsWarningsBeforeTheFigures() async throws {
        let state = try await sliced()
        var result = try XCTUnwrap(state.sliceResult)
        result.warnings = ["Thin walls near the top may not print."]
        let view = host(ScrollView { PrintSummary(result: result, isCurrent: true) }, state: state, height: 600)
        let text = view.accessibleText()
        let warning = try XCTUnwrap(text.firstIndex { $0.contains("Thin walls near the top") }, "\(text)")
        let figures = try XCTUnwrap(text.firstIndex { $0.hasPrefix("Filament") }, "\(text)")
        let time = try XCTUnwrap(text.firstIndex { $0.contains(Fmt.duration(result.stats.totalTime)) }, "\(text)")
        XCTAssertLessThan(time, warning, "the print time comes first")
        XCTAssertLessThan(warning, figures, "warnings come before the filament, cost and layer figures")
    }

    // MARK: What the controls do

    func testPressingALineSelectsThatObject() throws {
        let state = makeState()
        let cube = try addShape("cube", to: state)
        try addShape("torus", to: state)
        state.selection = []
        let view = host(ObjectsLedger(maxHeight: 300), state: state, width: 320, height: 300)
        try view.element("AXButton", named: "Cube, Model, 20 × 20 × 20 mm").press()
        XCTAssertEqual(state.selection, [cube])
    }

    func testSelectingAnObjectOpensItsTabAndLettingGoReturnsToSettings() throws {
        let state = makeState()
        let cube = try addShape("cube", to: state)
        state.selection = []
        defaults.set(LedgerTab.filament.rawValue, forKey: "ui.ledgerTab")
        let view = host(LedgerView(), state: state, height: 900)
        let filamentGroup = try XCTUnwrap(SettingsSection.visible(in: .filament, search: "", showAdvanced: false).first).title
        XCTAssertTrue(view.accessibleText().contains("\(filamentGroup), expanded"), "the saved tab should be restored")

        state.selection = [cube]
        view.settle()
        XCTAssertTrue(view.accessibleText().contains("Transform, expanded") || view.accessibleText().contains("TRANSFORM"),
                      "selecting an object should show its numbers: \(view.accessibleText().prefix(40))")

        state.selection = []
        view.settle()
        XCTAssertTrue(view.accessibleText().contains("\(filamentGroup), expanded"), "letting go should return to the settings that were open")
    }

    func testPressingATabShowsItsSettingsAndRemembersIt() throws {
        let state = makeState()
        let view = host(LedgerView(), state: state, height: 900)
        try view.element("AXRadioButton", named: "Printer").press()
        view.settle()
        let group = try XCTUnwrap(SettingsSection.visible(in: .printer, search: "", showAdvanced: false).first).title
        XCTAssertTrue(view.accessibleText().contains("\(group), expanded"))
        XCTAssertEqual(defaults.string(forKey: "ui.ledgerTab"), LedgerTab.printer.rawValue)
    }

    func testAdvancedSwitchShowsTheExpertSettings() throws {
        let state = makeState()
        let advanced = try XCTUnwrap(SettingsSchema.all.first { $0.category == .process && $0.isAdvanced })
        let view = host(SettingsLedger(category: .process), state: state, height: 4000)
        XCTAssertFalse(view.accessibleText().contains(advanced.label))
        state.showAdvancedSettings = true
        view.settle()
        XCTAssertTrue(view.accessibleText().contains(advanced.label), "\(advanced.label) should be listed once Advanced is on")
    }

    func testPressingTheHealthCardSlicesThePlate() async throws {
        let state = makeState()
        try addShape("cube", to: state)
        let view = host(HealthCard(), state: state, width: 320, height: 70)
        try view.element("AXButton", named: "Not sliced").press()
        let deadline = Date().addingTimeInterval(30)
        while !(state.sliceResult != nil && state.isSliceCurrent && !state.isSlicing), Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(state.healthStatus.text.hasPrefix("Sliced · "), state.healthStatus.text)
    }

    func testPressingTheSlicedCardOpensThePreviewOnce() async throws {
        let state = try await sliced()
        let view = host(HealthCard(), state: state, width: 320, height: 70)
        let status = state.healthStatus
        try view.element("AXButton", named: "\(try XCTUnwrap(status.headline)). \(status.text)").press()
        XCTAssertEqual(state.mode, .preview)
    }
}
