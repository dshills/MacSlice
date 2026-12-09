import Foundation

// MARK: - Enums

public enum GCodeFlavor: String, Codable, CaseIterable, Sendable {
    case marlin, klipper, reprapFirmware
}

public enum BedShape: String, Codable, CaseIterable, Sendable {
    case rectangular, circular
}

public enum SeamPosition: String, Codable, CaseIterable, Sendable {
    case aligned, nearest, rear, random, sharpestCorner
}

public enum WallOrder: String, Codable, CaseIterable, Sendable {
    case innerOuter, outerInner
}

public enum InfillPattern: String, Codable, CaseIterable, Sendable {
    case grid, lines, triangles, cubic, gyroid, honeycomb, concentric
}

public enum SurfacePattern: String, Codable, CaseIterable, Sendable {
    case monotonic, concentric
}

public enum SupportStyle: String, Codable, CaseIterable, Sendable {
    case normal, tree
}

public enum SupportPattern: String, Codable, CaseIterable, Sendable {
    case lines, grid, zigzag
}

public enum AdhesionType: String, Codable, CaseIterable, Sendable {
    case none, skirt, brim
}

// MARK: - Printer

/// Machine description. Start/end G-code may use placeholders in curly braces:
/// `{nozzle_temp}`, `{nozzle_temp_first_layer}`, `{bed_temp}`, `{bed_temp_first_layer}`,
/// `{bed_width}`, `{bed_depth}`, `{max_z}`, `{first_layer_height}`, `{filament_type}`,
/// `{print_min_x}`, `{print_min_y}`, `{print_max_x}`, `{print_max_y}`, `{layer_count}`, `{print_time}`,
/// `{nozzle_diameter}`, `{lift_z}` (top of the print + 1 mm) and `{park_z}` (top of the print + 49 mm), both capped at the build height.
public struct PrinterProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var vendor: String
    public var bedWidth: Double = 220
    public var bedDepth: Double = 220
    public var maxHeight: Double = 250
    public var bedShape: BedShape = .rectangular
    /// True when G-code X0/Y0 is the bed centre (delta printers). The app always works with a front-left origin.
    public var originAtCenter: Bool = false
    public var nozzleDiameter: Double = 0.4
    public var flavor: GCodeFlavor = .marlin
    public var heatedBed: Bool = true
    /// Hard limits (mm/s, mm/s²) — process speeds are clamped to these.
    public var maxPrintSpeed: Double = 200
    public var maxTravelSpeed: Double = 300
    public var maxAcceleration: Double = 5000
    /// Largest instantaneous speed change at a corner (mm/s). Used for the time estimate.
    public var jerk: Double = 9
    /// Z-axis limits (mm/s, mm/s²): z-hops are slow on lead-screw machines, which matters for the time estimate.
    public var maxZSpeed: Double = 12
    public var maxZAcceleration: Double = 500
    /// Extruder acceleration for retract and unretract moves (mm/s²).
    public var maxRetractAcceleration: Double = 5000
    /// Largest instantaneous speed change of the Z axis and of the extruder (mm/s): Marlin's `M205 Z E`.
    /// Used for the time estimate.
    public var zJerk: Double = 0.4
    public var eJerk: Double = 4.5
    /// Extruder limits (mm/s, mm/s²): Marlin's `M203 E` and `M201 E`. Used for the time estimate.
    public var maxExtruderSpeed: Double = 120
    public var maxExtruderAcceleration: Double = 5000
    /// Klipper's `square_corner_velocity` (mm/s): the speed a 90° corner is taken at. Klipper machines
    /// corner by this, not by jerk. Used for the time estimate.
    public var squareCornerVelocity: Double = 5
    public var retractLength: Double = 0.8
    public var retractSpeed: Double = 40
    public var deretractSpeed: Double = 40
    public var zHop: Double = 0.2
    /// Travel moves shorter than this never retract (mm).
    public var minTravelForRetraction: Double = 1.5
    public var startGCode: String = ""
    public var endGCode: String = ""
    /// Runs at every filament-slot change. Placeholders: `{tool}` (new slot, 0-based), `{previous_tool}`,
    /// `{nozzle_temp}` (new filament). Empty = `T{tool}`. Use `M600` for a manual filament swap on a
    /// single-extruder printer.
    public var toolChangeGCode: String = ""
    /// Seconds one automatic filament change takes (unload, load). Used for the time estimate only.
    public var filamentChangeTime: Double = 15
    /// Seconds one manual filament swap takes, when `toolChangeGCode` asks a person to do it.
    public var manualFilamentChangeTime: Double = 90
    public var notes: String = ""
    /// Parts of the plate the printer cannot print on (a purge chute, a cutter, a clip), at any
    /// height: rectangles separated by `;`, each `x, y, width, depth` in millimetres from the bed's
    /// front-left corner, for example `0,0,18,28`. Empty when the whole plate is printable.
    /// `unprintableRects` gives them parsed.
    public var unprintableAreas: String = ""

    /// True when filament is swapped by hand: the change sequence never names the new slot (for
    /// example `M600`), so the printer has one extruder and pauses for the user.
    public var manualFilamentChange: Bool {
        let t = toolChangeGCode.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && !t.contains("{tool}")
    }

    public init(id: String, name: String, vendor: String) {
        self.id = id
        self.name = name
        self.vendor = vendor
    }
}

