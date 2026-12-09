import Foundation
import simd

/// What an object on the bed is for.
public enum ObjectRole: String, Codable, CaseIterable, Sendable {
    /// Printed part.
    case model
    /// Not printed. The portion of any model inside this volume uses the modifier's `overrides`
    /// (infill density and pattern).
    case modifier
    /// Not printed. No support is generated for overhangs inside this volume.
    case supportBlocker
    /// Not printed. Overhangs inside this volume are always supported, even with supports switched off.
    case supportEnforcer

    public var isPrinted: Bool { self == .model }

    public var displayName: String {
        switch self {
        case .model: return "Model"
        case .modifier: return "Modifier"
        case .supportBlocker: return "Support blocker"
        case .supportEnforcer: return "Support enforcer"
        }
    }
}

/// Settings that differ from the project's process profile for one object (or inside one modifier volume).
/// `nil` = inherit. Layer height is always global.
public struct ObjectOverrides: Codable, Hashable, Sendable {
    public var wallCount: Int?
    public var topLayers: Int?
    public var bottomLayers: Int?
    /// Percent 0–100.
    public var infillDensity: Double?
    public var infillPattern: InfillPattern?
    public var seamPosition: SeamPosition?
    public var fuzzySkin: Bool?
    public var ironing: Bool?
    /// mm/s
    public var outerWallSpeed: Double?
    public var innerWallSpeed: Double?
    public var sparseInfillSpeed: Double?
    /// Multiplies the filament's flow ratio for this object (e.g. 1.05 = 5 % more). Used by flow calibration.
    public var flowMultiplier: Double?

    public init() {}

    public var isEmpty: Bool { self == ObjectOverrides() }

    /// The process profile with these overrides applied.
    public func applied(to base: ProcessProfile) -> ProcessProfile {
        var p = base
        if let v = wallCount { p.wallCount = v }
        if let v = topLayers { p.topLayers = v }
        if let v = bottomLayers { p.bottomLayers = v }
        if let v = infillDensity { p.infillDensity = v }
        if let v = infillPattern { p.infillPattern = v }
        if let v = seamPosition { p.seamPosition = v }
        if let v = fuzzySkin { p.fuzzySkin = v }
        if let v = ironing { p.ironing = v }
        if let v = outerWallSpeed { p.outerWallSpeed = v }
        if let v = innerWallSpeed { p.innerWallSpeed = v }
        if let v = sparseInfillSpeed { p.sparseInfillSpeed = v }
        return p
    }
}

/// Paint applied to a mesh with the brush tools: one byte per triangle, in `Mesh` triangle order.
/// An empty array means "nothing painted".
public struct MeshPaint: Codable, Hashable, Sendable {
    public enum Mark: UInt8, Sendable {
        case none = 0
        /// Supports: always support here. Seam: put the seam here.
        case enforce = 1
        /// Supports: never support here. Seam: keep the seam away from here.
        case block = 2
    }

    public var support: [UInt8] = []
    public var seam: [UInt8] = []

    public init() {}

    public var isEmpty: Bool { !support.contains { $0 != 0 } && !seam.contains { $0 != 0 } }
    public var hasSupportPaint: Bool { support.contains { $0 != 0 } }
    public var hasSeamPaint: Bool { seam.contains { $0 != 0 } }

    public enum Layer: String, Sendable, CaseIterable { case support, seam }

    public func marks(_ layer: Layer) -> [UInt8] { layer == .support ? support : seam }

    /// Sets `mark` on the given triangles, growing the array to `triangleCount` on first use.
    public mutating func set(_ mark: Mark, layer: Layer, triangles: some Sequence<Int>, triangleCount: Int) {
        var a = marks(layer)
        if a.count != triangleCount { a = [UInt8](repeating: 0, count: triangleCount) }
        for t in triangles where t >= 0 && t < triangleCount { a[t] = mark.rawValue }
        if layer == .support { support = a } else { seam = a }
    }

