import Foundation
import simd
import SliceKit

public struct RenderObject: Sendable {
    public var id: UUID
    public var mesh: Mesh
    public var transform: simd_float4x4
    /// Linear RGB 0…1.
    public var color: SIMD3<Float>
    public var isSelected: Bool
    /// Drawn with a warning tint when true (outside the build volume).
    public var isOutOfBounds: Bool
    /// Models are drawn solid. Helper volumes (modifier / support blocker / support enforcer) are drawn
    /// translucent with an outline, cast no shadow and are left out of overhang highlighting and painting.
    public var role: ObjectRole
    /// Brush paint, one byte per mesh triangle; painted triangles are tinted in prepare mode.
    public var paint: MeshPaint

    public init(id: UUID, mesh: Mesh, transform: simd_float4x4, color: SIMD3<Float>,
                isSelected: Bool = false, isOutOfBounds: Bool = false,
                role: ObjectRole = .model, paint: MeshPaint = MeshPaint()) {
        self.id = id
        self.mesh = mesh
        self.transform = transform
        self.color = color
        self.isSelected = isSelected
        self.isOutOfBounds = isOutOfBounds
        self.role = role
        self.paint = paint
    }

    var isHelper: Bool { role != .model }
}

// MARK: - Paint tools

/// The brush used while painting supports or seams onto models in prepare mode.
public struct PaintBrush: Sendable, Equatable {
    public var layer: MeshPaint.Layer
    /// `.none` erases.
    public var mark: MeshPaint.Mark
    /// Brush radius in millimetres.
    public var radius: Float

    public init(layer: MeshPaint.Layer, mark: MeshPaint.Mark, radius: Float) {
        self.layer = layer
        self.mark = mark
        self.radius = radius
    }
}

/// Delivered through `ViewportController.onPaint` while the user drags the brush over a model.
public enum PaintEvent: Sendable {
    /// Mouse went down on a model (a `.paint` event for the first dab follows immediately).
    case began
    /// Apply the current brush to these triangles (indices into the object's mesh).
    case paint(objectID: UUID, triangles: [Int])
    /// Mouse released; the stroke is complete.
    case ended
}

/// Result of a brush query: the surface point under the cursor and the triangles the brush touches.
public struct TrianglePick: Sendable {
    public let objectID: UUID
    /// World-space hit point.
    public let point: Vec3
    /// World-space unit normal of the hit triangle, flipped towards the viewer.
    public let normal: Vec3
    /// The triangle under the cursor.
    public let hitTriangle: Int
    /// Front-facing triangles of the object within the brush radius of `point` (always contains `hitTriangle`).
    public let triangles: [Int]
}

/// Colours of painted triangles, shared by the 3D view and the SwiftUI paint panel.
public enum PaintPalette {
    /// sRGB 0…1. `.none` returns a neutral colour (used for the eraser cursor).
    public static func color(layer: MeshPaint.Layer, mark: MeshPaint.Mark) -> SIMD3<Float> {
        switch (layer, mark) {
        case (.support, .enforce): return SIMD3(0.220, 0.741, 0.973)
        case (.support, .block): return SIMD3(0.957, 0.247, 0.369)
        case (.seam, .enforce): return SIMD3(0.133, 0.773, 0.369)
        case (.seam, .block): return SIMD3(0.655, 0.545, 0.980)
        case (_, .none): return SIMD3(0.92, 0.92, 0.94)
        }
    }

    /// sRGB 0…1 base colour of a helper volume, nil for ordinary models.
    public static func helperColor(for role: ObjectRole) -> SIMD3<Float>? {
        switch role {
        case .model: return nil
        case .modifier: return SIMD3(0.62, 0.64, 0.68)
        case .supportBlocker: return SIMD3(0.957, 0.247, 0.369)
        case .supportEnforcer: return SIMD3(0.220, 0.741, 0.973)
        }
    }
}

public struct BedConfig: Sendable, Equatable {
    public var width: Float
    public var depth: Float
    public var height: Float
    public var isCircular: Bool
    /// Parts of the plate the printer cannot print on, drawn hatched on the bed.
    public var unprintable: [BedRect]
    public init(width: Float, depth: Float, height: Float, isCircular: Bool = false, unprintable: [BedRect] = []) {
        self.width = width
        self.depth = depth
        self.height = height
        self.isCircular = isCircular
        self.unprintable = unprintable
    }
}

public enum ViewportMode: Sendable {
    /// Solid models on the bed, selectable and draggable.
    case prepare
    /// Sliced tool paths.
    case preview
}

