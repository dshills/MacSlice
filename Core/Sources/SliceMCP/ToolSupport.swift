import Foundation
import simd
import SliceKit
import SliceProfiles

enum ToolOutput {
    case json([String: Any], isError: Bool = false)
    case image(Data, info: [String: Any])
}

struct MCPTool {
    let name: String
    let title: String
    let description: String
    let inputSchema: [String: Any]
    let readOnly: Bool
    let destructive: Bool
    let idempotent: Bool
    let handler: (MCPServer, ToolArguments) async throws -> ToolOutput

    init(_ name: String, title: String, description: String, schema: [String: Any] = Schema.object(),
         readOnly: Bool = false, destructive: Bool = false, idempotent: Bool = false,
         handler: @escaping (MCPServer, ToolArguments) async throws -> ToolOutput) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = schema
        self.readOnly = readOnly
        self.destructive = destructive
        self.idempotent = idempotent
        self.handler = handler
    }

    var listing: [String: Any] {
        [
            "name": name,
            "title": title,
            "description": description,
            "inputSchema": inputSchema,
            "annotations": [
                "title": title,
                "readOnlyHint": readOnly,
                "destructiveHint": destructive,
                "idempotentHint": idempotent || readOnly,
                "openWorldHint": false,
            ] as [String: Any],
        ]
    }
}

// MARK: - Shared helpers for tool implementations

enum Describe {
    /// Finds an object by UUID, exact name (then case-insensitive name), or 1-based index.
    static func resolve(_ ref: String, in model: ProjectModel) throws -> Int {
        let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        if let uuid = UUID(uuidString: trimmed), let i = model.index(of: uuid) { return i }
        let exact = model.objects.indices.filter { model.objects[$0].name == trimmed }
        if exact.count == 1 { return exact[0] }
        if exact.count > 1 {
            throw ToolError("\(exact.count) objects are named '\(trimmed)'; use the UUID or 1-based index instead.")
        }
        let loose = model.objects.indices.filter { model.objects[$0].name.caseInsensitiveCompare(trimmed) == .orderedSame }
        if loose.count == 1 { return loose[0] }
        if let n = Int(trimmed) {
            guard n >= 1, n <= model.objects.count else {
                throw ToolError("Object index \(n) is out of range; the project has \(model.objects.count) object(s).")
            }
            return n - 1
        }
        if model.objects.isEmpty { throw ToolError("No object '\(trimmed)': the project is empty.") }
        let names = model.objects.enumerated().map { "\($0.offset + 1): \($0.element.name)" }.joined(separator: ", ")
        throw ToolError("No object matches '\(trimmed)'. Objects: \(names).")
    }

    static func object(_ o: SceneObject, index: Int, model: ProjectModel) -> [String: Any] {
        let b = o.worldBounds()
        var e = o.eulerDegrees
        for i in 0..<3 where abs(e[i]) < 1e-3 { e[i] = 0 }
        var out: [String: Any] = [
            "id": o.id.uuidString,
            "index": index + 1,
            "name": o.name,
            "role": roleName(o.role),
            "filament_slot": o.extruder + 1,
            "size_mm": JSON.array(b.size),
            "position_mm": JSON.array(o.position),
            "bounds_min_mm": JSON.array(b.isEmpty ? .zero : b.min),
            "bounds_max_mm": JSON.array(b.isEmpty ? .zero : b.max),
            "rotation_degrees": JSON.array(e, 2),
            "scale": JSON.array(o.scale, 4),
            "visible": o.isVisible,
            "within_build_volume": model.isWithinBuildVolume(o),
            "triangle_count": o.mesh.triangleCount,
        ]
        // Only printers with unprintable areas report this (see Describe.printer).
        if !model.settings.printer.unprintableRects.isEmpty {
            out["on_unprintable_area"] = model.unprintableArea(under: o) != nil
        }
        if !o.overrides.isEmpty { out["overrides"] = ObjectProperties.describe(o.overrides) }
        if !o.paint.isEmpty {
            out["painted"] = ["supports": o.paint.hasSupportPaint, "seam": o.paint.hasSeamPaint]
        }
        return out
    }

    /// API spelling of an object role (snake_case).
    static func roleName(_ role: ObjectRole) -> String {
        switch role {
        case .model: return "model"
        case .modifier: return "modifier"
        case .supportBlocker: return "support_blocker"
        case .supportEnforcer: return "support_enforcer"
        }
    }

    static let roleNames = ObjectRole.allCases.map(roleName)

