import Foundation

/// What a tool move is for. Used for preview colouring, speed selection and statistics.
public enum FeatureType: UInt8, CaseIterable, Codable, Sendable {
    case outerWall
    case innerWall
    case sparseInfill
    case solidInfill
    case topSurface
    case bottomSurface
    case bridge
    case support
    case supportInterface
    case skirtBrim
    case ironing
    /// Non-extruding XY(Z) move.
    case travel
    /// In-place filament retraction (negative `e`).
    case retract
    /// In-place filament recovery (positive `e`).
    case unretract
    // Added later; kept at the end so raw values of the cases above never change.
    /// Variable-width single lines that fill thin walls and the slivers between walls.
    case gapFill
    /// Purge / prime tower printed at tool changes.
    case wipeTower

    public var isExtrusion: Bool {
        switch self {
        case .travel, .retract, .unretract: return false
        default: return true
        }
    }

    public var displayName: String {
        switch self {
        case .outerWall: return "Outer wall"
        case .innerWall: return "Inner wall"
        case .sparseInfill: return "Sparse infill"
        case .solidInfill: return "Solid infill"
        case .topSurface: return "Top surface"
        case .bottomSurface: return "Bottom surface"
        case .bridge: return "Bridge"
        case .support: return "Support"
        case .supportInterface: return "Support interface"
        case .skirtBrim: return "Skirt / brim"
        case .ironing: return "Ironing"
        case .travel: return "Travel"
        case .retract: return "Retraction"
        case .unretract: return "Unretraction"
        case .gapFill: return "Gap fill"
        case .wipeTower: return "Wipe tower"
        }
    }

    /// Comment tag written to G-code (`;TYPE:...`).
    public var gcodeTag: String {
        switch self {
        case .outerWall: return "Outer wall"
        case .innerWall: return "Inner wall"
        case .sparseInfill: return "Sparse infill"
        case .solidInfill: return "Internal solid infill"
        case .topSurface: return "Top surface"
        case .bottomSurface: return "Bottom surface"
        case .bridge: return "Bridge"
        case .support: return "Support"
        case .supportInterface: return "Support interface"
        case .skirtBrim: return "Skirt"
        case .ironing: return "Ironing"
        case .travel: return "Travel"
        case .retract: return "Retract"
        case .unretract: return "Unretract"
        case .gapFill: return "Gap infill"
        case .wipeTower: return "Prime tower"
        }
    }
}

/// One linear tool move. The start point is the end of the previous move
/// (or `SlicedLayer.start` for the first move of a layer).
public struct ToolMove: Sendable {
    /// End position in mm, bed coordinates (front-left origin).
    public var x: Float
    public var y: Float
    public var z: Float
    /// Filament length (mm) fed during this move; negative for retractions, 0 for travel.
    public var e: Float
    /// mm/s
    public var feedrate: Float
    /// Extrusion width / layer height of the deposited line (mm). 0 for non-extruding moves.
    public var width: Float
    public var height: Float
    public var feature: FeatureType
    /// Part cooling fan 0–100 during this move.
    public var fan: UInt8
    /// Estimated seconds this move takes.
    public var duration: Float
    /// 0-based filament slot (extruder / tool) that performs this move.
    public var tool: UInt8

    public init(x: Float, y: Float, z: Float, e: Float, feedrate: Float, width: Float, height: Float,
                feature: FeatureType, fan: UInt8 = 0, duration: Float = 0, tool: UInt8 = 0) {
        self.tool = tool
        self.x = x
        self.y = y
        self.z = z
        self.e = e
        self.feedrate = feedrate
        self.width = width
        self.height = height
        self.feature = feature
        self.fan = fan
        self.duration = duration
    }
}

public struct SlicedLayer: Sendable {
    public var index: Int
    /// Top of the layer (nozzle Z while printing it), mm.
    public var z: Float
    public var height: Float
    /// Tool position before the first move of this layer.
    public var start: Vec3
    /// Moves in print order.
    public var moves: [ToolMove]
    /// Estimated seconds for the layer.
    public var duration: Float

    public init(index: Int, z: Float, height: Float, start: Vec3, moves: [ToolMove], duration: Float = 0) {
        self.index = index
        self.z = z
        self.height = height
        self.start = start
        self.moves = moves
        self.duration = duration
    }
}

public struct FeatureStats: Sendable, Codable {
    /// seconds
    public var time: Double = 0
    /// mm of filament
    public var filamentLength: Double = 0
    /// mm of tool path
    public var pathLength: Double = 0
    public init() {}
}

public struct PrintStats: Sendable {
    /// seconds, the printer's start and end G-code included
    public var totalTime: Double = 0
    /// Seconds of motion and dwell in the printer's start and end G-code (heating, homing and bed
    /// levelling are not counted). Both are part of `totalTime`.
    public var startGCodeTime: Double = 0
    public var endGCodeTime: Double = 0
    /// Seconds spent printing the layers: `totalTime` without the start and end G-code. Per-feature
    /// times add up to this, so shares of the print are taken from it.
    public var layerTime: Double { Swift.max(0, totalTime - startGCodeTime - endGCodeTime) }
    /// mm of filament
    public var filamentLength: Double = 0
    /// mm³
    public var filamentVolume: Double = 0
    /// grams
    public var filamentWeight: Double = 0
    public var cost: Double = 0
    public var layerCount: Int = 0
    public var maxZ: Double = 0
    public var travelDistance: Double = 0
    public var retractionCount: Int = 0
    public var perFeature: [FeatureType: FeatureStats] = [:]
    /// Printed extent on the bed (mm).
    public var printMin: Vec2 = .zero
    public var printMax: Vec2 = .zero
    /// Filament used per slot, mm (index = slot). One entry for single-material prints.
    public var filamentLengthByTool: [Double] = []
    /// grams per slot.
    public var filamentWeightByTool: [Double] = []
    public var toolChangeCount: Int = 0

    public init() {}

    /// e.g. "1h 23m", "12m 4s"
    public var formattedTime: String {
        let s = Int(totalTime.rounded())
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m \(sec)s" }
        return "\(sec)s"
    }
}

/// Complete output of a slice: planned moves per layer plus statistics.
public struct SliceResult: Sendable {
    public var layers: [SlicedLayer]
    public var stats: PrintStats
    public var settings: PrintSettings
    /// Human-readable problems worth showing the user (e.g. "Object exceeds build volume").
    public var warnings: [String]

    public init(layers: [SlicedLayer], stats: PrintStats, settings: PrintSettings, warnings: [String] = []) {
        self.layers = layers
        self.stats = stats
        self.settings = settings
        self.warnings = warnings
    }

    public var moveCount: Int { layers.reduce(0) { $0 + $1.moves.count } }
}

public struct SliceProgress: Sendable {
    public var stage: String
    /// 0…1 overall
    public var fraction: Double
    public init(stage: String, fraction: Double) {
        self.stage = stage
        self.fraction = fraction
    }
}

public enum SliceError: Error, LocalizedError, Sendable {
    case cancelled
    case noObjects
    case invalidSettings(String)
    case nothingToPrint

    public var errorDescription: String? {
        switch self {
        case .cancelled: return "Slicing was cancelled."
        case .noObjects: return "There are no printable objects on the bed."
        case .invalidSettings(let why): return "Invalid settings: \(why)"
        case .nothingToPrint: return "The objects produced no printable layers."
        }
    }
}
