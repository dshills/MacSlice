import SliceKit
import SliceProfiles
import SwiftUI
import XCTest

/// Saving, renaming, updating and deleting custom printer and filament presets through the app state,
/// and the ledger pieces that show them.
final class CustomPresetTests: AppTestCase {
    // MARK: Printers

    func testSavingThePrinterKeepsItsEditsAndSwitchesToTheNewPreset() throws {
        let state = makeState()
        state.selectPrinter(id: "generic-klipper-235")
        try state.setSetting("printer.bedWidth", to: .number(300))
        XCTAssertTrue(state.isModified("printer.bedWidth"))
        XCTAssertFalse(state.isPrinterCustom)

        XCTAssertTrue(state.savePrinterAsPreset(named: "Shop Voron"))
        let printer = state.project.settings.printer
        XCTAssertEqual(printer.name, "Shop Voron")
        XCTAssertEqual(printer.id, "custom-shop-voron")
        XCTAssertEqual(printer.vendor, UserPresets.vendor)
        XCTAssertEqual(printer.bedWidth, 300)
        XCTAssertEqual(state.userPresets.printers, [printer])
        XCTAssertTrue(state.isPrinterCustom)
        XCTAssertFalse(state.isModified("printer.bedWidth"), "the saved values are the preset's own now")
        XCTAssertFalse(state.printerDiffersFromItsPreset)
        XCTAssertEqual(state.windowSubtitle.components(separatedBy: " · ").first, "Shop Voron")
    }

    func testACustomPrinterIsThereAfterARelaunchAndStillSelected() throws {
        let state = makeState()
        state.selectPrinter(id: "generic-klipper-235")
        try state.setSetting("printer.bedWidth", to: .number(300))
        state.savePrinterAsPreset(named: "Shop Voron")
        try state.setSetting("printer.zHop", to: .number(0.9))

        ProfileLibrary.userPresets = UserPresets()
        let relaunched = AppState(defaults: defaults)
        XCTAssertEqual(relaunched.userPresets, state.userPresets)
        XCTAssertEqual(relaunched.project.settings.printer, state.project.settings.printer)
        XCTAssertTrue(relaunched.isPrinterCustom)
        XCTAssertTrue(relaunched.isModified("printer.zHop"), "a change made after saving is still a change")
        XCTAssertFalse(relaunched.isModified("printer.bedWidth"))

        relaunched.resetProfile(.printer)
        XCTAssertEqual(relaunched.project.settings.printer.zHop, state.userPresets.printers.first?.zHop)
        XCTAssertEqual(relaunched.project.settings.printer.bedWidth, 300, "resetting goes back to the custom preset, not the generic one")
    }

    func testACustomPrinterCanBeChosenAgainLater() throws {
        let state = makeState()
        state.savePrinterAsPreset(named: "Mine")
        let id = state.project.settings.printer.id
        state.selectPrinter(id: "prusa-mk3s")
        XCTAssertFalse(state.isPrinterCustom)
        state.selectPrinter(id: id)
        XCTAssertEqual(state.project.settings.printer.name, "Mine")
    }

    func testANameThatIsEmptyOrTakenIsRefusedWithAReason() {
        let state = makeState()
        XCTAssertEqual(state.presetNameProblem("  ", kind: .printer), "Give the printer a name.")
        XCTAssertEqual(state.presetNameProblem(state.project.settings.printer.name.lowercased(), kind: .printer),
                       "Another printer already has this name.")
        XCTAssertFalse(state.savePrinterAsPreset(named: state.project.settings.printer.name))
        XCTAssertFalse(state.savePrinterAsPreset(named: ""))
        XCTAssertTrue(state.userPresets.isEmpty)
        XCTAssertFalse(state.isPrinterCustom)

        let suggestion = state.suggestedPresetName(kind: .printer)
        XCTAssertNil(state.presetNameProblem(suggestion, kind: .printer), "the suggested name must be usable as it stands")
        XCTAssertTrue(state.savePrinterAsPreset(named: suggestion))
        XCTAssertNotEqual(state.suggestedPresetName(kind: .printer), suggestion)
    }