    static func role(named raw: String) -> ObjectRole? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
        return ObjectRole.allCases.first { $0.rawValue.lowercased() == key }
    }

    /// Every filament slot (1-based) with the objects printed from it.
    static func filamentSlots(_ model: ProjectModel) -> [[String: Any]] {
        model.settings.filamentSlots.enumerated().map { i, f -> [String: Any] in
            var d = filament(f)
            d["slot"] = i + 1
            d["color"] = f.colorHex
            d["object_count"] = model.objects.filter { $0.role.isPrinted && $0.extruder == i }.count
            return d
        }
    }

    /// The calibration sweep configured in a process profile, band by band, or nil when it is off.
    static func calibration(_ p: ProcessProfile, height: Double) -> [String: Any]? {
        guard p.calibration != .none, p.calibrationBandHeight > 0 else { return nil }
        let unit: String, parameter: String
        switch p.calibration {
        case .temperatureTower: unit = "°C"; parameter = "nozzle temperature"
        case .pressureAdvanceTower: unit = ""; parameter = "pressure advance"
        case .retractionTower: unit = "mm"; parameter = "retraction length"
        case .flowTower: unit = "mm³/s"; parameter = "volumetric flow"
        case .none: unit = ""; parameter = ""
        }
        let count = max(1, min(200, Int((max(height, 0.01) / p.calibrationBandHeight).rounded(.up))))
        let bands = (0..<count).map { k -> [String: Any] in
            [
                "band": k + 1,
                "z_from_mm": JSON.round(Double(k) * p.calibrationBandHeight, 2),
                "z_to_mm": JSON.round(min(Double(k + 1) * p.calibrationBandHeight, max(height, 0.01)), 2),
                "value": JSON.round(p.calibrationStart + Double(k) * p.calibrationStep, 4),
            ]
        }
        var out: [String: Any] = [
            "mode": p.calibration.rawValue,
            "parameter": parameter,
            "start": JSON.round(p.calibrationStart, 4),
            "step_per_band": JSON.round(p.calibrationStep, 4),
            "band_height_mm": JSON.round(p.calibrationBandHeight, 3),
            "bands": bands,
        ]
        if !unit.isEmpty { out["unit"] = unit }
        return out
    }

    static func objects(_ model: ProjectModel) -> [[String: Any]] {
        model.objects.enumerated().map { object($0.element, index: $0.offset, model: model) }
    }

    static func printer(_ p: PrinterProfile) -> [String: Any] {
        [
            "id": p.id, "name": p.name, "vendor": p.vendor,
            "bed_mm": [JSON.round(p.bedWidth), JSON.round(p.bedDepth), JSON.round(p.maxHeight)],
            "bed_shape": p.bedShape.rawValue,
            // Parts of the plate that cannot be printed on: [x, y, width, depth] from the front-left corner.
            "unprintable_areas_mm": p.unprintableRects.map { [JSON.round($0.x), JSON.round($0.y), JSON.round($0.width), JSON.round($0.depth)] },
            "nozzle_mm": JSON.round(p.nozzleDiameter),
            "gcode_flavor": p.flavor.rawValue,
            "heated_bed": p.heatedBed,
            "max_print_speed_mm_s": JSON.round(p.maxPrintSpeed),
        ]
    }

    static func filament(_ f: FilamentProfile) -> [String: Any] {
        [
            "id": f.id, "name": f.name, "type": f.type,
            "nozzle_temp_c": JSON.round(f.nozzleTemp),
            "bed_temp_c": JSON.round(f.bedTemp),
            "max_volumetric_speed_mm3_s": JSON.round(f.maxVolumetricSpeed),
            "density_g_cm3": JSON.round(f.density),
            "cost_per_kg": JSON.round(f.costPerKg, 2),
        ]
    }

    static func process(_ p: ProcessProfile) -> [String: Any] {
        [
            "id": p.id, "name": p.name,
            "layer_height_mm": JSON.round(p.layerHeight),
            "wall_count": p.wallCount,
            "top_layers": p.topLayers,
            "bottom_layers": p.bottomLayers,
            "infill_density_pct": JSON.round(p.infillDensity),
            "infill_pattern": p.infillPattern.rawValue,
            "supports": p.supportEnabled ? p.supportStyle.rawValue : "off",
            "adhesion": p.adhesionType.rawValue,
            "spiral_vase": p.spiralVase,
        ]
    }

    static func stats(_ result: SliceResult, detailed: Bool) -> [String: Any] {
        let s = result.stats
        var out: [String: Any] = [
            "time_seconds": JSON.round(s.totalTime, 0),
            "time_formatted": s.formattedTime,
            "filament_m": JSON.round(s.filamentLength / 1000, 2),
            "filament_g": JSON.round(s.filamentWeight, 1),
            "filament_cm3": JSON.round(s.filamentVolume / 1000, 2),
            "cost": JSON.round(s.cost, 2),
            "layer_count": s.layerCount,
            "max_z_mm": JSON.round(s.maxZ, 2),
        ]
        // Multi-material: usage per filament slot (1-based) and how often the slot changes.
        let slots = result.settings.filamentSlots
        if slots.count > 1 || s.toolChangeCount > 0 {
            out["tool_change_count"] = s.toolChangeCount
            out["per_slot"] = slots.enumerated().map { i, f -> [String: Any] in
                let mm = i < s.filamentLengthByTool.count ? s.filamentLengthByTool[i] : 0
                let grams = i < s.filamentWeightByTool.count ? s.filamentWeightByTool[i] : 0
                return [
                    "slot": i + 1,
                    "filament": f.name,
                    "filament_m": JSON.round(mm / 1000, 2),
                    "filament_g": JSON.round(grams, 1),
                    "cost": JSON.round(grams / 1000 * f.costPerKg, 2),
                ]
            }
        }
        if let cal = calibration(result.settings.process, height: Double(s.maxZ)) { out["calibration"] = cal }
        guard detailed else { return out }
        out["travel_m"] = JSON.round(s.travelDistance / 1000, 2)
        out["retraction_count"] = s.retractionCount
        out["move_count"] = result.moveCount
        out["print_bounds_mm"] = [
            "min": [JSON.round(s.printMin.x, 2), JSON.round(s.printMin.y, 2)],
            "max": [JSON.round(s.printMax.x, 2), JSON.round(s.printMax.y, 2)],
        ]
        // Start and end G-code belong to no feature; shares are of the time spent printing layers.
        out["start_end_gcode_seconds"] = JSON.round(s.startGCodeTime + s.endGCodeTime, 0)
        let total = max(s.layerTime, 1e-9)
        out["per_feature"] = s.perFeature
            .sorted { $0.value.time > $1.value.time }
            .map { feature, fs -> [String: Any] in
                [
                    "feature": feature.displayName,
                    "time_seconds": JSON.round(fs.time, 0),
                    "time_pct": JSON.round(fs.time / total * 100, 1),
                    "filament_m": JSON.round(fs.filamentLength / 1000, 3),
                    "path_m": JSON.round(fs.pathLength / 1000, 2),
                ]
            }
        out["warnings"] = result.warnings
        out["printer"] = result.settings.printer.name
        out["filament"] = result.settings.filament.name
        out["process"] = result.settings.process.name
        return out
    }

    static func settingValue(_ v: SettingValue) -> Any {
        switch v {
        case .number(let d): return JSON.round(d, 4)
        case .integer(let i): return i
        case .bool(let b): return b
        case .string(let s): return s
        }
    }

    static func settingKind(_ kind: SettingKind) -> [String: Any] {
        switch kind {
        case .number(let min, let max, let step):
            return ["type": "number", "min": min, "max": max, "step": step]
        case .integer(let min, let max):
            return ["type": "integer", "min": min, "max": max]
        case .toggle:
            return ["type": "boolean"]
        case .choice(let choices):
            return ["type": "choice", "choices": choices.map { ["value": $0.value, "label": $0.label] }]
        case .text(let multiline):
            return ["type": "text", "multiline": multiline]
        }
    }

    /// Converts a JSON value to the `SettingValue` the descriptor expects.
    static func coerce(_ raw: Any, for d: SettingDescriptor) throws -> SettingValue {
        func fail(_ why: String) -> ToolError { ToolError(why) }
        switch d.kind {
        case .number:
            guard let n = JSON.number(raw), n.isFinite else { throw fail("expected a number") }
            return .number(n)
        case .integer:
            guard let n = JSON.number(raw), n == n.rounded(), abs(n) < 1e12 else { throw fail("expected an integer") }
            return .integer(Int(n))
        case .toggle:
            guard let b = JSON.bool(raw) else { throw fail("expected true or false") }
            return .bool(b)
        case .choice(let choices):
            guard let s = raw as? String else {
                throw fail("expected one of: \(choices.map(\.value).joined(separator: ", "))")
            }
            if let c = choices.first(where: { $0.value == s })
                ?? choices.first(where: { $0.value.caseInsensitiveCompare(s) == .orderedSame })
                ?? choices.first(where: { $0.label.caseInsensitiveCompare(s) == .orderedSame }) {
                return .string(c.value)
            }
            throw fail("'\(s)' is not one of: \(choices.map(\.value).joined(separator: ", "))")
        case .text:
            if let s = raw as? String { return .string(s) }
            if !JSON.isBool(raw), let n = raw as? NSNumber { return .string(n.stringValue) }
            throw fail("expected a string")
        }
    }

    static func expandPath(_ path: String) -> URL {
        let expanded = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded).standardizedFileURL }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(expanded).standardizedFileURL
    }
}

