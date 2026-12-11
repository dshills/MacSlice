import Foundation
import SliceKit
import SliceProfiles

// The decisions the ledger makes, kept apart from the views that draw them so each one can be
// tested from plain values — no window, no pointer.

// MARK: - Health card

/// What the health card says about the plate.
struct HealthStatus: Equatable {
    enum Tone: Equatable {
        /// Nothing to report (`Lathe.secondary`).
        case neutral
        /// Something for the user to do or read (`Lathe.angular`).
        case attention
        /// Ready to print (`Lathe.safe`).
        case good
        /// The print would fail (`Lathe.removed`).
        case bad
    }

    /// What a click on the card does.
    enum Action: Equatable {
        case cancelSlice
        case slice
        case openPreview
    }

    /// Time, filament length and weight of the last slice, when there is one worth showing.
    var headline: String?
    var text: String
    var tone: Tone
    var help: String
    var action: Action?

    struct Input {
        struct Slice {
            var time: Double
            var filamentLength: Double
            var filamentWeight: Double
            var layerCount: Int
            var warnings: [String] = []
        }

        var isSlicing = false
        var progress = 0.0
        var stage = ""
        var error: String?
        var hasPrintableObjects = false
        /// Visible objects that reach outside the build volume.
        var outsideVolume = 0
        /// Visible objects inside the volume that stand on a part of the bed that cannot be printed on.
        var onUnprintableArea = 0
        var slice: Slice?
        /// True while `slice` still matches the plate.
        var isSliceCurrent = false
        var isPreviewing = false
    }

    static func resolve(_ input: Input) -> HealthStatus {
        if input.isSlicing {
            let percent = Int((input.progress * 100).rounded())
            let stage = input.stage.isEmpty ? "Slicing" : input.stage
            return HealthStatus(text: "\(stage) · \(percent)%", tone: .attention,
                                help: "Slicing. Click to cancel.", action: .cancelSlice)
        }
        if let error = input.error {
            return HealthStatus(text: "Slice failed", tone: .bad, help: error, action: .slice)
        }
        guard input.hasPrintableObjects else {
            return HealthStatus(text: "Empty plate", tone: .neutral,
                                help: "Import a model or add a shape to get started.", action: nil)
        }
        let headline = input.slice.map {
            "\(Fmt.duration($0.time)) · \(Fmt.filamentLength(mm: $0.filamentLength)) · \(Fmt.weight(grams: $0.filamentWeight))"
        }
        // An object the printer cannot reach is sliced anyway, so it outranks "Sliced": the print
        // would fail. The figures stay on show when there is a result.
        if input.outsideVolume > 0 {
            let n = input.outsideVolume
            return HealthStatus(headline: headline,
                                text: n == 1 ? "1 object outside the build volume" : "\(n) objects outside the build volume",
                                tone: .bad, help: "The printer cannot reach it. Move every object inside the build volume.",
                                action: nil)
        }
        if input.onUnprintableArea > 0 {
            let n = input.onUnprintableArea
            return HealthStatus(headline: headline,
                                text: n == 1 ? "1 object on an unprintable area" : "\(n) objects on an unprintable area",
                                tone: .bad, help: "Part of the bed cannot be printed on. Move the object off the marked area.",
                                action: nil)
        }
        guard let slice = input.slice else {
            return HealthStatus(text: "Not sliced", tone: .attention, help: "Click to slice the plate (⌘R).", action: .slice)
        }
        guard input.isSliceCurrent else {
            return HealthStatus(headline: headline, text: "Out of date · slice again", tone: .attention,
                                help: "The plate changed since it was sliced. Click to slice again (⌘R).", action: .slice)
        }
        let action: Action? = input.isPreviewing ? nil : .openPreview
        let help = input.isPreviewing ? "The slice is up to date." : "The slice is up to date. Click to preview it (⌘2)."
        if slice.warnings.isEmpty {
            return HealthStatus(headline: headline, text: "Sliced · \(slice.layerCount) layers · no warnings", tone: .good,
                                help: help, action: action)
        }
        let count = slice.warnings.count
        return HealthStatus(headline: headline, text: "Sliced · \(count == 1 ? "1 warning" : "\(count) warnings")",
                            tone: .attention, help: slice.warnings.joined(separator: "\n"), action: action)
    }
}

