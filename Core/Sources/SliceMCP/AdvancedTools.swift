import Foundation
import simd
import SliceKit
import SliceIO
import SliceProfiles
import SliceEngine

/// Per-object overrides as the tools spell them (snake_case keys, validated like the matching process setting).
enum ObjectProperties {
    struct Field {
        let key: String
        /// Process setting whose type, range and choices this override follows; nil for overrides without one.
        let settingKey: String?
        let get: (ObjectOverrides) -> Any?
        let set: (inout ObjectOverrides, SettingValue?) -> Void
    }

    private static func int(_ v: SettingValue?) -> Int? {
        if case .integer(let i)? = v { return i }
        if case .number(let d)? = v { return Int(d) }
        return nil
    }

    private static func double(_ v: SettingValue?) -> Double? {
        if case .number(let d)? = v { return d }
        if case .integer(let i)? = v { return Double(i) }
        return nil
    }

    private static func bool(_ v: SettingValue?) -> Bool? {
        if case .bool(let b)? = v { return b }
        return nil
    }

    private static func string(_ v: SettingValue?) -> String? {
        if case .string(let s)? = v { return s }
        return nil
    }

    static let fields: [Field] = [
        Field(key: "wall_count", settingKey: "process.wallCount",
              get: { $0.wallCount }, set: { $0.wallCount = int($1) }),
        Field(key: "top_layers", settingKey: "process.topLayers",
              get: { $0.topLayers }, set: { $0.topLayers = int($1) }),
        Field(key: "bottom_layers", settingKey: "process.bottomLayers",
              get: { $0.bottomLayers }, set: { $0.bottomLayers = int($1) }),
        Field(key: "infill_density", settingKey: "process.infillDensity",
              get: { $0.infillDensity.map { JSON.round($0, 2) } }, set: { $0.infillDensity = double($1) }),
        Field(key: "infill_pattern", settingKey: "process.infillPattern",
              get: { $0.infillPattern?.rawValue }, set: { $0.infillPattern = string($1).flatMap(InfillPattern.init(rawValue:)) }),
        Field(key: "seam_position", settingKey: "process.seamPosition",
              get: { $0.seamPosition?.rawValue }, set: { $0.seamPosition = string($1).flatMap(SeamPosition.init(rawValue:)) }),
        Field(key: "fuzzy_skin", settingKey: "process.fuzzySkin",
              get: { $0.fuzzySkin }, set: { $0.fuzzySkin = bool($1) }),
        Field(key: "ironing", settingKey: "process.ironing",
              get: { $0.ironing }, set: { $0.ironing = bool($1) }),
        Field(key: "outer_wall_speed", settingKey: "process.outerWallSpeed",
              get: { $0.outerWallSpeed.map { JSON.round($0, 2) } }, set: { $0.outerWallSpeed = double($1) }),
        Field(key: "inner_wall_speed", settingKey: "process.innerWallSpeed",
              get: { $0.innerWallSpeed.map { JSON.round($0, 2) } }, set: { $0.innerWallSpeed = double($1) }),
        Field(key: "sparse_infill_speed", settingKey: "process.sparseInfillSpeed",
              get: { $0.sparseInfillSpeed.map { JSON.round($0, 2) } }, set: { $0.sparseInfillSpeed = double($1) }),
        Field(key: "flow_multiplier", settingKey: nil,
              get: { $0.flowMultiplier.map { JSON.round($0, 4) } }, set: { $0.flowMultiplier = double($1) }),
    ]

    static let keys = fields.map(\.key)
    /// The only overrides that act inside a modifier volume.
    static let modifierKeys: Set<String> = ["infill_density", "infill_pattern"]
    static let flowRange = 0.5...2.0

    /// Only the overrides that are set, keyed like the `overrides` argument of set_object_properties.
    static func describe(_ o: ObjectOverrides) -> [String: Any] {
        var out: [String: Any] = [:]
        for f in fields {
            if let v = f.get(o) { out[f.key] = v }
        }
        return out
    }

    /// Accepts `wall_count`, `wallCount` and `process.wallCount`.
    static func field(named raw: String) -> Field? {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasPrefix("process.") { name = String(name.dropFirst("process.".count)) }
        var snake = ""
        for ch in name {
            if ch.isUppercase {
                if !snake.isEmpty && snake.last != "_" { snake.append("_") }
                snake.append(contentsOf: ch.lowercased())
            } else if ch == "-" || ch == " " {
                snake.append("_")
            } else {
                snake.append(ch)
            }
        }
        return fields.first { $0.key == snake }
    }

