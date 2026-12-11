import SwiftUI
import SliceKit
import SliceProfiles

/// The settings half of the ledger: every setting of one category rendered from `SettingsSchema`,
/// as capitalised sections of hairline-separated rows.
struct SettingsLedger: View {
    @EnvironmentObject private var state: AppState
    let category: SettingCategory
    @State private var search = ""
    @State private var collapsed: Set<String> = []
    /// Slot the Filament tab is editing (0 = the main filament).
    @State private var filamentSlot = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(Lathe.secondary)
                        .accessibilityHidden(true)
                    TextField("Search settings", text: $search)
                        .textFieldStyle(.plain)
                        .font(Lathe.rowFont)
                        .accessibilityLabel("Search settings")
                    if !search.isEmpty {
                        Button {
                            search = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(Lathe.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(Lathe.window, in: RoundedRectangle(cornerRadius: Lathe.pillRadius, style: .continuous))

                Toggle("Advanced", isOn: $state.showAdvancedSettings)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 11))
                    .foregroundStyle(Lathe.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .help("Show every setting, including expert options")
                    .accessibilityLabel("Advanced settings")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)

            Hairline()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    CalibrationBanner()
                    if showsSlotPicker {
                        slotPicker
                            .padding(.horizontal, 12)
                            .padding(.top, 10)
                    }
                    let sections = visibleSections
                    if sections.isEmpty {
                        emptyResults
                    }
                    ForEach(sections) { section in
                        SettingsGroup(section: section,
                                      isCollapsed: !isSearching && collapsed.contains(section.id)) {
                            if collapsed.contains(section.id) {
                                collapsed.remove(section.id)
                            } else {
                                collapsed.insert(section.id)
                            }
                        }
                    }
                }
                .padding(.bottom, 10)
                .environment(\.filamentSlot, editedSlot)
            }
        }
    }

    /// The Filament tab edits one slot at a time; everywhere else `filament.*` means the main filament.
    private var editedSlot: Int {
        guard category == .filament, !isSearching else { return 0 }
        return min(max(0, filamentSlot), state.filamentSlots.count - 1)
    }

    private var showsSlotPicker: Bool {
        category == .filament && !isSearching && state.filamentSlots.count > 1
    }

    private var slotPicker: some View {
        let slots = state.filamentSlots
        return HStack(spacing: 8) {
            Text("Editing")
                .font(.system(size: 11))
                .foregroundStyle(Lathe.secondary)
            Picker("Filament slot", selection: Binding(get: { editedSlot }, set: { filamentSlot = $0 })) {
                ForEach(Array(slots.enumerated()), id: \.offset) { index, filament in
                    Label {
                        Text(filament.name)
                    } icon: {
                        Image(nsImage: slotBadgeImage(hex: filament.colorHex, number: index + 1))
                    }
                    .tag(index)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .help("Choose which filament's settings to edit")
            Spacer(minLength: 0)
        }
    }

    private var isSearching: Bool {
        !search.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var emptyResults: some View {
        VStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.title2)
                .foregroundStyle(Lathe.faint)
            Text(isSearching ? "No settings match “\(search)”" : "No settings")
                .font(Lathe.rowFont)
                .foregroundStyle(Lathe.secondary)
            if isSearching && !state.showAdvancedSettings {
                Button("Search advanced settings too") { state.showAdvancedSettings = true }
                    .buttonStyle(.link)
                    .font(Lathe.rowFont)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 30)
    }

    private var visibleSections: [SettingsSection] {
        SettingsSection.visible(in: category, search: search, showAdvanced: state.showAdvancedSettings)
    }
}

// MARK: - Preset pickers

/// The three profiles the print is built from: printer, filament(s) and process.
struct ProfileSection: View {
    @EnvironmentObject private var state: AppState
    @AppStorage("ui.profileCollapsed") private var isCollapsed = false
    @State private var naming: PresetNaming?
    @State private var deleting: PresetDeletion?

    var body: some View {
        let settings = state.project.settings
        let base = state.baselineSettings
        VStack(spacing: 7) {
            LedgerHeader(title: "Profile", isCollapsed: isCollapsed, toggle: { isCollapsed.toggle() }) {
                if isCollapsed {
                    Text(state.windowSubtitle)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Lathe.faint)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            if !isCollapsed {
                pickers(settings: settings, base: base)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .controlSize(.small)
        .sheet(item: $naming) { naming in
            PresetNameSheet(naming: naming, problem: { problem(with: $0, for: naming) }, onCommit: { commit($0, for: naming) })
        }
        .alert("Delete “\(deleting?.name ?? "")”?",
               isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { deletion in
            Button("Delete", role: .destructive) { state.deletePreset(deletion.kind, id: deletion.presetID) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The preset is removed from the menu. A plate or project that uses it keeps its values.")
        }
    }

    private func problem(with name: String, for naming: PresetNaming) -> String? {
        switch naming.purpose {
        case .saveNew: return state.presetNameProblem(name, kind: naming.kind)
        case .rename(let id): return state.presetNameProblem(name, kind: naming.kind, renaming: id)
        }
    }

    private func commit(_ name: String, for naming: PresetNaming) {
        switch (naming.purpose, naming.kind) {
        case (.saveNew, .printer): state.savePrinterAsPreset(named: name)
        case (.saveNew(let slot), .filament): state.saveFilamentAsPreset(named: name, slot: slot)
        case (.saveNew, .process): state.saveProcessAsPreset(named: name)
        case (.rename(let id), _): state.renamePreset(naming.kind, id: id, to: name)
        }
    }

    /// The commands under a preset menu's list: save the profile as a new preset and, for a custom
    /// preset, save changes to it, rename it or delete it.
    @ViewBuilder
    private func presetCommands(kind: AppState.PresetKind, slot: Int, presetID: String, name: String,
                                isCustom: Bool, differs: Bool) -> some View {
        Divider()
        Button("Save as New \(kind.title)…") {
            naming = PresetNaming(kind: kind, purpose: .saveNew(slot: slot),
                                  initialName: state.suggestedPresetName(kind: kind, slot: slot))
        }
        if isCustom {
            if differs {
                Button("Save Changes to “\(name)”") {
                    switch kind {
                    case .printer: state.updatePrinterPreset()
                    case .filament: state.updateFilamentPreset(slot: slot)
                    case .process: state.updateProcessPreset()
                    }
                }
            }
            Button("Rename “\(name)”…") {
                naming = PresetNaming(kind: kind, purpose: .rename(presetID: presetID), initialName: name)
            }
            Button("Delete “\(name)”…", role: .destructive) {
                deleting = PresetDeletion(kind: kind, presetID: presetID, name: name)
            }
        }
    }

    @ViewBuilder
    private func pickers(settings: PrintSettings, base: PrintSettings) -> some View {
        Group {
            presetRow(symbol: "printer.fill", title: "Printer",
                      modified: settings.printer != base.printer, category: .printer) {
                LedgerMenu(title: "Printer", value: settings.printer.name) {
                    Picker("Printer", selection: printerBinding) {
                        if ProfileLibrary.printer(id: settings.printer.id) == nil {
                            Text(settings.printer.name).tag(settings.printer.id)
                        }
                        if !state.userPresets.printers.isEmpty {
                            Section(UserPresets.vendor) {
                                ForEach(state.userPresets.printers) { printer in
                                    Text(printer.name).tag(printer.id)
                                }
                            }
                        }
                        ForEach(vendors, id: \.self) { vendor in
                            Section(vendor) {
                                ForEach(ProfileLibrary.printers.filter { $0.vendor == vendor }) { printer in
                                    Text(printer.name).tag(printer.id)
                                }
                            }
                        }
                    }
                } commands: {
                    presetCommands(kind: .printer, slot: 0, presetID: settings.printer.id, name: settings.printer.name,
                                   isCustom: state.isPrinterCustom, differs: state.printerDiffersFromItsPreset)
                }
            }
            let slots = settings.filamentSlots
            ForEach(Array(slots.enumerated()), id: \.offset) { index, filament in
                filamentRow(slot: index, filament: filament, numbered: slots.count > 1,
                            modified: index == 0 ? settings.filament != base.filament : state.isFilamentSlotModified(index))
            }
            if state.canAddFilamentSlot {
                HStack(spacing: 8) {
                    Color.clear.frame(width: 18, height: 1)
                    Button {
                        state.addFilamentSlot()
                    } label: {
                        Label("Add Filament", systemImage: "plus.circle")
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Lathe.linear)
                    .help("Add another filament for multi-colour or multi-material prints")
                    Spacer()
                }
            }
            presetRow(symbol: "slider.horizontal.3", title: "Process",
                      modified: settings.process != base.process, category: .process) {
                LedgerMenu(title: "Process", value: settings.process.name) {
                    Picker("Process", selection: processBinding) {
                        if ProfileLibrary.process(id: settings.process.id) == nil {
                            Text(settings.process.name).tag(settings.process.id)
                        }
                        if !state.userPresets.processes.isEmpty {
                            Section(UserPresets.vendor) {
                                ForEach(state.userPresets.processes) { process in
                                    Text(process.name).tag(process.id)
                                }
                            }
                        }
                        Section {
                            ForEach(ProfileLibrary.processes) { process in
                                Text(process.name).tag(process.id)
                            }
                        }
                    }
                } commands: {
                    presetCommands(kind: .process, slot: 0, presetID: settings.process.id, name: settings.process.name,
                                   isCustom: state.isProcessCustom, differs: state.processDiffersFromItsPreset)
                }
            }
        }
    }

    private var vendors: [String] {
        var seen = Set<String>()
        return ProfileLibrary.printers.map(\.vendor).filter { seen.insert($0).inserted }
    }

    private var printerBinding: Binding<String> {
        Binding(get: { state.project.settings.printer.id }, set: { state.selectPrinter(id: $0) })
    }

    private func filamentRow(slot: Int, filament: FilamentProfile, numbered: Bool, modified: Bool) -> some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(AppState.slotPalette, id: \.hex) { colour in
                    Button {
                        state.setFilamentColor(colour.hex, slot: slot)
                    } label: {
                        Label {
                            Text(colour.name)
                        } icon: {
                            Image(nsImage: swatchImage(hex: colour.hex))
                        }
                    }
                }
            } label: {
                Image(nsImage: slotBadgeImage(hex: filament.colorHex, number: numbered ? slot + 1 : nil))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(width: 18)
            .help("Filament colour")
            .accessibilityLabel(numbered ? "Colour of filament \(slot + 1)" : "Filament colour")

            LedgerMenu(title: numbered ? "Filament \(slot + 1)" : "Filament", value: filament.name) {
                Picker("Filament", selection: Binding(get: { filament.id }, set: { state.selectFilament(id: $0, slot: slot) })) {
                    if ProfileLibrary.filament(id: filament.id) == nil {
                        Text(filament.name).tag(filament.id)
                    }
                    if !state.userPresets.filaments.isEmpty {
                        Section(UserPresets.vendor) {
                            ForEach(state.userPresets.filaments) { preset in
                                filamentLabel(preset).tag(preset.id)
                            }
                        }
                    }
                    Section {
                        ForEach(ProfileLibrary.filaments) { preset in
                            filamentLabel(preset).tag(preset.id)
                        }
                    }
                }
            } commands: {
                presetCommands(kind: .filament, slot: slot, presetID: filament.id, name: filament.name,
                               isCustom: state.isFilamentCustom(slot: slot), differs: state.filamentDiffersFromItsPreset(slot: slot))
            }

            if modified {
                Button {
                    if slot == 0 { state.resetProfile(.filament) } else { state.resetFilamentSlot(slot) }
                } label: {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .foregroundStyle(Lathe.linear)
                }
                .buttonStyle(.plain)
                .help("Filament settings differ from the preset. Click to reset them.")
                .accessibilityLabel("Reset filament settings to the preset")
            }
            if slot > 0 {
                Button {
                    state.removeFilamentSlot(slot)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .foregroundStyle(Lathe.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove this filament. Objects using it go back to filament 1.")
                .accessibilityLabel("Remove filament \(slot + 1)")
            }
        }
        .help(numbered ? "Filament \(slot + 1)" : "Filament")
    }

    private func filamentLabel(_ preset: FilamentProfile) -> some View {
        Label {
            Text(preset.name)
        } icon: {
            Image(nsImage: swatchImage(hex: preset.colorHex))
        }
    }

    private var processBinding: Binding<String> {
        Binding(get: { state.project.settings.process.id }, set: { state.selectProcess(id: $0) })
    }

    private func presetRow<P: View>(symbol: String, title: String, modified: Bool, category: SettingCategory,
                                    @ViewBuilder picker: () -> P) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11.5))
                .foregroundStyle(Lathe.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            picker()
            if modified {
                Button {
                    state.resetProfile(category)
                } label: {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .foregroundStyle(Lathe.linear)
                }
                .buttonStyle(.plain)
                .help("\(title) settings differ from the preset. Click to reset them.")
                .accessibilityLabel("Reset \(title) settings to the preset")
            }
        }
        .help(title)
    }
}

/// Full-width pop-up for the ledger: the current choice in a quiet field, the options in a menu.
/// Every menu in a column is the same width, whatever its text.
struct LedgerMenu<Options: View, Commands: View>: View {
    let title: String
    let value: String
    /// The choices: a `Picker`, shown inline so the current one is ticked.
    @ViewBuilder var options: () -> Options
    /// Menu commands listed under the choices.
    @ViewBuilder var commands: () -> Commands
    @State private var isHovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Lathe.pillRadius, style: .continuous)
        Menu {
            options()
                .pickerStyle(.inline)
                .labelsHidden()
            commands()
        } label: {
            HStack(spacing: 6) {
                Text(value)
                    .font(Lathe.rowFont)
                    .foregroundStyle(Lathe.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Lathe.secondary)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .frame(height: 22)
            .background(isHovering ? Lathe.ink.opacity(0.06) : Lathe.window, in: shape)
            .overlay(shape.strokeBorder(Lathe.hairline))
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(value)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(maxWidth: .infinity)
        .onHover { isHovering = $0 }
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}

extension LedgerMenu where Commands == EmptyView {
    init(title: String, value: String, @ViewBuilder options: @escaping () -> Options) {
        self.init(title: title, value: value, options: options, commands: { EmptyView() })
    }
}

// MARK: - Section

private struct SettingsGroup: View {
    let section: SettingsSection
    let isCollapsed: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            LedgerHeader(title: section.title, isCollapsed: isCollapsed, toggle: toggle) {
                Text("\(section.descriptors.count)")
                    .font(Lathe.captionMono)
                    .monospacedDigit()
                    .foregroundStyle(Lathe.faint)
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 5)

            if !isCollapsed {
                ForEach(Array(section.descriptors.enumerated()), id: \.element.id) { index, descriptor in
                    if index > 0 {
                        Hairline().padding(.leading, 12)
                    }
                    SettingRow(descriptor: descriptor)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                }
            }
        }
        .animation(.easeInOut(duration: 0.15), value: isCollapsed)
    }
}