extension AppState {
    /// The plate as the health card sees it.
    var healthInput: HealthStatus.Input {
        let visible = project.objects.filter(\.isVisible)
        return HealthStatus.Input(
            isSlicing: isSlicing,
            progress: sliceProgress,
            stage: sliceStage,
            error: sliceError,
            hasPrintableObjects: hasPrintableObjects,
            outsideVolume: visible.filter { !isInsideBuildVolume($0) }.count,
            onUnprintableArea: visible.filter { isInsideBuildVolume($0) && unprintableArea(under: $0) != nil }.count,
            slice: sliceResult.map {
                HealthStatus.Input.Slice(time: $0.stats.totalTime, filamentLength: $0.stats.filamentLength,
                                         filamentWeight: $0.stats.filamentWeight, layerCount: $0.stats.layerCount,
                                         warnings: $0.warnings)
            },
            isSliceCurrent: isSliceCurrent,
            isPreviewing: mode == .preview
        )
    }

    var healthStatus: HealthStatus { HealthStatus.resolve(healthInput) }
}

// MARK: - Plate Ledger selection

/// How clicks and arrow keys move the selection through the lines of the Plate Ledger.
enum PlateSelection {
    struct Outcome: Equatable {
        var selection: Set<UUID>
        /// Where the next ⇧-click range starts.
        var anchor: UUID?
    }

    /// Click selects, ⌘-click toggles, ⇧-click extends from the last clicked line.
    static func click(_ id: UUID, in ids: [UUID], selection: Set<UUID>, anchor: UUID?,
                      command: Bool, shift: Bool) -> Outcome {
        if command {
            var next = selection
            if next.contains(id) { next.remove(id) } else { next.insert(id) }
            return Outcome(selection: next, anchor: id)
        }
        if shift, let anchor, let from = ids.firstIndex(of: anchor), let to = ids.firstIndex(of: id) {
            return Outcome(selection: Set(ids[min(from, to)...max(from, to)]), anchor: anchor)
        }
        return Outcome(selection: [id], anchor: id)
    }

    /// ↑ and ↓: one line from the lowest selected line, stopping at the ends. With nothing selected,
    /// ↓ takes the first line and ↑ the last. nil when the plate is empty.
    static func step(_ delta: Int, in ids: [UUID], selection: Set<UUID>) -> Outcome? {
        guard !ids.isEmpty else { return nil }
        let current = ids.lastIndex { selection.contains($0) }
        let next = min(ids.count - 1, max(0, (current ?? (delta > 0 ? -1 : ids.count)) + delta))
        return Outcome(selection: [ids[next]], anchor: ids[next])
    }
}

// MARK: - Settings tabs

struct SettingsSection: Identifiable {
    let id: String
    let title: String
    let descriptors: [SettingDescriptor]

    /// The sections a settings tab shows. A search looks through every tab's settings (label, key,
    /// group and help text); advanced settings are left out unless `showAdvanced` is on.
    static func visible(in category: SettingCategory, search: String, showAdvanced: Bool) -> [SettingsSection] {
        let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else {
            return SettingsSchema.groups(in: category).compactMap { group in
                let items = SettingsSchema.descriptors(in: category, group: group).filter { showAdvanced || !$0.isAdvanced }
                guard !items.isEmpty else { return nil }
                return SettingsSection(id: "\(category.rawValue)/\(group)", title: group, descriptors: items)
            }
        }
        let matches = SettingsSchema.all.filter { d in
            (showAdvanced || !d.isAdvanced)
                && (d.label.lowercased().contains(needle) || d.key.lowercased().contains(needle)
                    || d.group.lowercased().contains(needle) || d.help.lowercased().contains(needle))
        }
        var order: [String] = []
        var grouped: [String: [SettingDescriptor]] = [:]
        for d in matches {
            let id = "\(d.category.rawValue)/\(d.group)"
            if grouped[id] == nil { order.append(id) }
            grouped[id, default: []].append(d)
        }
        return order.compactMap { id in
            guard let items = grouped[id], let first = items.first else { return nil }
            return SettingsSection(id: id, title: "\(first.category.rawValue.capitalized) · \(first.group)", descriptors: items)
        }
    }
}

// MARK: - Value pills

/// The text a value pill shows.
enum PillText {
    /// A fine scrub lands on tenths of a step; show that one extra digit rather than hide it.
    static func shownDecimals(for value: Double, decimals: Int) -> Int {
        let d = max(0, decimals)
        func isExact(_ digits: Int) -> Bool {
            let scaled = value * pow(10, Double(digits))
            return abs(scaled - scaled.rounded()) < 1e-6
        }
        return !isExact(d) && isExact(d + 1) ? d + 1 : d
    }

    /// The number as the editor starts with it: no unit.
    static func number(_ value: Double, decimals: Int) -> String {
        Fmt.number(value, decimals: shownDecimals(for: value, decimals: decimals))
    }

    /// The number with its unit: "%" and "°" sit against the digits, anything else after a space.
    static func display(_ value: Double, decimals: Int, unit: String) -> String {
        let number = number(value, decimals: decimals)
        switch unit {
        case "": return number
        case "%", "°": return number + unit
        default: return "\(number) \(unit)"
        }
    }
}
