import AppKit
import SwiftUI
import SliceKit
import SliceProfiles

// MARK: - Shared pieces

/// Colour dot with an optional slot number, usable in menus, pickers and lists.
func slotBadgeImage(hex: String, number: Int? = nil, diameter: CGFloat = 16) -> NSImage {
    let c = HexColor.components(hex) ?? SIMD3(0.5, 0.5, 0.5)
    let color = NSColor(srgbRed: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1)
    let luminance = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
    let image = NSImage(size: NSSize(width: diameter, height: diameter), flipped: false) { rect in
        let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 0.75, dy: 0.75))
        color.setFill()
        circle.fill()
        NSColor.black.withAlphaComponent(0.25).setStroke()
        circle.lineWidth = 0.75
        circle.stroke()
        if let number {
            let text = "\(number)" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: diameter * 0.62, weight: .bold),
                .foregroundColor: luminance > 0.6 ? NSColor.black.withAlphaComponent(0.8) : NSColor.white,
            ]
            let size = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
        }
        return true
    }
    image.isTemplate = false
    return image
}

/// Compact editor for one value described by a `SettingDescriptor`: number field with stepper, switch or menu.
/// `apply` returns false to reject a value (the field then reverts).
struct SettingValueControl: View {
    let descriptor: SettingDescriptor
    let value: SettingValue?
    let apply: (SettingValue) -> Bool

