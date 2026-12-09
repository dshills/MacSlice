import AppKit
import SwiftUI
import simd
import SliceIO
import SliceKit
import SliceProfiles

// Object roles, filament slots, per-object overrides and calibration set-up.

// MARK: - Per-object overrides

/// One overridable process setting. Each maps to a field of `ObjectOverrides` and borrows the label,
/// unit and range of the matching process setting.
enum OverrideField: String, CaseIterable, Identifiable {
    case wallCount, topLayers, bottomLayers
    case infillDensity, infillPattern
    case seamPosition, fuzzySkin, ironing
    case outerWallSpeed, innerWallSpeed, sparseInfillSpeed
    case flowMultiplier

    var id: String { rawValue }

    /// Fields that mean something for an object of this role.
    static func available(for role: ObjectRole) -> [OverrideField] {
        switch role {
        case .model: return allCases
        case .modifier: return [.infillDensity, .infillPattern]
        case .supportBlocker, .supportEnforcer: return []
        }
    }

    var descriptor: SettingDescriptor {
        if self == .flowMultiplier {
            return SettingDescriptor(
                key: "object.flowMultiplier", label: "Flow multiplier",
                help: "Multiplies the filament's flow ratio for this object only. 1.05 extrudes 5% more.",
                unit: "×", category: .process, group: "Object",
                kind: .number(min: 0.5, max: 1.5, step: 0.01), isAdvanced: false)
        }
        if let d = SettingsSchema.descriptor(for: "process.\(rawValue)") {
            // Speeds are just "Outer wall" inside the Speed group; spell them out when they stand alone.
            let label = d.unit == "mm/s" ? "\(d.label) speed" : d.label
            return SettingDescriptor(key: "object.\(rawValue)", label: label, help: d.help, unit: d.unit,
                                     category: d.category, group: "Object", kind: d.kind, isAdvanced: false)
        }
        return SettingDescriptor(key: "object.\(rawValue)", label: rawValue, help: "", unit: "",
                                 category: .process, group: "Object", kind: .toggle, isAdvanced: false)
    }

    func value(in o: ObjectOverrides) -> SettingValue? {
        switch self {
        case .wallCount: return o.wallCount.map(SettingValue.integer)
        case .topLayers: return o.topLayers.map(SettingValue.integer)
        case .bottomLayers: return o.bottomLayers.map(SettingValue.integer)
        case .infillDensity: return o.infillDensity.map(SettingValue.number)
        case .infillPattern: return o.infillPattern.map { .string($0.rawValue) }
        case .seamPosition: return o.seamPosition.map { .string($0.rawValue) }
        case .fuzzySkin: return o.fuzzySkin.map(SettingValue.bool)
        case .ironing: return o.ironing.map(SettingValue.bool)
        case .outerWallSpeed: return o.outerWallSpeed.map(SettingValue.number)
        case .innerWallSpeed: return o.innerWallSpeed.map(SettingValue.number)
        case .sparseInfillSpeed: return o.sparseInfillSpeed.map(SettingValue.number)
        case .flowMultiplier: return o.flowMultiplier.map(SettingValue.number)
        }
    }

    /// Stores a value (nil removes the override). Returns false when the value has the wrong type or is out of range.
    @discardableResult
    func set(_ value: SettingValue?, in o: inout ObjectOverrides) -> Bool {
        if let value, !accepts(value) { return false }
        switch self {
        case .wallCount: o.wallCount = value?.intValue
        case .topLayers: o.topLayers = value?.intValue
        case .bottomLayers: o.bottomLayers = value?.intValue
        case .infillDensity: o.infillDensity = value?.doubleValue
        case .infillPattern: o.infillPattern = value?.stringValue.flatMap(InfillPattern.init(rawValue:))
        case .seamPosition: o.seamPosition = value?.stringValue.flatMap(SeamPosition.init(rawValue:))
        case .fuzzySkin: o.fuzzySkin = value?.boolValue
        case .ironing: o.ironing = value?.boolValue
        case .outerWallSpeed: o.outerWallSpeed = value?.doubleValue
        case .innerWallSpeed: o.innerWallSpeed = value?.doubleValue
        case .sparseInfillSpeed: o.sparseInfillSpeed = value?.doubleValue
        case .flowMultiplier: o.flowMultiplier = value?.doubleValue
        }
        return true
    }

    private func accepts(_ value: SettingValue) -> Bool {
        switch descriptor.kind {
        case .number(let lo, let hi, _):
            guard let v = value.doubleValue, v.isFinite else { return false }
            return v >= lo - 1e-9 && v <= hi + 1e-9
        case .integer(let lo, let hi):
            guard let v = value.intValue else { return false }
            return v >= lo && v <= hi
        case .toggle:
            return value.boolValue != nil
        case .choice(let choices):
            guard let v = value.stringValue else { return false }
            return choices.contains { $0.value == v }
        case .text:
            return value.stringValue != nil
        }
    }