// MARK: - Resources

enum Resources {
    static let list: [[String: Any]] = [
        [
            "uri": "macslice://project", "name": "project", "title": "Current project",
            "description": "Objects on the bed and the active printer / filament / process (same data as get_project).",
            "mimeType": "application/json",
        ],
        [
            "uri": "macslice://slice-report", "name": "slice-report", "title": "Slice report",
            "description": "Statistics of the current slice (time, filament, per-feature breakdown). Empty until slice has run.",
            "mimeType": "application/json",
        ],
        [
            "uri": "macslice://gcode", "name": "gcode", "title": "G-code",
            "description": "Full G-code of the current slice. Can be large; prefer get_gcode_excerpt for inspection.",
            "mimeType": "text/x-gcode",
        ],
    ]

    static func read(uri: String, server: MCPServer) async throws -> [String: Any]? {
        switch uri {
        case "macslice://project":
            let json = await ToolCatalog.projectSummary(server)
            return ["uri": uri, "mimeType": "application/json", "text": JSON.string(json, pretty: true)]
        case "macslice://slice-report":
            let json: [String: Any]
            if let r = await server.host.lastSliceResult() {
                json = Describe.stats(r, detailed: true)
            } else {
                json = ["sliced": false, "hint": "Call the slice tool first."]
            }
            return ["uri": uri, "mimeType": "application/json", "text": JSON.string(json, pretty: true)]
        case "macslice://gcode":
            guard let r = await server.host.lastSliceResult() else {
                return ["uri": uri, "mimeType": "text/x-gcode", "text": "; No current slice. Call the slice tool first.\n"]
            }
            return ["uri": uri, "mimeType": "text/x-gcode", "text": ToolCatalog.gcode(server, r).text]
        default:
            return nil
        }
    }
}

