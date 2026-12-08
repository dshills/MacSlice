import Foundation
import SliceKit
import SliceProfiles
import SliceMCP

// macslice — command-line companion to the MacSlice app.
//   macslice mcp                          MCP server over stdio (headless)
//   macslice slice <model…> -o out.gcode  one-shot slice

let usage = """
macslice — MacSlice command-line slicer

USAGE
  macslice mcp
      Run a Model Context Protocol server over stdio (headless project, no 3D view).
      Example client config:  { "command": "/path/to/macslice", "args": ["mcp"] }

  macslice slice <model…> [options]
      Slice one or more .stl / .obj / .3mf files and print the statistics.
      -o, --output <file>     write G-code to this file
      --printer <id>          printer preset   (see: macslice presets printer)
      --filament <id>         filament preset  (see: macslice presets filament)
      --process <id>          process preset   (see: macslice presets process)
      --set <key=value>       override a setting, repeatable (see: macslice settings)
      --arrange               auto-arrange the objects on the bed
      --json                  print the slice report as JSON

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
        for p in ProfileLibrary.printers {
            print("  \(pad(p.id, 28)) \(pad(p.name, 34)) \(Int(p.bedWidth))×\(Int(p.bedDepth))×\(Int(p.maxHeight)) mm, \(p.nozzleDiameter) mm nozzle, \(p.flavor.rawValue)")
        }
    }
    if kind == nil || kind == "filament" {
        print("FILAMENTS")
        for f in ProfileLibrary.filaments {
            print("  \(pad(f.id, 28)) \(pad(f.name, 34)) \(f.type), \(Int(f.nozzleTemp)) °C nozzle / \(Int(f.bedTemp)) °C bed")
        }
    }
    if kind == nil || kind == "process" {
        print("PROCESSES")
        for p in ProfileLibrary.processes {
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

func runSlice(_ args: [String]) async -> Int32 {
    var models: [String] = []
    var output: String?
    var presets: [(kind: String, id: String)] = []
    var overrides: [String: Any] = [:]
    var arrange = false
    var asJSON = false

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
        case "--arrange": arrange = true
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
    guard !models.isEmpty else { fail("slice needs at least one model file (see macslice --help)", code: 2) }

    let server = MCPServer(host: HeadlessHost())

    func call(_ tool: String, _ arguments: [String: Any] = [:]) async -> [String: Any] {
        let r = await server.callTool(tool, arguments: arguments)
        if r.isError && r.json == nil { fail(r.text) }
        return r.json ?? [:]
    }

    for p in presets {
        _ = await call("select_preset", ["kind": p.kind, "id": p.id])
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
    for path in models {
        let r = await call("import_model", ["path": path])
        for o in (r["added"] as? [[String: Any]]) ?? [] where (o["within_build_volume"] as? Bool) == false {
            stderrPrint("macslice: warning: '\(o["name"] ?? path)' does not fit the build volume")
        }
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

    if asJSON {
        print(MCPServer.jsonString(report, pretty: true))
        return 0
    }

    func num(_ key: String) -> String {
        guard let n = report[key] as? NSNumber else { return "–" }
        return n.doubleValue == n.doubleValue.rounded() ? String(n.intValue) : String(n.doubleValue)
    }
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
    if let path = report["gcode_path"] as? String {
        print("G-code     \(path) (\(num("gcode_bytes")) bytes)")
    } else {
        print("G-code     not written (use -o <file>)")
    }
    return 0
}

// MARK: - Entry

let arguments = Array(CommandLine.arguments.dropFirst())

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
    exit(await runSlice(Array(arguments.dropFirst())))
case "presets"?:
    runPresets(Array(arguments.dropFirst()))
case "settings"?:
    runSettings()
case let other?:
    stderrPrint("macslice: unknown command '\(other)'\n")
    stderrPrint(usage)
    exit(2)
}
