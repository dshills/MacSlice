import SwiftUI

/// What the name sheet is being asked for.
struct PresetNaming: Identifiable {
    enum Purpose {
        /// Save the profile in `slot` (0 for the printer, the process and the main filament) under a new name.
        case saveNew(slot: Int)
        case rename(presetID: String)
    }

    let id = UUID()
    let kind: AppState.PresetKind
    let purpose: Purpose
    let initialName: String

    var title: String {
        switch purpose {
        case .saveNew: return "New \(kind.title) Preset"
        case .rename: return "Rename \(kind.title) Preset"
        }
    }

    var message: String {
        switch (purpose, kind) {
        case (.saveNew, .printer):
            return "Saves this printer as it is now, with your changes, as a new entry in the Printer menu."
        case (.saveNew, .filament):
            return "Saves this filament as it is now, with your changes and its colour, as a new entry in the Filament menu."
        case (.saveNew, .process):
            return "Saves these process settings as they are now, with your changes, as a new entry in the Process menu."
        case (.rename, _):
            return "Projects that use this preset keep using it under the new name."
        }
    }

    var actionTitle: String {
        if case .rename = purpose { return "Rename" }
        return "Save"
    }
}

/// A custom preset about to be deleted.
struct PresetDeletion: Identifiable {
    let id = UUID()
    let kind: AppState.PresetKind
    let presetID: String
    let name: String
}

/// Asks for a preset name. The action stays off, with the reason shown, while the name cannot be used.
struct PresetNameSheet: View {
    let naming: PresetNaming
    /// Why a name cannot be used, or nil when it can.
    let problem: (String) -> String?
    let onCommit: (String) -> Void

    @State private var name: String
    @FocusState private var nameFocused: Bool
    @Environment(\.dismiss) private var dismiss

    init(naming: PresetNaming, problem: @escaping (String) -> String?, onCommit: @escaping (String) -> Void) {
        self.naming = naming
        self.problem = problem
        self.onCommit = onCommit
        _name = State(initialValue: naming.initialName)
    }

    var body: some View {
        let reason = problem(name)
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(naming.title).font(.headline)
                Text(naming.message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 6) {
                TextField("Name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .focused($nameFocused)
                    .onSubmit(commit)
                    .accessibilityLabel("Preset name")
                // Always there, so the sheet does not change height as the reason comes and goes.
                Text(reason ?? " ")
                    .font(.caption)
                    .foregroundStyle(Lathe.removed)
                    .accessibilityHidden(reason == nil)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(naming.actionTitle, action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(reason != nil)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { nameFocused = true }
    }

    private func commit() {
        guard problem(name) == nil else { return }
        onCommit(name)
        dismiss()
    }
}
