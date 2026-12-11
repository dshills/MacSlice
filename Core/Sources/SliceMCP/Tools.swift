import Foundation
import simd
import SliceKit
import SliceIO
import SliceProfiles
import SliceEngine

enum ToolCatalog {
    static func all() -> [MCPTool] {
        projectTools() + presetTools() + settingTools() + objectTools() + sliceTools() + advancedTools()
    }

    static func projectSummary(_ server: MCPServer) async -> [String: Any] {
        let model = await server.host.model()
        let last = await server.host.lastSliceResult()
        let p = model.settings.printer
        var out: [String: Any] = [
            "printer": Describe.printer(p),
            "filament": Describe.filament(model.settings.filament),
            "process": Describe.process(model.settings.process),
            "bed_mm": ["width": JSON.round(p.bedWidth), "depth": JSON.round(p.bedDepth), "max_height": JSON.round(p.maxHeight)],
            "object_count": model.objects.count,
            "objects": Describe.objects(model),
            "filament_slots": Describe.filamentSlots(model),
        ]
        let tallest = model.objects.filter { $0.role.isPrinted }.map { Double($0.worldBounds().max.z) }.max() ?? 0
        if let cal = Describe.calibration(model.settings.process, height: tallest) { out["calibration"] = cal }
        if let last {
            var s = Describe.stats(last, detailed: false)
            s["is_current"] = true
            s["warnings"] = last.warnings
            out["slice"] = s
        } else {
            out["slice"] = ["is_current": false, "hint": "No up-to-date slice. Call slice."]
        }
        return out
    }

    static func gcode(_ server: MCPServer, _ result: SliceResult) -> (text: String, lines: [Substring]) {
        server.gcode(for: result) { GCodeWriter.gcode(for: $0) }
    }

    // MARK: - Project

    private static func projectTools() -> [MCPTool] {
        [
            MCPTool("get_project", title: "Get project",
                    description: "Returns the current MacSlice project: every object on the bed (id, name, role, filament_slot, per-object overrides, size, position, rotation, scale, whether it fits the build volume, and on printers that have them whether it stands on an unprintable area of the plate), the active printer (bed size and unprintable_areas_mm, rectangles [x, y, width, depth] from the front-left corner that nothing may be printed on), filament and process presets, the filament slots of a multi-material print, the calibration sweep if one is set up, the bed size, and headline statistics of the current slice if one is up to date. Call this first to orient yourself.",
                    readOnly: true) { server, _ in
                .json(await projectSummary(server))
            },
        ]
    }

    // MARK: - Presets

    private static func presetTools() -> [MCPTool] {
        let kinds = ["printer", "filament", "process"]
        return [
            MCPTool("list_presets", title: "List presets",
                    description: "Lists the presets: the built-in ones and any the user saved in the app (custom=true). kind=printer lists machines (bed size, nozzle, firmware flavor), kind=filament lists materials (temperatures, flow limit), kind=process lists print-quality presets (layer height, walls, infill). Omit kind to list all three. The active preset of each kind is marked with active=true; filaments also carry slots, the 1-based filament slots that hold them, and the loaded slots are returned under filament_slots.",
                    schema: Schema.object(["kind": Schema.string("Which preset family to list. Omit for all.", enum: kinds)]),
                    readOnly: true) { server, args in
                let kind = args.string("kind")
                if let kind, !kinds.contains(kind) {
                    throw ToolError("kind must be one of: printer, filament, process.")
                }
                let s = await server.host.model().settings
                var out: [String: Any] = [:]
                if kind == nil || kind == "printer" {
                    out["printers"] = ProfileLibrary.allPrinters.map { p -> [String: Any] in
                        var d = Describe.printer(p); d["active"] = p.id == s.printer.id
                        if ProfileLibrary.isCustomPrinter(id: p.id) { d["custom"] = true }
                        return d
                    }
                }
                if kind == nil || kind == "filament" {
                    let loaded = s.filamentSlots
                    out["filaments"] = ProfileLibrary.allFilaments.map { f -> [String: Any] in
                        var d = Describe.filament(f)
                        d["active"] = f.id == s.filament.id
                        if ProfileLibrary.isCustomFilament(id: f.id) { d["custom"] = true }
                        let slots = loaded.indices.filter { loaded[$0].id == f.id }.map { $0 + 1 }
                        if !slots.isEmpty { d["slots"] = slots }
                        return d
                    }
                    out["filament_slots"] = loaded.enumerated().map { i, f -> [String: Any] in
                        ["slot": i + 1, "id": f.id, "name": f.name, "type": f.type, "color": f.colorHex]
                    }
                }
                if kind == nil || kind == "process" {
                    out["processes"] = ProfileLibrary.allProcesses.map { p -> [String: Any] in
                        var d = Describe.process(p); d["active"] = p.id == s.process.id
                        if ProfileLibrary.isCustomProcess(id: p.id) { d["custom"] = true }
                        return d
                    }
                }
                return .json(out)
            },

            MCPTool("select_preset", title: "Select preset",
                    description: "Makes a preset active (built-in or custom), replacing ALL settings of that kind (printer, filament or process) with the preset's values — any manual tweaks of that kind are lost. Use list_presets to find ids. For kind=filament, slot picks the 1-based filament slot to load (default 1, the main filament; the next free number adds a slot). Invalidates the current slice.",
                    schema: Schema.object([
                        "kind": Schema.string("Preset family.", enum: kinds),
                        "id": Schema.string("Preset id from list_presets (the preset name is also accepted)."),
                        "slot": Schema.integer("kind=filament only: 1-based filament slot to load the preset into.", min: 1, max: 16, default: 1),
                    ], required: ["kind", "id"]),
                    idempotent: true) { server, args in
                let kind = try args.requireString("kind")
                let ref = try args.requireString("id")
                let slot = try args.int("slot") ?? 1
                if slot != 1 && kind != "filament" { throw ToolError("slot only applies to kind=filament.") }
                guard (1...16).contains(slot) else { throw ToolError("slot must be between 1 and 16.") }
                func pick<T>(_ items: [T], id: (T) -> String, name: (T) -> String) throws -> T {
                    if let m = items.first(where: { id($0) == ref })
                        ?? items.first(where: { id($0).caseInsensitiveCompare(ref) == .orderedSame })
                        ?? items.first(where: { name($0).caseInsensitiveCompare(ref) == .orderedSame }) {
                        return m
                    }
                    throw ToolError("No \(kind) preset '\(ref)'. Available ids: \(items.map(id).joined(separator: ", ")).")
                }
                let box: JSONBox
                switch kind {
                case "printer":
                    let p = try pick(ProfileLibrary.allPrinters, id: \.id, name: \.name)
                    box = try await server.host.update { model in
                        model.settings.printer = p
                        let outside = model.objects.filter { !model.isWithinBuildVolume($0) }.map(\.name)
                        var out: [String: Any] = ["selected": Describe.printer(p)]
                        if !outside.isEmpty {
                            out["objects_outside_build_volume"] = outside
                            out["hint"] = "Some objects no longer fit; use arrange_objects or transform_object."
                        }
                        let blocked = model.objects.filter { model.unprintableArea(under: $0) != nil }.map(\.name)
                        if !blocked.isEmpty {
                            out["objects_on_unprintable_areas"] = blocked
                            if outside.isEmpty {
                                out["hint"] = "Some objects stand on a part of the plate this printer cannot print on; use arrange_objects or transform_object."
                            }
                        }
                        return JSONBox(out)
                    }
                case "filament":
                    let f = try pick(ProfileLibrary.allFilaments, id: \.id, name: \.name)
                    box = try await server.host.update { model in
                        let count = model.settings.filamentSlots.count
                        guard slot <= count + 1 else {
                            throw ToolError("slot \(slot) does not exist: the project has \(count) filament slot(s); use slot \(count + 1) to add one.")
                        }
                        if slot == 1 {
                            model.settings.filament = f
                        } else if slot <= count {
                            model.settings.extraFilaments[slot - 2] = f
                        } else {
                            model.settings.extraFilaments.append(f)
                        }
                        return JSONBox(["selected": Describe.filament(f), "slot": slot,
                                        "filament_slots": Describe.filamentSlots(model)])
                    }
                case "process":
                    let p = try pick(ProfileLibrary.allProcesses, id: \.id, name: \.name)
                    box = try await server.host.update { model in
                        model.settings.process = p
                        return JSONBox(["selected": Describe.process(p)])
                    }
                default:
                    throw ToolError("kind must be one of: printer, filament, process.")
                }
                return .json(box.value)
            },
        ]
    }