// MARK: - Prompts

enum Prompts {
    static let list: [[String: Any]] = [
        [
            "name": "prepare_print",
            "title": "Prepare a print",
            "description": "Load a model, orient and place it, choose sensible settings, slice, and report the result.",
            "arguments": [
                ["name": "model_path", "description": "Path to an STL / OBJ / 3MF file (optional if objects are already loaded).", "required": false],
                ["name": "goal", "description": "What matters most: e.g. 'strong functional part', 'fast draft', 'best surface quality'.", "required": false],
            ],
        ],
        [
            "name": "troubleshoot_print",
            "title": "Troubleshoot a print problem",
            "description": "Suggest and apply setting changes for a described print defect.",
            "arguments": [
                ["name": "problem", "description": "The defect, e.g. 'stringing', 'warping corners', 'weak layer adhesion'.", "required": true],
            ],
        ],
    ]

    static func get(name: String, arguments: [String: Any]) -> [String: Any]? {
        func message(_ text: String) -> [String: Any] {
            ["role": "user", "content": ["type": "text", "text": text]]
        }
        switch name {
        case "prepare_print":
            let path = (arguments["model_path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let goal = (arguments["goal"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "a reliable, good-looking print"
            let load = path.map { "Import the model at \($0) with import_model." }
                ?? "Use the objects already in the project (check with get_project)."
            return [
                "description": "Prepare a print in MacSlice",
                "messages": [message("""
                Prepare a 3D print in MacSlice. Goal: \(goal).
                1. \(load)
                2. Run analyze_object on each object. If it reports large overhangs, try lay_flat and re-analyze; \
                enable supports (process.supportEnabled) only if overhangs remain. Fix anything outside the build volume.
                3. If there are several objects, call arrange_objects.
                4. Pick a process preset that fits the goal (list_presets kind=process, select_preset), then fine-tune \
                with set_settings (use list_settings to discover keys). Explain each change briefly.
                5. Call slice, then summarise time, filament, cost and any warnings from the report.
                6. Ask where to save the G-code before calling export_gcode.
                """)],
            ]
        case "troubleshoot_print":
            let problem = (arguments["problem"] as? String) ?? "an unspecified print defect"
            return [
                "description": "Troubleshoot a print problem in MacSlice",
                "messages": [message("""
                My print has this problem: \(problem).
                Inspect the current project (get_project) and the relevant settings (list_settings / get_settings), \
                explain the most likely causes, then propose specific setting changes with before → after values. \
                After I agree, apply them with set_settings, re-slice, and compare the new slice report with the old one.
                """)],
            ]
        default:
            return nil
        }
    }
}