/// Parameter swept over Z by a calibration print.
public enum CalibrationMode: String, Codable, CaseIterable, Sendable {
    case none
    /// Nozzle temperature (°C) per band.
    case temperatureTower
    /// Pressure / linear advance per band.
    case pressureAdvanceTower
    /// Retraction length (mm) per band.
    case retractionTower
    /// Volumetric flow (mm³/s) per band: print speed rises until the hotend cannot keep up.
    case flowTower

    public var displayName: String {
        switch self {
        case .none: return "Off"
        case .temperatureTower: return "Temperature tower"
        case .pressureAdvanceTower: return "Pressure advance tower"
        case .retractionTower: return "Retraction tower"
        case .flowTower: return "Max flow tower"
        }
    }
}

public extension ProcessProfile {
    /// Value of the swept calibration parameter at height `z` (mm), or nil when calibration is off.
    func calibrationValue(atZ z: Double) -> Double? {
        guard calibration != .none else { return nil }
        let band = Swift.max(0, Int((z - 1e-6) / Swift.max(0.5, calibrationBandHeight)))
        return calibrationStart + Double(band) * calibrationStep
    }
}

// MARK: - Filament

public struct FilamentProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    /// Material family, e.g. "PLA", "PETG", "ABS", "ASA", "TPU", "PA", "PC".
    public var type: String = "PLA"
    public var colorHex: String = "#2E9BFF"
    public var diameter: Double = 1.75
    /// g/cm³
    public var density: Double = 1.24
    public var costPerKg: Double = 22
    public var nozzleTemp: Double = 215
    public var nozzleTempFirstLayer: Double = 220
    public var bedTemp: Double = 60
    public var bedTempFirstLayer: Double = 60
    /// Extrusion multiplier.
    public var flowRatio: Double = 0.98
    /// mm³/s — extrusion speeds are capped so volumetric flow never exceeds this.
    public var maxVolumetricSpeed: Double = 15
    /// Part-cooling fan, percent 0–100: the speed for layers that take long enough to cool by themselves.
    public var fanSpeed: Double = 100
    public var bridgeFanSpeed: Double = 100
    /// Fan stays off for this many initial layers.
    public var disableFanFirstLayers: Int = 1
    /// Layers faster than this (seconds) are slowed down, never below `minPrintSpeed`. The time is
    /// path length over commanded speed, without acceleration (see `LayerCooling`).
    public var minLayerTime: Double = 6
    public var minPrintSpeed: Double = 10
    /// Fan for layers that print quickly, percent 0–100: a layer shorter than `minLayerTime` gets this
    /// much, and a layer shorter than `fanBelowLayerTime` something between this and `fanSpeed`.
    /// Anything below `fanSpeed` (0 by default) leaves the fan at `fanSpeed` on every layer.
    public var maxFanSpeed: Double = 0
    /// Layers shorter than this (seconds) get more fan than `fanSpeed`, rising to `maxFanSpeed` at
    /// `minLayerTime`. Below `minLayerTime` (0 by default) only layers shorter than that get more.
    public var fanBelowLayerTime: Double = 0
    /// The layer (counted from 1) on which the fan first runs at full strength; from the first layer
    /// it is on, fan and bridge fan grow evenly up to it. 0 switches the fan on at full strength.
    public var fullFanSpeedLayer: Int = 0
    /// 0 disables emitting a pressure/linear advance command.
    public var pressureAdvance: Double = 0
    /// Overrides the printer retraction length when set (e.g. flexible filaments).
    public var retractLengthOverride: Double? = nil

    public init(id: String, name: String, type: String = "PLA") {
        self.id = id
        self.name = name
        self.type = type
    }
}