    public mutating func clear(_ layer: Layer) {
        if layer == .support { support = [] } else { seam = [] }
    }
}

/// One model placed on the bed.
///
/// `mesh` is stored in local coordinates with its bounding-box centre at the origin.
/// World (bed) coordinates: origin at the front-left bed corner, X right, Y back, Z up, millimetres.
public struct SceneObject: Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var mesh: Mesh
    /// World position of the mesh origin (its local bounding-box centre).
    public var position: Vec3
    public var rotation: simd_quatf
    public var scale: Vec3
    public var isVisible: Bool
    /// Display colour as #RRGGBB; nil = use the filament colour.
    public var colorHex: String?
    /// Printed part, or a helper volume (modifier, support blocker / enforcer).
    public var role: ObjectRole = .model
    /// 0-based filament slot this object prints with (see `PrintSettings.filamentSlots`).
    public var extruder: Int = 0
    /// Per-object settings (models) or the settings applied inside the volume (modifiers).
    public var overrides = ObjectOverrides()
    /// Brush paint: support enforcers / blockers and seam hints, per triangle.
    public var paint = MeshPaint()

    public init(id: UUID = UUID(), name: String, mesh: Mesh, position: Vec3 = .zero,
                rotation: simd_quatf = .identity, scale: Vec3 = Vec3(repeating: 1),
                isVisible: Bool = true, colorHex: String? = nil) {
        self.id = id
        self.name = name
        self.mesh = mesh
        self.position = position
        self.rotation = rotation
        self.scale = scale
        self.isVisible = isVisible
        self.colorHex = colorHex
    }

    /// Local → world transform (translate · rotate · scale).
    public var transform: simd_float4x4 {
        simd_float4x4(translation: position) * simd_float4x4(rotation: rotation) * simd_float4x4(scale: scale)
    }

    /// Rotation as XYZ Euler angles in degrees.
    public var eulerDegrees: Vec3 {
        get { rotation.eulerDegrees }
        set { rotation = simd_quatf(eulerDegrees: newValue) }
    }

    /// Axis-aligned bounds in world space (exact: iterates all vertices).
    public func worldBounds() -> BoundingBox {
        let m = transform
        var b = BoundingBox.empty
        for v in mesh.vertices { b.expand(m.transformPoint(v)) }
        return b
    }

    /// Size in world space.
    public var worldSize: Vec3 { worldBounds().size }

    /// Mesh with the transform baked in.
    public func worldMesh() -> Mesh {
        mesh.transformed(by: transform, name: name)
    }

    /// Moves the object vertically so its lowest point rests on Z = 0.
    public mutating func dropToBed() {
        let b = worldBounds()
        guard !b.isEmpty else { return }
        position.z -= b.min.z
    }
}

/// The document: objects on the bed plus the active settings.
public struct ProjectModel: Sendable {
    public var objects: [SceneObject]
    public var settings: PrintSettings

    public init(objects: [SceneObject] = [], settings: PrintSettings) {
        self.objects = objects
        self.settings = settings
    }

    /// Objects that are printed (visible models), as opposed to modifier / blocker / enforcer volumes.
    public var printedObjects: [SceneObject] { objects.filter { $0.role.isPrinted && $0.isVisible } }

    public func object(_ id: UUID) -> SceneObject? {
        objects.first { $0.id == id }
    }

    public func index(of id: UUID) -> Int? {
        objects.firstIndex { $0.id == id }
    }

    /// True when the object lies fully inside the printer's build volume.
    public func isWithinBuildVolume(_ object: SceneObject, tolerance: Float = 0.01) -> Bool {
        let b = object.worldBounds()
        let p = settings.printer
        return b.min.x >= -tolerance && b.min.y >= -tolerance && b.min.z >= -tolerance
            && b.max.x <= Float(p.bedWidth) + tolerance
            && b.max.y <= Float(p.bedDepth) + tolerance
            && b.max.z <= Float(p.maxHeight) + tolerance
    }
}
