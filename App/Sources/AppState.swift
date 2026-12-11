import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import simd
import SliceEngine
import SliceIO
import SliceKit
import SliceNet
import SliceProfiles
import SliceRender

struct AlertInfo: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

/// The single source of truth for the main window: document, selection, slice state and the viewport.
@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    // MARK: Document

    @Published private(set) var project: ProjectModel
    @Published var selection: Set<UUID> = [] {
        didSet { if selection != oldValue { syncObjects() } }
    }

    // MARK: Workspace

    @Published var mode: ViewportMode = .prepare {
        didSet { if mode != oldValue { modeDidChange() } }
    }
    @Published var showOverhangs: Bool {
        didSet {
            defaults.set(showOverhangs, forKey: Keys.showOverhangs)
            syncOverhangs()
        }
    }
    @Published var showAdvancedSettings: Bool {
        didSet { defaults.set(showAdvancedSettings, forKey: Keys.showAdvanced) }
    }
    @Published var autoSlice: Bool {
        didSet { defaults.set(autoSlice, forKey: Keys.autoSlice) }
    }
    @Published var switchToPreviewAfterSlicing: Bool {
        didSet { defaults.set(switchToPreviewAfterSlicing, forKey: Keys.switchToPreview) }
    }

    // MARK: Slice state

    @Published private(set) var sliceResult: SliceResult?
    /// True while `sliceResult` still matches the document.
    @Published private(set) var isSliceCurrent = false
    @Published private(set) var isSlicing = false
    @Published private(set) var sliceProgress: Double = 0
    @Published private(set) var sliceStage = ""
    @Published var sliceError: String?
    @Published private(set) var busyMessage: String?

    // MARK: Preview state

    @Published var layerLow = 0 {
        didSet { if layerLow != oldValue { pushLayerRange() } }
    }
    @Published var layerHigh = 0 {
        didSet { if layerHigh != oldValue { pushLayerRange() } }
    }
    @Published var topLayerProgress: Double = 1 {
        didSet { viewport.setTopLayerProgress(Float(topLayerProgress)) }
    }
    @Published var colorMode: ToolpathColorMode = .feature {
        didSet { viewport.setColorMode(colorMode) }
    }
    @Published var visibleFeatures: Set<FeatureType> = AppState.defaultVisibleFeatures {
        didSet { viewport.setVisibleFeatures(visibleFeatures) }
    }
    @Published private(set) var isPlaying = false

    @Published var alert: AlertInfo?

    // MARK: Custom presets (logic in AppState+Presets.swift)

    /// Printers and filaments the user saved. Setting it updates the preset library and saves it.
    @Published var userPresets: UserPresets {
        didSet {
            guard userPresets != oldValue else { return }
            ProfileLibrary.userPresets = userPresets
            UserPresetStore(defaults: defaults).save(userPresets)
        }
    }

    // MARK: Network printing (logic in AppState+Network.swift)

    @Published var printHost: PrintHostConfig {
        didSet { if printHost != oldValue { persistPrintHost() } }
    }

    // MARK: Project file (logic in AppState+Document.swift)

    @Published var document: DocumentState {
        didSet { documentStateDidChange(from: oldValue) }
    }

    // MARK: Paint tools (logic in AppState+Paint.swift)

    @Published var paintTool: PaintTool = .off {
        didSet { if paintTool != oldValue { paintSettingsDidChange(); syncObjects() } }
    }
    @Published var paintMark: MeshPaint.Mark = .enforce {
        didSet { if paintMark != oldValue { paintSettingsDidChange() } }
    }
    /// Brush radius in millimetres.
    @Published var paintBrushRadius: Double = 3 {
        didSet { if paintBrushRadius != oldValue { paintSettingsDidChange() } }
    }
    /// Document as it was when the current brush stroke began (nil between strokes).
    var paintStrokeSnapshot: ProjectModel?

    /// Changes the document mid-gesture without an undo step or a re-slice; finish with `commitTransientEdit`.
    func applyTransientEdit(_ body: (inout ProjectModel) -> Void) {
        body(&project)
        syncObjects()
    }

    /// Ends a run of `applyTransientEdit` calls: one undo step back to `snapshot`, then the usual refresh.
    func commitTransientEdit(from snapshot: ProjectModel, actionName: String) {
        registerUndo(restoring: snapshot, selection: selection, actionName: actionName)
        documentDidChange(objects: true, settings: false)
    }

    // MARK: Collaborators

    let viewport = ViewportController()
    weak var undoManager: UndoManager?
    weak var mainWindow: NSWindow?

    // MARK: Private

    /// Where preferences are read and saved. The app uses the standard domain; tests pass their own.
    let defaults: UserDefaults
    private var documentRevision = 0
    private var currentToken: CancelToken?
    private var autoSliceTask: Task<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var pendingSwitchToPreview = false
    private var sliceWaiters: [CheckedContinuation<SliceResult, Error>] = []
    private struct InteractiveEdit {
        let before: ProjectModel
        let selection: Set<UUID>
        var actionName: String?
    }
    private var interactiveEdit: InteractiveEdit?
    private var dragOrigin: [UUID: Vec3]?
    private var dragSnapshot: ProjectModel?
    private var boundsCache: [UUID: BoundsEntry] = [:]
    private var didHandleLaunchArguments = false

    private struct BoundsEntry {
        let mesh: ObjectIdentifier
        let rotation: SIMD4<Float>
        let scale: Vec3
        /// Bounds with the object's position at the origin.
        let box: BoundingBox
    }

    private enum Keys {
        static let showOverhangs = "ui.showOverhangs"
        static let showAdvanced = "ui.showAdvancedSettings"
        static let autoSlice = "slice.auto"
        static let switchToPreview = "slice.switchToPreview"
    }

    static let defaultVisibleFeatures: Set<FeatureType> = Set(FeatureType.allCases.filter(\.isExtrusion))

    // MARK: Init

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Keys.autoSlice: true,
            Keys.switchToPreview: true,
            Keys.showOverhangs: false,
            Keys.showAdvanced: false,
        ])
        // The custom presets come first: the saved settings may be based on one.
        let savedPresets = UserPresetStore(defaults: defaults).load()
        ProfileLibrary.userPresets = savedPresets
        userPresets = savedPresets
        // Saved as the presets in use plus what was changed in them, so a built-in preset that a
        // new version corrects is picked up here and the user's own changes are kept.
        var settings = SettingsStore(defaults: defaults).load()
        // A calibration sweep belongs to the plate it was set up for, not to the next launch.
        settings.process.calibration = .none
        project = ProjectModel(objects: [], settings: settings)
        printHost = AppState.storedPrintHost(in: defaults)
        document = DocumentState(recents: AppState.storedRecentDocuments(in: defaults))
        showOverhangs = defaults.bool(forKey: Keys.showOverhangs)
        showAdvancedSettings = defaults.bool(forKey: Keys.showAdvanced)
        autoSlice = defaults.bool(forKey: Keys.autoSlice)
        switchToPreviewAfterSlicing = defaults.bool(forKey: Keys.switchToPreview)

        viewport.onSelect = { [weak self] id, extend in
            self?.handleViewportSelect(id, extend: extend)
        }
        viewport.onMoveSelection = { [weak self] delta, finished in
            self?.handleViewportMove(delta: delta, finished: finished)
        }
        viewport.onPaint = { [weak self] event in
            self?.handlePaintEvent(event)
        }
        syncBed()
        syncObjects()
        syncOverhangs()
        viewport.setMode(.prepare)
        viewport.setColorMode(colorMode)
        viewport.setVisibleFeatures(visibleFeatures)
        viewport.frameAll(objectsOnly: false, animated: false)
    }

    // MARK: - Derived

    var selectedObjects: [SceneObject] {
        project.objects.filter { selection.contains($0.id) }
    }

    /// The object whose numbers the transform panel shows.
    var primarySelection: SceneObject? {
        project.objects.first { selection.contains($0.id) }
    }

    var hasPrintableObjects: Bool {
        project.objects.contains { $0.isVisible && $0.role.isPrinted }
    }

    var canExportGCode: Bool {
        sliceResult != nil && isSliceCurrent && !isSlicing
    }

    var layerCount: Int { sliceResult?.layers.count ?? 0 }

    var windowSubtitle: String {
        let s = project.settings
        return "\(s.printer.name) · \(s.filament.name) · \(s.process.name)"
    }

    /// The library versions of the active profiles — used to flag and reset modified values.
    var baselineSettings: PrintSettings {
        let s = project.settings
        return PrintSettings(
            printer: ProfileLibrary.printer(id: s.printer.id) ?? s.printer,
            filament: ProfileLibrary.filament(id: s.filament.id) ?? s.filament,
            process: ProfileLibrary.process(id: s.process.id) ?? s.process)
    }

    func worldBounds(of object: SceneObject) -> BoundingBox {
        let meshID = ObjectIdentifier(object.mesh)
        let entry: BoundsEntry
        if let cached = boundsCache[object.id], cached.mesh == meshID,
           cached.rotation == object.rotation.vector, cached.scale == object.scale {
            entry = cached
        } else {
            var copy = object
            copy.position = .zero
            entry = BoundsEntry(mesh: meshID, rotation: object.rotation.vector, scale: object.scale,
                                box: copy.worldBounds())
            boundsCache[object.id] = entry
        }
        guard !entry.box.isEmpty else { return entry.box }
        return BoundingBox(min: entry.box.min + object.position, max: entry.box.max + object.position)
    }

    func isInsideBuildVolume(_ object: SceneObject) -> Bool {
        // Helper volumes are never printed, so reaching past the build volume is not a problem.
        guard object.role.isPrinted else { return true }
        let b = worldBounds(of: object)
        guard !b.isEmpty else { return true }
        let p = project.settings.printer
        let tol: Float = 0.01
        return b.min.x >= -tol && b.min.y >= -tol && b.min.z >= -tol
            && b.max.x <= Float(p.bedWidth) + tol
            && b.max.y <= Float(p.bedDepth) + tol
            && b.max.z <= Float(p.maxHeight) + tol
    }

    /// The part of the bed the printer cannot print on that the object stands over, if any
    /// (`PrinterProfile.unprintableAreas`). Helper volumes are never printed and never count.
    func unprintableArea(under object: SceneObject) -> BedRect? {
        guard object.role.isPrinted else { return nil }
        let areas = project.settings.printer.unprintableRects
        guard !areas.isEmpty else { return nil }
        return object.firstAreaUnderFootprint(areas, bounds: worldBounds(of: object))
    }

    // MARK: - Document editing

    /// Applies a mutation to the document with undo registration and all downstream refreshes.
    @discardableResult
    func edit<T>(_ actionName: String, _ body: (inout ProjectModel) throws -> T) rethrows -> T {
        let before = project
        let beforeSelection = selection
        var copy = project
        let result = try body(&copy)
        commit(copy, before: before, beforeSelection: beforeSelection, actionName: actionName)
        return result
    }

    private func commit(_ new: ProjectModel, before: ProjectModel, beforeSelection: Set<UUID>, actionName: String) {
        let objectsChanged = !Self.sameObjects(before.objects, new.objects)
        let settingsChanged = before.settings != new.settings
        guard objectsChanged || settingsChanged else { return }
        project = new
        if interactiveEdit != nil {
            // One undo step for the whole scrub, registered when it ends.
            interactiveEdit?.actionName = actionName
        } else {
            registerUndo(restoring: before, selection: beforeSelection, actionName: actionName)
        }
        pruneSelection()
        documentDidChange(objects: objectsChanged, settings: settingsChanged)
        if before.objects.isEmpty && !new.objects.isEmpty {
            viewport.frameAll(objectsOnly: false, animated: true)
        }
    }

    /// Starts a run of edits that should undo as one step, such as scrubbing a value pill.
    func beginInteractiveEdit() {
        guard interactiveEdit == nil else { return }
        interactiveEdit = InteractiveEdit(before: project, selection: selection)
    }

    /// Ends the run started by `beginInteractiveEdit`, registering a single undo step if anything changed.
    func endInteractiveEdit() {
        guard let run = interactiveEdit else { return }
        interactiveEdit = nil
        guard let name = run.actionName else { return }
        registerUndo(restoring: run.before, selection: run.selection, actionName: name)
    }

    private static func sameObjects(_ a: [SceneObject], _ b: [SceneObject]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            if x.id != y.id || x.mesh !== y.mesh || x.position != y.position
                || x.rotation.vector != y.rotation.vector || x.scale != y.scale
                || x.isVisible != y.isVisible || x.name != y.name || x.colorHex != y.colorHex
                || x.role != y.role || x.extruder != y.extruder || x.overrides != y.overrides || x.paint != y.paint {
                return false
            }
        }
        return true
    }

    private func registerUndo(restoring snapshot: ProjectModel, selection oldSelection: Set<UUID>, actionName: String) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                let current = target.project
                let currentSelection = target.selection
                target.project = snapshot
                target.registerUndo(restoring: current, selection: currentSelection, actionName: actionName)
                target.selection = oldSelection
                target.pruneSelection()
                target.documentDidChange(objects: true, settings: current.settings != snapshot.settings)
            }
        }
        undoManager.setActionName(actionName)
    }

    private func pruneSelection() {
        let ids = Set(project.objects.map(\.id))
        let pruned = selection.intersection(ids)
        if pruned != selection { selection = pruned }
        boundsCache = boundsCache.filter { ids.contains($0.key) }
    }

    private func documentDidChange(objects: Bool, settings: Bool) {
        documentRevision &+= 1
        noteDocumentEdited()
        isSliceCurrent = false
        stopPlayback()
        if settings {
            syncBed()
            syncOverhangs()
            persistSettings()
        }
        syncObjects()

        guard hasPrintableObjects else {
            cancelSlice()
            clearSliceResult()
            return
        }
        if isSlicing {
            scheduleSlice()
        } else if autoSlice && (mode == .preview || (settings && sliceResult != nil)) {
            scheduleSlice()
        }
    }

    /// Replaces the whole document (New / Open). Clears the undo history; not undoable.
    func replaceProject(with new: ProjectModel) {
        cancelSlice()
        clearSliceResult()
        undoManager?.removeAllActions()
        dragOrigin = nil
        dragSnapshot = nil
        if mode != .prepare { mode = .prepare }
        project = new
        selection = []
        pruneSelection()
        documentDidChange(objects: true, settings: true)
        viewport.frameAll(objectsOnly: false, animated: true)
    }

    /// Shows or clears the progress banner for work done outside this file.
    func setBusyMessage(_ message: String?) {
        busyMessage = message
    }

    private func persistSettings() {
        SettingsStore(defaults: defaults).save(project.settings)
    }

    // MARK: - Viewport sync

    private func syncBed() {
        let p = project.settings.printer
        viewport.setBed(BedConfig(width: Float(p.bedWidth), depth: Float(p.bedDepth), height: Float(p.maxHeight),
                                  isCircular: p.bedShape == .circular, unprintable: p.unprintableRects))
    }

    private func syncOverhangs() {
        viewport.setOverhangHighlight(enabled: showOverhangs,
                                      angle: Float(project.settings.process.supportOverhangAngle))
    }

    private func syncObjects() {
        let filament = HexColor.linear(project.settings.filament.colorHex)
        // While painting, models go neutral so the paint colours read clearly on any filament colour.
        let painting = isPaintActive
        let neutral = HexColor.linear("#C9CBD1")
        let objects = project.objects.filter(\.isVisible).map { o in
            RenderObject(id: o.id, mesh: o.mesh, transform: o.transform,
                         color: painting && o.role == .model ? neutral
                             : HexColor.linear(displayColorHex(for: o), fallback: filament),
                         isSelected: selection.contains(o.id),
                         // Helper volumes are not printed, so they may reach outside the build volume.
                         // An object standing on a part of the bed that cannot be printed on is flagged the same way.
                         isOutOfBounds: o.role.isPrinted && (!isInsideBuildVolume(o) || unprintableArea(under: o) != nil),
                         role: o.role, paint: o.paint)
        }
        viewport.setToolColors(project.settings.filamentSlots.map { HexColor.linear($0.colorHex) })
        viewport.setObjects(objects)
    }

    private func pushLayerRange() {
        guard layerCount > 0 else { return }
        let top = layerCount - 1
        let lo = min(max(0, min(layerLow, layerHigh)), top)
        let hi = min(max(0, max(layerLow, layerHigh)), top)
        viewport.setLayerRange(lo...hi)
    }

    private func modeDidChange() {
        viewport.setMode(mode)
        if paintTool != .off { syncObjects() }
        stopPlayback()
        if mode == .preview && !isSliceCurrent && !isSlicing && hasPrintableObjects {
            startSlice(switchToPreview: false)
        }
    }

    private func handleViewportSelect(_ id: UUID?, extend: Bool) {
        guard let id else {
            if !extend { selection = [] }
            return
        }
        if extend {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        } else {
            selection = [id]
        }
    }

    private func handleViewportMove(delta: Vec3, finished: Bool) {
        if dragOrigin == nil {
            dragOrigin = Dictionary(uniqueKeysWithValues: selectedObjects.map { ($0.id, $0.position) })
            dragSnapshot = project
        }
        guard let origin = dragOrigin, !origin.isEmpty else {
            if finished {
                dragOrigin = nil
                dragSnapshot = nil
            }
            return
        }
        var objects = project.objects
        for i in objects.indices {
            if let p = origin[objects[i].id] {
                objects[i].position = Vec3(p.x + delta.x, p.y + delta.y, p.z)
            }
        }
        project.objects = objects
        syncObjects()
        if finished {
            let snapshot = dragSnapshot
            dragOrigin = nil
            dragSnapshot = nil
            if let snapshot, !Self.sameObjects(snapshot.objects, project.objects) {
                registerUndo(restoring: snapshot, selection: selection, actionName: "Move")
                documentDidChange(objects: true, settings: false)
            }
        }
    }

    // MARK: - Object commands

    func selectAll() {
        selection = Set(project.objects.map(\.id))
    }

    func deleteSelection() {
        let ids = selection
        guard !ids.isEmpty else { return }
        edit(ids.count == 1 ? "Delete Object" : "Delete Objects") { model in
            for id in ids { model.removeObject(id) }
        }
    }

    func delete(_ id: UUID) {
        edit("Delete Object") { $0.removeObject(id) }
    }

    func duplicateSelection() {
        let ids = project.objects.map(\.id).filter { selection.contains($0) }
        guard !ids.isEmpty else { return }
        let copies = edit("Duplicate") { model in
            ids.compactMap { model.duplicateObject($0) }
        }
        if !copies.isEmpty { selection = Set(copies) }
    }

    func duplicate(_ id: UUID) {
        let copy = edit("Duplicate") { $0.duplicateObject(id) }
        if let copy { selection = [copy] }
    }

    func arrange() {
        guard !project.objects.isEmpty else { return }
        let fits = edit("Arrange") { $0.arrangeAll() }
        if !fits {
            alert = AlertInfo(title: "Not everything fits",
                              message: "Some objects could not be placed inside the build plate. Remove or scale objects, or choose a larger printer.")
        }
    }

    /// Orients the given objects (default: the selection, or the only object) onto their best face.
    func layFlat(ids explicit: [UUID]? = nil) {
        var ids = explicit ?? project.objects.map(\.id).filter { selection.contains($0) }
        if ids.isEmpty, project.objects.count == 1, let only = project.objects.first { ids = [only.id] }
        let targets = project.objects.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return }
        busyMessage = "Finding the best orientation…"
        Task {
            var rotations: [UUID: simd_quatf] = [:]
            for object in targets {
                let mesh = object.mesh
                let current = object.rotation
                let rotation = await Task.detached(priority: .userInitiated) {
                    MeshAnalysis.layFlatRotation(for: mesh, current: current)
                }.value
                rotations[object.id] = rotation
            }
            busyMessage = nil
            edit("Lay Flat") { model in
                for i in model.objects.indices {
                    if let r = rotations[model.objects[i].id] {
                        model.objects[i].rotation = r
                        model.objects[i].dropToBed()
                    }
                }
            }
        }
    }

    func dropToBed(ids explicit: [UUID]? = nil) {
        let ids = Set(explicit ?? Array(selection))
        edit("Drop to Bed") { model in
            for i in model.objects.indices where ids.contains(model.objects[i].id) {
                model.objects[i].dropToBed()
            }
        }
    }

    func centerOnBed(ids explicit: [UUID]? = nil) {
        let ids = Set(explicit ?? Array(selection))
        let printer = project.settings.printer
        let cx = Float(printer.bedWidth) / 2, cy = Float(printer.bedDepth) / 2
        edit("Centre on Bed") { model in
            var box = BoundingBox.empty
            for o in model.objects where ids.contains(o.id) { box = box.union(o.worldBounds()) }
            guard !box.isEmpty else { return }
            let shift = Vec3(cx - box.center.x, cy - box.center.y, 0)
            for i in model.objects.indices where ids.contains(model.objects[i].id) {
                model.objects[i].position += shift
            }
        }
    }

    func resetTransform(ids explicit: [UUID]? = nil) {
        let ids = Set(explicit ?? Array(selection))
        edit("Reset Transform") { model in
            for i in model.objects.indices where ids.contains(model.objects[i].id) {
                model.objects[i].rotation = .identity
                model.objects[i].scale = Vec3(repeating: 1)
                model.objects[i].dropToBed()
            }
        }
    }

    /// Mirrors along a world axis (0 = X, 1 = Y, 2 = Z) by baking the flip into the mesh so scale stays positive.
    func mirrorSelection(axis: Int) {
        let ids = selection
        guard !ids.isEmpty, (0..<3).contains(axis) else { return }
        edit("Mirror") { model in
            for i in model.objects.indices where ids.contains(model.objects[i].id) {
                var flip = Vec3(repeating: 1)
                flip[axis] = -1
                var object = model.objects[i]
                object.mesh = object.mesh.transformed(by: simd_float4x4(scale: flip))
                // Conjugating the rotation by the reflection keeps the object in place: M·R·S = (M·R·M)·S·M.
                var v = object.rotation.vector
                for k in 0..<3 where k != axis { v[k] = -v[k] }
                object.rotation = simd_quatf(vector: v)
                model.objects[i] = object
            }
        }
    }

    func setVisible(_ id: UUID, _ visible: Bool) {
        edit(visible ? "Show Object" : "Hide Object") { model in
            if let i = model.index(of: id) { model.objects[i].isVisible = visible }
        }
    }

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        edit("Rename") { model in
            if let i = model.index(of: id) { model.objects[i].name = trimmed }
        }
    }

    // MARK: Transform panel

    /// Moves the selection so the primary object's position component equals `value`.
    func setPosition(axis: Int, to value: Float) {
        guard let primary = primarySelection else { return }
        let delta = value - primary.position[axis]
        guard abs(delta) > 1e-6 else { return }
        let ids = selection
        edit("Move") { model in
            for i in model.objects.indices where ids.contains(model.objects[i].id) {
                model.objects[i].position[axis] += delta
            }
        }
    }

    func setRotation(axis: Int, to degrees: Float) {
        guard let primary = primarySelection else { return }
        var euler = primary.eulerDegrees
        euler[axis] = degrees
        let ids = selection
        edit("Rotate") { model in
            for i in model.objects.indices where ids.contains(model.objects[i].id) {
                model.objects[i].eulerDegrees = euler
                model.objects[i].dropToBed()
            }
        }
    }

    func rotateSelection(axis: Int, by degrees: Float) {
        let ids = selection
        var axisVector = Vec3.zero
        axisVector[axis] = 1
        let q = simd_quatf(angle: degrees * .pi / 180, axis: axisVector)
        edit("Rotate") { model in
            for i in model.objects.indices where ids.contains(model.objects[i].id) {
                model.objects[i].rotation = simd_normalize(q * model.objects[i].rotation)
                model.objects[i].dropToBed()
            }
        }
    }

    /// `factor` is 1.0 for 100 %. With `uniform`, all axes get the same relative change.
    func setScale(axis: Int, to factor: Float, uniform: Bool) {
        guard let primary = primarySelection, factor > 0.0001 else { return }
        let old = primary.scale[axis]
        guard old > 0 else { return }
        let ratio = factor / old
        let ids = selection
        edit("Scale") { model in
            for i in model.objects.indices where ids.contains(model.objects[i].id) {
                if uniform {
                    model.objects[i].scale *= ratio
                } else {
                    model.objects[i].scale[axis] *= ratio
                }
                model.objects[i].dropToBed()
            }
        }
    }

    /// Sets the world-space size along an axis (mm) by scaling.
    func setSize(axis: Int, to millimetres: Float, uniform: Bool) {
        guard let primary = primarySelection, millimetres > 0.001 else { return }
        let current = worldBounds(of: primary).size[axis]
        guard current > 0.0001 else { return }
        setScale(axis: axis, to: primary.scale[axis] * millimetres / current, uniform: uniform)
    }

    // MARK: - Settings

    func settingValue(_ key: String) -> SettingValue? {
        SettingsSchema.value(for: key, in: project.settings)
    }

    func setSetting(_ key: String, to value: SettingValue) throws {
        var settings = project.settings
        try SettingsSchema.set(key, to: value, in: &settings)
        guard settings != project.settings else { return }
        let label = SettingsSchema.descriptor(for: key)?.label ?? "Setting"
        edit("Change \(label)") { $0.settings = settings }
    }

    func resetSetting(_ key: String) {
        guard let value = SettingsSchema.value(for: key, in: baselineSettings) else { return }
        try? setSetting(key, to: value)
    }

    func isModified(_ key: String) -> Bool {
        SettingsSchema.value(for: key, in: project.settings) != SettingsSchema.value(for: key, in: baselineSettings)
    }

    func selectPrinter(id: String) {
        guard let profile = ProfileLibrary.printer(id: id) else { return }
        edit("Change Printer") { $0.settings.printer = profile }
        viewport.frameAll(objectsOnly: false, animated: true)
    }

    func selectFilament(id: String) {
        guard let profile = ProfileLibrary.filament(id: id) else { return }
        edit("Change Filament") { $0.settings.filament = profile }
    }

    func selectProcess(id: String) {
        guard let profile = ProfileLibrary.process(id: id) else { return }
        edit("Change Process") { $0.settings.process = profile }
    }

    func resetProfile(_ category: SettingCategory) {
        let base = baselineSettings
        edit("Reset \(category.rawValue.capitalized) Settings") { model in
            switch category {
            case .printer: model.settings.printer = base.printer
            case .filament: model.settings.filament = base.filament
            case .process: model.settings.process = base.process
            }
        }
    }

    func resetAllSettings() {
        edit("Reset All Settings") { model in
            model.settings = ProfileLibrary.defaultSettings
            // The extra filament slots are gone, so everything prints from slot 1 again.
            for i in model.objects.indices { model.objects[i].extruder = 0 }
        }
        viewport.frameAll(objectsOnly: false, animated: true)
    }

    // MARK: - Import / export

    static var importContentTypes: [UTType] {
        MeshIO.supportedExtensions.compactMap { UTType(filenameExtension: $0) }
    }

    func presentImportPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import Models"
        panel.prompt = "Import"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = Self.importContentTypes
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in self?.importFiles(urls) }
        }
        if let window = mainWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    func importFiles(_ urls: [URL]) {
        let supported = urls.filter { MeshIO.supportedExtensions.contains($0.pathExtension.lowercased()) }
        guard !supported.isEmpty else {
            if !urls.isEmpty {
                alert = AlertInfo(title: "Unsupported file",
                                  message: "MacSlice can import STL, OBJ and 3MF models.")
            }
            return
        }
        busyMessage = supported.count == 1 ? "Importing \(supported[0].lastPathComponent)…" : "Importing \(supported.count) files…"
        Task {
            var meshes: [Mesh] = []
            var failures: [String] = []
            for url in supported {
                let outcome = await Task.detached(priority: .userInitiated) {
                    Result { try MeshIO.load(url: url) }
                }.value
                switch outcome {
                case .success(let loaded):
                    meshes.append(contentsOf: loaded)
                    NSDocumentController.shared.noteNewRecentDocumentURL(url)
                case .failure(let error):
                    failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
            busyMessage = nil
            if !meshes.isEmpty { addMeshes(meshes, actionName: "Import") }
            if !failures.isEmpty {
                alert = AlertInfo(title: failures.count == 1 ? "Could not import the file" : "Some files could not be imported",
                                  message: failures.joined(separator: "\n"))
            }
        }
    }

    func addMeshes(_ meshes: [Mesh], actionName: String) {
        guard !meshes.isEmpty else { return }
        let ids = edit(actionName) { model in
            meshes.map { model.addMesh($0, name: $0.name.isEmpty ? nil : $0.name) }
        }
        if mode != .prepare { mode = .prepare }
        selection = Set(ids)
    }

    func addPrimitive(_ info: PrimitiveInfo) {
        busyMessage = "Adding \(info.name)…"
        Task {
            let make = info.make
            let mesh = await Task.detached(priority: .userInitiated) { make() }.value
            busyMessage = nil
            addMeshes([mesh.name.isEmpty ? mesh.renamed(info.name) : mesh], actionName: "Add \(info.name)")
        }
    }

    func exportSTL(ids explicit: [UUID]? = nil) {
        let ids = explicit ?? Array(selection)
        let objects = ids.isEmpty ? project.objects : project.objects.filter { ids.contains($0.id) }
        guard !objects.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "Export STL"
        panel.allowedContentTypes = [UTType(filenameExtension: "stl") ?? .data]
        panel.nameFieldStringValue = Fmt.sanitizedFileName(objects.count == 1 ? objects[0].name : "MacSlice_plate") + ".stl"
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                guard let self else { return }
                self.busyMessage = "Exporting STL…"
                let outcome = await Task.detached(priority: .userInitiated) {
                    Result { try MeshIO.stlData(for: objects.map { $0.worldMesh() }).write(to: url, options: .atomic) }
                }.value
                self.busyMessage = nil
                if case .failure(let error) = outcome {
                    self.alert = AlertInfo(title: "Could not export STL", message: error.localizedDescription)
                }
            }
        }
        if let window = mainWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    var suggestedGCodeName: String {
        let s = project.settings
        let base = project.objects.first(where: \.isVisible)?.name ?? "print"
        var parts = [Fmt.sanitizedFileName(base), "\(Fmt.number(s.process.layerHeight, decimals: 2))mm", s.filament.type]
        if let result = sliceResult { parts.append(Fmt.compactDuration(result.stats.totalTime)) }
        return parts.joined(separator: "_") + ".gcode"
    }

    func exportGCode() {
        guard canExportGCode, let result = sliceResult else { return }
        let panel = NSSavePanel()
        panel.title = "Export G-code"
        panel.allowedContentTypes = [UTType(filenameExtension: "gcode") ?? .plainText]
        panel.nameFieldStringValue = suggestedGCodeName
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                guard let self else { return }
                self.busyMessage = "Writing G-code…"
                let outcome = await Task.detached(priority: .userInitiated) {
                    Result { try GCodeWriter.gcode(for: result).write(to: url, atomically: true, encoding: .utf8) }
                }.value
                self.busyMessage = nil
                if case .failure(let error) = outcome {
                    self.alert = AlertInfo(title: "Could not export G-code", message: error.localizedDescription)
                }
            }
        }
        if let window = mainWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    // MARK: - Slicing

    /// User-initiated slice.
    func sliceNow() {
        guard hasPrintableObjects else {
            alert = AlertInfo(title: "Nothing to slice", message: "Add a model to the build plate first.")
            return
        }
        startSlice(switchToPreview: switchToPreviewAfterSlicing)
    }

    /// Used by the MCP host: returns the current result or waits for a fresh slice.
    func sliceAndWait() async throws -> SliceResult {
        if isSliceCurrent, !isSlicing, let result = sliceResult { return result }
        return try await withCheckedThrowingContinuation { continuation in
            sliceWaiters.append(continuation)
            if !isSlicing { startSlice(switchToPreview: switchToPreviewAfterSlicing) }
        }
    }

    func cancelSlice() {
        autoSliceTask?.cancel()
        autoSliceTask = nil
        currentToken?.cancel()
        currentToken = nil
        pendingSwitchToPreview = false
        if isSlicing { isSlicing = false }
        resumeWaiters(.failure(SliceError.cancelled))
    }

    private func scheduleSlice() {
        autoSliceTask?.cancel()
        autoSliceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.startSlice(switchToPreview: false)
        }
    }

    private func startSlice(switchToPreview: Bool) {
        autoSliceTask?.cancel()
        autoSliceTask = nil
        currentToken?.cancel()
        currentToken = nil

        let objects = project.objects.filter(\.isVisible)
        guard !objects.isEmpty else {
            isSlicing = false
            resumeWaiters(.failure(SliceError.noObjects))
            return
        }
        let token = CancelToken()
        currentToken = token
        let revision = documentRevision
        let settings = project.settings
        pendingSwitchToPreview = pendingSwitchToPreview || switchToPreview
        isSlicing = true
        sliceProgress = 0
        sliceStage = "Preparing"
        sliceError = nil
        let throttle = ProgressThrottle()

        // AppState lives for the whole process, so strong captures are fine here.
        let report: @Sendable (SliceProgress) -> Void = { p in
            guard throttle.shouldEmit() else { return }
            Task { @MainActor in self.sliceProgressed(p, token: token) }
        }
        Task.detached(priority: .userInitiated) {
            let outcome: Result<SliceResult, Error>
            do {
                let result = try SliceEngine.slice(objects: objects, settings: settings, progress: report,
                                                   isCancelled: { token.isCancelled })
                outcome = .success(result)
            } catch {
                outcome = .failure(error)
            }
            await self.sliceFinished(outcome, revision: revision, token: token)
        }
    }

    private func sliceProgressed(_ p: SliceProgress, token: CancelToken) {
        guard token === currentToken else { return }
        sliceProgress = min(1, max(0, p.fraction))
        sliceStage = p.stage
    }

    private func sliceFinished(_ outcome: Result<SliceResult, Error>, revision: Int, token: CancelToken) {
        guard token === currentToken else { return } // superseded or cancelled
        currentToken = nil
        switch outcome {
        case .success(let result):
            guard revision == documentRevision else {
                startSlice(switchToPreview: false)
                return
            }
            isSlicing = false
            apply(result)
            resumeWaiters(.success(result))
        case .failure(let error):
            isSlicing = false
            pendingSwitchToPreview = false
            if case SliceError.cancelled = error {
                // Silent: the user asked for it.
            } else {
                sliceError = error.localizedDescription
            }
            resumeWaiters(.failure(error))
        }
    }

    private func apply(_ result: SliceResult) {
        let oldCount = layerCount
        let wasFullRange = oldCount == 0 || (layerLow == 0 && layerHigh >= oldCount - 1)
        let wasAtTop = oldCount == 0 || layerHigh >= oldCount - 1
        sliceResult = result
        isSliceCurrent = true
        sliceError = nil
        viewport.setToolpath(result)
        let top = max(0, result.layers.count - 1)
        layerLow = wasFullRange ? 0 : min(layerLow, top)
        layerHigh = wasAtTop ? top : min(layerHigh, top)
        topLayerProgress = 1
        pushLayerRange()
        if pendingSwitchToPreview {
            pendingSwitchToPreview = false
            if mode != .preview { mode = .preview }
        }
    }

    private func clearSliceResult() {
        guard sliceResult != nil else { return }
        sliceResult = nil
        isSliceCurrent = false
        viewport.setToolpath(nil)
        layerLow = 0
        layerHigh = 0
    }

    private func resumeWaiters(_ outcome: Result<SliceResult, Error>) {
        guard !sliceWaiters.isEmpty else { return }
        let waiters = sliceWaiters
        sliceWaiters.removeAll()
        for w in waiters { w.resume(with: outcome) }
    }

    // MARK: - Preview navigation

    func stepTopLayer(by delta: Int) {
        guard layerCount > 0 else { return }
        let top = layerCount - 1
        let newHigh = min(top, max(0, layerHigh + delta))
        if newHigh < layerLow { layerLow = newHigh }
        layerHigh = newHigh
    }

    func showAllLayers() {
        guard layerCount > 0 else { return }
        layerLow = 0
        layerHigh = layerCount - 1
        topLayerProgress = 1
    }

    func togglePlayback() {
        if isPlaying {
            stopPlayback()
            return
        }
        guard layerCount > 0, mode == .preview else { return }
        if topLayerProgress >= 1 {
            if layerHigh >= layerCount - 1 { layerHigh = layerLow }
            topLayerProgress = 0
        }
        isPlaying = true
        playbackTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 16_000_000)
                guard let self, !Task.isCancelled, self.isPlaying else { return }
                var p = self.topLayerProgress + 0.02
                if p >= 1 {
                    if self.layerHigh >= self.layerCount - 1 {
                        self.topLayerProgress = 1
                        self.isPlaying = false
                        return
                    }
                    self.layerHigh += 1
                    p = 0
                }
                self.topLayerProgress = p
            }
        }
    }

    private func stopPlayback() {
        playbackTask?.cancel()
        playbackTask = nil
        if isPlaying { isPlaying = false }
    }

    func toggleFeature(_ feature: FeatureType) {
        if visibleFeatures.contains(feature) {
            visibleFeatures.remove(feature)
        } else {
            visibleFeatures.insert(feature)
        }
    }

    // MARK: - MCP bridge

    func applyExternalUpdate<T>(_ body: (inout ProjectModel) throws -> T) throws -> T {
        try edit("AI Edit", body)
    }

    func renderSnapshot(width: Int, height: Int, preview: Bool) -> Data? {
        let wanted: ViewportMode = (preview && sliceResult != nil) ? .preview : .prepare
        guard wanted != mode else { return viewport.snapshotPNG(width: width, height: height) }
        viewport.setMode(wanted)
        let data = viewport.snapshotPNG(width: width, height: height)
        viewport.setMode(mode)
        return data
    }

    // MARK: - Launch

    func handleLaunchArguments() {
        guard !didHandleLaunchArguments else { return }
        didHandleLaunchArguments = true
        let args = ProcessInfo.processInfo.arguments
        let wantsSlice = args.contains("--autoslice")
        guard args.contains("--demo") else {
            if wantsSlice && hasPrintableObjects { sliceNow() }
            return
        }
        let preferred = ["calibration-cube", "twisted-vase", "cube"]
        let mesh = preferred.lazy.compactMap { Primitives.make(id: $0) }.first ?? Primitives.catalog.first?.make()
        guard let mesh else { return }
        addMeshes([mesh.name.isEmpty ? mesh.renamed("Demo") : mesh], actionName: "Add Demo")
        if wantsSlice { sliceNow() }
    }
}
