import Foundation
import simd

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