    /// Starting value when the override is first added: the project's current value, or the opposite for switches
    /// (an override equal to the global switch would change nothing).
    func initialValue(in settings: PrintSettings) -> SettingValue {
        if self == .flowMultiplier { return .number(1) }
        let current = SettingsSchema.value(for: "process.\(rawValue)", in: settings)
        if case .bool(let flag)? = current { return .bool(!flag) }
        return current ?? .bool(true)
    }
}

/// Shapes offered for modifier and support helper volumes.
enum HelperShape: String, CaseIterable, Identifiable {
    case box, cylinder, sphere

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .box: return "Box"
        case .cylinder: return "Cylinder"
        case .sphere: return "Sphere"
        }
    }
    var symbol: String {
        switch self {
        case .box: return "cube"
        case .cylinder: return "cylinder"
        case .sphere: return "circle"
        }
    }
}

extension ObjectRole {
    /// SF Symbol for object lists and menus.
    var symbol: String {
        switch self {
        case .model: return "cube.fill"
        case .modifier: return "cube.transparent"
        case .supportBlocker: return "nosign"
        case .supportEnforcer: return "building.columns.fill"
        }
    }

    /// One line explaining what an object of this role does.
    var explanation: String {
        switch self {
        case .model: return "Printed as part of the job."
        case .modifier: return "Not printed. Changes the infill of any model it overlaps."
        case .supportBlocker: return "Not printed. No supports are generated inside this volume."
        case .supportEnforcer: return "Not printed. Supports are always generated under model surfaces inside this volume."
        }
    }

    /// Helper volumes that can be added from the menus.
    static var helperRoles: [ObjectRole] { [.modifier, .supportBlocker, .supportEnforcer] }
}

// MARK: - Objects

extension AppState {
    /// Most slots a project can hold (matches the largest common multi-material units).
    static let maxFilamentSlots = 8

    /// Colours offered for filament slots.
    static let slotPalette: [(name: String, hex: String)] = [
        ("Orange", "#FA6831"), ("Red", "#D32F2F"), ("Pink", "#EC6FA8"), ("Purple", "#7E57C2"),
        ("Blue", "#1E88E5"), ("Teal", "#00A6A6"), ("Green", "#43A047"), ("Yellow", "#FDD835"),
        ("Brown", "#795548"), ("White", "#F5F5F5"), ("Grey", "#9E9E9E"), ("Black", "#212121"),
    ]

    var filamentSlots: [FilamentProfile] { project.settings.filamentSlots }

    /// Colour an object is drawn in: its own colour, else the colour of its filament slot.
    func displayColorHex(for object: SceneObject) -> String {
        object.colorHex ?? project.settings.filament(slot: object.extruder).colorHex
    }

    private func targets(_ explicit: [UUID]?) -> Set<UUID> {
        Set(explicit ?? Array(selection))
    }

    /// Applies a change to the given objects (default: the selection) as one undoable step.
    func updateObjects(_ actionName: String, ids explicit: [UUID]? = nil, _ body: (inout SceneObject) -> Void) {
        let ids = targets(explicit)
        guard !ids.isEmpty else { return }
        edit(actionName) { model in
            for i in model.objects.indices where ids.contains(model.objects[i].id) {
                body(&model.objects[i])
            }
        }
    }

    func setRole(_ role: ObjectRole, ids: [UUID]? = nil) {
        updateObjects("Change Object Type", ids: ids) { object in
            guard object.role != role else { return }
            object.role = role
            // Keep only the overrides the new role can use, so nothing lingers out of sight.
            let allowed = Set(OverrideField.available(for: role))
            for field in OverrideField.allCases where !allowed.contains(field) {
                field.set(nil, in: &object.overrides)
            }
            if role != .model { object.extruder = 0 }
        }
    }

    func setExtruder(_ slot: Int, ids: [UUID]? = nil) {
        let count = filamentSlots.count
        guard slot >= 0, slot < count else { return }
        updateObjects("Change Filament", ids: ids) { object in
            if object.role == .model { object.extruder = slot }
        }
    }

    /// Adds an override to the selection, starting from the project's current value.
    func addOverride(_ field: OverrideField, ids: [UUID]? = nil) {
        let initial = field.initialValue(in: project.settings)
        updateObjects("Add \(field.descriptor.label) Override", ids: ids) { object in
            guard OverrideField.available(for: object.role).contains(field),
                  field.value(in: object.overrides) == nil else { return }
            field.set(initial, in: &object.overrides)
        }
    }

