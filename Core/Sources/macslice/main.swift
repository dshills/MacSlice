import Foundation
import SliceKit
import SliceIO
import SliceProfiles
import SliceMCP

// macslice — command-line companion to the MacSlice app.
//   macslice mcp                          MCP server over stdio (headless)
//   macslice slice <model…> -o out.gcode  one-shot slice
//   macslice calibrate <test> -o out.gcode  one-shot calibration print

let usage = """
macslice — MacSlice command-line slicer

USAGE
  macslice mcp
      Run a Model Context Protocol server over stdio (headless project, no 3D view).
      Example client config:  { "command": "/path/to/macslice", "args": ["mcp"] }

  macslice slice [<model…>] [options]
      Slice one or more .stl / .obj / .3mf files and print the statistics.
      -o, --output <file>     write G-code to this file
      --project <file.3mf>    start from a saved MacSlice project (objects and settings);
                              model files are added to it, presets and --set are applied on top
      --save-project <file>   save the resulting project as a .3mf project file
      --printer <id>          printer preset   (see: macslice presets printer)
      --filament <id>         filament preset  (see: macslice presets filament)
      --process <id>          process preset   (see: macslice presets process)
      --slots <id,id,…>       multi-material: load these filaments into slots 1, 2, …;
                              the Nth model file prints from slot N (later files use slot 1)
      --set <key=value>       override a setting, repeatable (see: macslice settings)
      --arrange               auto-arrange the objects on the bed
      --json                  print the slice report as JSON

  macslice calibrate <test> [options]
      Generate a calibration print and slice it. Tests: temperature_tower, pressure_advance,
      retraction, max_flow, flow_rate, first_layer  (macslice calibrate list  describes them).
      Takes -o, --printer, --filament, --process, --set, --save-project and --json as above;
      --set is applied after the test has configured the process.

  macslice presets [printer|filament|process]
      List built-in presets.

  macslice settings
      List every setting key with its type, range and default value.

  macslice --help | --version
"""

func stderrPrint(_ s: String) {
    FileHandle.standardError.write(Data((s + "\n").utf8))
}

func fail(_ message: String, code: Int32 = 1) -> Never {
    stderrPrint("macslice: \(message)")
    exit(code)
}

func pad(_ s: String, _ width: Int) -> String {
    s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
}

// MARK: - Commands

func runPresets(_ args: [String]) {
    let kind = args.first
    if let kind, !["printer", "filament", "process"].contains(kind) {
        fail("unknown preset kind '\(kind)' (expected printer, filament or process)", code: 2)
    }
    if kind == nil || kind == "printer" {
        print("PRINTERS")
        for p in ProfileLibrary.allPrinters {
            print("  \(pad(p.id, 28)) \(pad(p.name, 34)) \(Int(p.bedWidth))×\(Int(p.bedDepth))×\(Int(p.maxHeight)) mm, \(p.nozzleDiameter) mm nozzle, \(p.flavor.rawValue)")
        }
    }
    if kind == nil || kind == "filament" {
        print("FILAMENTS")
        for f in ProfileLibrary.allFilaments {
            print("  \(pad(f.id, 28)) \(pad(f.name, 34)) \(f.type), \(Int(f.nozzleTemp)) °C nozzle / \(Int(f.bedTemp)) °C bed")
        }
    }
    if kind == nil || kind == "process" {
        print("PROCESSES")
        for p in ProfileLibrary.allProcesses {
            print("  \(pad(p.id, 28)) \(pad(p.name, 34)) \(p.layerHeight) mm layers, \(p.wallCount) walls, \(Int(p.infillDensity))% \(p.infillPattern.rawValue)")
        }
    }
}

func runSettings() {
    let defaults = ProfileLibrary.defaultSettings
    var lastHeader = ""
    for d in SettingsSchema.all {
        let header = "\(d.category.rawValue.uppercased()) — \(d.group)"
        if header != lastHeader {
            print(header)
            lastHeader = header
        }
        let kind: String
        switch d.kind {
        case .number(let min, let max, _): kind = "number \(min)…\(max)"
        case .integer(let min, let max): kind = "integer \(min)…\(max)"
        case .toggle: kind = "true|false"
        case .choice(let c): kind = c.map(\.value).joined(separator: "|")
        case .text: kind = "text"
        }
        var value = ""
        switch SettingsSchema.value(for: d.key, in: defaults) {
        case .number(let n)?: value = String(n)
        case .integer(let i)?: value = String(i)
        case .bool(let b)?: value = String(b)
        case .string(let s)?: value = s.count > 24 ? "…" : s
        case nil: break
        }
        let unit = d.unit.isEmpty ? "" : " \(d.unit)"
        print("  \(pad(d.key, 40)) \(pad(value + unit, 16)) \(kind)")
    }
}

func runCalibrationList() {
    for test in CalibrationKit.Test.allCases {
        print(pad(calibrationID(test), 20) + CalibrationKit.title(test))
        print("    " + CalibrationKit.summary(test))
    }
}

