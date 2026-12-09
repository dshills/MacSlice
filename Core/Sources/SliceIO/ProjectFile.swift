import Foundation
import simd
import SliceKit
import SliceProfiles

/// MacSlice project files.
///
/// A project is an ordinary 3MF package — any slicer can open it and gets the printed models in
/// place — plus one extra part, `Metadata/macslice_project.json`, with everything MacSlice needs to
/// restore the plate: the print settings and, per object, its identity, placement, role,
/// filament slot, overrides and paint.
///
/// Settings are stored twice (see `SettingsArchive`). `profiles` names the built-in preset each
/// profile is based on and lists only what differs from it, so a project follows later corrections
/// to a preset and keeps what its author changed. `settings` is the complete set of values; versions
/// that wrote format 1 read only that, and this version uses it for a preset it does not know.
///
/// Meshes are stored once, in the 3MF model part, in each object's local coordinates. Vertices are
/// written as the shortest decimal that parses back to the same `Float`, so geometry round-trips
/// bit-exactly (same vertex order, same index order). Objects that share a `Mesh` instance are
/// written once and share one instance again after loading.
public enum ProjectFile {
    public static let fileExtension = "3mf"

    /// Path of the MacSlice part inside the package.
    static let metadataPath = "Metadata/macslice_project.json"
    static let formatName = "macslice-project"
    /// 2: `profiles` added (format 1 had only the complete `settings`).
    static let formatVersion = 2

    /// A 3MF holding the models plus everything MacSlice needs to restore the project.
    public static func data(for project: ProjectModel, presets: PresetCatalog = ProfileLibrary.catalog) throws -> Data {
        let layout = ThreeMFWriter.Layout(project: project, printedOnly: false)
        var records: [ObjectRecord] = []
        records.reserveCapacity(project.objects.count)
        for object in project.objects {
            guard let resource = layout.resourceIDs[object.id] else { continue }
            records.append(ObjectRecord(object, resource: resource))
        }
        let manifest = Manifest(format: formatName, version: formatVersion, generator: "MacSlice",
                                profiles: SettingsArchive.references(for: project.settings, presets: presets),
                                settings: project.settings, objects: records)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let json = try encoder.encode(manifest)
        return try ThreeMFWriter.archive(layout, title: nil, extraParts: [(name: metadataPath, data: json)])
    }

    /// Reads a project written by `data(for:)`. A plain 3MF from another tool loads as models only.
    /// A profile based on a built-in preset is rebuilt from that preset as it is now plus the changes
    /// the file records; a file from a version that stored every value is compared with the preset
    /// instead. What the file cannot supply comes from `defaults`.
    public static func load(_ data: Data, defaults: PrintSettings,
                            presets: PresetCatalog = ProfileLibrary.catalog) throws -> ProjectModel {
        let zip = try ZipArchive(data: data)
        guard let entry = zip.entry(named: metadataPath) else {
            // Not a MacSlice project: bring the models in the way Import does.
            var project = ProjectModel(objects: [], settings: defaults)
            for mesh in try MeshIO.load(data: data, fileExtension: "3mf", name: "Model") {
                project.addMesh(mesh, name: mesh.name.isEmpty ? nil : mesh.name)
            }
            return project
        }

        let json = try zip.extract(entry)
        guard let root = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else {
            throw MeshIOError.parse("the project description inside the file is damaged")
        }

        let manifest = JSONValue(data: json)?.object
        let settings = SettingsArchive.restore(references: manifest?["profiles"], snapshot: manifest?["settings"],
                                               defaults: defaults, presets: presets) ?? defaults

        let rawObjects = root["objects"] as? [Any] ?? []
        guard !rawObjects.isEmpty else { return ProjectModel(objects: [], settings: settings) }

        guard let modelEntry = zip.entry(named: ThreeMFWriter.modelPath) else {
            throw MeshIOError.parse("the project has no 3D model part")
        }
        let model = ThreeMFCodec.parseModel(try zip.extract(modelEntry))

        var meshes: [Int: Mesh] = [:]
        var usedIDs = Set<UUID>()
        var objects: [SceneObject] = []
        objects.reserveCapacity(rawObjects.count)
        let decoder = JSONDecoder()
        for raw in rawObjects {
            guard JSONSerialization.isValidJSONObject(raw),
                  let recordData = try? JSONSerialization.data(withJSONObject: raw),
                  let record = try? decoder.decode(ObjectRecord.self, from: recordData) else { continue }
            let mesh: Mesh
            if let cached = meshes[record.resource] {
                mesh = cached
            } else {
                guard let source = model.objects[record.resource] else {
                    throw MeshIOError.parse("the project refers to a mesh that is not in the file")
                }
                mesh = Mesh(name: record.meshName ?? source.name ?? record.name,
                            vertices: source.vertices, indices: source.indices)
                meshes[record.resource] = mesh
            }
            var id = record.id.flatMap(UUID.init(uuidString:)) ?? UUID()
            if !usedIDs.insert(id).inserted {
                id = UUID()
                usedIDs.insert(id)
            }
            objects.append(record.sceneObject(id: id, mesh: mesh, overridesJSON: (raw as? [String: Any])?["overrides"]))
        }
        return ProjectModel(objects: objects, settings: settings)
    }

