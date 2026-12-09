import Foundation
import SliceKit

// MARK: - Internal plumbing

/// Typed access to one field of `PrintSettings`.
private enum Accessor {
    case double(WritableKeyPath<PrintSettings, Double>)
    /// Optional number exposed as a plain number where 0 means "unset".
    case optionalDouble(WritableKeyPath<PrintSettings, Double?>)
    case int(WritableKeyPath<PrintSettings, Int>)
    case bool(WritableKeyPath<PrintSettings, Bool>)
    case string(WritableKeyPath<PrintSettings, String>)
    case choice(get: (PrintSettings) -> String, set: (inout PrintSettings, String) -> Void)
}

private struct Entry: @unchecked Sendable {
    let descriptor: SettingDescriptor
    let accessor: Accessor
}

/// Collects entries for one category/group at a time.
private struct Builder {
    var entries: [Entry] = []
    var category: SettingCategory = .process
    var group: String = ""

    mutating func section(_ category: SettingCategory, _ group: String) {
        self.category = category
        self.group = group
    }

    private mutating func add(_ name: String, _ label: String, _ help: String, unit: String,
                              kind: SettingKind, advanced: Bool, accessor: Accessor) {
        let d = SettingDescriptor(key: "\(category.rawValue).\(name)", label: label, help: help, unit: unit,
                                  category: category, group: group, kind: kind, isAdvanced: advanced)
        entries.append(Entry(descriptor: d, accessor: accessor))
    }

    mutating func number(_ name: String, _ kp: WritableKeyPath<PrintSettings, Double>, _ label: String,
                         unit: String = "", _ range: ClosedRange<Double>, step: Double,
                         advanced: Bool = false, _ help: String) {
        add(name, label, help, unit: unit,
            kind: .number(min: range.lowerBound, max: range.upperBound, step: step),
            advanced: advanced, accessor: .double(kp))
    }

    mutating func optionalNumber(_ name: String, _ kp: WritableKeyPath<PrintSettings, Double?>, _ label: String,
                                 unit: String = "", _ range: ClosedRange<Double>, step: Double,
                                 advanced: Bool = false, _ help: String) {
        add(name, label, help, unit: unit,
            kind: .number(min: range.lowerBound, max: range.upperBound, step: step),
            advanced: advanced, accessor: .optionalDouble(kp))
    }

    mutating func integer(_ name: String, _ kp: WritableKeyPath<PrintSettings, Int>, _ label: String,
                          unit: String = "", _ range: ClosedRange<Int>,
                          advanced: Bool = false, _ help: String) {
        add(name, label, help, unit: unit, kind: .integer(min: range.lowerBound, max: range.upperBound),
            advanced: advanced, accessor: .int(kp))
    }

    mutating func toggle(_ name: String, _ kp: WritableKeyPath<PrintSettings, Bool>, _ label: String,
                         advanced: Bool = false, _ help: String) {
        add(name, label, help, unit: "", kind: .toggle, advanced: advanced, accessor: .bool(kp))
    }

    mutating func text(_ name: String, _ kp: WritableKeyPath<PrintSettings, String>, _ label: String,
                       multiline: Bool = false, advanced: Bool = false, _ help: String) {
        add(name, label, help, unit: "", kind: .text(multiline: multiline), advanced: advanced, accessor: .string(kp))
    }

    mutating func choice<E: RawRepresentable & CaseIterable>(
        _ name: String, _ kp: WritableKeyPath<PrintSettings, E>, _ label: String,
        advanced: Bool = false, _ help: String, labels: (E) -> String
    ) where E.RawValue == String {
        let choices = E.allCases.map { SettingChoice(value: $0.rawValue, label: labels($0)) }
        add(name, label, help, unit: "", kind: .choice(choices), advanced: advanced,
            accessor: .choice(get: { $0[keyPath: kp].rawValue },
                              set: { settings, raw in
                                  if let v = E(rawValue: raw) { settings[keyPath: kp] = v }
                              }))
    }
}

// MARK: - Schema definition

