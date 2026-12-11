import SwiftUI
import simd
import SliceIO
import SliceKit

/// The plate ledger: every object on the build plate as a numbered line.
struct ObjectsLedger: View {
    @EnvironmentObject private var state: AppState
    let maxHeight: CGFloat
    @State private var renamingID: UUID?
    /// Where a shift-click range starts.
    @State private var anchorID: UUID?
    @FocusState private var listFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            LedgerHeader(title: "Plate Ledger", symbol: "square.stack.3d.down.right") {
                if state.selection.count > 1 {
                    Text("\(state.selection.count) selected")
                        .font(Lathe.captionMono)
                        .foregroundStyle(Lathe.faint)
                }
                Menu {
                    Button {
                        state.presentImportPanel()
                    } label: {
                        Label("Import…", systemImage: "square.and.arrow.down")
                    }
                    Divider()
                    ForEach(Primitives.catalog) { info in
                        Button {
                            state.addPrimitive(info)
                        } label: {
                            Label(info.name, systemImage: info.symbol)
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Lathe.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Import a model or add a built-in shape")
                .accessibilityLabel("Add to the plate")
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 6)

            if state.project.objects.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Nothing on the plate")
                        .font(Lathe.rowFont)
                        .foregroundStyle(Lathe.secondary)
                    Text("Import a model or add a shape to get started.")
                        .font(.system(size: 11))
                        .foregroundStyle(Lathe.faint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.top, 2)
                .padding(.bottom, 14)
            } else {
                // Lines are a fixed height, so the list is exactly as tall as its lines until it has to scroll.
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(state.project.objects.enumerated()), id: \.element.id) { index, object in
                            ObjectRow(object: object, number: index + 1,
                                      isSelected: state.selection.contains(object.id), renamingID: $renamingID,
                                      onSelect: { select(object.id) })
                                .onTapGesture { select(object.id) }
                                .simultaneousGesture(TapGesture(count: 2).onEnded { renamingID = object.id })
                                .contextMenu { rowMenu(for: object) }
                        }
                    }
                    .padding(.bottom, 8)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(maxHeight, CGFloat(state.project.objects.count) * ObjectRow.height + 8))
                .focusable()
                .focusEffectDisabled()
                .focused($listFocused)
                .onKeyPress(.upArrow) {
                    step(-1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    step(1)
                    return .handled
                }
            }
        }
    }

    /// Click selects, ⌘-click toggles, ⇧-click extends from the last clicked line.
    private func select(_ id: UUID) {
        listFocused = true
        let flags = NSEvent.modifierFlags
        let ids = state.project.objects.map(\.id)
        if flags.contains(.command) {
            if state.selection.contains(id) { state.selection.remove(id) } else { state.selection.insert(id) }
            anchorID = id
        } else if flags.contains(.shift), let anchor = anchorID,
                  let from = ids.firstIndex(of: anchor), let to = ids.firstIndex(of: id) {
            state.selection = Set(ids[min(from, to)...max(from, to)])
        } else {
            state.selection = [id]
            anchorID = id
        }
    }

    private func step(_ delta: Int) {
        let ids = state.project.objects.map(\.id)
        guard !ids.isEmpty else { return }
        let current = ids.lastIndex { state.selection.contains($0) }
        let next = min(ids.count - 1, max(0, (current ?? (delta > 0 ? -1 : ids.count)) + delta))
        state.selection = [ids[next]]
        anchorID = ids[next]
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
    static let height: CGFloat = 27
    @EnvironmentObject private var state: AppState
    let object: SceneObject
    let number: Int
    let isSelected: Bool
    @Binding var renamingID: UUID?
    let onSelect: () -> Void
    @State private var draftName = ""
    @State private var isHovering = false
    @FocusState private var nameFocused: Bool

    var body: some View {
        let inBounds = state.isInsideBuildVolume(object)
        let blockedArea = inBounds ? state.unprintableArea(under: object) : nil
        let size = Fmt.size(state.worldBounds(of: object).size)
        HStack(spacing: 8) {
            LedgerLineNumber(number: number)
            Image(systemName: object.role.symbol)
                .font(.system(size: 12))
                .foregroundStyle(object.role == .model ? Color(hex: state.displayColorHex(for: object)) : Lathe.secondary)
                .opacity(object.isVisible ? 1 : 0.35)
                .frame(width: 16)
                .help(object.role.displayName)
            if renamingID == object.id {
                TextField("Name", text: $draftName)
                    .textFieldStyle(.plain)
                    .font(Lathe.rowFont)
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
                    .font(Lathe.rowFont)
                    .foregroundStyle(Lathe.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .opacity(object.isVisible ? 1 : 0.5)
                    .layoutPriority(1)
                Text(object.role == .model ? size : "\(object.role.displayName) · \(size)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Lathe.faint)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            if !object.paint.isEmpty {
                Image(systemName: "paintbrush.pointed.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Lathe.secondary)
                    .help("Has painted supports or seams")
                    .accessibilityLabel("Painted")
            }
            if !object.overrides.isEmpty {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 10))
                    .foregroundStyle(Lathe.secondary)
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
                    .font(.system(size: 11))
                    .foregroundStyle(Lathe.removed)
                    .help("This object is outside the build volume")
                    .accessibilityLabel("Outside the build volume")
            } else if let blockedArea, object.isVisible {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Lathe.angular)
                    .help("This object stands on a part of the bed this printer cannot print on (\(blockedArea.label))")
                    .accessibilityLabel("On an unprintable part of the bed")
            }
            Button {
                state.setVisible(object.id, !object.isVisible)
            } label: {
                Image(systemName: object.isVisible ? "eye" : "eye.slash")
                    .font(.system(size: 11))
                    .foregroundStyle(object.isVisible ? Lathe.secondary : Lathe.faint)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(object.isVisible ? "Hide (excluded from the print)" : "Show")
            .accessibilityLabel(object.isVisible ? "Hide object" : "Show object")
        }
        .padding(.leading, 10)
        .padding(.trailing, 10)
        .frame(height: Self.height)
        .background(isSelected ? Lathe.linear.opacity(0.14) : Lathe.ink.opacity(isHovering ? 0.04 : 0))
        .overlay(alignment: .leading) {
            if isSelected {
                Rectangle()
                    .fill(Lathe.linear)
                    .frame(width: 2)
            }
        }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        // One element per line: pressing it selects the object, and hiding is a named action,
        // so assistive tools never toggle visibility by accident.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(object.name), \(object.role.displayName), \(size)\(object.isVisible ? "" : ", hidden")")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { onSelect() }
        .accessibilityAction(named: object.isVisible ? "Hide" : "Show") {
            state.setVisible(object.id, !object.isVisible)
        }
        .accessibilityAction(named: "Rename") { renamingID = object.id }
    }

    private func finishRename() {
        guard renamingID == object.id else { return }
        state.rename(object.id, to: draftName)
        renamingID = nil
    }
}

// MARK: - Transform panel

struct TransformPanel: View {
    @EnvironmentObject private var state: AppState
    @AppStorage("ui.uniformScale") private var uniformScale = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LedgerHeader(title: "Transform", symbol: "move.3d") {
                if state.selection.count > 1 {
                    Text("\(state.selection.count) objects")
                        .font(Lathe.captionMono)
                        .foregroundStyle(Lathe.faint)
                }
            }
            if let object = state.primarySelection {
                fields(for: object)
            } else {
                Text("Select an object to move, rotate or scale it.")
                    .font(Lathe.rowFont)
                    .foregroundStyle(Lathe.faint)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func fields(for object: SceneObject) -> some View {
        let euler = object.eulerDegrees
        let size = state.worldBounds(of: object).size

        TransformRow(title: "Position", unit: "mm") { axis in
            NumberField(value: Double(object.position[axis]), decimals: 2, step: 1, width: nil, tint: Lathe.linear,
                        label: "Position \(["X", "Y", "Z"][axis])") { v in
                state.setPosition(axis: axis, to: Float(v))
                return true
            }
        }
        TransformRow(title: "Rotation", unit: "°") { axis in
            NumberField(value: Double(euler[axis]), decimals: 1, step: 1, width: nil, tint: Lathe.angular,
                        label: "Rotation \(["X", "Y", "Z"][axis])") { v in
                guard abs(v) <= 3600 else { return false }
                state.setRotation(axis: axis, to: Float(v))
                return true
            }
        }
        TransformRow(title: "Scale", unit: "%", trailing: {
            Button {
                uniformScale.toggle()
            } label: {
                Image(systemName: uniformScale ? "lock.fill" : "lock.open")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(uniformScale ? Lathe.linear : Lathe.secondary)
                    .frame(width: 18, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(uniformScale ? "Uniform scaling is on" : "Uniform scaling is off")
            .accessibilityLabel("Uniform scaling")
        }) { axis in
            NumberField(value: Double(object.scale[axis]) * 100, decimals: 1, step: 1, width: nil, tint: Lathe.angular,
                        bounds: 0.1...100_000, label: "Scale \(["X", "Y", "Z"][axis])") { v in
                guard v > 0.01, v <= 100_000 else { return false }
                state.setScale(axis: axis, to: Float(v / 100), uniform: uniformScale)
                return true
            }
        }
        TransformRow(title: "Size", unit: "mm") { axis in
            NumberField(value: Double(size[axis]), decimals: 2, step: 1, width: nil, tint: Lathe.linear,
                        bounds: 0.02...100_000, label: "Size \(["X", "Y", "Z"][axis])") { v in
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
        .buttonStyle(LatheQuietButtonStyle())
        .labelStyle(.titleAndIcon)
        .padding(.top, 2)

        HStack(spacing: 6) {
            Text("Mirror")
                .font(.system(size: 11))
                .foregroundStyle(Lathe.secondary)
                .lineLimit(1)
                .fixedSize()
            ForEach(0..<3, id: \.self) { axis in
                Button(["X", "Y", "Z"][axis]) { state.mirrorSelection(axis: axis) }
                    .help("Mirror along the \(["X", "Y", "Z"][axis]) axis")
            }
            Spacer()
            Text("Rotate")
                .font(.system(size: 11))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(Lathe.secondary)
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
        .buttonStyle(LatheQuietButtonStyle())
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
                    .font(.system(size: 11))
                    .foregroundStyle(Lathe.secondary)
                Text(unit)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Lathe.faint)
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