    /// Changes an override on every selected object that can have it. Returns false when the value is not valid.
    @discardableResult
    func setOverride(_ field: OverrideField, to value: SettingValue, ids: [UUID]? = nil) -> Bool {
        var probe = ObjectOverrides()
        guard field.set(value, in: &probe) else { return false }
        updateObjects("Change \(field.descriptor.label) Override", ids: ids) { object in
            if OverrideField.available(for: object.role).contains(field) {
                field.set(value, in: &object.overrides)
            }
        }
        return true
    }

    func removeOverride(_ field: OverrideField, ids: [UUID]? = nil) {
        updateObjects("Remove \(field.descriptor.label) Override", ids: ids) { object in
            field.set(nil, in: &object.overrides)
        }
    }

    func clearOverrides(ids: [UUID]? = nil) {
        updateObjects("Remove Overrides", ids: ids) { $0.overrides = ObjectOverrides() }
    }

    /// Adds a modifier, support blocker or support enforcer volume. With a model selected the volume is half
    /// the model's size and sits at its centre; otherwise it is a 20 mm shape at the centre of the bed.
    func addHelperVolume(role: ObjectRole, shape: HelperShape) {
        guard role != .model else { return }
        let target = selectedObjects.first { $0.role == .model } ?? selectedObjects.first
        let targetBounds = target.map { worldBounds(of: $0) }

        var size = Vec3(repeating: 20)
        var centre: Vec3
        if let b = targetBounds, !b.isEmpty {
            size = simd_max(b.size * 0.5, Vec3(repeating: 5))
            centre = b.center
        } else {
            let p = project.settings.printer
            centre = Vec3(Float(p.bedWidth) / 2, Float(p.bedDepth) / 2, size.z / 2)
        }

        let mesh: Mesh
        switch shape {
        case .box:
            mesh = Primitives.box(size: size)
        case .cylinder:
            mesh = Primitives.cylinder(radius: min(size.x, size.y) / 2, height: size.z)
        case .sphere:
            let r = min(size.x, min(size.y, size.z)) / 2
            mesh = Primitives.sphere(radius: r)
            if targetBounds == nil { centre.z = r }
        }

        let existing = project.objects.filter { $0.role == role }.count
        let name = existing == 0 ? role.displayName : "\(role.displayName) \(existing + 1)"
        var object = SceneObject(name: name, mesh: mesh.centered().renamed(name), position: centre)
        object.role = role
        // Whatever origin the primitive uses, put the centre of its bounds where we want it.
        let b = object.worldBounds()
        if !b.isEmpty { object.position += centre - b.center }

        let id = object.id
        edit("Add \(role.displayName)") { $0.objects.append(object) }
        if mode != .prepare { mode = .prepare }
        selection = [id]
    }

    // MARK: - Filament slots

    var canAddFilamentSlot: Bool { filamentSlots.count < AppState.maxFilamentSlots }

    /// Appends a filament slot, preferring a library filament of the same material in a colour not yet used.
    func addFilamentSlot() {
        guard canAddFilamentSlot else { return }
        let slots = filamentSlots
        let usedColours = Set(slots.map { $0.colorHex.uppercased() })
        let usedIDs = Set(slots.map(\.id))
        let type = project.settings.filament.type
        let library = ProfileLibrary.filaments
        var profile = library.first { $0.type == type && !usedIDs.contains($0.id) && !usedColours.contains($0.colorHex.uppercased()) }
            ?? library.first { !usedIDs.contains($0.id) && !usedColours.contains($0.colorHex.uppercased()) }
            ?? project.settings.filament
        if usedColours.contains(profile.colorHex.uppercased()),
           let free = AppState.slotPalette.first(where: { !usedColours.contains($0.hex.uppercased()) }) {
            profile.colorHex = free.hex
        }
        edit("Add Filament") { $0.settings.extraFilaments.append(profile) }
    }

    /// Removes an extra slot (1-based index into `filamentSlots`; slot 0 cannot be removed).
    /// Objects on it fall back to the first filament; objects on later slots follow their filament down.
    func removeFilamentSlot(_ slot: Int) {
        guard slot >= 1, slot <= project.settings.extraFilaments.count else { return }
        edit("Remove Filament") { model in
            model.settings.extraFilaments.remove(at: slot - 1)
            for i in model.objects.indices {
                if model.objects[i].extruder == slot {
                    model.objects[i].extruder = 0
                } else if model.objects[i].extruder > slot {
                    model.objects[i].extruder -= 1
                }
            }
        }
    }

