import Foundation
import SliceKit
import SliceProfiles

/// Custom presets: saving the printer or a filament as it stands under a name of its own, and
/// renaming, updating and deleting those. The presets themselves live in `userPresets`.
extension AppState {
    enum PresetKind: String {
        case printer
        case filament

        var title: String { rawValue.capitalized }
    }

    // MARK: Reading

    func filament(inSlot slot: Int) -> FilamentProfile? {
        let slots = filamentSlots
        return slots.indices.contains(slot) ? slots[slot] : nil
    }

    var isPrinterCustom: Bool {
        userPresets.printers.contains { $0.id == project.settings.printer.id }
    }

    func isFilamentCustom(slot: Int) -> Bool {
        guard let id = filament(inSlot: slot)?.id else { return false }
        return userPresets.filaments.contains { $0.id == id }
    }

    /// True when the printer is a custom preset whose values have been changed since it was saved.
    var printerDiffersFromItsPreset: Bool {
        guard let saved = userPresets.printers.first(where: { $0.id == project.settings.printer.id }) else { return false }
        return saved != project.settings.printer
    }

    func filamentDiffersFromItsPreset(slot: Int) -> Bool {
        guard let current = filament(inSlot: slot),
              let saved = userPresets.filaments.first(where: { $0.id == current.id }) else { return false }
        return saved != current
    }

    /// Why `name` cannot be used for a preset of this kind, in words for the user; nil when it can.
    /// `id` is the preset being renamed, whose own name is allowed.
    func presetNameProblem(_ name: String, kind: PresetKind, renaming id: String? = nil) -> String? {
        let problem: UserPresets.NameProblem?
        switch kind {
        case .printer: problem = userPresets.problem(withPrinterName: name, ignoring: id)
        case .filament: problem = userPresets.problem(withFilamentName: name, ignoring: id)
        }
        switch problem {
        case nil: return nil
        case .empty: return "Give the \(kind.rawValue) a name."
        case .taken: return "Another \(kind.rawValue) already has this name."
        }
    }

    func suggestedPresetName(kind: PresetKind, slot: Int = 0) -> String {
        switch kind {
        case .printer: return userPresets.suggestedPrinterName(from: project.settings.printer.name)
        case .filament: return userPresets.suggestedFilamentName(from: filament(inSlot: slot)?.name ?? "")
        }
    }

    // MARK: Saving

    /// Saves the printer as it stands, edits included, as a new preset and switches to it.
    /// - Returns: false when the name cannot be used (`presetNameProblem`).
    @discardableResult
    func savePrinterAsPreset(named name: String) -> Bool {
        var presets = userPresets
        guard let preset = try? presets.addPrinter(from: project.settings.printer, named: name) else { return false }
        userPresets = presets
        edit("Save Printer Preset") { $0.settings.printer = preset }
        return true
    }

    /// Saves the filament in `slot` (0 = the main filament) as a new preset and loads it into that slot.
    @discardableResult
    func saveFilamentAsPreset(named name: String, slot: Int) -> Bool {
        guard let current = filament(inSlot: slot) else { return false }
        var presets = userPresets
        guard let preset = try? presets.addFilament(from: current, named: name) else { return false }
        userPresets = presets
        edit("Save Filament Preset") { model in
            if slot == 0 {
                model.settings.filament = preset
            } else if slot <= model.settings.extraFilaments.count {
                model.settings.extraFilaments[slot - 1] = preset
            }
        }
        return true
    }

    /// Writes the printer's current values into the custom preset it is based on.
    func updatePrinterPreset() {
        var presets = userPresets
        guard presets.updatePrinter(project.settings.printer) else { return }
        userPresets = presets
    }

    func updateFilamentPreset(slot: Int) {
        guard let current = filament(inSlot: slot) else { return }
        var presets = userPresets
        guard presets.updateFilament(current) else { return }
        userPresets = presets
    }

    // MARK: Renaming and deleting

    /// Renames a custom preset, and the profile on the plate when it is that preset.
    @discardableResult
    func renamePreset(_ kind: PresetKind, id: String, to name: String) -> Bool {
        var presets = userPresets
        let newName: String
        switch kind {
        case .printer:
            guard let renamed = try? presets.renamePrinter(id: id, to: name) else { return false }
            newName = renamed.name
        case .filament:
            guard let renamed = try? presets.renameFilament(id: id, to: name) else { return false }
            newName = renamed.name
        }
        userPresets = presets
        let settings = project.settings
        let inUse = kind == .printer ? settings.printer.id == id : settings.filamentSlots.contains { $0.id == id }
        guard inUse else { return true }
        edit("Rename \(kind.title) Preset") { model in
            switch kind {
            case .printer:
                model.settings.printer.name = newName
            case .filament:
                if model.settings.filament.id == id { model.settings.filament.name = newName }
                for i in model.settings.extraFilaments.indices where model.settings.extraFilaments[i].id == id {
                    model.settings.extraFilaments[i].name = newName
                }
            }
        }
        return true
    }

    /// Removes a custom preset from the library. A plate or project that uses it keeps its values;
    /// they are simply no longer tied to a preset.
    func deletePreset(_ kind: PresetKind, id: String) {
        var presets = userPresets
        switch kind {
        case .printer: presets.removePrinter(id: id)
        case .filament: presets.removeFilament(id: id)
        }
        userPresets = presets
    }
}