    /// Applies `{key: value | null}` to `overrides`; returns the reason per rejected key.
    static func apply(_ values: [String: Any], to overrides: inout ObjectOverrides,
                      settings: PrintSettings) -> [String: String] {
        var rejected: [String: String] = [:]
        for raw in values.keys.sorted() {
            guard let value = values[raw] else { continue }
            guard let f = field(named: raw) else {
                rejected[raw] = "Unknown override. Valid keys: \(keys.joined(separator: ", "))."
                continue
            }
            if value is NSNull {
                f.set(&overrides, nil)
                continue
            }
            guard let settingKey = f.settingKey, let d = SettingsSchema.descriptor(for: settingKey) else {
                // flow_multiplier has no process setting behind it.
                guard let n = JSON.number(value), n.isFinite else {
                    rejected[raw] = "Invalid value: expected a number."
                    continue
                }
                guard flowRange.contains(n) else {
                    rejected[raw] = "Invalid value: must be between \(flowRange.lowerBound) and \(flowRange.upperBound) (1 = unchanged)."
                    continue
                }
                f.set(&overrides, .number(n))
                continue
            }
            do {
                let v = try Describe.coerce(value, for: d)
                var scratch = settings
                try SettingsSchema.set(settingKey, to: v, in: &scratch)      // range / choice validation
                f.set(&overrides, SettingsSchema.value(for: settingKey, in: scratch) ?? v)
            } catch let e as ToolError {
                rejected[raw] = "Invalid value: \(e.message)."
            } catch {
                rejected[raw] = error.localizedDescription
            }
        }
        return rejected
    }
}

/// Calibration tests as the tools spell them.
enum CalibrationCatalog {
    static func id(_ test: CalibrationKit.Test) -> String {
        switch test {
        case .temperatureTower: return "temperature_tower"
        case .pressureAdvance: return "pressure_advance"
        case .retraction: return "retraction"
        case .maxFlow: return "max_flow"
        case .flowRate: return "flow_rate"
        case .firstLayer: return "first_layer"
        }
    }

    static let ids = CalibrationKit.Test.allCases.map(id)

    static func test(named raw: String) -> CalibrationKit.Test? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
        return CalibrationKit.Test.allCases.first {
            $0.rawValue.lowercased() == key || id($0).replacingOccurrences(of: "_", with: "") == key
                || CalibrationKit.title($0).lowercased().replacingOccurrences(of: " ", with: "") == key
        }
    }

    static func describe(_ test: CalibrationKit.Test) -> [String: Any] {
        let varies: String
        switch test {
        case .temperatureTower: varies = "nozzle temperature, by height"
        case .pressureAdvance: varies = "pressure advance, by height"
        case .retraction: varies = "retraction length, by height"
        case .maxFlow: varies = "volumetric flow (print speed), by height"
        case .flowRate: varies = "flow multiplier, one value per tile"
        case .firstLayer: varies = "nothing; prints a single layer across the bed"
        }
        return [
            "id": id(test),
            "title": CalibrationKit.title(test),
            "summary": CalibrationKit.summary(test),
            "varies": varies,
        ]
    }
}

extension ToolCatalog {
    static func advancedTools() -> [MCPTool] {
        objectPropertyTools() + filamentSlotTools() + calibrationTools() + projectFileTools()
    }

    // MARK: - Object properties