    /// Loads a library filament into a slot. Slot 0 is the main filament.
    func selectFilament(id: String, slot: Int) {
        guard slot != 0 else {
            selectFilament(id: id)
            return
        }
        guard let profile = ProfileLibrary.filament(id: id),
              slot >= 1, slot <= project.settings.extraFilaments.count else { return }
        edit("Change Filament") { $0.settings.extraFilaments[slot - 1] = profile }
    }

    func setFilamentColor(_ hex: String, slot: Int) {
        try? setSetting("filament.colorHex", to: .string(hex), filamentSlot: slot)
    }

    // MARK: Slot-aware settings (the Filament tab can edit any slot)

    func settingValue(_ key: String, filamentSlot slot: Int) -> SettingValue? {
        SettingsSchema.value(for: key, in: project.settings, filamentSlot: slot)
    }

    func setSetting(_ key: String, to value: SettingValue, filamentSlot slot: Int) throws {
        var settings = project.settings
        try SettingsSchema.set(key, to: value, in: &settings, filamentSlot: slot)
        guard settings != project.settings else { return }
        let label = SettingsSchema.descriptor(for: key)?.label ?? "Setting"
        edit("Change \(label)") { $0.settings = settings }
    }

    /// The preset an extra slot was loaded from (itself when it is not a library filament).
    private func baselineFilament(slot: Int) -> FilamentProfile? {
        guard slot >= 1, slot <= project.settings.extraFilaments.count else { return nil }
        let current = project.settings.extraFilaments[slot - 1]
        return ProfileLibrary.filament(id: current.id) ?? current
    }

    private func baselineValue(_ key: String, filamentSlot slot: Int) -> SettingValue? {
        guard slot != 0, SettingsSchema.descriptor(for: key)?.category == .filament else {
            return SettingsSchema.value(for: key, in: baselineSettings)
        }
        guard let base = baselineFilament(slot: slot) else { return nil }
        var scratch = project.settings
        scratch.filament = base
        return SettingsSchema.value(for: key, in: scratch)
    }

    func isModified(_ key: String, filamentSlot slot: Int) -> Bool {
        settingValue(key, filamentSlot: slot) != baselineValue(key, filamentSlot: slot)
    }

    func resetSetting(_ key: String, filamentSlot slot: Int) {
        guard let value = baselineValue(key, filamentSlot: slot) else { return }
        try? setSetting(key, to: value, filamentSlot: slot)
    }

    func isFilamentSlotModified(_ slot: Int) -> Bool {
        guard let base = baselineFilament(slot: slot) else { return false }
        return project.settings.extraFilaments[slot - 1] != base
    }

    func resetFilamentSlot(_ slot: Int) {
        guard let base = baselineFilament(slot: slot) else { return }
        edit("Reset Filament Settings") { $0.settings.extraFilaments[slot - 1] = base }
    }

    // MARK: - Calibration

    var isCalibrationActive: Bool { project.settings.process.calibration != .none }

    func turnOffCalibration() {
        try? setSetting("process.calibration", to: .string(CalibrationMode.none.rawValue))
    }

    /// Sets up a calibration print, asking first when that would replace what is on the plate.
    func startCalibration(_ test: CalibrationKit.Test) {
        guard !project.objects.isEmpty else {
            applyCalibration(test)
            return
        }
        let count = project.objects.count
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Replace the plate with the \(CalibrationKit.title(test)) test?"
        alert.informativeText = "This removes the \(count == 1 ? "object" : "\(count) objects") on the plate and changes some print settings. You can undo it with ⌘Z."
        alert.addButton(withTitle: "Replace")
        alert.addButton(withTitle: "Cancel")
        if let window = mainWindow {
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertFirstButtonReturn else { return }
                MainActor.assumeIsolated { self?.applyCalibration(test) }
            }
        } else if alert.runModal() == .alertFirstButtonReturn {
            applyCalibration(test)
        }
    }

    private func applyCalibration(_ test: CalibrationKit.Test) {
        edit("Set Up \(CalibrationKit.title(test))") { model in
            CalibrationKit.apply(test, to: &model)
        }
        selection = []
        if mode != .prepare { mode = .prepare }
        viewport.frameAll(objectsOnly: false, animated: true)
        CalibrationPresenter.shared.notice = CalibrationNotice(test: test)
    }
}

// MARK: - Calibration sheet state

struct CalibrationNotice: Identifiable {
    let test: CalibrationKit.Test
    var id: String { test.rawValue }
}

/// Holds the "what to do next" sheet shown after a calibration print is set up.
@MainActor
final class CalibrationPresenter: ObservableObject {
    static let shared = CalibrationPresenter()
    @Published var notice: CalibrationNotice?
}
