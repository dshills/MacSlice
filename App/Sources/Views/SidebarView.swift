import SwiftUI
import simd
import SliceKit

struct SidebarView: View {
    @EnvironmentObject private var state: AppState
    @State private var renamingID: UUID?
    @State private var panelHeight: CGFloat = 330

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $state.selection) {
                Section("Objects") {
                    ForEach(state.project.objects) { object in
                        ObjectRow(object: object, renamingID: $renamingID)
                            .tag(object.id)
                            .contextMenu { rowMenu(for: object) }
                    }
                }
            }
            .listStyle(.sidebar)
            .frame(minHeight: 110)
            .overlay {
                if state.project.objects.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "cube.transparent")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(.tertiary)
                        Text("No objects yet")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Text("Import a model or add a shape to get started.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                    .allowsHitTesting(false)
                }
            }

            Divider()
            // The panels keep their natural height while there is room and scroll when the window is short.
            ScrollView {
                VStack(spacing: 0) {
                    TransformPanel()
                    ObjectPropertiesPanel()
                }
                .background(GeometryReader { geo in
                    Color.clear.preference(key: PanelHeightKey.self, value: geo.size.height.rounded(.up))
                })
            }
            .scrollBounceBehavior(.basedOnSize)
            .onPreferenceChange(PanelHeightKey.self) { height in
                if height > 0, abs(height - panelHeight) > 0.5 { panelHeight = height }
            }
            .frame(maxHeight: panelHeight)
            .layoutPriority(1)
        }
    }

    @ViewBuilder
    private func rowMenu(for object: SceneObject) -> some View {
        let ids = state.selection.contains(object.id) ? Array(state.selection) : [object.id]
        Button("Rename") { renamingID = object.id }
        Button("Duplicate") {
            if ids.count > 1 { state.duplicateSelection() } else { state.duplicate(object.id) }
        }
        Button(object.isVisible ? "Hide" : "Show") { state.setVisible(object.id, !object.isVisible) }
        Divider()
        Menu("Type") {
            ForEach(ObjectRole.allCases, id: \.self) { role in
                Toggle(role.displayName, isOn: Binding(get: { object.role == role },
                                                       set: { if $0 { state.setRole(role, ids: ids) } }))
            }
        }
        if object.role == .model && state.filamentSlots.count > 1 {
            Menu("Filament") {
                ForEach(Array(state.filamentSlots.enumerated()), id: \.offset) { index, filament in
                    Toggle(isOn: Binding(get: { object.extruder == index },
                                         set: { if $0 { state.setExtruder(index, ids: ids) } })) {
                        Label {
                            Text("\(index + 1) · \(filament.name)")
                        } icon: {
                            Image(nsImage: swatchImage(hex: filament.colorHex))
                        }
                    }
                }
            }
        }
        if !object.overrides.isEmpty {
            Button("Remove Overrides") { state.clearOverrides(ids: ids) }
        }
        Divider()
        Button("Lay Flat") { state.layFlat(ids: ids) }
        Button("Centre on Bed") { state.centerOnBed(ids: ids) }
        Button("Drop to Bed") { state.dropToBed(ids: ids) }
        Button("Reset Transform") { state.resetTransform(ids: ids) }
        Divider()
        Button("Export as STL…") { state.exportSTL(ids: ids) }
        Divider()
        Button("Delete", role: .destructive) {
            if ids.count > 1 { state.deleteSelection() } else { state.delete(object.id) }
        }
    }
}