    private static func objectPropertyTools() -> [MCPTool] {
        [
            MCPTool("set_object_properties", title: "Set object role, filament and overrides",
                    description: "Changes what an object is and how it prints. role: model (printed part), modifier (not printed; model volume inside it uses the modifier's infill_density / infill_pattern overrides), support_blocker (no supports inside it) or support_enforcer (always support overhangs inside it). filament_slot: 1-based slot from get_project.filament_slots the object prints with (add slots with set_filament_slots). overrides: per-object settings that replace the process profile for this object — keys wall_count, top_layers, bottom_layers, infill_density, infill_pattern, seam_position, fuzzy_skin, ironing, outer_wall_speed, inner_wall_speed, sparse_infill_speed, flow_multiplier (1 = unchanged); a null value removes that override, clear_overrides=true removes them all first. Also renames (name) and hides / shows (visible) the object. Invalid override keys are listed under rejected; valid ones are still applied. Invalidates the current slice.",
                    schema: Schema.object([
                        "id": Schema.objectRef,
                        "role": Schema.string("What the object is for.", enum: Describe.roleNames),
                        "filament_slot": Schema.integer("1-based filament slot to print the object with.", min: 1, max: 16),
                        "overrides": [
                            "type": "object",
                            "description": "Map of override key → value, or null to remove that override. Keys: \(ObjectProperties.keys.joined(separator: ", ")).",
                            "additionalProperties": true,
                        ] as [String: Any],
                        "clear_overrides": Schema.bool("Remove every existing override before applying overrides.", default: false),
                        "name": Schema.string("New display name."),
                        "visible": Schema.bool("Hidden objects are not sliced."),
                    ], required: ["id"]),
                    idempotent: true) { server, args in
                let ref = try args.requireString("id")
                let role: ObjectRole? = try args.string("role").map { raw in
                    guard let r = Describe.role(named: raw) else {
                        throw ToolError("role must be one of: \(Describe.roleNames.joined(separator: ", ")).")
                    }
                    return r
                }
                let slot = try args.int("filament_slot")
                let overrides = try args.object("overrides")
                let clear = try args.bool("clear_overrides") ?? false
                let visible = try args.bool("visible")
                let name = args.string("name")?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let name, name.isEmpty { throw ToolError("name must not be empty.") }
                if role == nil && slot == nil && overrides == nil && !clear && visible == nil && name == nil {
                    throw ToolError("Nothing to change: pass at least one of role, filament_slot, overrides, clear_overrides, name, visible.")
                }
                let values = JSONBox(overrides ?? [:])
                let box = try await server.host.update { model -> JSONBox in
                    let i = try Describe.resolve(ref, in: model)
                    var o = model.objects[i]
                    if let slot {
                        let count = model.settings.filamentSlots.count
                        guard slot >= 1, slot <= count else {
                            throw ToolError("filament_slot must be between 1 and \(count); the project has \(count) filament slot(s). Add more with set_filament_slots.")
                        }
                        o.extruder = slot - 1
                    }
                    if let role { o.role = role }
                    if let name { o.name = name }
                    if let visible { o.isVisible = visible }
                    if clear { o.overrides = ObjectOverrides() }
                    let rejected = ObjectProperties.apply(values.value, to: &o.overrides, settings: model.settings)
                    if !values.value.isEmpty && rejected.count == values.value.count
                        && role == nil && slot == nil && !clear && visible == nil && name == nil {
                        let why = rejected.keys.sorted().map { "\($0): \(rejected[$0] ?? "")" }.joined(separator: " ")
                        throw ToolError("No override was applied. \(why)")
                    }
                    model.objects[i] = o

                    var notes: [String] = []
                    if o.role == .modifier {
                        let inert = ObjectProperties.describe(o.overrides).keys
                            .filter { !ObjectProperties.modifierKeys.contains($0) }.sorted()
                        if !inert.isEmpty {
                            notes.append("Inside a modifier only infill_density and infill_pattern take effect; ignored here: \(inert.joined(separator: ", ")).")
                        }
                        if o.overrides.infillDensity == nil && o.overrides.infillPattern == nil {
                            notes.append("This modifier changes nothing yet: set overrides.infill_density or overrides.infill_pattern.")
                        }
                    }
                    if !model.objects.contains(where: { $0.role.isPrinted && $0.isVisible }) {
                        notes.append("No visible object has role=model, so there is nothing to print.")
                    }
                    var out: [String: Any] = ["object": Describe.object(o, index: i, model: model)]
                    if !rejected.isEmpty { out["rejected"] = rejected }
                    if !notes.isEmpty { out["notes"] = notes }
                    return JSONBox(out)
                }
                return .json(box.value)
            },
        ]
    }

    // MARK: - Filament slots

