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

    public init(id: UUID, mesh: Mesh, transform: simd_float4x4, color: SIMD3<Float>,
                isSelected: Bool = false, isOutOfBounds: Bool = false) {
        self.id = id
        self.mesh = mesh
        self.transform = transform
        self.color = color
        self.isSelected = isSelected
        self.isOutOfBounds = isOutOfBounds
    }
}

public struct BedConfig: Sendable, Equatable {
    public var width: Float
    public var depth: Float
    public var height: Float
    public var isCircular: Bool
    public init(width: Float, depth: Float, height: Float, isCircular: Bool = false) {
        self.width = width
        self.depth = depth
        self.height = height
        self.isCircular = isCircular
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
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .feature: return "Feature type"
        case .speed: return "Speed"
        case .layerHeight: return "Layer height"
        case .lineWidth: return "Line width"
        case .fan: return "Fan speed"
        case .flow: return "Volumetric flow"
        }
    }

    /// Unit of the scalar shown in the legend ("" for feature mode).
    public var unit: String {
        switch self {
        case .feature: return ""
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
    /// sRGB 0…1 colour for a feature in `.feature` colour mode.
    public static func color(for feature: FeatureType) -> SIMD3<Float> {
        switch feature {
        case .outerWall: return SIMD3(1.00, 0.55, 0.10)
        case .innerWall: return SIMD3(0.98, 0.80, 0.22)
        case .sparseInfill: return SIMD3(0.80, 0.16, 0.22)
        case .solidInfill: return SIMD3(0.62, 0.35, 0.85)
        case .topSurface: return SIMD3(0.98, 0.50, 0.58)
        case .bottomSurface: return SIMD3(0.10, 0.62, 0.62)
        case .bridge: return SIMD3(0.25, 0.50, 0.95)
        case .support: return SIMD3(0.25, 0.72, 0.32)
        case .supportInterface: return SIMD3(0.62, 0.88, 0.52)
        case .skirtBrim: return SIMD3(0.42, 0.60, 0.62)
        case .ironing: return SIMD3(0.35, 0.85, 0.95)
        case .travel: return SIMD3(0.55, 0.57, 0.60)
        case .retract: return SIMD3(0.85, 0.20, 0.75)
        case .unretract: return SIMD3(0.20, 0.75, 0.85)
        }
    }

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