private struct ObjectRow: View {
    @EnvironmentObject private var state: AppState
    let object: SceneObject
    @Binding var renamingID: UUID?
    @State private var draftName = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        let inBounds = state.isInsideBuildVolume(object)
        let blockedArea = inBounds ? state.unprintableArea(under: object) : nil
        HStack(spacing: 8) {
            Image(systemName: object.role.symbol)
                .foregroundStyle(object.role == .model ? Color(hex: state.displayColorHex(for: object)) : Color.secondary)
                .opacity(object.isVisible ? 1 : 0.35)
                .frame(width: 18)
                .help(object.role.displayName)
            VStack(alignment: .leading, spacing: 1) {
                if renamingID == object.id {
                    TextField("Name", text: $draftName)
                        .textFieldStyle(.plain)
                        .focused($nameFocused)
                        .onSubmit { finishRename() }
                        .onChange(of: nameFocused) { _, focused in
                            if !focused { finishRename() }
                        }
                        .onAppear {
                            draftName = object.name
                            nameFocused = true
                        }
                } else {
                    Text(object.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .opacity(object.isVisible ? 1 : 0.5)
                }
                Text(object.role == .model
                     ? Fmt.size(state.worldBounds(of: object).size)
                     : "\(object.role.displayName) · \(Fmt.size(state.worldBounds(of: object).size))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if !object.paint.isEmpty {
                Image(systemName: "paintbrush.pointed.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Has painted supports or seams")
                    .accessibilityLabel("Painted")
            }
            if !object.overrides.isEmpty {
                Image(systemName: "slider.horizontal.3")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Has its own settings")
                    .accessibilityLabel("Has overrides")
            }
            if object.role == .model && state.filamentSlots.count > 1 {
                let slot = min(max(0, object.extruder), state.filamentSlots.count - 1)
                Image(nsImage: slotBadgeImage(hex: state.filamentSlots[slot].colorHex, number: slot + 1, diameter: 14))
                    .help("Filament \(slot + 1): \(state.filamentSlots[slot].name)")
                    .accessibilityLabel("Filament \(slot + 1)")
            }
            if !inBounds && object.isVisible {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                    .help("This object is outside the build volume")
                    .accessibilityLabel("Outside the build volume")
            } else if let blockedArea, object.isVisible {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                    .help("This object stands on a part of the bed this printer cannot print on (\(blockedArea.label))")
                    .accessibilityLabel("On an unprintable part of the bed")
            }
            Button {
                state.setVisible(object.id, !object.isVisible)
            } label: {
                Image(systemName: object.isVisible ? "eye" : "eye.slash")
                    .foregroundStyle(object.isVisible ? .secondary : .tertiary)
            }
            .buttonStyle(.plain)
            .help(object.isVisible ? "Hide (excluded from the print)" : "Show")
            .accessibilityLabel(object.isVisible ? "Hide object" : "Show object")
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded { renamingID = object.id })
    }

    private func finishRename() {
        guard renamingID == object.id else { return }
        state.rename(object.id, to: draftName)
        renamingID = nil
    }
}

private struct PanelHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Transform panel

struct TransformPanel: View {
    @EnvironmentObject private var state: AppState
    @AppStorage("ui.uniformScale") private var uniformScale = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Transform")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if state.selection.count > 1 {
                    Text("\(state.selection.count) objects")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            if let object = state.primarySelection {
                fields(for: object)
            } else {
                Text("Select an object to move, rotate or scale it.")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func fields(for object: SceneObject) -> some View {
        let euler = object.eulerDegrees
        let size = state.worldBounds(of: object).size

        TransformRow(title: "Position", unit: "mm") { axis in
            NumberField(value: Double(object.position[axis]), decimals: 2, step: 1, width: nil) { v in
                state.setPosition(axis: axis, to: Float(v))
                return true
            }
        }
        TransformRow(title: "Rotation", unit: "°") { axis in
            NumberField(value: Double(euler[axis]), decimals: 1, step: 15, width: nil) { v in
                guard abs(v) <= 3600 else { return false }
                state.setRotation(axis: axis, to: Float(v))
                return true
            }
        }
        TransformRow(title: "Scale", unit: "%", trailing: {
            Toggle(isOn: $uniformScale) {
                Image(systemName: uniformScale ? "lock.fill" : "lock.open")
            }
            .toggleStyle(.button)
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help(uniformScale ? "Uniform scaling is on" : "Uniform scaling is off")
            .accessibilityLabel("Uniform scaling")
        }) { axis in
            NumberField(value: Double(object.scale[axis]) * 100, decimals: 1, step: 5, width: nil) { v in
                guard v > 0.01, v <= 100_000 else { return false }
                state.setScale(axis: axis, to: Float(v / 100), uniform: uniformScale)
                return true
            }
        }
        TransformRow(title: "Size", unit: "mm") { axis in
            NumberField(value: Double(size[axis]), decimals: 2, step: 1, width: nil) { v in
                guard v > 0.01, v <= 100_000 else { return false }
                state.setSize(axis: axis, to: Float(v), uniform: uniformScale)
                return true
            }
        }

        HStack(spacing: 6) {
            Button {
                state.dropToBed()
            } label: {
                Label("Drop", systemImage: "arrow.down.to.line.compact")
            }
            .help("Rest the selection on the build plate")
            Button {
                state.centerOnBed()
            } label: {
                Label("Centre", systemImage: "scope")
            }
            .help("Move the selection to the centre of the build plate")
            Button {
                state.resetTransform()
            } label: {
                Label("Reset", systemImage: "arrow.counterclockwise")
            }
            .help("Remove rotation and scaling")
        }
        .controlSize(.small)
        .labelStyle(.titleAndIcon)

        HStack(spacing: 6) {
            Text("Mirror")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
            ForEach(0..<3, id: \.self) { axis in
                Button(["X", "Y", "Z"][axis]) { state.mirrorSelection(axis: axis) }
                    .help("Mirror along the \(["X", "Y", "Z"][axis]) axis")
            }
            Spacer()
            Text("Rotate")
                .font(.caption)
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(.secondary)
            Button {
                state.rotateSelection(axis: 2, by: -90)
            } label: {
                Image(systemName: "rotate.right")
            }
            .help("Rotate 90° clockwise around Z")
            .accessibilityLabel("Rotate 90 degrees clockwise")
            Button {
                state.rotateSelection(axis: 2, by: 90)
            } label: {
                Image(systemName: "rotate.left")
            }
            .help("Rotate 90° counter-clockwise around Z")
            .accessibilityLabel("Rotate 90 degrees counter-clockwise")
        }
        .controlSize(.small)
    }
}

private struct TransformRow<Field: View, Trailing: View>: View {
    let title: String
    let unit: String
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var field: (Int) -> Field

    init(title: String, unit: String, @ViewBuilder trailing: @escaping () -> Trailing,
         @ViewBuilder field: @escaping (Int) -> Field) {
        self.title = title
        self.unit = unit
        self.trailing = trailing
        self.field = field
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(unit)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
                trailing()
            }
            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { axis in
                    HStack(spacing: 3) {
                        AxisLabel(axis: axis)
                        field(axis)
                    }
                }
            }
        }
    }
}

extension TransformRow where Trailing == EmptyView {
    init(title: String, unit: String, @ViewBuilder field: @escaping (Int) -> Field) {
        self.init(title: title, unit: unit, trailing: { EmptyView() }, field: field)
    }
}