    // MARK: - Settings

    private static func settingTools() -> [MCPTool] {
        let categories = SettingCategory.allCases.map(\.rawValue)
        return [
            MCPTool("list_settings", title: "List settings",
                    description: "Describes editable settings: dotted key (e.g. process.layerHeight), label, help text, unit, value type with range or choices, and the current value. Filter with category (printer / filament / process), group (e.g. Quality, Strength, Speed, Support, Adhesion) or a free-text search over key, label and help. Advanced settings are hidden unless include_advanced is true. Use the returned keys with set_settings.",
                    schema: Schema.object([
                        "category": Schema.string("Only settings of this category.", enum: categories),
                        "group": Schema.string("Only settings in this group (case-insensitive), e.g. \"Support\"."),
                        "search": Schema.string("Case-insensitive text to find in key, label, group or help, e.g. \"infill\"."),
                        "include_advanced": Schema.bool("Include advanced settings.", default: false),
                    ]),
                    readOnly: true) { server, args in
                let category = args.string("category")
                if let category, SettingCategory(rawValue: category) == nil {
                    throw ToolError("category must be one of: \(categories.joined(separator: ", ")).")
                }
                let group = args.string("group")?.lowercased()
                let search = args.string("search")?.lowercased()
                let advanced = try args.bool("include_advanced") ?? false
                let settings = await server.host.model().settings
                var hiddenAdvanced = 0
                var items: [[String: Any]] = []
                for d in SettingsSchema.all {
                    if let category, d.category.rawValue != category { continue }
                    if let group, d.group.lowercased() != group { continue }
                    if let search, !search.isEmpty {
                        let hay = "\(d.key) \(d.label) \(d.group) \(d.help)".lowercased()
                        if !hay.contains(search) { continue }
                    }
                    if d.isAdvanced && !advanced { hiddenAdvanced += 1; continue }
                    var item = Describe.settingKind(d.kind)
                    item["key"] = d.key
                    item["label"] = d.label
                    item["help"] = d.help
                    if !d.unit.isEmpty { item["unit"] = d.unit }
                    item["category"] = d.category.rawValue
                    item["group"] = d.group
                    if d.isAdvanced { item["advanced"] = true }
                    if let v = SettingsSchema.value(for: d.key, in: settings) { item["value"] = Describe.settingValue(v) }
                    items.append(item)
                }
                var out: [String: Any] = ["count": items.count, "settings": items]
                if hiddenAdvanced > 0 {
                    out["hidden_advanced_count"] = hiddenAdvanced
                    out["hint"] = "Pass include_advanced=true to see \(hiddenAdvanced) more."
                }
                return .json(out)
            },

            MCPTool("get_settings", title: "Get setting values",
                    description: "Returns current values for the given setting keys (e.g. [\"process.layerHeight\", \"filament.nozzleTemp\"]). Omit keys to get every setting as a compact key → value map. filament_slot (1-based) reads filament.* keys from that slot of a multi-material print instead of the main filament.",
                    schema: Schema.object([
                        "keys": Schema.stringArray("Dotted setting keys. Omit for all settings."),
                        "filament_slot": Schema.integer("1-based filament slot that filament.* keys are read from.", min: 1, max: 16, default: 1),
                    ]),
                    readOnly: true) { server, args in
                let settings = await server.host.model().settings
                let keys = try args.strings("keys") ?? SettingsSchema.all.map(\.key)
                let slot = try args.int("filament_slot") ?? 1
                guard slot >= 1, slot <= settings.filamentSlots.count else {
                    throw ToolError("filament_slot must be between 1 and \(settings.filamentSlots.count).")
                }
                var values: [String: Any] = [:]
                var unknown: [String] = []
                for key in keys {
                    if let v = SettingsSchema.value(for: key, in: settings, filamentSlot: slot - 1) {
                        values[key] = Describe.settingValue(v)
                    } else {
                        unknown.append(key)
                    }
                }
                var out: [String: Any] = ["values": values]
                if !unknown.isEmpty {
                    out["unknown_keys"] = unknown
                    out["hint"] = "Use list_settings to discover valid keys."
                }
                return .json(out)
            },

            MCPTool("set_settings", title: "Change settings",
                    description: "Changes one or more settings. values maps dotted keys to new values, e.g. {\"process.layerHeight\": 0.16, \"process.supportEnabled\": true, \"process.infillPattern\": \"gyroid\"}. Each key is validated independently (type, range, allowed choices): valid ones are applied and returned under applied, invalid ones are listed under rejected with the reason. filament_slot (1-based) writes filament.* keys to that slot of a multi-material print instead of the main filament. Invalidates the current slice.",
                    schema: Schema.object([
                        "values": [
                            "type": "object",
                            "description": "Map of setting key → new value (number, integer, boolean or string depending on the setting).",
                            "additionalProperties": true,
                        ] as [String: Any],
                        "filament_slot": Schema.integer("1-based filament slot that filament.* keys are written to.", min: 1, max: 16, default: 1),
                    ], required: ["values"]),
                    idempotent: true) { server, args in
                guard let values = try args.object("values"), !values.isEmpty else {
                    throw ToolError("'values' must be a non-empty object of setting key → value.")
                }
                // Validate against a scratch copy first so a fully rejected call leaves the document untouched.
                var scratch = await server.host.model().settings
                let slot = try args.int("filament_slot") ?? 1
                guard slot >= 1, slot <= scratch.filamentSlots.count else {
                    throw ToolError("filament_slot must be between 1 and \(scratch.filamentSlots.count); add slots with set_filament_slots.")
                }
                var accepted: [(String, SettingValue)] = []
                var rejected: [String: Any] = [:]
                for key in values.keys.sorted() {
                    guard let raw = values[key], let d = SettingsSchema.descriptor(for: key) else {
                        let needle = (key.split(separator: ".").last.map(String.init) ?? key).lowercased()
                        let similar = SettingsSchema.all.map(\.key)
                            .filter { $0.lowercased().contains(needle) }.prefix(4)
                        rejected[key] = similar.isEmpty
                            ? "Unknown setting. Use list_settings to discover valid keys."
                            : "Unknown setting. Did you mean: \(similar.joined(separator: ", "))?"
                        continue
                    }
                    do {
                        let v = try Describe.coerce(raw, for: d)
                        try SettingsSchema.set(key, to: v, in: &scratch, filamentSlot: slot - 1)
                        accepted.append((key, v))
                    } catch let e as ToolError {
                        rejected[key] = "Invalid value: \(e.message)."
                    } catch {
                        rejected[key] = error.localizedDescription
                    }
                }
                var applied: [String: Any] = [:]
                if !accepted.isEmpty {
                    let toApply = accepted
                    let box = try await server.host.update { model -> JSONBox in
                        var done: [String: Any] = [:]
                        for (key, value) in toApply {
                            try SettingsSchema.set(key, to: value, in: &model.settings, filamentSlot: slot - 1)
                            done[key] = SettingsSchema.value(for: key, in: model.settings, filamentSlot: slot - 1).map(Describe.settingValue)
                                ?? Describe.settingValue(value)
                        }
                        return JSONBox(done)
                    }
                    applied = box.value
                }
                var out: [String: Any] = ["applied": applied, "rejected": rejected]
                if !applied.isEmpty { out["note"] = "Settings changed; call slice to update the result." }
                return .json(out, isError: applied.isEmpty)
            },
        ]
    }