func calibrationID(_ test: CalibrationKit.Test) -> String {
    var out = ""
    for ch in test.rawValue {
        if ch.isUppercase { out += "_" + ch.lowercased() } else { out.append(ch) }
    }
    return out
}

/// `macslice slice …` (calibrate == false) and `macslice calibrate <test> …`.
func runJob(_ args: [String], calibrate: Bool) async -> Int32 {
    var models: [String] = []
    var output: String?
    var presets: [(kind: String, id: String)] = []
    var overrides: [String: Any] = [:]
    var arrange = false
    var asJSON = false
    var projectPath: String?
    var saveProjectPath: String?
    var slots: [String] = []

    var i = 0
    func value(for flag: String) -> String {
        i += 1
        guard i < args.count else { fail("\(flag) needs a value", code: 2) }
        return args[i]
    }
    while i < args.count {
        let a = args[i]
        switch a {
        case "-o", "--output": output = value(for: a)
        case "--printer": presets.append(("printer", value(for: a)))
        case "--filament": presets.append(("filament", value(for: a)))
        case "--process": presets.append(("process", value(for: a)))
        case "--set":
            let pair = value(for: a)
            guard let eq = pair.firstIndex(of: "="), eq != pair.startIndex else {
                fail("--set expects key=value, got '\(pair)'", code: 2)
            }
            overrides[String(pair[..<eq])] = String(pair[pair.index(after: eq)...])
        case "--project":
            if calibrate { fail("--project cannot be combined with calibrate (a calibration replaces the plate)", code: 2) }
            projectPath = value(for: a)
        case "--save-project": saveProjectPath = value(for: a)
        case "--slots":
            if calibrate { fail("--slots cannot be combined with calibrate", code: 2) }
            slots = value(for: a).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if slots.isEmpty { fail("--slots expects a comma-separated list of filament ids", code: 2) }
        case "--arrange":
            if calibrate { fail("--arrange cannot be combined with calibrate", code: 2) }
            arrange = true
        case "--json": asJSON = true
        case "-h", "--help":
            print(usage)
            return 0
        default:
            if a.hasPrefix("-") { fail("unknown option '\(a)' (see macslice --help)", code: 2) }
            models.append(a)
        }
        i += 1
    }
    var test: String?
    if calibrate {
        guard models.count == 1 else {
            fail(models.isEmpty ? "calibrate needs a test name (see macslice calibrate list)"
                                : "calibrate takes exactly one test name", code: 2)
        }
        test = models.removeFirst()
    } else if models.isEmpty && projectPath == nil {
        fail("slice needs at least one model file or --project (see macslice --help)", code: 2)
    }

    let server = MCPServer(host: HeadlessHost())

    func call(_ tool: String, _ arguments: [String: Any] = [:]) async -> [String: Any] {
        let r = await server.callTool(tool, arguments: arguments)
        if r.isError && r.json == nil { fail(r.text) }
        return r.json ?? [:]
    }

    if let projectPath {
        let r = await call("open_project", ["path": projectPath])
        if let note = r["note"] as? String { stderrPrint("macslice: note: \(note)") }
    }
    for p in presets {
        _ = await call("select_preset", ["kind": p.kind, "id": p.id])
    }
    if !slots.isEmpty {
        _ = await call("set_filament_slots", ["filaments": slots])
    }
    var calibration: [String: Any]?
    if let test {
        let r = await call("run_calibration", ["test": test])
        if let w = r["warning"] as? String { stderrPrint("macslice: warning: \(w)") }
        calibration = r
    }
    if !overrides.isEmpty {
        let r = await call("set_settings", ["values": overrides])
        if let rejected = r["rejected"] as? [String: Any], !rejected.isEmpty {
            for key in rejected.keys.sorted() {
                stderrPrint("macslice: --set \(key): \(rejected[key] ?? "")")
            }
            return 2
        }
    }
    for (n, path) in models.enumerated() {
        let r = await call("import_model", ["path": path])
        for o in (r["added"] as? [[String: Any]]) ?? [] {
            if (o["within_build_volume"] as? Bool) == false {
                stderrPrint("macslice: warning: '\(o["name"] ?? path)' does not fit the build volume")
            }
            if n >= 1, n < slots.count, let id = o["id"] as? String {
                _ = await call("set_object_properties", ["id": id, "filament_slot": n + 1])
            }
        }
    }
    if let saveProjectPath {
        let saved = await call("save_project", ["path": saveProjectPath])
        if !asJSON { stderrPrint("Project saved to \(saved["path"] ?? saveProjectPath)") }
    }
    if arrange {
        let r = await call("arrange_objects")
        if (r["all_fit"] as? Bool) == false {
            stderrPrint("macslice: warning: not all objects fit on the bed")
        }
    }

    if !asJSON { stderrPrint("Slicing…") }
    var report = await call("slice")
    for w in (report["warnings"] as? [String]) ?? [] {
        stderrPrint("macslice: warning: \(w)")
    }
    if let output {
        let exported = await call("export_gcode", ["path": output])
        report["gcode_path"] = exported["path"]
        report["gcode_bytes"] = exported["bytes"]
    }
    if let calibration {
        report["test"] = calibration["id"]
        report["title"] = calibration["title"]
        report["summary"] = calibration["summary"]
    }

    if asJSON {
        print(MCPServer.jsonString(report, pretty: true))
        return 0
    }

    func num(_ key: String) -> String {
        guard let n = report[key] as? NSNumber else { return "–" }
        return n.doubleValue == n.doubleValue.rounded() ? String(n.intValue) : String(n.doubleValue)
    }
    if let title = report["title"] as? String { print("Test       \(title)") }
    print("Printer    \(report["printer"] ?? "–")")
    print("Filament   \(report["filament"] ?? "–")")
    print("Process    \(report["process"] ?? "–")")
    print("Time       \(report["time_formatted"] ?? "–")")
    print("Filament   \(num("filament_m")) m  /  \(num("filament_g")) g  /  cost \(num("cost"))")
    print("Layers     \(num("layer_count"))  (height \(num("max_z_mm")) mm)")
    if let features = report["per_feature"] as? [[String: Any]], !features.isEmpty {
        print("Breakdown")
        for f in features {
            let name = f["feature"] as? String ?? ""
            let pct = (f["time_pct"] as? NSNumber)?.doubleValue ?? 0
            let secs = (f["time_seconds"] as? NSNumber)?.intValue ?? 0
            let meters = (f["filament_m"] as? NSNumber)?.doubleValue ?? 0
            let time = secs >= 3600 ? "\(secs / 3600)h \(secs % 3600 / 60)m" : (secs >= 60 ? "\(secs / 60)m \(secs % 60)s" : "\(secs)s")
            print("  \(pad(name, 20)) \(pad(time, 10)) \(pad(String(format: "%.1f%%", pct), 7)) \(String(format: "%.2f m", meters))")
        }
    }
    if let slotRows = report["per_slot"] as? [[String: Any]], slotRows.count > 1 {
        print("Filament slots  (\(num("tool_change_count")) filament changes)")
        for row in slotRows {
            let slot = (row["slot"] as? NSNumber)?.intValue ?? 0
            let meters = (row["filament_m"] as? NSNumber)?.doubleValue ?? 0
            let grams = (row["filament_g"] as? NSNumber)?.doubleValue ?? 0
            print("  \(pad("\(slot)", 3)) \(pad(row["filament"] as? String ?? "", 28)) \(pad(String(format: "%.2f m", meters), 10)) \(String(format: "%.1f g", grams))")
        }
    }
    if let cal = report["calibration"] as? [String: Any], let bands = cal["bands"] as? [[String: Any]] {
        let unit = (cal["unit"] as? String).map { " " + $0 } ?? ""
        print("Calibration  \(cal["parameter"] ?? "")")
        for b in bands {
            let from = (b["z_from_mm"] as? NSNumber)?.doubleValue ?? 0
            let to = (b["z_to_mm"] as? NSNumber)?.doubleValue ?? 0
            let v = (b["value"] as? NSNumber)?.doubleValue ?? 0
            let text = v == v.rounded() ? String(Int(v)) : String(v)
            print("  band \(pad("\(b["band"] ?? "")", 3)) Z \(pad(String(format: "%.1f–%.1f mm", from, to), 16)) \(text)\(unit)")
        }
    }
    if let summary = report["summary"] as? String { print("How to read  \(summary)") }
    if let path = report["gcode_path"] as? String {
        print("G-code     \(path) (\(num("gcode_bytes")) bytes)")
    } else {
        print("G-code     not written (use -o <file>)")
    }
    return 0
}