    func testSavingChangesWritesThemIntoTheCustomPreset() throws {
        let state = makeState()
        state.savePrinterAsPreset(named: "Mine")
        try state.setSetting("printer.nozzleDiameter", to: .number(0.6))
        XCTAssertTrue(state.printerDiffersFromItsPreset)
        XCTAssertTrue(state.isModified("printer.nozzleDiameter"))

        state.updatePrinterPreset()
        XCTAssertFalse(state.printerDiffersFromItsPreset)
        XCTAssertFalse(state.isModified("printer.nozzleDiameter"))
        XCTAssertEqual(state.userPresets.printers.first?.nozzleDiameter, 0.6)
        XCTAssertEqual(UserPresetStore(defaults: defaults).load().printers.first?.nozzleDiameter, 0.6)
    }

    func testABuiltInPrinterCannotBeOverwritten() throws {
        let state = makeState()
        let before = ProfileLibrary.printer(id: state.project.settings.printer.id)
        try state.setSetting("printer.nozzleDiameter", to: .number(0.6))
        state.updatePrinterPreset()
        XCTAssertTrue(state.userPresets.isEmpty)
        XCTAssertEqual(ProfileLibrary.printer(id: state.project.settings.printer.id), before)
    }

    func testRenamingAPresetRenamesItOnThePlateToo() {
        let state = makeState()
        state.savePrinterAsPreset(named: "Mine")
        let id = state.project.settings.printer.id
        XCTAssertFalse(state.renamePreset(.printer, id: id, to: " "))
        XCTAssertTrue(state.renamePreset(.printer, id: id, to: "Workshop"))
        XCTAssertEqual(state.userPresets.printers.first?.name, "Workshop")
        XCTAssertEqual(state.project.settings.printer.name, "Workshop")
        XCTAssertEqual(state.project.settings.printer.id, id, "a rename keeps the id, so saved projects still find the preset")
        XCTAssertFalse(state.printerDiffersFromItsPreset)
    }

    func testDeletingAPresetInUseLeavesThePlateWithItsValues() throws {
        let state = makeState()
        state.selectPrinter(id: "generic-klipper-235")
        try state.setSetting("printer.bedWidth", to: .number(300))
        state.savePrinterAsPreset(named: "Mine")
        let printer = state.project.settings.printer

        state.deletePreset(.printer, id: printer.id)
        XCTAssertTrue(state.userPresets.isEmpty)
        XCTAssertNil(ProfileLibrary.printer(id: printer.id))
        XCTAssertEqual(state.project.settings.printer, printer)
        XCTAssertFalse(state.isPrinterCustom)
        XCTAssertNil(defaults.object(forKey: UserPresetStore.key))
        XCTAssertEqual(AppState(defaults: defaults).project.settings.printer, printer, "the values survive a relaunch without the preset")
    }

    // MARK: Filaments

    func testSavingAFilamentKeepsItsColourAndLoadsItIntoThatSlot() throws {
        let state = makeState()
        state.addFilamentSlot()
        let other = state.filamentSlots[0]
        state.setFilamentColor("#AA00FF", slot: 1)
        try state.setSetting("filament.nozzleTemp", to: .number(207), filamentSlot: 1)

        XCTAssertTrue(state.saveFilamentAsPreset(named: "Purple", slot: 1))
        let saved = state.filamentSlots[1]
        XCTAssertEqual(saved.name, "Purple")
        XCTAssertEqual(saved.colorHex, "#AA00FF")
        XCTAssertEqual(saved.nozzleTemp, 207)
        XCTAssertEqual(state.userPresets.filaments, [saved])
        XCTAssertTrue(state.isFilamentCustom(slot: 1))
        XCTAssertFalse(state.isFilamentCustom(slot: 0))
        XCTAssertFalse(state.isFilamentSlotModified(1))
        XCTAssertEqual(state.filamentSlots[0], other, "the other slot is left alone")

        state.selectFilament(id: saved.id, slot: 0)
        XCTAssertEqual(state.project.settings.filament, saved, "a custom filament can be loaded into any slot")
    }

    func testRenamingAFilamentRenamesEverySlotThatHoldsIt() {
        let state = makeState()
        state.saveFilamentAsPreset(named: "Mine", slot: 0)
        let id = state.project.settings.filament.id
        state.addFilamentSlot()
        state.selectFilament(id: id, slot: 1)
        XCTAssertTrue(state.renamePreset(.filament, id: id, to: "House PLA"))
        XCTAssertEqual(state.filamentSlots.map(\.name), ["House PLA", "House PLA"])
    }