    private static func filamentSlotTools() -> [MCPTool] {
        [
            MCPTool("set_filament_slots", title: "Set filament slots",
                    description: "Defines the filaments loaded for a multi-material print. filaments is the complete ordered list of filament preset ids (see list_presets kind=filament): the first is slot 1, the project's main filament; further entries become slots 2, 3, …. A slot that already holds the same preset keeps its tweaked values. Pass a single id to go back to one material. Objects assigned to a slot that no longer exists fall back to slot 1. Assign objects with set_object_properties filament_slot. With more than one slot the slice changes filament with T<n> (or printer.toolChangeGCode) and prints a wipe tower (process.wipeTower, wipeTowerX / Y / Width, purgeVolume). Invalidates the current slice.",
                    schema: Schema.object([
                        "filaments": Schema.stringArray("Filament preset ids, slot 1 first (1 to 16 entries)."),
                    ], required: ["filaments"]),
                    idempotent: true) { server, args in
                guard let refs = try args.strings("filaments"), !refs.isEmpty else {
                    throw ToolError("'filaments' must be a non-empty array of filament preset ids.")
                }
                guard refs.count <= 16 else { throw ToolError("At most 16 filament slots are supported.") }
                var presets: [FilamentProfile] = []
                for ref in refs {
                    guard let f = ProfileLibrary.filaments.first(where: { $0.id == ref })
                        ?? ProfileLibrary.filaments.first(where: { $0.id.caseInsensitiveCompare(ref) == .orderedSame })
                        ?? ProfileLibrary.filaments.first(where: { $0.name.caseInsensitiveCompare(ref) == .orderedSame }) else {
                        throw ToolError("No filament preset '\(ref)'. Available ids: \(ProfileLibrary.filaments.map(\.id).joined(separator: ", ")).")
                    }
                    presets.append(f)
                }
                let wanted = presets
                let box = try await server.host.update { model -> JSONBox in
                    let existing = model.settings.filamentSlots
                    let resolved = wanted.enumerated().map { i, preset in
                        i < existing.count && existing[i].id == preset.id ? existing[i] : preset
                    }
                    model.settings.filament = resolved[0]
                    model.settings.extraFilaments = Array(resolved.dropFirst())
                    var reassigned: [String] = []
                    for i in model.objects.indices where model.objects[i].extruder >= resolved.count || model.objects[i].extruder < 0 {
                        model.objects[i].extruder = 0
                        reassigned.append(model.objects[i].name)
                    }
                    var out: [String: Any] = [
                        "slot_count": resolved.count,
                        "filament_slots": Describe.filamentSlots(model),
                    ]
                    if !reassigned.isEmpty { out["reassigned_to_slot_1"] = reassigned }
                    if resolved.count > 1 {
                        out["note"] = "Assign objects with set_object_properties {id, filament_slot}. The wipe tower is controlled by process.wipeTower and process.wipeTowerX / wipeTowerY."
                    }
                    return JSONBox(out)
                }
                return .json(box.value)
            },
        ]
    }

    // MARK: - Calibration

    private static func calibrationTools() -> [MCPTool] {
        [
            MCPTool("list_calibrations", title: "List calibration tests",
                    description: "Lists the built-in calibration prints that run_calibration can set up (temperature tower, pressure advance, retraction, max flow, flow rate tiles, first layer), with what each varies and how to read the printed result.",
                    readOnly: true) { _, _ in
                .json(["calibrations": CalibrationKit.Test.allCases.map(CalibrationCatalog.describe)])
            },

            MCPTool("run_calibration", title: "Set up a calibration print",
                    description: "REPLACES everything on the bed with a generated calibration model and configures the process for it, keeping the active printer and filament. Tower tests (temperature_tower, pressure_advance, retraction, max_flow) change one parameter every band of height: the result lists each band's Z range and value, and a groove on the model marks every band boundary. flow_rate adds five tiles printed at 90–110 % flow; first_layer adds one-layer squares across the bed. Follow with slice and export_gcode; after printing, read the best band from the returned table and store the value with set_settings (e.g. filament.nozzleTemp, filament.pressureAdvance, printer.retractLength, filament.maxVolumetricSpeed, filament.flowRatio). Choose another process preset afterwards to leave calibration mode.",
                    schema: Schema.object([
                        "test": Schema.string("Which calibration to set up (ids from list_calibrations).", enum: CalibrationCatalog.ids),
                    ], required: ["test"]),
                    destructive: true, idempotent: true) { server, args in
                let raw = try args.requireString("test")
                guard let test = CalibrationCatalog.test(named: raw) else {
                    throw ToolError("Unknown calibration '\(raw)'. Available: \(CalibrationCatalog.ids.joined(separator: ", ")).")
                }
                let box = try await server.host.update { model -> JSONBox in
                    let before = SettingsSchema.allValues(in: model.settings)
                    let removed = model.objects.count
                    CalibrationKit.apply(test, to: &model)
                    let after = SettingsSchema.allValues(in: model.settings)
                    var changed: [String: Any] = [:]
                    for (key, value) in after where before[key] != value {
                        changed[key] = Describe.settingValue(value)
                    }
                    var out = CalibrationCatalog.describe(test)
                    out["removed_object_count"] = removed
                    out["object_count"] = model.objects.count
                    out["objects"] = Describe.objects(model)
                    out["settings_changed"] = changed
                    let height = model.objects.map { Double($0.worldBounds().max.z) }.max() ?? 0
                    if let cal = Describe.calibration(model.settings.process, height: height) {
                        out["calibration"] = cal
                    }
                    if test == .flowRate {
                        out["tiles"] = model.objects.map { o -> [String: Any] in
                            ["name": o.name, "flow_multiplier": JSON.round(o.overrides.flowMultiplier ?? 1, 3)]
                        }
                    }
                    let outside = model.objects.filter { !model.isWithinBuildVolume($0) }.map(\.name)
                    if !outside.isEmpty {
                        out["warning"] = "The test does not fit this printer's build volume: \(outside.joined(separator: ", "))."
                    }
                    out["next"] = "Call slice, then export_gcode."
                    return JSONBox(out)
                }
                return .json(box.value)
            },
        ]
    }
}

