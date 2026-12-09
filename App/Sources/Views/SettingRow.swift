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
                control(value: value)
                if modified {
                    Button {
                        errorText = nil
                        state.resetSetting(descriptor.key, filamentSlot: filamentSlot)
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help("Reset to the preset value")
                    .accessibilityLabel("Reset \(descriptor.label) to the preset value")
                }
            }
            if let slider = sliderConfig, case .number(let number)? = value {
                Slider(value: Binding(get: { number }, set: { apply(.number(($0 / slider.step).rounded() * slider.step)) }),
                       in: slider.min...slider.max)
                    .controlSize(.mini)
                    .accessibilityLabel(descriptor.label)
            }
            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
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
        HStack(spacing: 4) {
            if modified {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 5, height: 5)
                    .accessibilityLabel("Modified")
            }
            Text(descriptor.label)
                .font(.callout)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                showHelp.toggle()
            } label: {
                Image(systemName: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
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
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                }
                .padding(12)
                .frame(width: 270, alignment: .leading)
            }
        }
    }

    // MARK: Controls

    private var sliderConfig: (min: Double, max: Double, step: Double)? {
        guard case .number(let min, let max, let step) = descriptor.kind,
              descriptor.unit == "%", max - min <= 100, max > min, step > 0 else { return nil }
        return (min, max, step)
    }

    @ViewBuilder
    private func control(value: SettingValue?) -> some View {
        switch descriptor.kind {
        case .number(let min, let max, let step):
            if case .number(let number)? = value {
                HStack(spacing: 4) {
                    NumberField(value: number, decimals: Fmt.decimals(forStep: step), step: step, width: 62) { v in
                        apply(.number(v))
                    }
                    unitLabel
                    if sliderConfig == nil {
                        Stepper("", value: Binding(get: { number }, set: { v in
                            let scale = 10000.0
                            _ = apply(.number((Swift.min(max, Swift.max(min, v)) * scale).rounded() / scale))
                        }), step: step)
                        .labelsHidden()
                        .controlSize(.small)
                        .accessibilityLabel(descriptor.label)
                    }
                }
            } else {
                unavailable
            }
        case .integer(let min, let max):
            if case .integer(let number)? = value {
                HStack(spacing: 4) {
                    NumberField(value: Double(number), decimals: 0, step: 1, width: 62) { v in
                        guard v == v.rounded() else {
                            flash("Enter a whole number.")
                            return false
                        }
                        return apply(.integer(Int(v)))
                    }
                    unitLabel
                    Stepper("", value: Binding(get: { number }, set: { _ = apply(.integer(Swift.min(max, Swift.max(min, $0)))) }),
                            in: min...Swift.max(min, max))
                        .labelsHidden()
                        .controlSize(.small)
                        .accessibilityLabel(descriptor.label)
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
                    .controlSize(.small)
                    .help("Edit \(descriptor.label)")
                } else {
                    InlineTextField(text: text) { apply(.string($0)) }
                        .frame(width: 130)
                }
            } else {
                unavailable
            }
        }
    }

    @ViewBuilder
    private var unitLabel: some View {
        if !descriptor.unit.isEmpty {
            Text(descriptor.unit)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(minWidth: 26, alignment: .leading)
        }
    }

    private var unavailable: some View {
        Text("–").foregroundStyle(.tertiary)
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
    let onCommit: (String) -> Bool

    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $draft)
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .focused($focused)
            .onSubmit { commit() }
            .onChange(of: focused) { _, isFocused in
                if !isFocused { commit() }
            }
            .onChange(of: text) { _, newValue in draft = newValue }
            .onAppear { draft = text }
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
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    if onSave(draft) { dismiss() } else { failed = true }
                }
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
    }
}