// MARK: - Entry

let arguments = Array(CommandLine.arguments.dropFirst())

// Printers and filaments saved in the app are available here too, under their `custom-…` ids.
if let appDefaults = UserDefaults(suiteName: "com.macslice.app") {
    ProfileLibrary.userPresets = UserPresetStore(defaults: appDefaults).load()
}

switch arguments.first {
case nil, "-h"?, "--help"?, "help"?:
    print(usage)
    exit(arguments.isEmpty ? 2 : 0)
case "--version"?, "version"?:
    print("macslice 1.0.0 (MCP \(MCPServer.protocolVersion))")
case "mcp"?:
    let server = MCPServer(host: HeadlessHost())
    await server.runStdio()
case "slice"?:
    exit(await runJob(Array(arguments.dropFirst()), calibrate: false))
case "calibrate"?:
    let rest = Array(arguments.dropFirst())
    if rest.isEmpty || rest == ["list"] {
        runCalibrationList()
        exit(rest.isEmpty ? 2 : 0)
    }
    exit(await runJob(rest, calibrate: true))
case "presets"?:
    runPresets(Array(arguments.dropFirst()))
case "settings"?:
    runSettings()
case let other?:
    stderrPrint("macslice: unknown command '\(other)'\n")
    stderrPrint(usage)
    exit(2)
}