    /// True when the 3MF carries MacSlice project metadata.
    public static func isProject(_ data: Data) -> Bool {
        guard let zip = try? ZipArchive(data: data) else { return false }
        return zip.entry(named: metadataPath) != nil
    }

    // MARK: - Manifest

    private struct Manifest: Encodable {
        let format: String
        let version: Int
        let generator: String
        let profiles: JSONValue
        let settings: PrintSettings
        let objects: [ObjectRecord]
    }

    /// One scene object. Every field except `resource` is optional when reading, so files written
    /// by older or newer versions still load.
    struct ObjectRecord: Codable {
        var id: String?
        /// Id of the mesh `<object>` in `3D/3dmodel.model`.
        var resource: Int
        var name: String
        var meshName: String?
        /// Stored as doubles: every `Float` converts exactly, whatever the JSON implementation does.
        var position: [Double]
        /// Quaternion as x, y, z, w.
        var rotation: [Double]
        var scale: [Double]
        var visible: Bool
        var color: String?
        var role: String
        var extruder: Int
        var overrides: ObjectOverrides?
        var paint: PaintRecord?

        init(_ o: SceneObject, resource: Int) {
            id = o.id.uuidString
            self.resource = resource
            name = o.name
            meshName = o.mesh.name == o.name ? nil : o.mesh.name
            position = [Double(o.position.x), Double(o.position.y), Double(o.position.z)]
            let q = o.rotation.vector
            rotation = [Double(q.x), Double(q.y), Double(q.z), Double(q.w)]
            scale = [Double(o.scale.x), Double(o.scale.y), Double(o.scale.z)]
            visible = o.isVisible
            color = o.colorHex
            role = o.role.rawValue
            extruder = o.extruder
            overrides = o.overrides.isEmpty ? nil : o.overrides
            paint = PaintRecord(o.paint)
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            resource = try c.decode(Int.self, forKey: .resource)
            id = try? c.decodeIfPresent(String.self, forKey: .id)
            name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Object"
            meshName = try? c.decodeIfPresent(String.self, forKey: .meshName)
            position = (try? c.decodeIfPresent([Double].self, forKey: .position)) ?? []
            rotation = (try? c.decodeIfPresent([Double].self, forKey: .rotation)) ?? []
            scale = (try? c.decodeIfPresent([Double].self, forKey: .scale)) ?? []
            visible = (try? c.decodeIfPresent(Bool.self, forKey: .visible)) ?? true
            color = try? c.decodeIfPresent(String.self, forKey: .color)
            role = (try? c.decodeIfPresent(String.self, forKey: .role)) ?? ObjectRole.model.rawValue
            extruder = (try? c.decodeIfPresent(Int.self, forKey: .extruder)) ?? 0
            // Overrides are decoded separately (and leniently) from the raw JSON.
            overrides = nil
            paint = try? c.decodeIfPresent(PaintRecord.self, forKey: .paint)
        }

