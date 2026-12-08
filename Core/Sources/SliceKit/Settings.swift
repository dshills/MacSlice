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
/// `{print_min_x}`, `{print_min_y}`, `{print_max_x}`, `{print_max_y}`, `{layer_count}`, `{print_time}`.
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
    public var retractLength: Double = 0.8
    public var retractSpeed: Double = 40
    public var deretractSpeed: Double = 40
    public var zHop: Double = 0.2
    /// Travel moves shorter than this never retract (mm).
    public var minTravelForRetraction: Double = 1.5
    public var startGCode: String = ""
    public var endGCode: String = ""
    public var notes: String = ""

    public init(id: String, name: String, vendor: String) {
        self.id = id
        self.name = name
        self.vendor = vendor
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
    /// Part-cooling fan, percent 0–100.
    public var fanSpeed: Double = 100
    public var bridgeFanSpeed: Double = 100
    /// Fan stays off for this many initial layers.
    public var disableFanFirstLayers: Int = 1
    /// Layers faster than this (seconds) are slowed down, never below `minPrintSpeed`.
    public var minLayerTime: Double = 6
    public var minPrintSpeed: Double = 10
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

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

// MARK: - Combined

/// Everything the engine needs to slice: one printer, one filament, one process profile.
public struct PrintSettings: Codable, Hashable, Sendable {
    public var printer: PrinterProfile
    public var filament: FilamentProfile
    public var process: ProcessProfile

    public init(printer: PrinterProfile, filament: FilamentProfile, process: ProcessProfile) {
        self.printer = printer
        self.filament = filament
        self.process = process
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