    func testFilamentChangesAreSavedPerSlot() throws {
        let state = makeState()
        state.saveFilamentAsPreset(named: "Mine", slot: 0)
        try state.setSetting("filament.bedTemp", to: .number(71))
        XCTAssertTrue(state.filamentDiffersFromItsPreset(slot: 0))
        state.updateFilamentPreset(slot: 0)
        XCTAssertFalse(state.filamentDiffersFromItsPreset(slot: 0))
        XCTAssertEqual(state.userPresets.filaments.first?.bedTemp, 71)

        state.deletePreset(.filament, id: state.project.settings.filament.id)
        XCTAssertEqual(state.project.settings.filament.bedTemp, 71)
        XCTAssertFalse(state.isFilamentCustom(slot: 0))
    }

    // MARK: Processes

    func testSavingTheProcessKeepsItsEditsAndSwitchesToTheNewPreset() throws {
        let state = makeState()
        try state.setSetting("process.layerHeight", to: .number(0.16))
        try state.setSetting("process.wallCount", to: .number(4))
        XCTAssertFalse(state.isProcessCustom)

        XCTAssertTrue(state.saveProcessAsPreset(named: "Strong 0.16"))
        let process = state.project.settings.process
        XCTAssertEqual(process.id, "custom-strong-0-16")
        XCTAssertEqual(process.name, "Strong 0.16")
        XCTAssertEqual(process.layerHeight, 0.16)
        XCTAssertEqual(process.wallCount, 4)
        XCTAssertEqual(state.userPresets.processes, [process])
        XCTAssertTrue(state.isProcessCustom)
        XCTAssertFalse(state.isModified("process.layerHeight"))
        XCTAssertFalse(state.processDiffersFromItsPreset)
        XCTAssertTrue(state.windowSubtitle.contains("Strong 0.16"), state.windowSubtitle)
        XCTAssertTrue(state.userPresets.printers.isEmpty && state.userPresets.filaments.isEmpty)
    }

    func testACustomProcessSurvivesARelaunchAndResetsToItself() throws {
        let state = makeState()
        try state.setSetting("process.layerHeight", to: .number(0.16))
        state.saveProcessAsPreset(named: "Mine")
        try state.setSetting("process.wallCount", to: .number(6))

        ProfileLibrary.userPresets = UserPresets()
        let relaunched = AppState(defaults: defaults)
        XCTAssertEqual(relaunched.userPresets, state.userPresets)
        XCTAssertEqual(relaunched.project.settings.process, state.project.settings.process)
        XCTAssertTrue(relaunched.isModified("process.wallCount"))
        XCTAssertFalse(relaunched.isModified("process.layerHeight"))

        relaunched.resetProfile(.process)
        XCTAssertEqual(relaunched.project.settings.process, relaunched.userPresets.processes.first)

        relaunched.selectProcess(id: "std-020")
        XCTAssertFalse(relaunched.isProcessCustom)
        relaunched.selectProcess(id: state.project.settings.process.id)
        XCTAssertEqual(relaunched.project.settings.process.layerHeight, 0.16)
    }

    func testProcessNamesUpdateRenameAndDelete() throws {
        let state = makeState()
        XCTAssertEqual(state.presetNameProblem("", kind: .process), "Give the process a name.")
        XCTAssertEqual(state.presetNameProblem(state.project.settings.process.name, kind: .process),
                       "Another process already has this name.")
        XCTAssertFalse(state.saveProcessAsPreset(named: state.project.settings.process.name))
        XCTAssertTrue(state.saveProcessAsPreset(named: state.suggestedPresetName(kind: .process)))
        let id = state.project.settings.process.id

        try state.setSetting("process.infillDensity", to: .number(42))
        XCTAssertTrue(state.processDiffersFromItsPreset)
        state.updateProcessPreset()
        XCTAssertFalse(state.processDiffersFromItsPreset)
        XCTAssertEqual(UserPresetStore(defaults: defaults).load().processes.first?.infillDensity, 42)

        XCTAssertTrue(state.renamePreset(.process, id: id, to: "Draft"))
        XCTAssertEqual(state.project.settings.process.name, "Draft")
        XCTAssertEqual(state.project.settings.process.id, id)
        XCTAssertNil(state.presetNameProblem("Draft", kind: .process, renaming: id))

        let process = state.project.settings.process
        state.deletePreset(.process, id: id)
        XCTAssertTrue(state.userPresets.isEmpty)
        XCTAssertEqual(state.project.settings.process, process, "the plate keeps the values")
        XCTAssertFalse(state.isProcessCustom)
        XCTAssertEqual(AppState(defaults: defaults).project.settings.process, process)
    }