private func buildEntries() -> [Entry] {
    var b = Builder()

    // ───────────── Process ─────────────

    b.section(.process, "Quality")
    b.number("layerHeight", \.process.layerHeight, "Layer height", unit: "mm", 0.04...0.8, step: 0.02,
             "Thickness of each printed layer. Thinner layers look smoother but take longer; keep it at or below 75% of the nozzle diameter.")
    b.number("firstLayerHeight", \.process.firstLayerHeight, "First layer height", unit: "mm", 0.08...0.8, step: 0.02,
             advanced: true,
             "Thickness of the first layer. A slightly thicker first layer (0.2–0.3 mm) sticks better and hides small bed-levelling errors.")
    b.toggle("adaptiveLayers", \.process.adaptiveLayers, "Adaptive layer height",
             "Automatically uses thin layers on curved and sloped areas and thick layers on vertical walls, giving smoother curves without slowing the whole print.")
    b.number("adaptiveMinHeight", \.process.adaptiveMinHeight, "Adaptive minimum height", unit: "mm", 0.04...0.4, step: 0.02,
             advanced: true,
             "Thinnest layer adaptive layer height may use, on the shallowest slopes.")
    b.number("adaptiveMaxHeight", \.process.adaptiveMaxHeight, "Adaptive maximum height", unit: "mm", 0.08...0.8, step: 0.02,
             advanced: true,
             "Thickest layer adaptive layer height may use, on vertical walls. Keep it at or below 75% of the nozzle diameter.")
    b.choice("seamPosition", \.process.seamPosition, "Seam position",
             "Where each wall loop starts and ends. The seam leaves a small mark, so choose where it is least visible.") {
        (v: SeamPosition) in
        switch v {
        case .aligned: return "Aligned"
        case .nearest: return "Nearest"
        case .rear: return "Rear"
        case .random: return "Random"
        case .sharpestCorner: return "Sharpest corner"
        }
    }
    b.choice("wallOrder", \.process.wallOrder, "Wall order", advanced: true,
             "Inner walls first gives better overhangs; outer wall first gives slightly better dimensional accuracy and surface finish.") {
        (v: WallOrder) in
        switch v {
        case .innerOuter: return "Inner, then outer"
        case .outerInner: return "Outer, then inner"
        }
    }
    b.number("lineWidth", \.process.lineWidth, "Line width", unit: "mm", 0...2, step: 0.01, advanced: true,
             "Default width of extruded lines. 0 picks a width automatically from the nozzle diameter (about 105%).")
    b.number("outerWallLineWidth", \.process.outerWallLineWidth, "Outer wall line width", unit: "mm", 0...2, step: 0.01,
             advanced: true,
             "Width of the visible outer wall. 0 uses the default line width; a slightly narrower line can sharpen fine detail.")
    b.number("firstLayerLineWidth", \.process.firstLayerLineWidth, "First layer line width", unit: "mm", 0...2, step: 0.01,
             advanced: true,
             "Width of lines on the first layer. 0 picks a wider line automatically (about 125% of the nozzle) for better bed adhesion.")
    b.number("infillLineWidth", \.process.infillLineWidth, "Infill line width", unit: "mm", 0...2, step: 0.01,
             advanced: true,
             "Width of sparse infill lines. 0 picks a slightly wider line automatically, which prints faster and stronger.")
    b.number("elephantFootCompensation", \.process.elephantFootCompensation, "Elephant foot compensation", unit: "mm",
             0...1, step: 0.01, advanced: true,
             "Shrinks the first layer outline by this amount to cancel the bulge caused by squishing the first layer into the bed.")
    b.toggle("thinWalls", \.process.thinWalls, "Detect thin walls", advanced: true,
             "Prints features narrower than two line widths as a single line of matching width instead of leaving them out. Turn off if thin fins come out stringy.")
    b.toggle("gapFill", \.process.gapFill, "Fill gaps", advanced: true,
             "Fills the narrow slivers left between walls, and between walls and infill, with lines of matching width. Makes thin parts solid and stronger.")
    b.toggle("ironing", \.process.ironing, "Ironing",
             "Runs the hot nozzle over top surfaces a second time with very little flow to leave them glassy smooth. Adds print time.")
    b.number("ironingFlow", \.process.ironingFlow, "Ironing flow", 0.02...0.5, step: 0.01, advanced: true,
             "Fraction of normal flow extruded while ironing. Raise it if the surface shows gaps, lower it if it looks over-filled.")
    b.number("ironingSpacing", \.process.ironingSpacing, "Ironing line spacing", unit: "mm", 0.05...1, step: 0.01,
             advanced: true,
             "Distance between ironing passes. Smaller spacing is smoother but slower.")
    b.number("ironingSpeed", \.process.ironingSpeed, "Ironing speed", unit: "mm/s", 5...200, step: 5, advanced: true,
             "Nozzle speed while ironing. Slow speeds give the smoothest finish.")
    b.toggle("fuzzySkin", \.process.fuzzySkin, "Fuzzy skin",
             "Jitters the outer wall to create a rough, textured surface that hides layer lines and improves grip.")
    b.number("fuzzySkinThickness", \.process.fuzzySkinThickness, "Fuzzy skin thickness", unit: "mm", 0.05...1.5, step: 0.05,
             advanced: true,
             "How far the outer wall is allowed to wander in and out. Larger values give a coarser texture.")
    b.number("fuzzySkinPointDistance", \.process.fuzzySkinPointDistance, "Fuzzy skin point distance", unit: "mm",
             0.1...5, step: 0.1, advanced: true,
             "Average distance between the random points along the wall. Smaller values give a finer, denser texture.")

    b.section(.process, "Strength")
    b.integer("wallCount", \.process.wallCount, "Walls", 1...20,
              "Number of perimeter loops around each layer. More walls add strength far more effectively than more infill.")
    b.integer("topLayers", \.process.topLayers, "Top layers", 0...50,
              "Number of solid layers closing the top of the model. Use more with thin layers or low infill to avoid gaps and pillowing.")
    b.integer("bottomLayers", \.process.bottomLayers, "Bottom layers", 0...50,
              "Number of solid layers at the bottom of the model.")
    b.number("infillDensity", \.process.infillDensity, "Infill density", unit: "%", 0...100, step: 5,
             "How much of the interior is filled. 10–20% suits most prints; raise it for parts that carry load.")
    b.choice("infillPattern", \.process.infillPattern, "Infill pattern",
             "Shape of the interior fill. Grid and lines are fast; gyroid and cubic are strong in every direction; honeycomb is stiff but slow.") {
        (v: InfillPattern) in
        switch v {
        case .grid: return "Grid"
        case .lines: return "Lines"
        case .triangles: return "Triangles"
        case .cubic: return "Cubic"
        case .gyroid: return "Gyroid"
        case .honeycomb: return "Honeycomb"
        case .concentric: return "Concentric"
        }
    }
    b.number("infillAngle", \.process.infillAngle, "Infill angle", unit: "°", 0...180, step: 5, advanced: true,
             "Direction of infill and solid fill lines relative to the X axis. 45° spreads load evenly across both machine axes.")
    b.number("infillOverlap", \.process.infillOverlap, "Infill / wall overlap", unit: "%", 0...60, step: 1, advanced: true,
             "How far infill extends into the innermost wall, as a percentage of line width. More overlap bonds infill to walls more strongly.")
    b.number("solidInfillBelowArea", \.process.solidInfillBelowArea, "Solid infill below area", unit: "mm²", 0...1000,
             step: 5, advanced: true,
             "Infill regions smaller than this are filled solid, because a sparse pattern has no room to form in them. 0 turns this off.")
    b.toggle("ensureVerticalShells", \.process.ensureVerticalShells, "Ensure vertical shell thickness", advanced: true,
             "Adds solid fill under and over sloping walls, where the walls of neighbouring layers no longer line up, so the shell stays as thick on a slope as on a vertical face.")
    b.choice("topSurfacePattern", \.process.topSurfacePattern, "Top surface pattern", advanced: true,
             "Monotonic prints every line in the same direction for an even sheen; concentric follows the outline of the surface.") {
        (v: SurfacePattern) in
        switch v {
        case .monotonic: return "Monotonic lines"
        case .concentric: return "Concentric"
        }
    }
    b.choice("bottomSurfacePattern", \.process.bottomSurfacePattern, "Bottom surface pattern", advanced: true,
             "Pattern of the first layer and other downward-facing surfaces.") {
        (v: SurfacePattern) in
        switch v {
        case .monotonic: return "Monotonic lines"
        case .concentric: return "Concentric"
        }
    }
    b.toggle("spiralVase", \.process.spiralVase, "Spiral vase",
             "Prints the model as one continuous outer wall that rises steadily, with a solid bottom and no infill or top. For seamless vases and lampshades; one object at a time.")

    b.section(.process, "Speed")
    b.number("firstLayerSpeed", \.process.firstLayerSpeed, "First layer", unit: "mm/s", 5...300, step: 5, advanced: true,
             "Speed for everything on the first layer. Slow first layers stick far more reliably.")
    b.number("outerWallSpeed", \.process.outerWallSpeed, "Outer wall", unit: "mm/s", 5...1000, step: 5, advanced: true,
             "Speed of the visible outer wall. Slower gives a cleaner surface with less ringing.")
    b.number("innerWallSpeed", \.process.innerWallSpeed, "Inner walls", unit: "mm/s", 5...1000, step: 5, advanced: true,
             "Speed of the hidden inner walls.")
    b.number("sparseInfillSpeed", \.process.sparseInfillSpeed, "Sparse infill", unit: "mm/s", 5...1000, step: 5,
             advanced: true,
             "Speed of interior infill. It is hidden, so it can be fast; the filament's maximum volumetric speed still caps it.")
    b.number("solidInfillSpeed", \.process.solidInfillSpeed, "Solid infill", unit: "mm/s", 5...1000, step: 5,
             advanced: true,
             "Speed of the solid layers under top surfaces and above bottom surfaces.")
    b.number("topSurfaceSpeed", \.process.topSurfaceSpeed, "Top surface", unit: "mm/s", 5...1000, step: 5, advanced: true,
             "Speed of the final, visible top layer. Slower gives a smoother finish.")
    b.number("bridgeSpeed", \.process.bridgeSpeed, "Bridges", unit: "mm/s", 5...300, step: 5, advanced: true,
             "Speed for lines printed over thin air. Slow, well-cooled bridges sag less.")
    b.number("supportSpeed", \.process.supportSpeed, "Supports", unit: "mm/s", 5...1000, step: 5, advanced: true,
             "Speed of support structures.")
    b.number("gapFillSpeed", \.process.gapFillSpeed, "Gap fill", unit: "mm/s", 5...300, step: 5, advanced: true,
             "Speed for thin-wall and gap-fill lines. Their width changes along the line, so they print best at a moderate speed.")
    b.number("travelSpeed", \.process.travelSpeed, "Travel", unit: "mm/s", 10...1000, step: 10, advanced: true,
             "Speed of non-printing moves. Limited by the printer's maximum travel speed.")
    b.number("defaultAcceleration", \.process.defaultAcceleration, "Acceleration", unit: "mm/s²", 100...50000, step: 100,
             advanced: true,
             "Acceleration for most printing moves. Limited by the printer's maximum acceleration.")
    b.number("outerWallAcceleration", \.process.outerWallAcceleration, "Outer wall acceleration", unit: "mm/s²",
             100...50000, step: 100, advanced: true,
             "Acceleration for outer walls. Lower values reduce ringing on visible surfaces.")
    b.number("firstLayerAcceleration", \.process.firstLayerAcceleration, "First layer acceleration", unit: "mm/s²",
             100...50000, step: 100, advanced: true,
             "Acceleration on the first layer. Gentle acceleration helps the first layer stay stuck.")
    b.number("travelAcceleration", \.process.travelAcceleration, "Travel acceleration", unit: "mm/s²",
             100...50000, step: 100, advanced: true,
             "Acceleration for non-printing moves.")

    b.section(.process, "Support")
    b.toggle("supportEnabled", \.process.supportEnabled, "Generate supports",
             "Builds removable scaffolding under overhangs that would otherwise print in mid-air.")
    b.choice("supportStyle", \.process.supportStyle, "Support style",
             "Normal supports are a dense scaffold directly under overhangs. Tree supports grow branches around the model, use less material and are easier to remove from organic shapes.") {
        (v: SupportStyle) in
        switch v {
        case .normal: return "Normal"
        case .tree: return "Tree"
        }
    }
    b.number("supportOverhangAngle", \.process.supportOverhangAngle, "Overhang angle", unit: "°", 0...89, step: 1,
             "Overhangs leaning further than this from vertical get support. 45° is a safe default; well-cooled PLA often manages 55–60°.")
    b.toggle("supportOnBuildPlateOnly", \.process.supportOnBuildPlateOnly, "On build plate only",
             "Only creates supports that start on the bed, never on top of the model. Avoids marks on the model but leaves some overhangs unsupported.")
    b.number("supportDensity", \.process.supportDensity, "Support density", unit: "%", 5...100, step: 5, advanced: true,
             "How closely support lines are spaced. Denser supports hold overhangs better but are harder to remove.")
    b.choice("supportPattern", \.process.supportPattern, "Support pattern", advanced: true,
             "Zigzag is quick and peels off in one piece; lines are easiest to break away; grid is the sturdiest for tall supports.") {
        (v: SupportPattern) in
        switch v {
        case .lines: return "Lines"
        case .grid: return "Grid"
        case .zigzag: return "Zigzag"
        }
    }
    b.number("supportZGap", \.process.supportZGap, "Top Z gap", unit: "mm", 0...2, step: 0.01, advanced: true,
             "Vertical gap between the support and the model. A larger gap makes supports easier to remove but the supported surface rougher.")
    b.number("supportXYGap", \.process.supportXYGap, "XY gap", unit: "mm", 0...5, step: 0.05, advanced: true,
             "Horizontal clearance between supports and the model's walls so they do not fuse together.")
    b.integer("supportInterfaceLayers", \.process.supportInterfaceLayers, "Interface layers", 0...10, advanced: true,
              "Number of dense layers at the top of the support, right under the model. They give the supported surface a smoother finish.")

    b.section(.process, "Adhesion")
    b.choice("adhesionType", \.process.adhesionType, "Bed adhesion",
             "A skirt primes the nozzle with loops around the print. A brim attaches a flat rim to the first layer to stop corners lifting and help small parts stay put.") {
        (v: AdhesionType) in
        switch v {
        case .none: return "None"
        case .skirt: return "Skirt"
        case .brim: return "Brim"
        }
    }
    b.number("brimWidth", \.process.brimWidth, "Brim width", unit: "mm", 0...50, step: 1, advanced: true,
             "Width of the brim around the first layer. Wider brims hold warp-prone materials such as ABS down more firmly.")
    b.integer("skirtLoops", \.process.skirtLoops, "Skirt loops", 0...20, advanced: true,
              "Number of loops printed around the model before it starts, to prime the nozzle.")
    b.number("skirtDistance", \.process.skirtDistance, "Skirt distance", unit: "mm", 0...50, step: 0.5, advanced: true,
             "Gap between the skirt and the model.")

    b.integer("raftLayers", \.process.raftLayers, "Raft layers", 0...10, advanced: true,
              "Prints the model on a disposable platform of this many layers. Helps warp-prone materials and uneven beds. 0 turns the raft off.")
    b.number("raftMargin", \.process.raftMargin, "Raft margin", unit: "mm", 0...30, step: 0.5, advanced: true,
             "How far the raft sticks out beyond the model's first layer. A wider raft grips the bed better.")
    b.number("raftGap", \.process.raftGap, "Raft air gap", unit: "mm", 0...1, step: 0.01, advanced: true,
             "Vertical gap between the raft and the model. A larger gap peels off more easily but leaves a rougher underside.")

    b.section(.process, "Travel")
    b.toggle("retractOnlyWhenCrossingWalls", \.process.retractOnlyWhenCrossingWalls, "Retract only when crossing walls",
             advanced: true,
             "Skips retraction for travel moves that stay inside infill, where a little oozing is invisible. Saves time and extruder wear.")

    b.section(.process, "Multi-material")
    b.toggle("wipeTower", \.process.wipeTower, "Wipe tower", advanced: true,
             "Prints a small tower where the nozzle purges the old colour after each filament change. Only used when the print needs more than one filament.")
    b.number("wipeTowerX", \.process.wipeTowerX, "Wipe tower X", unit: "mm", 0...2000, step: 1, advanced: true,
             "Position of the wipe tower's front-left corner, measured from the left edge of the bed.")
    b.number("wipeTowerY", \.process.wipeTowerY, "Wipe tower Y", unit: "mm", 0...2000, step: 1, advanced: true,
             "Position of the wipe tower's front-left corner, measured from the front edge of the bed.")
    b.number("wipeTowerWidth", \.process.wipeTowerWidth, "Wipe tower width", unit: "mm", 10...200, step: 1, advanced: true,
             "Width of the wipe tower. A wider tower is more stable on tall prints but takes more bed space.")
    b.number("purgeVolume", \.process.purgeVolume, "Purge volume", unit: "mm³", 0...1000, step: 5, advanced: true,
             "Filament pushed out after each automatic change to flush the previous colour. Raise it if colours bleed into each other, especially dark to light. Every change costs this much filament and the time to melt it, so it adds up on prints that change filament on every layer.")
    b.number("manualPurgeVolume", \.process.manualPurgeVolume, "Prime after manual swap", unit: "mm³", 0...1000, step: 5, advanced: true,
             "Filament pushed out on the wipe tower after a manual filament swap. The printer's own change routine has already flushed the old colour, so a small amount is enough to get the nozzle flowing again.")

    b.section(.process, "Output")
    b.toggle("arcFitting", \.process.arcFitting, "Arc fitting", advanced: true,
             "Replaces runs of short segments on curves with G2/G3 arc commands. Smaller files and smoother motion, but the firmware must support arcs (Klipper needs gcode_arcs enabled).")
    b.number("arcTolerance", \.process.arcTolerance, "Arc tolerance", unit: "mm", 0.005...0.5, step: 0.005, advanced: true,
             "Largest distance a fitted arc may stray from the original path. Smaller values follow the model more closely but fit fewer arcs.")

    b.section(.process, "Calibration")
    b.choice("calibration", \.process.calibration, "Calibration print", advanced: true,
             "Sweeps one parameter up the print in bands so you can pick the best value by eye. Normally set from the Calibration menu; leave Off for real prints.") {
        (v: CalibrationMode) in v.displayName
    }
    b.number("calibrationStart", \.process.calibrationStart, "Start value", 0...500, step: 0.01, advanced: true,
             "Value of the swept parameter in the lowest band: °C for temperature, mm for retraction, mm³/s for flow, or the pressure advance factor.")
    b.number("calibrationStep", \.process.calibrationStep, "Step per band", -100...100, step: 0.01, advanced: true,
             "How much the swept parameter changes from one band to the next. Negative values count down.")
    b.number("calibrationBandHeight", \.process.calibrationBandHeight, "Band height", unit: "mm", 0.5...50, step: 0.5, advanced: true,
             "Height of each band. Match it to the blocks or markings on the calibration model.")

    // ───────────── Filament ─────────────

    b.section(.filament, "Material")
    b.text("type", \.filament.type, "Material type",
           "Material family, such as PLA, PETG, ABS, ASA or TPU. Written to the G-code so the printer can show it.")
    b.text("colorHex", \.filament.colorHex, "Color",
           "Display colour of the filament as #RRGGBB. Only affects how models look on screen.")
    b.number("diameter", \.filament.diameter, "Diameter", unit: "mm", 1...3.5, step: 0.01, advanced: true,
             "Filament diameter: 1.75 mm for nearly all current printers, 2.85 mm for some older machines. Measure with calipers for the best accuracy.")
    b.number("density", \.filament.density, "Density", unit: "g/cm³", 0.5...5, step: 0.01, advanced: true,
             "Material density, used to estimate the weight of filament a print uses.")
    b.number("costPerKg", \.filament.costPerKg, "Cost", unit: "/kg", 0...2000, step: 1,
             "Price of one kilogram of this filament, used to estimate what a print costs.")

    b.section(.filament, "Temperature")
    b.number("nozzleTemp", \.filament.nozzleTemp, "Nozzle", unit: "°C", 150...500, step: 5,
             "Nozzle temperature after the first layer. Follow the range printed on the spool; hotter improves layer bonding, cooler reduces stringing.")
    b.number("nozzleTempFirstLayer", \.filament.nozzleTempFirstLayer, "Nozzle, first layer", unit: "°C", 150...500, step: 5,
             "Nozzle temperature for the first layer. Usually 5 °C hotter than the rest to help it stick.")
    b.number("bedTemp", \.filament.bedTemp, "Bed", unit: "°C", 0...150, step: 5,
             "Bed temperature after the first layer. 0 leaves the bed off.")
    b.number("bedTempFirstLayer", \.filament.bedTempFirstLayer, "Bed, first layer", unit: "°C", 0...150, step: 5,
             "Bed temperature for the first layer. 0 leaves the bed off.")

    b.section(.filament, "Cooling")
    b.number("fanSpeed", \.filament.fanSpeed, "Fan speed", unit: "%", 0...100, step: 5,
             "Part-cooling fan speed for normal printing. PLA wants full cooling; ABS and ASA want very little to avoid warping and weak layers.")
    b.number("maxFanSpeed", \.filament.maxFanSpeed, "Fan speed for short layers", unit: "%", 0...100, step: 5, advanced: true,
             "Fan speed for layers that print faster than the minimum layer time. A value below Fan speed leaves the fan at Fan speed on every layer.")
    b.number("fanBelowLayerTime", \.filament.fanBelowLayerTime, "More fan below layer time", unit: "s", 0...300, step: 1,
             advanced: true,
             "Layers shorter than this get more fan: it rises from Fan speed to the short-layer speed as the layer time falls to the minimum layer time. 0 gives only layers under the minimum more fan.")
    b.number("bridgeFanSpeed", \.filament.bridgeFanSpeed, "Bridge fan speed", unit: "%", 0...100, step: 5, advanced: true,
             "Fan speed while printing bridges. Extra cooling helps bridges set before they sag.")
    b.integer("disableFanFirstLayers", \.filament.disableFanFirstLayers, "Fan off for first layers", 0...20, advanced: true,
              "The fan stays off for this many layers so the first layers stay warm and bond to the bed.")
    b.integer("fullFanSpeedLayer", \.filament.fullFanSpeedLayer, "Full fan at layer", 0...50, advanced: true,
              "The fan grows evenly from the first layer it runs on to full strength at this layer. 0 switches it on at full strength.")
    b.number("minLayerTime", \.filament.minLayerTime, "Minimum layer time", unit: "s", 0...120, step: 1, advanced: true,
             "Layers that would finish faster than this are slowed down so the plastic underneath has time to cool: the fastest moves are capped first, bridges never. Measured as path length over speed, so the printer takes a little longer. Matters most on small parts.")
    b.number("minPrintSpeed", \.filament.minPrintSpeed, "Minimum print speed", unit: "mm/s", 1...100, step: 1, advanced: true,
             "Slowest speed the minimum layer time is allowed to slow a move down to. A layer that is still too short at this speed stays short.")

    b.section(.filament, "Flow")
    b.number("flowRatio", \.filament.flowRatio, "Flow ratio", 0.5...1.5, step: 0.01, advanced: true,
             "Extrusion multiplier. Lower it slightly if top surfaces look over-filled or dimensions come out large; raise it if you see gaps.")
    b.number("maxVolumetricSpeed", \.filament.maxVolumetricSpeed, "Max volumetric speed", unit: "mm³/s", 0.5...80, step: 0.5,
             "The most plastic the hotend can melt per second with this filament. Print speeds are capped so this is never exceeded.")
    b.number("pressureAdvance", \.filament.pressureAdvance, "Pressure advance", 0...2, step: 0.001, advanced: true,
             "Pressure / linear advance value sent to the firmware to sharpen corners. 0 leaves the printer's own setting untouched.")
    b.optionalNumber("retractLengthOverride", \.filament.retractLengthOverride, "Retraction length override", unit: "mm",
                     0...15, step: 0.1, advanced: true,
                     "Retraction length to use with this filament instead of the printer's value, for example a short retraction for flexible TPU. 0 uses the printer setting.")

    // ───────────── Printer ─────────────

    b.section(.printer, "Machine")
    b.number("bedWidth", \.printer.bedWidth, "Bed width (X)", unit: "mm", 50...2000, step: 1,
             "Printable width of the bed along X. For a round bed, enter the diameter.")
    b.number("bedDepth", \.printer.bedDepth, "Bed depth (Y)", unit: "mm", 50...2000, step: 1,
             "Printable depth of the bed along Y. For a round bed, enter the diameter.")
    b.number("maxHeight", \.printer.maxHeight, "Max height (Z)", unit: "mm", 50...2000, step: 1,
             "Tallest object the printer can build.")
    b.choice("bedShape", \.printer.bedShape, "Bed shape", advanced: true,
             "Rectangular for most printers; circular for delta printers.") {
        (v: BedShape) in
        switch v {
        case .rectangular: return "Rectangular"
        case .circular: return "Circular"
        }
    }
    b.toggle("originAtCenter", \.printer.originAtCenter, "Origin at bed centre", advanced: true,
             "Turn on when the printer's X0 Y0 is the middle of the bed (delta printers and a few others) rather than the front-left corner.")
    b.text("unprintableAreas", \.printer.unprintableAreas, "Unprintable areas", advanced: true,
           "Parts of the plate the printer cannot print on, such as a purge chute or cutter corner. Rectangles separated by semicolons, each as x, y, width, depth in mm from the front-left corner of the bed: for example 0,0,18,28. Leave empty when the whole plate can be used. Objects are arranged clear of these areas, the skirt, purge line and wipe tower avoid them, and a part, brim, raft or support that reaches into one gives a warning.")
    b.number("nozzleDiameter", \.printer.nozzleDiameter, "Nozzle diameter", unit: "mm", 0.1...2, step: 0.05,
             "Diameter of the installed nozzle. Automatic line widths and the sensible layer height range follow from it.")
    b.choice("flavor", \.printer.flavor, "G-code flavor",
             "Firmware dialect the G-code is written for. Affects acceleration, pressure-advance and similar commands.") {
        (v: GCodeFlavor) in
        switch v {
        case .marlin: return "Marlin"
        case .klipper: return "Klipper"
        case .reprapFirmware: return "RepRapFirmware"
        }
    }
    b.toggle("heatedBed", \.printer.heatedBed, "Heated bed", advanced: true,
             "Turn off for printers without a heated bed so no bed-temperature commands are written.")

    b.section(.printer, "Limits")
    b.number("maxPrintSpeed", \.printer.maxPrintSpeed, "Max print speed", unit: "mm/s", 10...1500, step: 10, advanced: true,
             "Fastest the machine should move while extruding. Process speeds above this are clamped.")
    b.number("maxTravelSpeed", \.printer.maxTravelSpeed, "Max travel speed", unit: "mm/s", 10...1500, step: 10, advanced: true,
             "Fastest the machine should move without extruding. Travel speeds above this are clamped.")
    b.number("maxAcceleration", \.printer.maxAcceleration, "Max acceleration", unit: "mm/s²", 100...100000, step: 100,
             advanced: true,
             "Highest acceleration the machine handles reliably. Process accelerations above this are clamped.")
    b.number("jerk", \.printer.jerk, "Jerk", unit: "mm/s", 1...50, step: 0.5, advanced: true,
             "Largest instant speed change at a corner. Only used for the print-time estimate.")
    b.number("maxZSpeed", \.printer.maxZSpeed, "Max Z speed", unit: "mm/s", 1...1000, step: 1, advanced: true,
             "Fastest the Z axis moves. Affects the time estimate for z-hops and layer changes.")
    b.number("maxZAcceleration", \.printer.maxZAcceleration, "Max Z acceleration", unit: "mm/s²", 20...20000, step: 10,
             advanced: true, "Z-axis acceleration. Affects the time estimate for z-hops and layer changes.")
    b.number("maxRetractAcceleration", \.printer.maxRetractAcceleration, "Retraction acceleration", unit: "mm/s²",
             100...50000, step: 50, advanced: true,
             "Extruder acceleration during retraction. Only used for the print-time estimate.")
    b.number("squareCornerVelocity", \.printer.squareCornerVelocity, "Square corner velocity", unit: "mm/s",
             0.1...50, step: 0.5, advanced: true,
             "Klipper's square_corner_velocity from printer.cfg: the speed a 90° corner is taken at. Klipper printers only; used for the print-time estimate.")
    b.number("zJerk", \.printer.zJerk, "Z jerk", unit: "mm/s", 0.1...50, step: 0.1, advanced: true,
             "Largest instant speed change of the Z axis (Marlin M205 Z). Only used for the print-time estimate.")
    b.number("eJerk", \.printer.eJerk, "Extruder jerk", unit: "mm/s", 0.1...50, step: 0.5, advanced: true,
             "Largest instant speed change of the extruder (Marlin M205 E). Only used for the print-time estimate.")
    b.number("maxExtruderSpeed", \.printer.maxExtruderSpeed, "Max extruder speed", unit: "mm/s", 1...500, step: 5,
             advanced: true,
             "Fastest the extruder feeds filament (Marlin M203 E). Retractions asked to go faster are timed at this speed. Only used for the print-time estimate.")
    b.number("maxExtruderAcceleration", \.printer.maxExtruderAcceleration, "Max extruder acceleration", unit: "mm/s²",
             100...100000, step: 100, advanced: true,
             "Hardest the extruder accelerates (Marlin M201 E). Only used for the print-time estimate.")

    b.section(.printer, "Retraction")
    b.number("retractLength", \.printer.retractLength, "Retraction length", unit: "mm", 0...15, step: 0.1,
             "How far filament is pulled back before a travel move to prevent stringing. About 0.5–1 mm for direct drive, 4–6 mm for bowden.")
    b.number("retractSpeed", \.printer.retractSpeed, "Retraction speed", unit: "mm/s", 5...150, step: 5, advanced: true,
             "How fast filament is pulled back.")
    b.number("deretractSpeed", \.printer.deretractSpeed, "Deretraction speed", unit: "mm/s", 0...150, step: 5, advanced: true,
             "How fast filament is pushed back after a travel move. 0 uses the retraction speed.")
    b.number("zHop", \.printer.zHop, "Z hop", unit: "mm", 0...5, step: 0.05,
             "Lifts the nozzle by this much during retracted travel so it does not drag across the print. 0 turns it off.")
    b.number("minTravelForRetraction", \.printer.minTravelForRetraction, "Minimum travel for retraction", unit: "mm",
             0...20, step: 0.5, advanced: true,
             "Travel moves shorter than this never retract.")

    b.section(.printer, "G-code")
    b.text("startGCode", \.printer.startGCode, "Start G-code", multiline: true, advanced: true,
           "Commands run before the print: heating, homing, levelling and priming. Placeholders such as {nozzle_temp_first_layer} and {bed_temp_first_layer} are filled in when slicing.")
    b.text("endGCode", \.printer.endGCode, "End G-code", multiline: true, advanced: true,
           "Commands run after the print: retract, move away, and switch off heaters, fan and motors.")
    b.text("toolChangeGCode", \.printer.toolChangeGCode, "Filament change G-code", multiline: true, advanced: true,
           "Commands run at every filament change. Leave empty to send T{tool}. Use M600 for a manual swap on a single-extruder printer. Placeholders: {tool}, {previous_tool}, {nozzle_temp}.")
    b.number("filamentChangeTime", \.printer.filamentChangeTime, "Filament change time", unit: "s", 0...600, step: 1, advanced: true,
             "How long one automatic filament change takes. Only used for the time estimate.")
    b.number("manualFilamentChangeTime", \.printer.manualFilamentChangeTime, "Manual swap time", unit: "s", 0...3600, step: 5, advanced: true,
             "How long one manual filament swap takes, when the filament change G-code pauses for you (for example M600). Only used for the time estimate.")

    return b.entries
}

