import SwiftUI
import SliceKit
import SliceProfiles

/// Trailing panel: preset pickers plus every setting rendered from `SettingsSchema`.
struct InspectorView: View {
    @EnvironmentObject private var state: AppState
    @State private var category: SettingCategory = .process
    @State private var search = ""
    @State private var collapsed: Set<String> = []
    /// Slot the Filament tab is editing (0 = the main filament).
    @State private var filamentSlot = 0

    var body: some View {
        VStack(spacing: 0) {
            PresetPickers()
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 10)

            Divider()

            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search settings", text: $search)
                        .textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button {
                            search = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                HStack(spacing: 8) {
                    Picker("Category", selection: $category) {
                        Text("Process").tag(SettingCategory.process)
                        Text("Filament").tag(SettingCategory.filament)
                        Text("Printer").tag(SettingCategory.printer)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(isSearching)

                    Toggle("Advanced", isOn: $state.showAdvancedSettings)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.caption)
                        .lineLimit(1)
                        .fixedSize()
                        .help("Show every setting, including expert options")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    CalibrationBanner()
                    if showsSlotPicker {
                        slotPicker
                    }
                    let sections = visibleSections
                    if sections.isEmpty {
                        emptyResults
                    }
                    ForEach(sections) { section in
                        SettingsGroupCard(section: section,
                                          isCollapsed: !isSearching && collapsed.contains(section.id)) {
                            if collapsed.contains(section.id) {
                                collapsed.remove(section.id)
                            } else {
                                collapsed.insert(section.id)
                            }
                        }
                    }
                }
                .padding(12)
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
                .font(.caption)
                .foregroundStyle(.secondary)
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
                .foregroundStyle(.tertiary)
            Text(isSearching ? "No settings match “\(search)”" : "No settings")
                .font(.callout)
                .foregroundStyle(.secondary)
            if isSearching && !state.showAdvancedSettings {
                Button("Search advanced settings too") { state.showAdvancedSettings = true }
                    .buttonStyle(.link)
                    .font(.callout)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 30)
    }

    private var visibleSections: [SettingsSection] {
        let showAdvanced = state.showAdvancedSettings
        if isSearching {
            let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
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
        return SettingsSchema.groups(in: category).compactMap { group in
            let items = SettingsSchema.descriptors(in: category, group: group).filter { showAdvanced || !$0.isAdvanced }
            guard !items.isEmpty else { return nil }
            return SettingsSection(id: "\(category.rawValue)/\(group)", title: group, descriptors: items)
        }
    }
}

struct SettingsSection: Identifiable {
    let id: String
    let title: String
    let descriptors: [SettingDescriptor]
}

// MARK: - Preset pickers

private struct PresetPickers: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        let settings = state.project.settings
        let base = state.baselineSettings
        VStack(spacing: 8) {
            presetRow(symbol: "printer.fill", title: "Printer",
                      modified: settings.printer != base.printer, category: .printer) {
                Picker("Printer", selection: printerBinding) {
                    if ProfileLibrary.printer(id: settings.printer.id) == nil {
                        Text(settings.printer.name).tag(settings.printer.id)
                    }
                    ForEach(vendors, id: \.self) { vendor in
                        Section(vendor) {
                            ForEach(ProfileLibrary.printers.filter { $0.vendor == vendor }) { printer in
                                Text(printer.name).tag(printer.id)
                            }
                        }
                    }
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
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("Add another filament for multi-colour or multi-material prints")
                    Spacer()
                }
            }
            presetRow(symbol: "slider.horizontal.3", title: "Process",
                      modified: settings.process != base.process, category: .process) {
                Picker("Process", selection: processBinding) {
                    if ProfileLibrary.process(id: settings.process.id) == nil {
                        Text(settings.process.name).tag(settings.process.id)
                    }
                    ForEach(ProfileLibrary.processes) { process in
                        Text(process.name).tag(process.id)
                    }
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

            Picker("Filament", selection: Binding(get: { filament.id }, set: { state.selectFilament(id: $0, slot: slot) })) {
                if ProfileLibrary.filament(id: filament.id) == nil {
                    Text(filament.name).tag(filament.id)
                }
                ForEach(ProfileLibrary.filaments) { preset in
                    Label {
                        Text(preset.name)
                    } icon: {
                        Image(nsImage: swatchImage(hex: preset.colorHex))
                    }
                    .tag(preset.id)
                }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)

            if modified {
                Button {
                    if slot == 0 { state.resetProfile(.filament) } else { state.resetFilamentSlot(slot) }
                } label: {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .foregroundStyle(Color.accentColor)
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
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove this filament. Objects using it go back to filament 1.")
                .accessibilityLabel("Remove filament \(slot + 1)")
            }
        }
        .help(numbered ? "Filament \(slot + 1)" : "Filament")
    }

    private var processBinding: Binding<String> {
        Binding(get: { state.project.settings.process.id }, set: { state.selectProcess(id: $0) })
    }

    private func presetRow<P: View>(symbol: String, title: String, modified: Bool, category: SettingCategory,
                                    @ViewBuilder picker: () -> P) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            picker()
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
            if modified {
                Button {
                    state.resetProfile(category)
                } label: {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help("\(title) settings differ from the preset. Click to reset them.")
                .accessibilityLabel("Reset \(title) settings to the preset")
            }
        }
        .help(title)
    }
}

// MARK: - Group card

private struct SettingsGroupCard: View {
    let section: SettingsSection
    let isCollapsed: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    Text(section.title)
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(section.descriptors.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(section.title), \(isCollapsed ? "collapsed" : "expanded")")

            if !isCollapsed {
                ForEach(section.descriptors) { descriptor in
                    Divider().padding(.leading, 10)
                    SettingRow(descriptor: descriptor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
            }
        }
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .animation(.easeInOut(duration: 0.15), value: isCollapsed)
    }
}