    // MARK: - Objects

    private static func objectTools() -> [MCPTool] {
        [
            MCPTool("import_model", title: "Import model file",
                    description: "Loads a 3D model file (.stl, .obj or .3mf) from disk and adds every object in it to the bed, centred and resting on the build plate at a free spot. Returns the new objects with their sizes. Follow up with analyze_object to check printability.",
                    schema: Schema.object([
                        "path": Schema.string("Absolute path to the file (a leading ~ is expanded)."),
                        "name": Schema.string("Optional display name for the object (files with several objects get numbered names)."),
                    ], required: ["path"])) { server, args in
                let url = Describe.expandPath(try args.requireString("path"))
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                    throw ToolError("No file at \(url.path).")
                }
                let ext = url.pathExtension.lowercased()
                guard MeshIO.supportedExtensions.contains(ext) else {
                    throw ToolError("Unsupported format '.\(ext)'. Supported: \(MeshIO.supportedExtensions.joined(separator: ", ")).")
                }
                let meshes = try MeshIO.load(url: url)
                guard !meshes.isEmpty else { throw MeshIOError.empty }
                let custom = args.string("name")
                let box = try await server.host.update { model -> JSONBox in
                    var added: [[String: Any]] = []
                    for (i, mesh) in meshes.enumerated() {
                        var name: String? = nil
                        if let custom { name = meshes.count > 1 ? "\(custom) \(i + 1)" : custom }
                        let id = model.addMesh(mesh, name: name)
                        if let idx = model.index(of: id) {
                            added.append(Describe.object(model.objects[idx], index: idx, model: model))
                        }
                    }
                    return JSONBox(["added": added, "object_count": model.objects.count])
                }
                return .json(box.value)
            },

            MCPTool("list_primitives", title: "List built-in shapes",
                    description: "Lists built-in shapes and test parts (cube, cylinder, sphere, calibration parts, …) that add_primitive can create, with their default sizes.",
                    readOnly: true) { _, _ in
                let items = Primitives.catalog.map { p -> [String: Any] in
                    ["id": p.id, "name": p.name, "default_size_mm": JSON.array(p.make().bounds.size)]
                }
                return .json(["primitives": items])
            },

            MCPTool("add_primitive", title: "Add built-in shape",
                    description: "Adds a built-in shape or test part to the bed (ids from list_primitives, e.g. cube, cylinder, sphere, calibration-cube). Optionally resize it: size_mm scales uniformly so the longest side equals that length; dimensions_mm [x, y, z] sets the exact bounding box (non-uniform). role makes it a helper volume instead of a printed part: modifier (changes infill inside it), support_blocker or support_enforcer — move it over the model with transform_object (drop_to_bed=false to keep its height) and configure it with set_object_properties.",
                    schema: Schema.object([
                        "shape": Schema.string("Primitive id from list_primitives."),
                        "size_mm": Schema.number("Uniform scale so the longest side has this length in mm.", min: 0.1, max: 2000),
                        "dimensions_mm": Schema.numberArray("Exact bounding-box size [x, y, z] in mm (overrides size_mm).", min: 3, max: 3),
                        "name": Schema.string("Optional display name."),
                        "role": Schema.string("What the shape is for (default model).", enum: Describe.roleNames),
                    ], required: ["shape"])) { server, args in
                let shape = try args.requireString("shape")
                guard let info = Primitives.catalog.first(where: { $0.id == shape })
                    ?? Primitives.catalog.first(where: { $0.id.caseInsensitiveCompare(shape) == .orderedSame
                        || $0.name.caseInsensitiveCompare(shape) == .orderedSame }) else {
                    throw ToolError("Unknown shape '\(shape)'. Available: \(Primitives.catalog.map(\.id).joined(separator: ", ")).")
                }
                let size = try args.double("size_mm")
                let dims = try args.numbers("dimensions_mm", counts: [3])
                if let size, size <= 0 { throw ToolError("size_mm must be positive.") }
                if let dims, dims.contains(where: { $0 <= 0 }) { throw ToolError("dimensions_mm values must be positive.") }
                let role: ObjectRole = try args.string("role").map { raw in
                    guard let r = Describe.role(named: raw) else {
                        throw ToolError("role must be one of: \(Describe.roleNames.joined(separator: ", ")).")
                    }
                    return r
                } ?? .model
                let mesh = info.make()
                let name = args.string("name") ?? (role == .model ? info.name : "\(role.displayName) (\(info.name))")
                let box = try await server.host.update { model -> JSONBox in
                    let id = model.addMesh(mesh, name: name)
                    guard let idx = model.index(of: id) else { throw ToolError("The shape could not be added.") }
                    let local = model.objects[idx].mesh.bounds.size
                    if let dims {
                        model.objects[idx].scale = Vec3(
                            local.x > 1e-6 ? Float(dims[0]) / local.x : 1,
                            local.y > 1e-6 ? Float(dims[1]) / local.y : 1,
                            local.z > 1e-6 ? Float(dims[2]) / local.z : 1)
                    } else if let size {
                        let longest = max(local.x, max(local.y, local.z))
                        if longest > 1e-6 { model.objects[idx].scale = Vec3(repeating: Float(size) / longest) }
                    }
                    model.objects[idx].dropToBed()
                    model.objects[idx].role = role
                    return JSONBox(["added": Describe.object(model.objects[idx], index: idx, model: model),
                                    "object_count": model.objects.count])
                }
                return .json(box.value)
            },

            MCPTool("transform_object", title: "Move / rotate / scale object",
                    description: "Changes an object's placement. All fields are optional and absolute unless noted: position [x, y] or [x, y, z] of the object's centre in bed coordinates (mm, origin front-left); translate [dx, dy, dz] relative move; rotation_degrees [x, y, z] Euler angles; scale as one number or [x, y, z] factors; size_mm [x, y, z] sets the size of the object's unrotated bounding box (alternative to scale). By default the object is then dropped so its lowest point rests on the bed (drop_to_bed=false keeps the given Z). Invalidates the current slice.",
                    schema: Schema.object([
                        "id": Schema.objectRef,
                        "position": Schema.numberArray("Absolute centre position [x, y] or [x, y, z] in mm.", min: 2, max: 3),
                        "translate": Schema.numberArray("Relative move [dx, dy] or [dx, dy, dz] in mm, applied after position.", min: 2, max: 3),
                        "rotation_degrees": Schema.numberArray("Absolute rotation as XYZ Euler angles in degrees.", min: 3, max: 3),
                        "scale": [
                            "description": "Absolute scale factor: one number (uniform) or [x, y, z]. 1 = original size.",
                            "anyOf": [["type": "number"], ["type": "array", "items": ["type": "number"], "minItems": 3, "maxItems": 3]],
                        ] as [String: Any],
                        "size_mm": Schema.numberArray("Target size [x, y, z] in mm of the unrotated bounding box (overrides scale).", min: 3, max: 3),
                        "drop_to_bed": Schema.bool("Rest the object on the build plate after transforming.", default: true),
                    ], required: ["id"]),
                    idempotent: true) { server, args in
                let ref = try args.requireString("id")
                let position = try args.numbers("position", counts: [2, 3])
                let translate = try args.numbers("translate", counts: [2, 3])
                let rotation = try args.numbers("rotation_degrees", counts: [3])
                let size = try args.numbers("size_mm", counts: [3])
                let drop = try args.bool("drop_to_bed") ?? true
                var scale: [Double]? = nil
                if args.has("scale") {
                    if let s = JSON.number(args.dict["scale"]) {
                        scale = [s, s, s]
                    } else {
                        scale = try args.numbers("scale", counts: [3])
                    }
                    if scale!.contains(where: { $0 <= 0 }) { throw ToolError("scale factors must be positive.") }
                }
                if let size, size.contains(where: { $0 <= 0 }) { throw ToolError("size_mm values must be positive.") }
                if position == nil && translate == nil && rotation == nil && size == nil && scale == nil && !args.has("drop_to_bed") {
                    throw ToolError("Nothing to change: pass at least one of position, translate, rotation_degrees, scale, size_mm.")
                }
                let finalScale = scale
                let box = try await server.host.update { model -> JSONBox in
                    let i = try Describe.resolve(ref, in: model)
                    var o = model.objects[i]
                    if let rotation {
                        o.eulerDegrees = Vec3(Float(rotation[0]), Float(rotation[1]), Float(rotation[2]))
                    }
                    if let size {
                        let local = o.mesh.bounds.size
                        o.scale = Vec3(local.x > 1e-6 ? Float(size[0]) / local.x : o.scale.x,
                                       local.y > 1e-6 ? Float(size[1]) / local.y : o.scale.y,
                                       local.z > 1e-6 ? Float(size[2]) / local.z : o.scale.z)
                    } else if let s = finalScale {
                        o.scale = Vec3(Float(s[0]), Float(s[1]), Float(s[2]))
                    }
                    if let position {
                        o.position.x = Float(position[0])
                        o.position.y = Float(position[1])
                        if position.count > 2 { o.position.z = Float(position[2]) }
                    }
                    if let translate {
                        o.position.x += Float(translate[0])
                        o.position.y += Float(translate[1])
                        if translate.count > 2 { o.position.z += Float(translate[2]) }
                    }
                    if drop { o.dropToBed() }
                    model.objects[i] = o
                    var out: [String: Any] = ["object": Describe.object(o, index: i, model: model)]
                    if !model.isWithinBuildVolume(o) {
                        out["warning"] = "The object is now partly outside the build volume."
                    } else if let area = model.unprintableArea(under: o) {
                        out["warning"] = "The object now stands on a part of the bed this printer cannot print on (\(area.label))."
                    }
                    return JSONBox(out)
                }
                return .json(box.value)
            },

            MCPTool("duplicate_object", title: "Duplicate object",
                    description: "Creates one or more copies of an object, placed next to the original. Call arrange_objects afterwards for a tidy layout.",
                    schema: Schema.object([
                        "id": Schema.objectRef,
                        "copies": Schema.integer("How many copies to add.", min: 1, max: 100, default: 1),
                    ], required: ["id"])) { server, args in
                let ref = try args.requireString("id")
                let copies = try args.int("copies") ?? 1
                guard (1...100).contains(copies) else { throw ToolError("copies must be between 1 and 100.") }
                let box = try await server.host.update { model -> JSONBox in
                    let i = try Describe.resolve(ref, in: model)
                    let source = model.objects[i].id
                    var added: [[String: Any]] = []
                    for _ in 0..<copies {
                        guard let id = model.duplicateObject(source), let idx = model.index(of: id) else { continue }
                        added.append(Describe.object(model.objects[idx], index: idx, model: model))
                    }
                    return JSONBox(["added": added, "object_count": model.objects.count])
                }
                return .json(box.value)
            },

            MCPTool("remove_object", title: "Remove object",
                    description: "Deletes one object from the bed. Invalidates the current slice.",
                    schema: Schema.object(["id": Schema.objectRef], required: ["id"]),
                    destructive: true) { server, args in
                let ref = try args.requireString("id")
                let box = try await server.host.update { model -> JSONBox in
                    let i = try Describe.resolve(ref, in: model)
                    let o = model.objects[i]
                    model.removeObject(o.id)
                    return JSONBox(["removed": ["id": o.id.uuidString, "name": o.name], "object_count": model.objects.count])
                }
                return .json(box.value)
            },

            MCPTool("clear_objects", title: "Remove all objects",
                    description: "Deletes every object from the bed (settings are kept). Invalidates the current slice.",
                    destructive: true, idempotent: true) { server, _ in
                let removed = try await server.host.update { model -> Int in
                    let n = model.objects.count
                    for id in model.objects.map(\.id) { model.removeObject(id) }
                    return n
                }
                return .json(["removed_count": removed, "object_count": 0])
            },

            MCPTool("arrange_objects", title: "Auto-arrange objects",
                    description: "Packs all objects on the bed without overlaps, clear of the printer's unprintable areas if it has any (changes only X/Y positions). Returns whether everything fits and the new positions.",
                    schema: Schema.object(["spacing": Schema.number("Gap between objects in mm.", min: 0, max: 100, default: 6)]),
                    idempotent: true) { server, args in
                let spacing = try args.double("spacing") ?? 6
                guard (0...100).contains(spacing) else { throw ToolError("spacing must be between 0 and 100 mm.") }
                let box = try await server.host.update { model -> JSONBox in
                    guard !model.objects.isEmpty else { throw ToolError("There are no objects to arrange.") }
                    let fits = model.arrangeAll(spacing: Float(spacing))
                    var out: [String: Any] = ["all_fit": fits, "objects": Describe.objects(model)]
                    if !fits { out["warning"] = "Not everything fits on the bed; remove or scale down objects." }
                    return JSONBox(out)
                }
                return .json(box.value)
            },

            MCPTool("lay_flat", title: "Lay object flat",
                    description: "Automatically rotates an object so its best flat face rests on the build plate (largest stable face with the least overhang), then drops it to the bed. Use when analyze_object reports large overhangs or a small contact area.",
                    schema: Schema.object(["id": Schema.objectRef], required: ["id"]),
                    idempotent: true) { server, args in
                let ref = try args.requireString("id")
                let box = try await server.host.update { model -> JSONBox in
                    let i = try Describe.resolve(ref, in: model)
                    let id = model.objects[i].id
                    model.layFlat(id)
                    guard let idx = model.index(of: id) else { throw ToolError("The object disappeared.") }
                    return JSONBox(["object": Describe.object(model.objects[idx], index: idx, model: model)])
                }
                return .json(box.value)
            },

            MCPTool("analyze_object", title: "Analyze printability",
                    description: "Inspects one object as currently placed: mesh statistics (triangles, volume, surface area, size, watertightness), estimated solid weight, overhang area at the current support angle, whether it fits the build volume, plus plain-language recommendations (supports, orientation, repair, brim).",
                    schema: Schema.object(["id": Schema.objectRef], required: ["id"]),
                    readOnly: true) { server, args in
                let ref = try args.requireString("id")
                let model = await server.host.model()
                let i = try Describe.resolve(ref, in: model)
                let o = model.objects[i]
                let world = o.worldMesh()
                let stats = MeshAnalysis.stats(for: world)
                let angle = model.settings.process.supportOverhangAngle
                let overhang = MeshAnalysis.overhangArea(worldMesh: world, angle: Float(angle))
                let fits = model.isWithinBuildVolume(o)
                let bounds = world.bounds
                let p = model.settings.printer
                let volume = abs(Double(stats.volume))
                let solidGrams = volume / 1000 * model.settings.filament.density

                var advice: [String] = []
                if !stats.isWatertight {
                    advice.append("The mesh is not watertight (\(stats.openEdgeCount) open or non-manifold edges). Slicing may leave gaps; repair the model if the preview looks wrong.")
                }
                if !fits {
                    let size = bounds.size
                    if Double(size.x) > p.bedWidth || Double(size.y) > p.bedDepth || Double(size.z) > p.maxHeight {
                        let f = min(p.bedWidth / Double(max(size.x, 1e-3)), p.bedDepth / Double(max(size.y, 1e-3)),
                                    p.maxHeight / Double(max(size.z, 1e-3)))
                        advice.append("The object is larger than the build volume (\(Int(p.bedWidth))×\(Int(p.bedDepth))×\(Int(p.maxHeight)) mm). Scale it to at most \(JSON.round(f * 0.99, 3))× its current size, rotate it, or pick a larger printer.")
                    } else {
                        advice.append("The object sticks out of the build volume; move it with transform_object or call arrange_objects.")
                    }
                }
                if fits, let area = model.unprintableArea(under: o) {
                    advice.append("The object stands on a part of the bed this printer cannot print on (\(area.label)); move it with transform_object or call arrange_objects.")
                }
                if bounds.min.z > 0.05 {
                    advice.append("The object floats \(JSON.round(bounds.min.z, 2)) mm above the bed; transform it with drop_to_bed=true.")
                } else if bounds.min.z < -0.05 {
                    advice.append("Part of the object is below the bed and will be cut off; transform it with drop_to_bed=true.")
                }
                let significantOverhang = overhang > max(20, stats.surfaceArea * 0.01)
                if significantOverhang {
                    if model.settings.process.supportEnabled {
                        advice.append("About \(Int(overhang)) mm² of overhang beyond \(Int(angle))° will be supported (supports are enabled). Try lay_flat to reduce support material.")
                    } else {
                        advice.append("About \(Int(overhang)) mm² of surface overhangs beyond \(Int(angle))° and supports are off. Try lay_flat to reorient, or enable supports with set_settings {\"process.supportEnabled\": true}.")
                    }
                } else if model.settings.process.supportEnabled {
                    advice.append("Overhangs are negligible; supports could be disabled to save time and material.")
                }
                let footprint = min(bounds.size.x, bounds.size.y)
                if footprint > 0, bounds.size.z / footprint > 5, model.settings.process.adhesionType != .brim {
                    advice.append("The object is tall and narrow; a brim (process.adhesionType = brim) will help it stay attached.")
                }
                if advice.isEmpty { advice.append("No problems found; the object should print as placed.") }

                return .json([
                    "object": Describe.object(o, index: i, model: model),
                    "triangle_count": stats.triangleCount,
                    "vertex_count": stats.vertexCount,
                    "volume_cm3": JSON.round(volume / 1000, 3),
                    "surface_area_cm2": JSON.round(Double(stats.surfaceArea) / 100, 2),
                    "solid_weight_g": JSON.round(solidGrams, 1),
                    "is_watertight": stats.isWatertight,
                    "open_edge_count": stats.openEdgeCount,
                    "overhang_area_mm2": JSON.round(overhang, 1),
                    "support_overhang_angle_deg": JSON.round(angle, 1),
                    "needs_supports": significantOverhang,
                    "supports_enabled": model.settings.process.supportEnabled,
                    "within_build_volume": fits,
                    "recommendations": advice,
                ])
            },
        ]
    }

    // MARK: - Slicing

    private static func currentOrFreshSlice(_ server: MCPServer) async throws -> SliceResult {
        if let r = await server.host.lastSliceResult() { return r }
        let model = await server.host.model()
        guard model.objects.contains(where: { $0.isVisible }) else {
            throw ToolError("There is nothing to slice: add a model with import_model or add_primitive first.")
        }
        return try await server.host.slice()
    }

    private static func sliceTools() -> [MCPTool] {
        [
            MCPTool("slice", title: "Slice",
                    description: "Slices all objects with the current settings and returns the report: estimated print time, filament length / weight / cost, layer count, a per-feature time and material breakdown, and warnings. Multi-material prints add per_slot (filament per slot) and tool_change_count; calibration prints add the band table under calibration. Objects with role modifier / support_blocker / support_enforcer shape the result but are not printed. May take a few seconds for large models. Required before export_gcode after any change.",
                    idempotent: true) { server, _ in
                let model = await server.host.model()
                guard model.objects.contains(where: { $0.isVisible }) else {
                    throw ToolError("There is nothing to slice: add a model with import_model or add_primitive first.")
                }
                let result = try await server.host.slice()
                return .json(Describe.stats(result, detailed: true))
            },

            MCPTool("get_slice_report", title: "Get slice report",
                    description: "Returns the report of the current slice (same data as slice) without re-slicing. Fails if nothing has been sliced since the last change.",
                    readOnly: true) { server, _ in
                guard let result = await server.host.lastSliceResult() else {
                    throw ToolError("There is no up-to-date slice. Call slice first.")
                }
                return .json(Describe.stats(result, detailed: true))
            },

            MCPTool("get_layer", title: "Inspect one layer",
                    description: "Details of a single sliced layer: Z height, layer height, estimated duration, move count, tool-path length / filament / time per feature type, fan range, the printed bounding box, the filament slots used and, for calibration prints, the calibration value at that height. Select by 0-based layer index or by z_mm (nearest layer).",
                    schema: Schema.object([
                        "layer": Schema.integer("0-based layer index.", min: 0),
                        "z_mm": Schema.number("Height in mm; the nearest layer is returned. Used when layer is omitted.", min: 0),
                    ]),
                    readOnly: true) { server, args in
                guard let result = await server.host.lastSliceResult() else {
                    throw ToolError("There is no up-to-date slice. Call slice first.")
                }
                guard !result.layers.isEmpty else { throw ToolError("The slice has no layers.") }
                let layer: SlicedLayer
                if let index = try args.int("layer") {
                    guard index >= 0, index < result.layers.count else {
                        throw ToolError("layer must be between 0 and \(result.layers.count - 1).")
                    }
                    layer = result.layers[index]
                } else if let z = try args.double("z_mm") {
                    layer = result.layers.min { abs(Double($0.z) - z) < abs(Double($1.z) - z) }!
                } else {
                    throw ToolError("Pass either layer (0-based index) or z_mm.")
                }
                var per: [FeatureType: (path: Double, filament: Double, time: Double)] = [:]
                var prev = layer.start
                var lo = SIMD2<Float>(repeating: .greatestFiniteMagnitude)
                var hi = SIMD2<Float>(repeating: -.greatestFiniteMagnitude)
                var fanLo: UInt8 = 255, fanHi: UInt8 = 0
                var extrusionMoves = 0
                for m in layer.moves {
                    let end = Vec3(m.x, m.y, m.z)
                    let dist = Double(simd_distance(prev, end))
                    var e = per[m.feature] ?? (0, 0, 0)
                    e.path += dist
                    e.filament += Double(max(m.e, 0))
                    e.time += Double(m.duration)
                    per[m.feature] = e
                    if m.feature.isExtrusion {
                        extrusionMoves += 1
                        lo = simd_min(lo, simd_min(SIMD2(prev.x, prev.y), SIMD2(end.x, end.y)))
                        hi = simd_max(hi, simd_max(SIMD2(prev.x, prev.y), SIMD2(end.x, end.y)))
                        fanLo = min(fanLo, m.fan)
                        fanHi = max(fanHi, m.fan)
                    }
                    prev = end
                }
                let features = per.sorted { $0.value.time > $1.value.time }.map { f, v -> [String: Any] in
                    [
                        "feature": f.displayName,
                        "path_mm": JSON.round(v.path, 1),
                        "filament_mm": JSON.round(v.filament, 2),
                        "time_seconds": JSON.round(v.time, 1),
                    ]
                }
                var out: [String: Any] = [
                    "layer": layer.index,
                    "layer_count": result.layers.count,
                    "z_mm": JSON.round(layer.z, 3),
                    "height_mm": JSON.round(layer.height, 3),
                    "duration_seconds": JSON.round(layer.duration, 1),
                    "move_count": layer.moves.count,
                    "extrusion_move_count": extrusionMoves,
                    "features": features,
                ]
                let tools = Set(layer.moves.filter { $0.feature.isExtrusion }.map { Int($0.tool) + 1 }).sorted()
                if result.settings.filamentSlots.count > 1 { out["filament_slots_used"] = tools }
                if let value = result.settings.process.calibrationValue(atZ: Double(layer.z)) {
                    out["calibration_value"] = JSON.round(value, 4)
                }
                if extrusionMoves > 0 {
                    out["bounds_mm"] = ["min": [JSON.round(lo.x, 2), JSON.round(lo.y, 2)],
                                        "max": [JSON.round(hi.x, 2), JSON.round(hi.y, 2)]]
                    out["fan_pct"] = ["min": Int(fanLo), "max": Int(fanHi)]
                }
                return .json(out)
            },

            MCPTool("export_gcode", title: "Export G-code",
                    description: "Writes the G-code of the current slice to a file (slices first if there is no up-to-date slice). path is the destination file; a directory gets a file named after the first object, and a missing extension becomes .gcode. An existing file is overwritten. Returns the final path, size and headline print statistics.",
                    schema: Schema.object([
                        "path": Schema.string("Destination file or directory (a leading ~ is expanded)."),
                    ], required: ["path"])) { server, args in
                var url = Describe.expandPath(try args.requireString("path"))
                let result = try await currentOrFreshSlice(server)
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                    let model = await server.host.model()
                    let base = model.objects.first?.name.replacingOccurrences(of: "/", with: "-") ?? "print"
                    url.appendPathComponent(base.isEmpty ? "print" : base)
                }
                if url.pathExtension.isEmpty { url.appendPathExtension("gcode") }
                let gcode = ToolCatalog.gcode(server, result)
                guard !gcode.text.isEmpty else { throw ToolError("The slicer produced no G-code.") }
                do {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(gcode.text.utf8).write(to: url, options: .atomic)
                } catch {
                    throw ToolError("Could not write \(url.path): \(error.localizedDescription)")
                }
                var out = Describe.stats(result, detailed: false)
                out["path"] = url.path
                out["bytes"] = gcode.text.utf8.count
                out["line_count"] = gcode.lines.count
                out["warnings"] = result.warnings
                return .json(out)
            },

            MCPTool("get_gcode_excerpt", title: "Read G-code lines",
                    description: "Returns part of the current slice's G-code for inspection without writing a file: up to max_lines lines starting at start_line (1-based). With contains, returns only lines containing that text (case-insensitive), e.g. \"M104\" or \";LAYER\". Each returned line is prefixed with its line number.",
                    schema: Schema.object([
                        "start_line": Schema.integer("First line to return (1-based).", min: 1, default: 1),
                        "max_lines": Schema.integer("Maximum number of lines to return.", min: 1, max: 400, default: 100),
                        "contains": Schema.string("Only return lines containing this text (case-insensitive)."),
                    ]),
                    readOnly: true) { server, args in
                guard let result = await server.host.lastSliceResult() else {
                    throw ToolError("There is no up-to-date slice. Call slice first.")
                }
                let start = max(1, try args.int("start_line") ?? 1)
                let maxLines = min(400, max(1, try args.int("max_lines") ?? 100))
                let needle = args.string("contains")?.lowercased()
                let lines = ToolCatalog.gcode(server, result).lines
                var picked: [String] = []
                var next: Int? = nil
                var i = start - 1
                while i < lines.count {
                    if let needle, !needle.isEmpty, !lines[i].lowercased().contains(needle) {
                        i += 1
                        continue
                    }
                    if picked.count == maxLines { next = i + 1; break }
                    picked.append("\(i + 1): \(lines[i])")
                    i += 1
                }
                var out: [String: Any] = [
                    "total_lines": lines.count,
                    "start_line": start,
                    "returned": picked.count,
                    "text": picked.joined(separator: "\n"),
                ]
                if let next { out["next_start_line"] = next }
                return .json(out)
            },

            MCPTool("render_view", title: "Render 3D view",
                    description: "Returns a PNG image of the 3D viewport so you can see the scene: mode=model shows the solid objects on the bed, mode=toolpath shows the sliced tool paths coloured by feature (requires a current slice). Only available when connected to the running MacSlice app; the headless command-line server cannot render.",
                    schema: Schema.object([
                        "width": Schema.integer("Image width in pixels.", min: 64, max: 4096, default: 1024),
                        "height": Schema.integer("Image height in pixels.", min: 64, max: 4096, default: 768),
                        "mode": Schema.string("What to draw.", enum: ["model", "toolpath"]),
                    ]),
                    readOnly: true) { server, args in
                let width = try args.int("width") ?? 1024
                let height = try args.int("height") ?? 768
                guard (64...4096).contains(width), (64...4096).contains(height) else {
                    throw ToolError("width and height must be between 64 and 4096.")
                }
                let mode = args.string("mode") ?? "model"
                guard mode == "model" || mode == "toolpath" else {
                    throw ToolError("mode must be \"model\" or \"toolpath\".")
                }
                if mode == "toolpath", await server.host.lastSliceResult() == nil {
                    throw ToolError("There is no up-to-date slice to draw. Call slice first, or use mode=\"model\".")
                }
                guard let png = await server.host.renderPNG(width: width, height: height, preview: mode == "toolpath"),
                      !png.isEmpty else {
                    throw ToolError("Rendering is not available from this server (the headless `macslice mcp` has no 3D view). Connect to the running MacSlice app's MCP endpoint to get images; get_project, analyze_object and get_layer describe the scene as data.")
                }
                return .image(png, info: ["width": width, "height": height, "mode": mode, "mime_type": "image/png"])
            },
        ]
    }
}