extension ToolCatalog {
    // MARK: - Project files

    static func projectFileTools() -> [MCPTool] {
        [
            MCPTool("save_project", title: "Save project",
                    description: "Writes the whole project to a .3mf project file: every object with its placement, role, filament slot, overrides and paint, plus all printer / filament / process settings and filament slots. The file is a standard 3MF, so other slicers can open the models. path is the destination file; a missing extension becomes .3mf and a directory gets a file named after the first object. An existing file is overwritten. Reopen it with open_project.",
                    schema: Schema.object([
                        "path": Schema.string("Destination file or directory (a leading ~ is expanded)."),
                    ], required: ["path"]),
                    idempotent: true) { server, args in
                var url = Describe.expandPath(try args.requireString("path"))
                let model = await server.host.model()
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                    let base = model.objects.first?.name.replacingOccurrences(of: "/", with: "-") ?? "project"
                    url.appendPathComponent(base.isEmpty ? "project" : base)
                }
                if url.pathExtension.isEmpty { url.appendPathExtension(ProjectFile.fileExtension) }
                guard url.pathExtension.lowercased() == ProjectFile.fileExtension else {
                    throw ToolError("Projects are saved as .\(ProjectFile.fileExtension) files; '\(url.lastPathComponent)' has a different extension.")
                }
                let data: Data
                do {
                    data = try ProjectFile.data(for: model)
                } catch {
                    throw ToolError("Could not encode the project: \(error.localizedDescription)")
                }
                do {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: url, options: .atomic)
                } catch {
                    throw ToolError("Could not write \(url.path): \(error.localizedDescription)")
                }
                return .json([
                    "path": url.path,
                    "bytes": data.count,
                    "object_count": model.objects.count,
                    "filament_slot_count": model.settings.filamentSlots.count,
                ])
            },

            MCPTool("open_project", title: "Open project",
                    description: "REPLACES the current project with one read from a .3mf file saved by save_project (or the app): objects, placements, roles, filament slots, overrides, paint and all settings. A plain 3MF from another program has no MacSlice settings, so its models are loaded onto an empty bed and the current settings are kept (use import_model instead to add models without clearing the bed). Returns the same data as get_project. Invalidates the current slice.",
                    schema: Schema.object([
                        "path": Schema.string("Path to the .3mf project file (a leading ~ is expanded)."),
                    ], required: ["path"]),
                    destructive: true, idempotent: true) { server, args in
                let url = Describe.expandPath(try args.requireString("path"))
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                    throw ToolError("No file at \(url.path).")
                }
                guard url.pathExtension.lowercased() == ProjectFile.fileExtension else {
                    throw ToolError("Projects are .\(ProjectFile.fileExtension) files. Use import_model for .\(url.pathExtension.lowercased()) models.")
                }
                let data: Data
                do {
                    data = try Data(contentsOf: url)
                } catch {
                    throw ToolError("Could not read \(url.path): \(error.localizedDescription)")
                }
                let isProject = ProjectFile.isProject(data)
                let current = await server.host.model().settings
                let loaded: ProjectModel
                do {
                    loaded = try ProjectFile.load(data, defaults: current)
                } catch {
                    throw ToolError("Could not open \(url.lastPathComponent): \(error.localizedDescription)")
                }
                _ = try await server.host.update { model -> Int in
                    model = loaded
                    return model.objects.count
                }
                var out = await projectSummary(server)
                out["path"] = url.path
                out["is_macslice_project"] = isProject
                if !isProject {
                    out["note"] = "The file has no MacSlice project data: its models were loaded and the current settings kept."
                }
                return .json(out)
            },
        ]
    }
}
