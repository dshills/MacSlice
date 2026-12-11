import SwiftUI
import SliceKit
import SliceProfiles

/// Which filament slot `filament.*` settings read and write (0 = the main filament).
private struct FilamentSlotKey: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    var filamentSlot: Int {
        get { self[FilamentSlotKey.self] }
        set { self[FilamentSlotKey.self] = newValue }
    }
}

/// One setting: label, control chosen by `SettingKind`, help, modified marker and inline validation.
struct SettingRow: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.filamentSlot) private var filamentSlot
    let descriptor: SettingDescriptor

    @State private var errorText: String?
    @State private var showHelp = false
    @State private var showEditor = false

    var body: some View {
        let value = state.settingValue(descriptor.key, filamentSlot: filamentSlot)
        let modified = state.isModified(descriptor.key, filamentSlot: filamentSlot)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                labelView(modified: modified)
                Spacer(minLength: 6)
                // The reset arrow sits before the control, so controls stay flush right and never shift.
                if modified {
                    Button {
                        errorText = nil
                        state.resetSetting(descriptor.key, filamentSlot: filamentSlot)
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Lathe.linear)
                            .frame(width: 16, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Reset to the preset value")
                    .accessibilityLabel("Reset \(descriptor.label) to the preset value")
                }
                control(value: value)
            }
            .frame(minHeight: 22)
            if let errorText {
                Text(errorText)
                    .font(.system(size: 11))
                    .foregroundStyle(Lathe.removed)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
            }
        }
        .help(descriptor.help)
        .sheet(isPresented: $showEditor) {
            if case .string(let text)? = value {
                TextSettingEditor(title: descriptor.label, help: descriptor.help, text: text) { newText in
                    apply(.string(newText))
                }
            }
        }
    }

    // MARK: Label

    private func labelView(modified: Bool) -> some View {
        HStack(spacing: 5) {
            Text(descriptor.label)
                .font(Lathe.rowFont)
                .foregroundStyle(Lathe.ink)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if modified {
                Circle()
                    .fill(Lathe.linear)
                    .frame(width: 5, height: 5)
                    .help("Differs from the preset")
                    .accessibilityLabel("Modified")
            }
            Button {
                showHelp.toggle()
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Lathe.faint)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("About \(descriptor.label)")
            .popover(isPresented: $showHelp, arrowEdge: .leading) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(descriptor.label).font(.headline)
                    Text(descriptor.help)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(descriptor.key)
                        .font(Lathe.captionMono)
                        .foregroundStyle(Lathe.secondary)
                        .textSelection(.enabled)
                }
                .padding(12)
                .frame(width: 270, alignment: .leading)
            }
        }
    }

    // MARK: Controls

    @ViewBuilder
    private func control(value: SettingValue?) -> some View {
        switch descriptor.kind {
        case .number(let min, let max, let step):
            if case .number(let number)? = value {
                NumberField(value: number, decimals: Fmt.decimals(forStep: step), step: step, width: 62,
                            unit: descriptor.unit, bounds: min...Swift.max(min, max), label: descriptor.label) { v in
                    apply(.number(v))
                }
            } else {
                unavailable
            }
        case .integer(let min, let max):
            if case .integer(let number)? = value {
                NumberField(value: Double(number), decimals: 0, step: 1, width: 62, unit: descriptor.unit,
                            bounds: Double(min)...Double(Swift.max(min, max)), label: descriptor.label) { v in
                    guard v == v.rounded() else {
                        flash("Enter a whole number.")
                        return false
                    }
                    return apply(.integer(Int(v)))
                }
            } else {
                unavailable
            }
        case .toggle:
            if case .bool(let flag)? = value {
                Toggle(descriptor.label, isOn: Binding(get: { flag }, set: { _ = apply(.bool($0)) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            } else {
                unavailable
            }
        case .choice(let choices):
            if case .string(let current)? = value {
                Picker(descriptor.label, selection: Binding(get: { current }, set: { _ = apply(.string($0)) })) {
                    if !choices.contains(where: { $0.value == current }) {
                        Text(current).tag(current)
                    }
                    ForEach(choices, id: \.value) { choice in
                        Text(choice.label).tag(choice.value)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            } else {
                unavailable
            }
        case .text(let multiline):
            if case .string(let text)? = value {
                if multiline {
                    Button {
                        showEditor = true
                    } label: {
                        Label("\(text.split(whereSeparator: \.isNewline).count) lines", systemImage: "pencil")
                    }
                    .buttonStyle(LatheQuietButtonStyle())
                    .help("Edit \(descriptor.label)")
                } else {
                    InlineTextField(text: text, label: descriptor.label) { apply(.string($0)) }
                        .frame(width: 130)
                }
            } else {
                unavailable
            }
        }
    }

    private var unavailable: some View {
        Text("–").foregroundStyle(Lathe.faint)
    }

    // MARK: Applying

    @discardableResult
    private func apply(_ value: SettingValue) -> Bool {
        do {
            try state.setSetting(descriptor.key, to: value, filamentSlot: filamentSlot)
            if errorText != nil { errorText = nil }
            return true
        } catch {
            flash(rangeHint(for: error))
            return false
        }
    }

    private func rangeHint(for error: Error) -> String {
        switch descriptor.kind {
        case .number(let min, let max, _):
            let unit = descriptor.unit.isEmpty ? "" : " \(descriptor.unit)"
            return "Enter a value from \(Fmt.number(min))\(unit) to \(Fmt.number(max))\(unit)."
        case .integer(let min, let max):
            return "Enter a whole number from \(min) to \(max)."
        default:
            return error.localizedDescription
        }
    }

    private func flash(_ message: String) {
        withAnimation { errorText = message }
        let shown = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            if errorText == shown {
                withAnimation { errorText = nil }
            }
        }
    }
}

/// Single-line text setting that commits on Return or blur.
private struct InlineTextField: View {
    let text: String
    let label: String
    let onCommit: (String) -> Bool

    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $draft)
            .textFieldStyle(.plain)
            .font(Lathe.monoFont)
            .padding(.horizontal, 6)
            .frame(height: 21)
            .background(Lathe.window, in: RoundedRectangle(cornerRadius: Lathe.pillRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Lathe.pillRadius, style: .continuous)
                .strokeBorder(focused ? Lathe.linear : Lathe.hairline, lineWidth: focused ? 1.5 : 1))
            .focused($focused)
            .onSubmit { commit() }
            .onChange(of: focused) { _, isFocused in
                if !isFocused { commit() }
            }
            .onChange(of: text) { _, newValue in draft = newValue }
            .onAppear { draft = text }
            .accessibilityLabel(label)
    }

    private func commit() {
        guard draft != text else { return }
        if !onCommit(draft) { draft = text }
    }
}

/// Sheet for multi-line values such as start / end G-code.
private struct TextSettingEditor: View {
    let title: String
    let help: String
    let onSave: (String) -> Bool

    @State private var draft: String
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    init(title: String, help: String, text: String, onSave: @escaping (String) -> Bool) {
        self.title = title
        self.help = help
        self.onSave = onSave
        _draft = State(initialValue: text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            Text(help)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $draft)
                .font(.system(.body, design: .monospaced))
                .autocorrectionDisabled()
                .frame(minWidth: 540, minHeight: 320)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
            if failed {
                Text("The value was not accepted.")
                    .font(.caption)
                    .foregroundStyle(Lathe.removed)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    if onSave(draft) { dismiss() } else { failed = true }
                }
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(LatheProminentButtonStyle())
            }
        }
        .padding(16)
    }
}
