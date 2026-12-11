import SliceKit
import SliceProfiles
import XCTest

/// The app's state driven the way the ledger drives it, on throwaway preferences.
final class AppStateTests: AppTestCase {
    private func waitUntil(_ what: String, timeout: TimeInterval = 30, _ condition: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out waiting until \(what)", file: file, line: line) }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: Preferences

    func testStartsWithAnEmptyPlateOnBuiltInProfiles() {
        let state = makeState()
        XCTAssertTrue(state.project.objects.isEmpty)
        XCTAssertEqual(state.filamentSlots.count, 1)
        XCTAssertNotNil(ProfileLibrary.printer(id: state.project.settings.printer.id))
        XCTAssertEqual(state.healthStatus.text, "Empty plate")
        XCTAssertFalse(state.hasUnsavedChanges)
    }

    func testPreferencesAreKeptInTheStoreTheStateWasGiven() {
        let state = makeState()
        state.showAdvancedSettings = true
        XCTAssertTrue(defaults.bool(forKey: "ui.showAdvancedSettings"))
        let own = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") ?? [:]
        XCTAssertNil(own["ui.showAdvancedSettings"], "a test state must not write to the process's own preferences")
        XCTAssertTrue(AppState(defaults: defaults).showAdvancedSettings)
    }

    func testAChangedSettingIsFlaggedSavedAndCanBeReset() throws {
        let key = "process.wallCount"
        let state = makeState()
        let original = try XCTUnwrap(state.settingValue(key))
        XCTAssertFalse(state.isModified(key))

        try state.setSetting(key, to: .integer(5))
        XCTAssertEqual(state.settingValue(key), .integer(5))
        XCTAssertTrue(state.isModified(key))
        XCTAssertEqual(AppState(defaults: defaults).settingValue(key), .integer(5), "the change should survive a relaunch")

        state.resetSetting(key)
        XCTAssertEqual(state.settingValue(key), original)
        XCTAssertFalse(state.isModified(key))
    }

    func testAValueOutsideItsRangeIsRefused() throws {
        let state = makeState()
        let before = state.settingValue("process.wallCount")
        XCTAssertThrowsError(try state.setSetting("process.wallCount", to: .integer(-3)))
        XCTAssertEqual(state.settingValue("process.wallCount"), before)
    }

    // MARK: Objects

    func testAddingAnObjectSelectsItAndTheCardOffersToSlice() throws {
        let state = makeState()
        let id = try addShape("cube", to: state)
        XCTAssertEqual(state.selection, [id])
        XCTAssertEqual(state.primarySelection?.name, "Cube")
        XCTAssertTrue(state.hasUnsavedChanges)
        XCTAssertEqual(state.healthStatus.text, "Not sliced")
        XCTAssertEqual(state.healthStatus.action, .slice)
    }

    func testRenameTrimsTheNameAndIgnoresAnEmptyOne() throws {
        let state = makeState()
        let id = try addShape("cube", to: state)
        state.rename(id, to: "  Bracket \n")
        XCTAssertEqual(state.project.objects.first?.name, "Bracket")
        state.rename(id, to: "   ")
        XCTAssertEqual(state.project.objects.first?.name, "Bracket")
    }

    func testSelectAllAndDeleteLeaveNoStaleSelection() throws {
        let state = makeState()
        let cube = try addShape("cube", to: state)
        let torus = try addShape("torus", to: state)
        XCTAssertEqual(state.selection, [torus])
        state.selectAll()
        XCTAssertEqual(state.selection, [cube, torus])
        state.delete(cube)
        XCTAssertEqual(state.selection, [torus])
        state.deleteSelection()
        XCTAssertTrue(state.project.objects.isEmpty)
        XCTAssertTrue(state.selection.isEmpty)
        XCTAssertEqual(state.healthStatus.text, "Empty plate")
    }

    func testAHiddenObjectIsNotPrinted() throws {
        let state = makeState()
        let id = try addShape("cube", to: state)
        state.setVisible(id, false)
        XCTAssertFalse(state.hasPrintableObjects)
        XCTAssertEqual(state.healthStatus.text, "Empty plate")
    }

    func testAnObjectOffTheBedTurnsTheCardRed() throws {
        let state = makeState()
        let cube = try addShape("cube", to: state)
        let torus = try addShape("torus", to: state)
        state.edit("Move") { model in
            if let i = model.index(of: cube) { model.objects[i].position.x = -80 }
        }
        XCTAssertEqual(state.healthStatus.text, "1 object outside the build volume")
        XCTAssertEqual(state.healthStatus.tone, .bad)
        XCTAssertNil(state.healthStatus.action)

        state.edit("Move") { model in
            if let i = model.index(of: torus) { model.objects[i].position.z = 5000 }
        }
        XCTAssertEqual(state.healthStatus.text, "2 objects outside the build volume")

        state.setVisible(cube, false)
        state.setVisible(torus, false)
        try addShape("cylinder", to: state)
        XCTAssertEqual(state.healthStatus.text, "Not sliced", "hidden objects are not printed, so they cannot block the print")
    }

    func testAnObjectOnAnUnprintableAreaTurnsTheCardRed() throws {
        let state = makeState()
        let printer = try XCTUnwrap(ProfileLibrary.printers.first { !$0.unprintableRects.isEmpty },
                                    "no built-in printer has an unprintable area")
        state.selectPrinter(id: printer.id)
        let area = try XCTUnwrap(state.project.settings.printer.unprintableRects.first)
        let id = try addShape("cube", to: state)
        XCTAssertEqual(state.healthStatus.text, "Not sliced")
        // Over the middle of the area, then nudged back onto the bed if that hangs it over the edge.
        func move(x: Float, y: Float) {
            state.edit("Move") { model in
                guard let i = model.index(of: id) else { return }
                model.objects[i].position.x += x
                model.objects[i].position.y += y
            }
        }
        var object = try XCTUnwrap(state.project.objects.first)
        move(x: Float(area.x + area.width / 2) - object.position.x, y: Float(area.y + area.depth / 2) - object.position.y)
        object = try XCTUnwrap(state.project.objects.first)
        let bounds = state.worldBounds(of: object)
        let bed = state.project.settings.printer
        move(x: max(0, -bounds.min.x) - max(0, bounds.max.x - Float(bed.bedWidth)),
             y: max(0, -bounds.min.y) - max(0, bounds.max.y - Float(bed.bedDepth)))
        object = try XCTUnwrap(state.project.objects.first)
        XCTAssertTrue(state.isInsideBuildVolume(object))
        XCTAssertEqual(state.healthStatus.text, "1 object on an unprintable area")
        XCTAssertEqual(state.healthStatus.tone, .bad)
    }

    // MARK: Filaments

    func testFilamentSlotsCanBeAddedAndRemoved() throws {
        let state = makeState()
        let id = try addShape("cube", to: state)
        state.addFilamentSlot()
        state.addFilamentSlot()
        XCTAssertEqual(state.filamentSlots.count, 3)
        XCTAssertEqual(Set(state.filamentSlots.map { $0.colorHex.uppercased() }).count, 3, "each slot should get its own colour")

        state.setExtruder(2, ids: [id])
        state.removeFilamentSlot(1)
        XCTAssertEqual(state.filamentSlots.count, 2)
        XCTAssertEqual(state.project.objects.first?.extruder, 1, "an object on a later slot follows its filament down")
        state.removeFilamentSlot(1)
        XCTAssertEqual(state.project.objects.first?.extruder, 0, "an object on the removed slot falls back to the first filament")
        state.removeFilamentSlot(0)
        XCTAssertEqual(state.filamentSlots.count, 1, "the first filament cannot be removed")
    }

    // MARK: Slicing

    func testSlicingFillsTheCardAndAnEditPutsItOutOfDate() async throws {
        let state = makeState()
        try addShape("cube", to: state)
        let result = try await state.sliceAndWait()
        XCTAssertGreaterThan(result.stats.layerCount, 10)
        XCTAssertTrue(state.isSliceCurrent)
        XCTAssertEqual(state.mode, .prepare)

        let sliced = state.healthStatus
        XCTAssertTrue(sliced.text.hasPrefix("Sliced · "), sliced.text)
        XCTAssertEqual(sliced.action, .openPreview)
        let headline = try XCTUnwrap(sliced.headline)
        XCTAssertTrue(headline.contains(Fmt.duration(result.stats.totalTime)), headline)

        try state.setSetting("process.wallCount", to: .integer(4))
        XCTAssertFalse(state.isSliceCurrent)
        XCTAssertEqual(state.healthStatus.text, "Out of date · slice again")
        XCTAssertEqual(state.healthStatus.headline, headline, "the last figures stay on show until the next slice")
        XCTAssertFalse(state.canExportGCode)
    }

    func testSlicingOpensThePreviewWhenThatPreferenceIsOn() async throws {
        let state = makeState()
        state.switchToPreviewAfterSlicing = true
        try addShape("cube", to: state)
        _ = try await state.sliceAndWait()
        await waitUntil("the preview opens") { state.mode == .preview }
        XCTAssertNil(state.healthStatus.action, "the card has nothing to open once the preview is showing")
        XCTAssertTrue(state.canExportGCode)
    }

    func testAutoSliceRefreshesASliceWhenASettingChanges() async throws {
        let state = makeState(autoSlice: true)
        try addShape("cube", to: state)
        XCTAssertEqual(state.healthStatus.text, "Not sliced", "a plate that was never sliced waits to be asked")
        let first = try await state.sliceAndWait()

        try state.setSetting("process.wallCount", to: .integer(first.settings.process.wallCount + 1))
        XCTAssertFalse(state.isSliceCurrent)
        await waitUntil("the plate slices itself again") { state.isSliceCurrent && !state.isSlicing }
        XCTAssertTrue(state.healthStatus.text.hasPrefix("Sliced · "), state.healthStatus.text)
    }

    func testWithAutoSliceOffAChangedPlateWaitsToBeSliced() async throws {
        let state = makeState(autoSlice: false)
        try addShape("cube", to: state)
        _ = try await state.sliceAndWait()
        try state.setSetting("process.wallCount", to: .integer(5))
        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertFalse(state.isSliceCurrent)
        XCTAssertFalse(state.isSlicing)
    }

    func testAFailedSliceShowsOnTheCardUntilTheNextTry() throws {
        let state = makeState()
        try addShape("cube", to: state)
        state.sliceError = "The model has no closed volume."
        XCTAssertEqual(state.healthStatus.text, "Slice failed")
        XCTAssertEqual(state.healthStatus.help, "The model has no closed volume.")
        XCTAssertEqual(state.healthStatus.action, .slice)
    }
}