        func sceneObject(id: UUID, mesh: Mesh, overridesJSON: Any?) -> SceneObject {
            func finite(_ a: [Double], _ i: Int, _ fallback: Float) -> Float {
                i < a.count && a[i].isFinite ? Float(a[i]) : fallback
            }
            var q = simd_quatf(ix: finite(rotation, 0, 0), iy: finite(rotation, 1, 0),
                               iz: finite(rotation, 2, 0), r: finite(rotation, 3, 1))
            if rotation.count < 4 || simd_length_squared(q.vector) < 1e-12 { q = .identity }
            var object = SceneObject(
                id: id, name: name, mesh: mesh,
                position: Vec3(finite(position, 0, 0), finite(position, 1, 0), finite(position, 2, 0)),
                rotation: q,
                scale: Vec3(finite(scale, 0, 1), finite(scale, 1, 1), finite(scale, 2, 1)),
                isVisible: visible, colorHex: color)
            object.role = ObjectRole(rawValue: role) ?? .model
            object.extruder = max(0, extruder)
            object.overrides = ProjectFile.decodeOverrides(overridesJSON)
            object.paint = paint?.meshPaint(triangleCount: mesh.triangleCount) ?? MeshPaint()
            return object
        }
    }

    /// Decodes per-object overrides, keeping every value that still makes sense when one of them
    /// does not (an infill pattern this version does not know, say).
    static func decodeOverrides(_ json: Any?) -> ObjectOverrides {
        guard let dict = json as? [String: Any], !dict.isEmpty, JSONSerialization.isValidJSONObject(dict) else {
            return ObjectOverrides()
        }
        let decoder = JSONDecoder()
        if let data = try? JSONSerialization.data(withJSONObject: dict),
           let all = try? decoder.decode(ObjectOverrides.self, from: data) {
            return all
        }
        var kept: [String: Any] = [:]
        for (key, value) in dict {
            let single = [key: value]
            if let data = try? JSONSerialization.data(withJSONObject: single),
               (try? decoder.decode(ObjectOverrides.self, from: data)) != nil {
                kept[key] = value
            }
        }
        if let data = try? JSONSerialization.data(withJSONObject: kept),
           let partial = try? decoder.decode(ObjectOverrides.self, from: data) {
            return partial
        }
        return ObjectOverrides()
    }

    // MARK: - Paint

    /// Per-triangle paint, run-length encoded and base64'd: painted regions are large patches of
    /// one value, so a million-triangle mesh usually takes a few hundred bytes.
    struct PaintRecord: Codable {
        var support: String?
        var seam: String?

        init?(_ paint: MeshPaint) {
            guard !paint.support.isEmpty || !paint.seam.isEmpty else { return nil }
            support = paint.support.isEmpty ? nil : PaintCoding.encode(paint.support)
            seam = paint.seam.isEmpty ? nil : PaintCoding.encode(paint.seam)
        }

        /// Layers whose length does not match the mesh are dropped rather than trusted.
        func meshPaint(triangleCount: Int) -> MeshPaint {
            var paint = MeshPaint()
            if let s = support, let marks = PaintCoding.decode(s, limit: triangleCount), marks.count == triangleCount {
                paint.support = marks
            }
            if let s = seam, let marks = PaintCoding.decode(s, limit: triangleCount), marks.count == triangleCount {
                paint.seam = marks
            }
            return paint
        }
    }

    /// Run-length coding of per-triangle marks: repeated (value byte, LEB128 run length) pairs.
    enum PaintCoding {
        static func encode(_ marks: [UInt8]) -> String {
            var out = [UInt8]()
            var i = 0
            let n = marks.count
            while i < n {
                let value = marks[i]
                var j = i + 1
                while j < n && marks[j] == value { j += 1 }
                out.append(value)
                var run = UInt64(j - i)
                repeat {
                    var byte = UInt8(run & 0x7F)
                    run >>= 7
                    if run != 0 { byte |= 0x80 }
                    out.append(byte)
                } while run != 0
                i = j
            }
            return Data(out).base64EncodedString()
        }

        /// Returns nil for malformed input or when the decoded length would exceed `limit`.
        static func decode(_ text: String, limit: Int) -> [UInt8]? {
            guard let data = Data(base64Encoded: text) else { return nil }
            let bytes = [UInt8](data)
            var out = [UInt8]()
            out.reserveCapacity(limit)
            var i = 0
            while i < bytes.count {
                let value = bytes[i]
                i += 1
                var run: UInt64 = 0
                var shift: UInt64 = 0
                var terminated = false
                while i < bytes.count {
                    let b = bytes[i]
                    i += 1
                    guard shift < 63 else { return nil }
                    run |= UInt64(b & 0x7F) << shift
                    shift += 7
                    if b & 0x80 == 0 {
                        terminated = true
                        break
                    }
                }
                guard terminated, run > 0, run <= UInt64(limit - out.count) else { return nil }
                out.append(contentsOf: repeatElement(value, count: Int(run)))
            }
            return out
        }
    }
}