    var body: some View {
        switch (descriptor.kind, value) {
        case (.number(let lo, let hi, let step), .number(let number)?):
            HStack(spacing: 4) {
                NumberField(value: number, decimals: Fmt.decimals(forStep: step), step: step, width: 56) { v in
                    apply(.number(v))
                }
                unit
                Stepper("", value: Binding(get: { number }, set: { v in
                    _ = apply(.number((min(hi, max(lo, v)) * 10000).rounded() / 10000))
                }), step: step)
                .labelsHidden()
                .controlSize(.small)
                .accessibilityLabel(descriptor.label)
            }
        case (.integer(let lo, let hi), .integer(let number)?):
            HStack(spacing: 4) {
                NumberField(value: Double(number), decimals: 0, step: 1, width: 56) { v in
                    guard v == v.rounded() else { return false }
                    return apply(.integer(Int(v)))
                }
                unit
                Stepper("", value: Binding(get: { number }, set: { _ = apply(.integer(min(hi, max(lo, $0)))) }),
                        in: lo...max(lo, hi))
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityLabel(descriptor.label)
            }
        case (.toggle, .bool(let flag)?):
            Toggle(descriptor.label, isOn: Binding(get: { flag }, set: { _ = apply(.bool($0)) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        case (.choice(let choices), .string(let current)?):
            Picker(descriptor.label, selection: Binding(get: { current }, set: { _ = apply(.string($0)) })) {
                ForEach(choices, id: \.value) { choice in
                    Text(choice.label).tag(choice.value)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
        default:
            Text("–").foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private var unit: some View {
        if !descriptor.unit.isEmpty {
            Text(descriptor.unit)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// "Modifier ▸ Box / Cylinder / Sphere" entries for any add menu.
struct HelperVolumeMenus: View {
    @ObservedObject var state: AppState

    var body: some View {
        ForEach(ObjectRole.helperRoles, id: \.self) { role in
            Menu {
                ForEach(HelperShape.allCases) { shape in
                    Button {
                        state.addHelperVolume(role: role, shape: shape)
                    } label: {
                        Label(shape.displayName, systemImage: shape.symbol)
                    }
                }
            } label: {
                Label(role.displayName, systemImage: role.symbol)
            }
        }
    }
}

// MARK: - Object properties

/// Role, filament slot and per-object overrides for the selection. Shown under the transform panel.
struct ObjectPropertiesPanel: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        if let object = state.primarySelection {
            VStack(alignment: .leading, spacing: 8) {
                Text("Object")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                propertyRow("Type") {
                    Picker("Type", selection: Binding(get: { object.role }, set: { state.setRole($0) })) {
                        ForEach(ObjectRole.allCases, id: \.self) { role in
                            Label(role.displayName, systemImage: role.symbol).tag(role)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .help(object.role.explanation)
                }

                if object.role == .model {
                    let slots = state.filamentSlots
                    if slots.count > 1 {
                        propertyRow("Filament") {
                            Picker("Filament", selection: Binding(get: { min(object.extruder, slots.count - 1) },
                                                                  set: { state.setExtruder($0) })) {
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
                            .help("Which filament this object is printed with")
                        }
                    }
                } else {
                    Text(object.role.explanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                let fields = OverrideField.available(for: object.role)
                if !fields.isEmpty {
                    overrides(for: object, fields: fields)
                }

                if object.role == .model {
                    Menu {
                        HelperVolumeMenus(state: state)
                    } label: {
                        Label("Add Volume", systemImage: "plus.square.dashed")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .controlSize(.small)
                    .help("Add a modifier or support volume over this object")
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func propertyRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .leading)
            control()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func overrides(for object: SceneObject, fields: [OverrideField]) -> some View {
        let active = fields.filter { $0.value(in: object.overrides) != nil }
        let unused = fields.filter { $0.value(in: object.overrides) == nil }

        HStack(spacing: 6) {
            Text(object.role == .modifier ? "Inside This Volume" : "Overrides")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Menu {
                ForEach(unused) { field in
                    Button(field.descriptor.label) { state.addOverride(field) }
                }
                if !active.isEmpty {
                    Divider()
                    Button("Remove All") { state.clearOverrides() }
                }
            } label: {
                Label("Add", systemImage: "plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .controlSize(.small)
            .disabled(unused.isEmpty && active.isEmpty)
            .help("Give this object its own value for a process setting")
        }

        if active.isEmpty {
            Text(object.role == .modifier
                 ? "Add an infill override to change the infill where this volume overlaps a model."
                 : "Uses the project's process settings.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            ForEach(active) { field in
                OverrideRow(field: field, value: field.value(in: object.overrides))
            }
        }
    }
}

private struct OverrideRow: View {
    @EnvironmentObject private var state: AppState
    let field: OverrideField
    let value: SettingValue?

    var body: some View {
        let descriptor = field.descriptor
        HStack(spacing: 4) {
            Text(descriptor.label)
                .font(.caption)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            SettingValueControl(descriptor: descriptor, value: value) { state.setOverride(field, to: $0) }
            Button {
                state.removeOverride(field)
            } label: {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Remove this override")
            .accessibilityLabel("Remove \(descriptor.label) override")
        }
        .help(descriptor.help)
    }
}

// MARK: - Filament usage

/// Per-slot filament use for multi-material prints. Renders nothing for single-material results.
struct FilamentUsageView: View {
    @EnvironmentObject private var state: AppState
    let stats: PrintStats

    private struct Row: Identifiable {
        let id: Int
        let name: String
        let hex: String
        let grams: Double
        let length: Double
    }

    private var rows: [Row] {
        let settings = state.project.settings
        return stats.filamentLengthByTool.enumerated().compactMap { index, length in
            guard length > 0 else { return nil }
            let filament = settings.filament(slot: index)
            let grams = index < stats.filamentWeightByTool.count ? stats.filamentWeightByTool[index] : 0
            return Row(id: index, name: filament.name, hex: filament.colorHex, grams: grams, length: length)
        }
    }

    var body: some View {
        if stats.filamentLengthByTool.count > 1 {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(rows) { row in
                    HStack(spacing: 6) {
                        Image(nsImage: slotBadgeImage(hex: row.hex, number: row.id + 1, diameter: 14))
                            .frame(width: 16)
                        Text(row.name)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 6)
                        Text(Fmt.weight(grams: row.grams))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .help("\(row.name): \(Fmt.filamentLength(mm: row.length)), \(Fmt.weight(grams: row.grams))")
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Filament \(row.id + 1), \(row.name), \(Fmt.weight(grams: row.grams))")
                }
                if stats.toolChangeCount > 0 {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .frame(width: 16)
                            .foregroundStyle(.secondary)
                        Text("Filament changes")
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 6)
                        Text("\(stats.toolChangeCount)")
                            .monospacedDigit()
                    }
                }
            }
            .font(.caption)
        }
    }
}