    func testABuiltInProcessCannotBeOverwritten() throws {
        let state = makeState()
        let before = ProfileLibrary.process(id: state.project.settings.process.id)
        try state.setSetting("process.wallCount", to: .number(6))
        state.updateProcessPreset()
        XCTAssertTrue(state.userPresets.isEmpty)
        XCTAssertEqual(ProfileLibrary.process(id: state.project.settings.process.id), before)
    }

    func testACustomPresetSlicesLikeAnyOther() async throws {
        let state = makeState()
        state.savePrinterAsPreset(named: "Mine")
        state.saveFilamentAsPreset(named: "Mine", slot: 0)
        state.saveProcessAsPreset(named: "Mine")
        try addShape("cube", to: state)
        let result = try await state.sliceAndWait()
        XCTAssertGreaterThan(result.stats.layerCount, 10)
        XCTAssertEqual(result.settings.printer.name, "Mine")
    }

    // MARK: Ledger

    func testProfileMenusShowTheCustomPresetAndStillFit() throws {
        let state = makeState()
        state.savePrinterAsPreset(named: "A custom printer with a name far too long for the ledger to show in full")
        state.saveFilamentAsPreset(named: "House PLA", slot: 0)
        state.saveProcessAsPreset(named: "Strong 0.16")
        let view = host(ProfileSection(), state: state, width: 300, height: 200)
        XCTAssertEqual(try view.element("AXMenuButton", named: "Printer").value, state.project.settings.printer.name)
        XCTAssertEqual(try view.element("AXMenuButton", named: "Filament").value, "House PLA")
        XCTAssertEqual(try view.element("AXMenuButton", named: "Process").value, "Strong 0.16")
        for element in view.accessibilityElements() where element.frame.width > 0 && element.parentRole != "" {
            XCTAssertLessThanOrEqual(element.frame.maxX, 300.5, "\(element.role) “\(element.name)” runs past the ledger")
        }
        XCTAssertFalse(view.accessibilityElements().contains { $0.names.contains("Reset Printer settings to the preset") },
                       "a freshly saved preset has nothing to reset")
    }

    func testNameSheetExplainsWhyANameCannotBeUsed() throws {
        let state = makeState()
        let taken = state.project.settings.printer.name
        func sheet(_ name: String) -> HostedView {
            let naming = PresetNaming(kind: .printer, purpose: .saveNew(slot: 0), initialName: name)
            return host(PresetNameSheet(naming: naming, problem: { state.presetNameProblem($0, kind: .printer) }, onCommit: { _ in }),
                        state: state, width: 380, height: 220)
        }
        let bad = sheet(taken)
        XCTAssertTrue(bad.accessibleText().contains("Another printer already has this name."), "\(bad.accessibleText())")
        XCTAssertNoThrow(try bad.element("AXTextField", named: "Preset name"))
        XCTAssertNoThrow(try bad.element("AXButton", named: "Cancel"))
        XCTAssertNoThrow(try bad.element("AXButton", named: "Save"))
        XCTAssertTrue(bad.accessibleText().contains("New Printer Preset"))

        let process = PresetNaming(kind: .process, purpose: .saveNew(slot: 0), initialName: "")
        let empty = host(PresetNameSheet(naming: process, problem: { state.presetNameProblem($0, kind: .process) }, onCommit: { _ in }),
                         state: state, width: 380, height: 220)
        XCTAssertTrue(empty.accessibleText().contains("New Process Preset"))
        XCTAssertTrue(empty.accessibleText().contains("Give the process a name."), "\(empty.accessibleText())")

        let good = sheet(state.suggestedPresetName(kind: .printer))
        XCTAssertFalse(good.accessibleText().contains { $0.contains("already has this name") })

        for dark in [true, false] {
            let naming = PresetNaming(kind: .filament, purpose: .rename(presetID: "custom-x"), initialName: "House PLA")
            let view = host(PresetNameSheet(naming: naming, problem: { _ in nil }, onCommit: { _ in }),
                            state: state, width: 380, height: 220, dark: dark)
            XCTAssertNoThrow(try view.element("AXButton", named: "Rename"))
            XCTAssertGreaterThan(try view.bitmap().distinctColours(), 20)
        }
    }
}