// MARK: - Process

public struct ProcessProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String

    // Quality
    public var layerHeight: Double = 0.2
    public var firstLayerHeight: Double = 0.2
    public var adaptiveLayers: Bool = false
    public var adaptiveMinHeight: Double = 0.08
    public var adaptiveMaxHeight: Double = 0.28
    /// Extrusion widths in mm. 0 = automatic (derived from nozzle diameter).
    public var lineWidth: Double = 0
    public var outerWallLineWidth: Double = 0
    public var firstLayerLineWidth: Double = 0
    public var infillLineWidth: Double = 0
    public var seamPosition: SeamPosition = .aligned
    public var wallOrder: WallOrder = .innerOuter
    /// Shrinks the first layer outline to counter elephant foot (mm).
    public var elephantFootCompensation: Double = 0.1
    public var fuzzySkin: Bool = false
    public var fuzzySkinThickness: Double = 0.3
    public var fuzzySkinPointDistance: Double = 0.8
    public var ironing: Bool = false
    /// Fraction of normal flow used while ironing (0.05–0.3).
    public var ironingFlow: Double = 0.15
    public var ironingSpacing: Double = 0.15
    public var ironingSpeed: Double = 30

    // Strength
    public var wallCount: Int = 3
    public var topLayers: Int = 5
    public var bottomLayers: Int = 4
    /// Percent 0–100.
    public var infillDensity: Double = 15
    public var infillPattern: InfillPattern = .grid
    public var infillAngle: Double = 45
    /// Percent of line width that infill overlaps the innermost wall.
    public var infillOverlap: Double = 15
    /// Sparse infill regions with less area than this (mm²) are filled solid: a pattern has no room to
    /// form there and adds no strength. 0 turns the rule off.
    public var solidInfillBelowArea: Double = 70
    /// Fill solid where the walls of the layers just above or below sit over this layer's infill
    /// (sloping walls), so the shell keeps its thickness on a slope.
    public var ensureVerticalShells: Bool = true
    public var topSurfacePattern: SurfacePattern = .monotonic
    public var bottomSurfacePattern: SurfacePattern = .monotonic
    /// Vase mode: single continuous outer wall with steadily rising Z, no top layers or infill.
    public var spiralVase: Bool = false

    // Speed (mm/s) and acceleration (mm/s²)
    public var firstLayerSpeed: Double = 30
    public var outerWallSpeed: Double = 60
    public var innerWallSpeed: Double = 100
    public var sparseInfillSpeed: Double = 150
    public var solidInfillSpeed: Double = 120
    public var topSurfaceSpeed: Double = 60
    public var bridgeSpeed: Double = 30
    public var supportSpeed: Double = 80
    public var travelSpeed: Double = 250
    public var defaultAcceleration: Double = 3000
    public var outerWallAcceleration: Double = 2000
    public var firstLayerAcceleration: Double = 500
    public var travelAcceleration: Double = 5000

    // Support
    public var supportEnabled: Bool = false
    public var supportStyle: SupportStyle = .normal
    /// Overhangs steeper than this angle from vertical (degrees) are supported.
    public var supportOverhangAngle: Double = 45
    public var supportOnBuildPlateOnly: Bool = false
    public var supportDensity: Double = 15
    public var supportPattern: SupportPattern = .zigzag
    public var supportZGap: Double = 0.2
    public var supportXYGap: Double = 0.6
    public var supportInterfaceLayers: Int = 2

    // Bed adhesion
    public var adhesionType: AdhesionType = .skirt
    public var skirtLoops: Int = 2
    public var skirtDistance: Double = 3
    public var brimWidth: Double = 5

    // Travel
    /// Skip retraction for travel moves that stay inside the same infill region.
    public var retractOnlyWhenCrossingWalls: Bool = true

    // Thin features
    /// Print walls thinner than two line widths as a single variable-width line instead of dropping them.
    public var thinWalls: Bool = true
    /// Fill the slivers left between walls (and between walls and infill) with variable-width lines.
    public var gapFill: Bool = true
    public var gapFillSpeed: Double = 40

    // Raft
    /// Number of raft layers under the print; 0 = no raft.
    public var raftLayers: Int = 0
    /// How far the raft extends beyond the first layer (mm).
    public var raftMargin: Double = 3
    /// Air gap between the raft and the print so it peels off (mm).
    public var raftGap: Double = 0.2

    // G-code
    /// Replace runs of short segments with G2/G3 arcs.
    public var arcFitting: Bool = false
    /// Largest deviation an arc may have from the original path (mm).
    public var arcTolerance: Double = 0.05

    // Multi-material
    /// Print a purge tower when the print uses more than one filament slot.
    public var wipeTower: Bool = true
    /// Front-left corner of the tower on the bed (mm).
    public var wipeTowerX: Double = 170
    public var wipeTowerY: Double = 140
    public var wipeTowerWidth: Double = 40
    /// Filament purged after each automatic change, to flush the previous filament out of the nozzle (mm³).
    public var purgeVolume: Double = 140
    /// Filament primed after a manual swap (mm³). The printer's own change routine has already flushed
    /// the old filament, so the tower only brings the nozzle back up to pressure.
    public var manualPurgeVolume: Double = 15

    // Calibration
    /// When not `.none`, one parameter changes by `calibrationStep` every `calibrationBandHeight` mm of Z,
    /// starting at `calibrationStart`.
    public var calibration: CalibrationMode = .none
    public var calibrationStart: Double = 0
    public var calibrationStep: Double = 0
    public var calibrationBandHeight: Double = 5

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