public enum ToolpathColorMode: String, CaseIterable, Sendable, Identifiable {
    case feature, speed, layerHeight, lineWidth, fan, flow
    /// Each move in the colour of the filament slot (tool) that prints it.
    case filament
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .feature: return "Feature type"
        case .speed: return "Speed"
        case .layerHeight: return "Layer height"
        case .lineWidth: return "Line width"
        case .fan: return "Fan speed"
        case .flow: return "Volumetric flow"
        case .filament: return "Filament"
        }
    }

    /// True for the modes that map a number onto the gradient (and so have a `scalarRange`).
    public var isScalar: Bool {
        switch self {
        case .feature, .filament: return false
        default: return true
        }
    }

    /// Unit of the scalar shown in the legend ("" for the feature and filament modes).
    public var unit: String {
        switch self {
        case .feature, .filament: return ""
        case .speed: return "mm/s"
        case .layerHeight, .lineWidth: return "mm"
        case .fan: return "%"
        case .flow: return "mm³/s"
        }
    }
}

public enum CameraPreset: Sendable {
    case isometric, top, front, back, left, right, bottom
}

/// Colours shared by the 3D preview and the SwiftUI legend.
public enum ToolpathPalette {
    /// sRGB 0…1 colour for a feature in `.feature` colour mode. The hues sit in the Lathe family:
    /// printed walls in the cool linear accents, rapids in drafting amber.
    public static func color(for feature: FeatureType) -> SIMD3<Float> {
        switch feature {
        case .outerWall: return SIMD3(0.220, 0.741, 0.973)  // cyan: the surface the print is judged by
        case .innerWall: return SIMD3(0.231, 0.510, 0.965)
        case .sparseInfill: return SIMD3(0.984, 0.573, 0.235)
        case .solidInfill: return SIMD3(0.655, 0.545, 0.980)
        case .topSurface: return SIMD3(0.957, 0.447, 0.714)
        case .bottomSurface: return SIMD3(0.176, 0.831, 0.749)
        case .bridge: return SIMD3(0.506, 0.549, 0.973)
        case .support: return SIMD3(0.133, 0.773, 0.369)
        case .supportInterface: return SIMD3(0.639, 0.902, 0.208)
        case .skirtBrim: return SIMD3(0.580, 0.639, 0.722)
        case .ironing: return SIMD3(0.992, 0.878, 0.278)
        case .travel: return SIMD3(0.961, 0.620, 0.043)  // amber: rapids
        case .retract: return SIMD3(0.957, 0.247, 0.369)
        case .unretract: return SIMD3(0.204, 0.827, 0.600)
        case .gapFill: return SIMD3(0.886, 0.910, 0.941)
        case .wipeTower: return SIMD3(0.792, 0.541, 0.016)
        }
    }

    /// Extrusion features in the order the legend lists them (walls first, helpers last).
    public static let legendOrder: [FeatureType] = [
        .outerWall, .innerWall, .gapFill, .topSurface, .solidInfill, .bottomSurface, .sparseInfill,
        .bridge, .ironing, .support, .supportInterface, .skirtBrim, .wipeTower,
    ]

    /// Fallback sRGB colours for filament slots when the app has not supplied any (`.filament` colour mode).
    public static let defaultToolColors: [SIMD3<Float>] = [
        SIMD3(0.18, 0.61, 1.00), SIMD3(1.00, 0.58, 0.12), SIMD3(0.25, 0.78, 0.36), SIMD3(0.90, 0.26, 0.30),
        SIMD3(0.66, 0.42, 0.92), SIMD3(0.98, 0.84, 0.22), SIMD3(0.20, 0.78, 0.80), SIMD3(0.92, 0.46, 0.76),
    ]

    /// Most tools the preview can colour individually.
    public static let maxTools = 16

    static let gradientStops: [SIMD3<Float>] = [
        SIMD3(0.10, 0.25, 0.85),
        SIMD3(0.05, 0.70, 0.90),
        SIMD3(0.20, 0.80, 0.35),
        SIMD3(0.98, 0.85, 0.20),
        SIMD3(0.90, 0.20, 0.15),
    ]

    /// sRGB colour for a normalised scalar 0…1 (used for speed / height / width / fan / flow modes).
    public static func gradient(_ t: Float) -> SIMD3<Float> {
        let stops = gradientStops
        let x = max(0, min(1, t.isNaN ? 0 : t)) * Float(stops.count - 1)
        let i = min(Int(x), stops.count - 2)
        let f = x - Float(i)
        return stops[i] + (stops[i + 1] - stops[i]) * f
    }
}

@inline(__always)
func srgbToLinear(_ c: Float) -> Float {
    c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
}

@inline(__always)
func srgbToLinear(_ c: SIMD3<Float>) -> SIMD3<Float> {
    SIMD3(srgbToLinear(c.x), srgbToLinear(c.y), srgbToLinear(c.z))
}