private let schemaEntries: [Entry] = buildEntries()
private let schemaIndex: [String: Entry] = Dictionary(
    schemaEntries.map { ($0.descriptor.key, $0) }, uniquingKeysWith: { first, _ in first })

// MARK: - Public API

public enum SettingsSchema {
    /// Every user-editable setting, in display order.
    public static let all: [SettingDescriptor] = schemaEntries.map(\.descriptor)

    /// Ordered group names for a category.
    public static func groups(in category: SettingCategory) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for d in all where d.category == category {
            if seen.insert(d.group).inserted { out.append(d.group) }
        }
        return out
    }

    public static func descriptors(in category: SettingCategory, group: String) -> [SettingDescriptor] {
        all.filter { $0.category == category && $0.group == group }
    }

    public static func descriptor(for key: String) -> SettingDescriptor? {
        schemaIndex[key]?.descriptor
    }

    public static func value(for key: String, in settings: PrintSettings) -> SettingValue? {
        guard let entry = schemaIndex[key] else { return nil }
        switch entry.accessor {
        case .double(let kp): return .number(settings[keyPath: kp])
        case .optionalDouble(let kp): return .number(settings[keyPath: kp] ?? 0)
        case .int(let kp): return .integer(settings[keyPath: kp])
        case .bool(let kp): return .bool(settings[keyPath: kp])
        case .string(let kp): return .string(settings[keyPath: kp])
        case .choice(let get, _): return .string(get(settings))
        }
    }

    /// Validates (range / choice membership, numbers clamp is NOT applied — out-of-range throws) and applies.
    public static func set(_ key: String, to value: SettingValue, in settings: inout PrintSettings) throws {
        guard let entry = schemaIndex[key] else { throw SettingsError.unknownKey(key) }
        let d = entry.descriptor

        func fail(_ reason: String) -> SettingsError { .invalidValue(key: key, reason: reason) }

        switch (d.kind, entry.accessor) {
        case (.number(let lo, let hi, _), .double), (.number(let lo, let hi, _), .optionalDouble):
            guard let v = value.doubleValue else { throw fail("expected a number") }
            guard v.isFinite else { throw fail("must be a finite number") }
            let eps = 1e-9
            guard v >= lo - eps && v <= hi + eps else {
                throw fail("must be between \(SettingValue.number(lo)) and \(SettingValue.number(hi))\(d.unit.isEmpty ? "" : " " + d.unit)")
            }
            if case .double(let kp) = entry.accessor {
                settings[keyPath: kp] = v
            } else if case .optionalDouble(let kp) = entry.accessor {
                settings[keyPath: kp] = v == 0 ? nil : v
            }

        case (.integer(let lo, let hi), .int(let kp)):
            guard let v = value.intValue else { throw fail("expected a whole number") }
            guard v >= lo && v <= hi else { throw fail("must be between \(lo) and \(hi)") }
            settings[keyPath: kp] = v

        case (.toggle, .bool(let kp)):
            guard let v = value.boolValue else { throw fail("expected true or false") }
            settings[keyPath: kp] = v

        case (.choice(let choices), .choice(_, let apply)):
            guard let v = value.stringValue else { throw fail("expected one of: \(choices.map(\.value).joined(separator: ", "))") }
            guard choices.contains(where: { $0.value == v }) else {
                throw fail("\"\(v)\" is not one of: \(choices.map(\.value).joined(separator: ", "))")
            }
            apply(&settings, v)

        case (.text, .string(let kp)):
            guard let v = value.stringValue else { throw fail("expected text") }
            settings[keyPath: kp] = v

        default:
            throw fail("setting is misconfigured")
        }
    }

    // MARK: Convenience (additive)

    /// Converts a loosely-typed value (JSON number / bool / string, including numeric or boolean strings)
    /// to the type the setting expects. Returns nil when it cannot be interpreted.
    public static func coerce(_ raw: Any, for key: String) -> SettingValue? {
        guard let d = descriptor(for: key) else { return nil }
        let isJSONBool = (raw as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        switch d.kind {
        case .number:
            if let n = raw as? NSNumber, !isJSONBool { return .number(n.doubleValue) }
            if let s = raw as? String, let v = Double(s.trimmingCharacters(in: .whitespaces)) { return .number(v) }
        case .integer:
            if let n = raw as? NSNumber, !isJSONBool, let i = Int(exactly: n.doubleValue) { return .integer(i) }
            if let s = raw as? String, let v = Int(s.trimmingCharacters(in: .whitespaces)) { return .integer(v) }
        case .toggle:
            if let n = raw as? NSNumber, isJSONBool { return .bool(n.boolValue) }
            if let n = raw as? NSNumber, n.doubleValue == 0 || n.doubleValue == 1 { return .bool(n.doubleValue == 1) }
            if let s = raw as? String {
                switch s.trimmingCharacters(in: .whitespaces).lowercased() {
                case "true", "yes", "on", "1": return .bool(true)
                case "false", "no", "off", "0": return .bool(false)
                default: break
                }
            }
        case .choice(let choices):
            if let s = raw as? String {
                if choices.contains(where: { $0.value == s }) { return .string(s) }
                // Accept case-insensitive values and display labels.
                let lower = s.lowercased()
                if let match = choices.first(where: { $0.value.lowercased() == lower || $0.label.lowercased() == lower }) {
                    return .string(match.value)
                }
                return .string(s)
            }
        case .text:
            if let s = raw as? String { return .string(s) }
        }
        return nil
    }

    /// Coerces a JSON-ish value and applies it with full validation.
    public static func set(_ key: String, json raw: Any, in settings: inout PrintSettings) throws {
        guard descriptor(for: key) != nil else { throw SettingsError.unknownKey(key) }
        guard let value = coerce(raw, for: key) else {
            throw SettingsError.invalidValue(key: key, reason: "value has the wrong type")
        }
        try set(key, to: value, in: &settings)
    }

    // MARK: Filament slots

    // `PrintSettings.extraFilaments` (slots 1…) is a list, not a scalar setting, so it has no descriptor of
    // its own: slots are added and removed as a whole. `filament.*` keys address slot 0 unless a slot is given.

    /// Value of a setting, reading `filament.*` keys from the given filament slot (0 = main filament).
    /// Returns nil for an unknown key or a slot that does not exist.
    public static func value(for key: String, in settings: PrintSettings, filamentSlot slot: Int) -> SettingValue? {
        guard slot != 0, descriptor(for: key)?.category == .filament else { return value(for: key, in: settings) }
        guard slot >= 1, slot <= settings.extraFilaments.count else { return nil }
        var scratch = settings
        scratch.filament = settings.extraFilaments[slot - 1]
        return value(for: key, in: scratch)
    }

    /// Validates and applies a value, writing `filament.*` keys to the given filament slot (0 = main filament).
    public static func set(_ key: String, to value: SettingValue, in settings: inout PrintSettings,
                           filamentSlot slot: Int) throws {
        guard slot != 0, descriptor(for: key)?.category == .filament else {
            try set(key, to: value, in: &settings)
            return
        }
        guard slot >= 1, slot <= settings.extraFilaments.count else {
            throw SettingsError.invalidValue(key: key, reason: "there is no filament slot \(slot + 1)")
        }
        var scratch = settings
        scratch.filament = settings.extraFilaments[slot - 1]
        try set(key, to: value, in: &scratch)
        settings.extraFilaments[slot - 1] = scratch.filament
    }

    /// Current value of every setting, keyed by descriptor key.
    public static func allValues(in settings: PrintSettings) -> [String: SettingValue] {
        var out: [String: SettingValue] = [:]
        out.reserveCapacity(all.count)
        for d in all {
            if let v = value(for: d.key, in: settings) { out[d.key] = v }
        }
        return out
    }
}