// MARK: - Combined

/// Everything the engine needs to slice: one printer, one filament, one process profile.
public struct PrintSettings: Codable, Hashable, Sendable {
    public var printer: PrinterProfile
    /// Filament in slot 0.
    public var filament: FilamentProfile
    public var process: ProcessProfile
    /// Filaments in slots 1, 2, … for multi-material prints. Empty for single-material.
    public var extraFilaments: [FilamentProfile] = []

    public init(printer: PrinterProfile, filament: FilamentProfile, process: ProcessProfile) {
        self.printer = printer
        self.filament = filament
        self.process = process
    }

    /// All filament slots; index = `SceneObject.extruder`.
    public var filamentSlots: [FilamentProfile] { [filament] + extraFilaments }

    /// Filament for a slot; out-of-range slots fall back to slot 0.
    public func filament(slot: Int) -> FilamentProfile {
        slot >= 1 && slot <= extraFilaments.count ? extraFilaments[slot - 1] : filament
    }

    // Resolved extrusion widths (mm).
    public var resolvedLineWidth: Double {
        process.lineWidth > 0 ? process.lineWidth : (printer.nozzleDiameter * 1.05 * 100).rounded() / 100
    }
    public var resolvedOuterWallLineWidth: Double {
        process.outerWallLineWidth > 0 ? process.outerWallLineWidth : resolvedLineWidth
    }
    public var resolvedFirstLayerLineWidth: Double {
        process.firstLayerLineWidth > 0 ? process.firstLayerLineWidth : (printer.nozzleDiameter * 1.25 * 100).rounded() / 100
    }
    public var resolvedInfillLineWidth: Double {
        process.infillLineWidth > 0 ? process.infillLineWidth : (printer.nozzleDiameter * 1.125 * 100).rounded() / 100
    }
    public var resolvedRetractLength: Double {
        filament.retractLengthOverride ?? printer.retractLength
    }
}

// MARK: - Forward-compatible decoding

public extension PrintSettings {
    /// Decodes settings saved by any version of the app: fields the saved data lacks (because they were
    /// added later) take their value from `defaults` instead of making the whole decode fail.
    static func decodeLenient(_ data: Data, defaults: PrintSettings) -> PrintSettings? {
        LenientCoding.decode(PrintSettings.self, from: data, defaults: defaults)
    }
}

public enum LenientCoding {
    /// Overlays `data` (a JSON object) on the JSON form of `defaults`, key by key and recursively, then decodes.
    public static func decode<T: Codable>(_ type: T.Type, from data: Data, defaults: T) -> T? {
        guard let saved = try? JSONSerialization.jsonObject(with: data),
              let base = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(defaults)) else { return nil }
        let merged = merge(base: base, overlay: saved)
        guard JSONSerialization.isValidJSONObject(merged),
              let out = try? JSONSerialization.data(withJSONObject: merged) else { return nil }
        return try? JSONDecoder().decode(T.self, from: out)
    }

    static func merge(base: Any, overlay: Any) -> Any {
        guard let b = base as? [String: Any], let o = overlay as? [String: Any] else { return overlay }
        var out = b
        for (k, v) in o {
            if let existing = b[k] { out[k] = merge(base: existing, overlay: v) } else { out[k] = v }
        }
        return out
    }
}
