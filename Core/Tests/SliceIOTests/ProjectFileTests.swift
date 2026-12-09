import XCTest
import simd
import SliceKit
@testable import SliceIO

// MARK: - Helpers

private func baseSettings() -> PrintSettings {
    var printer = PrinterProfile(id: "test", name: "Test & <Printer>", vendor: "Test")
    printer.bedWidth = 250
    printer.bedDepth = 210
    var settings = PrintSettings(printer: printer, filament: FilamentProfile(id: "pla", name: "PLA"),
                                 process: ProcessProfile(id: "std", name: "Standard"))
    var second = FilamentProfile(id: "petg", name: "PETG \"orange\"")
    second.colorHex = "#FF8800"
    var third = FilamentProfile(id: "tpu", name: "TPU")
    third.colorHex = "not a colour"
    settings.extraFilaments = [second, third]
    settings.process.wallCount = 5
    settings.process.infillDensity = 0.37
    return settings
}

private func bits(_ v: [Vec3]) -> [UInt32] {
    var out: [UInt32] = []
    out.reserveCapacity(v.count * 3)
    for p in v {
        out.append(p.x.bitPattern)
        out.append(p.y.bitPattern)
        out.append(p.z.bitPattern)
    }
    return out
}

private func bits(_ v: Vec3) -> [UInt32] { [v.x.bitPattern, v.y.bitPattern, v.z.bitPattern] }
private func bits(_ q: simd_quatf) -> [UInt32] { [q.vector.x, q.vector.y, q.vector.z, q.vector.w].map(\.bitPattern) }

/// A plate with models, a duplicate, a modifier, a blocker, an enforcer and a hidden model.
private func samplePlate() -> ProjectModel {
    var project = ProjectModel(objects: [], settings: baseSettings())

    let cubeID = project.addMesh(Primitives.box(size: Vec3(20, 20, 20)), name: "Cube <1> & \"friends\"")
    let cylID = project.addMesh(Primitives.cylinder(radius: 8, height: 30, segments: 48), name: "Cylinder")
    let copyID = project.duplicateObject(cubeID)!

    var modifier = SceneObject(name: "Dense zone", mesh: Primitives.box(size: Vec3(8, 8, 8)).centered(),
                               position: Vec3(60.25, 70.125, 4))
    modifier.role = .modifier
    modifier.overrides.infillDensity = 0.8
    modifier.overrides.infillPattern = InfillPattern.allCases.last
    modifier.overrides.wallCount = 6
    modifier.overrides.fuzzySkin = true
    modifier.overrides.flowMultiplier = 0.97
    project.objects.append(modifier)

    var blocker = SceneObject(name: "Blocker", mesh: Primitives.sphere(radius: 5, segments: 16).centered(),
                              position: Vec3(100, 50, 5),
                              rotation: simd_quatf(angle: 0.3, axis: simd_normalize(Vec3(1, 2, 3))))
    blocker.role = .supportBlocker
    project.objects.append(blocker)

    var enforcer = SceneObject(name: "Enforcer", mesh: Primitives.box(size: Vec3(4, 4, 12)).centered(),
                               position: Vec3(120, 40, 6))
    enforcer.role = .supportEnforcer
    project.objects.append(enforcer)

    var hidden = SceneObject(name: "Hidden", mesh: Primitives.cone(radius: 6, height: 12, segments: 24).centered(),
                             position: Vec3(30, 150, 6), isVisible: false, colorHex: "#11AA33")
    hidden.extruder = 2
    project.objects.append(hidden)

    let cyl = project.index(of: cylID)!
    project.objects[cyl].rotation = simd_quatf(angle: 1.234567, axis: simd_normalize(Vec3(0.3, -0.7, 0.2)))
    project.objects[cyl].scale = Vec3(1.5, 0.75, 1.1)
    project.objects[cyl].position = Vec3(180.333, 99.777, 31.4159)
    project.objects[cyl].extruder = 1
    project.objects[cyl].colorHex = "#FF8800"
    project.objects[cyl].overrides.seamPosition = SeamPosition.allCases.last
    project.objects[cyl].overrides.outerWallSpeed = 42.5
    let cylTriangles = project.objects[cyl].mesh.triangleCount
    project.objects[cyl].paint.set(.enforce, layer: .support, triangles: 3..<20, triangleCount: cylTriangles)
    project.objects[cyl].paint.set(.block, layer: .support, triangles: [40, 41, 45], triangleCount: cylTriangles)
    project.objects[cyl].paint.set(.enforce, layer: .seam, triangles: [cylTriangles - 1], triangleCount: cylTriangles)

    let copy = project.index(of: copyID)!
    project.objects[copy].extruder = 0
    project.objects[copy].paint.set(.block, layer: .seam, triangles: 0..<4, triangleCount: project.objects[copy].mesh.triangleCount)
    return project
}

private func assertSameProject(_ a: ProjectModel, _ b: ProjectModel, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(a.settings, b.settings, file: file, line: line)
    XCTAssertEqual(a.objects.count, b.objects.count, file: file, line: line)
    for (x, y) in zip(a.objects, b.objects) {
        XCTAssertEqual(x.id, y.id, file: file, line: line)
        XCTAssertEqual(x.name, y.name, file: file, line: line)
        XCTAssertEqual(x.mesh.name, y.mesh.name, file: file, line: line)
        XCTAssertEqual(bits(x.mesh.vertices), bits(y.mesh.vertices), "vertices of \(x.name)", file: file, line: line)
        XCTAssertEqual(x.mesh.indices, y.mesh.indices, "indices of \(x.name)", file: file, line: line)
        XCTAssertEqual(bits(x.position), bits(y.position), file: file, line: line)
        XCTAssertEqual(bits(x.rotation), bits(y.rotation), file: file, line: line)
        XCTAssertEqual(bits(x.scale), bits(y.scale), file: file, line: line)
        XCTAssertEqual(x.isVisible, y.isVisible, file: file, line: line)
        XCTAssertEqual(x.colorHex, y.colorHex, file: file, line: line)
        XCTAssertEqual(x.role, y.role, file: file, line: line)
        XCTAssertEqual(x.extruder, y.extruder, file: file, line: line)
        XCTAssertEqual(x.overrides, y.overrides, file: file, line: line)
        XCTAssertEqual(x.paint, y.paint, file: file, line: line)
    }
}

/// Unpacks an archive, lets the caller change parts, and packs it again.
private func repack(_ data: Data, _ change: (inout [String: Data]) throws -> Void) throws -> Data {
    let zip = try ZipArchive(data: data)
    var parts: [String: Data] = [:]
    var order: [String] = []
    for e in zip.entries {
        parts[e.name] = try zip.extract(e)
        order.append(e.name)
    }
    try change(&parts)
    var writer = ZipWriter()
    for name in order + parts.keys.filter({ !order.contains($0) }).sorted() {
        if let d = parts[name] { try writer.add(name: name, data: d) }
    }
    return writer.finish()
}

private func editManifest(_ data: Data, _ change: (inout [String: Any]) -> Void) throws -> Data {
    try repack(data) { parts in
        var root = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(parts[ProjectFile.metadataPath])) as? [String: Any])
        change(&root)
        parts[ProjectFile.metadataPath] = try JSONSerialization.data(withJSONObject: root)
    }
}

// MARK: - ZIP writer

final class ZipWriterTests: XCTestCase {
    func testCRC32() {
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(CRC32.checksum(Data()), 0)
        XCTAssertEqual(CRC32.checksum(Data("The quick brown fox jumps over the lazy dog".utf8)), 0x414F_A339)
        // The 8-bytes-at-a-time path must agree with the plain bytewise definition at every length.
        var bytes = [UInt8]()
        var state: UInt32 = 12345
        for _ in 0..<1031 {
            state = state &* 1_664_525 &+ 1_013_904_223
            bytes.append(UInt8(truncatingIfNeeded: state >> 24))
        }
        for length in [1, 7, 8, 9, 15, 16, 17, 255, 1024, 1031] {
            var crc: UInt32 = 0xFFFF_FFFF
            for b in bytes[0..<length] {
                crc ^= UInt32(b)
                for _ in 0..<8 { crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1) }
            }
            XCTAssertEqual(CRC32.checksum(Data(bytes[0..<length])), crc ^ 0xFFFF_FFFF, "length \(length)")
        }
    }

    func testRoundTripThroughReader() throws {
        let text = Data(String(repeating: "MacSlice project files are ordinary ZIP archives. ", count: 400).utf8)
        var noise = Data(count: 4096)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for i in 0..<noise.count {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            noise[i] = UInt8(truncatingIfNeeded: state >> 56)
        }
        var writer = ZipWriter()
        try writer.add(name: "text/compressible.txt", data: text)
        try writer.add(name: "noise.bin", data: noise)
        try writer.add(name: "stored.txt", data: text, compress: false)
        try writer.add(name: "empty", data: Data())
        try writer.add(name: "Ünïcode/naïve.txt", data: Data("hi".utf8))
        let archive = writer.finish()

        let zip = try ZipArchive(data: archive)
        XCTAssertEqual(zip.entries.map(\.name), ["text/compressible.txt", "noise.bin", "stored.txt", "empty", "Ünïcode/naïve.txt"])
        XCTAssertEqual(zip.entries[0].method, 8)
        XCTAssertLessThan(zip.entries[0].compressedSize, text.count / 10)
        XCTAssertEqual(zip.entries[1].method, 0, "incompressible data is stored")
        XCTAssertEqual(zip.entries[2].method, 0)
        XCTAssertEqual(try zip.extract(zip.entries[0]), text)
        XCTAssertEqual(try zip.extract(zip.entries[1]), noise)
        XCTAssertEqual(try zip.extract(zip.entries[2]), text)
        XCTAssertEqual(try zip.extract(zip.entries[3]), Data())
        XCTAssertEqual(try zip.extract(zip.entries[4]), Data("hi".utf8))

        // Same input, same bytes.
        var again = ZipWriter()
        try again.add(name: "text/compressible.txt", data: text)
        try again.add(name: "noise.bin", data: noise)
        try again.add(name: "stored.txt", data: text, compress: false)
        try again.add(name: "empty", data: Data())
        try again.add(name: "Ünïcode/naïve.txt", data: Data("hi".utf8))
        XCTAssertEqual(again.finish(), archive)
    }

    /// The system `unzip` checks every CRC and the directory structure independently of our reader.
    func testArchivePassesSystemUnzipTest() throws {
        let unzip = "/usr/bin/unzip"
        guard FileManager.default.isExecutableFile(atPath: unzip) else { throw XCTSkip("no /usr/bin/unzip") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("macslice-zip-\(UUID().uuidString).3mf")
        defer { try? FileManager.default.removeItem(at: url) }
        try ProjectFile.data(for: samplePlate()).write(to: url)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: unzip)
        process.arguments = ["-t", url.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, output)
        XCTAssertTrue(output.contains("No errors detected"), output)
        XCTAssertTrue(output.contains("3D/3dmodel.model"), output)
    }
}

// MARK: - 3MF export

final class ThreeMFExportTests: XCTestCase {
    func testExportReimportsThroughReader() throws {
        let project = samplePlate()
        let data = try MeshIO.threeMFData(for: project)
        XCTAssertFalse(ProjectFile.isProject(data), "a plain export carries no MacSlice metadata")

        let zip = try ZipArchive(data: data)
        XCTAssertEqual(zip.entries.map(\.name), ["[Content_Types].xml", "_rels/.rels", "3D/3dmodel.model"])
        let xml = String(decoding: try zip.extract(try XCTUnwrap(zip.entry(named: "3D/3dmodel.model"))), as: UTF8.self)
        XCTAssertTrue(xml.contains("xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\""))
        XCTAssertTrue(xml.contains("unit=\"millimeter\""))
        XCTAssertTrue(xml.contains("name=\"Cube &lt;1&gt; &amp; &quot;friends&quot;\""), "names are XML-escaped")
        XCTAssertTrue(xml.contains("displaycolor=\"#FF8800\""))
        XCTAssertTrue(xml.contains("displaycolor=\"#808080\""), "an invalid colour falls back to grey")
        XCTAssertFalse(xml.contains("type=\"other\""), "helper volumes are left out of a plain export")
        let rels = String(decoding: try zip.extract(try XCTUnwrap(zip.entry(named: "_rels/.rels"))), as: UTF8.self)
        XCTAssertTrue(rels.contains("Target=\"/3D/3dmodel.model\""))
        XCTAssertTrue(rels.contains("http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"))

        // Only printed objects come back, each where it stood on the bed.
        let printed = project.printedObjects
        XCTAssertEqual(printed.count, 3)
        let meshes = try MeshIO.load(data: data, fileExtension: "3mf", name: "plate")
        XCTAssertEqual(meshes.count, printed.count)
        for (mesh, object) in zip2(meshes, printed) {
            let world = object.worldMesh()
            XCTAssertEqual(mesh.triangleCount, world.triangleCount)
            XCTAssertEqual(mesh.vertices.count, world.vertices.count)
            var worst: Float = 0
            for (a, b) in zip2(mesh.vertices, world.vertices) { worst = max(worst, simd_length(a - b)) }
            XCTAssertLessThan(worst, 1e-3, object.name)
            XCTAssertEqual(mesh.volume(), world.volume(), accuracy: abs(world.volume()) * 1e-4)
        }
        // The two cubes share one mesh resource and are placed by two build items.
        XCTAssertEqual(xml.components(separatedBy: "<object ").count - 1, 2)
        XCTAssertEqual(xml.components(separatedBy: "<item ").count - 1, 3)
    }

    func testEmptyPlateCannotBeExported() {
        var project = samplePlate()
        project.objects.removeAll { $0.role == .model }
        XCTAssertThrowsError(try MeshIO.threeMFData(for: project))
    }

    private func zip2<A, B>(_ a: [A], _ b: [B]) -> Zip2Sequence<[A], [B]> { zip(a, b) }
}

// MARK: - Project files

final class ProjectFileTests: XCTestCase {
    func testRoundTripWithModifiersSlotsOverridesAndPaint() throws {
        let project = samplePlate()
        let data = try ProjectFile.data(for: project)
        XCTAssertTrue(ProjectFile.isProject(data))
        XCTAssertEqual(try ProjectFile.data(for: project), data, "saving is deterministic")

        // Defaults that differ from the file everywhere: nothing may leak through.
        var other = baseSettings()
        other.extraFilaments = []
        other.process.wallCount = 1
        other.printer.bedWidth = 100
        let loaded = try ProjectFile.load(data, defaults: other)
        assertSameProject(project, loaded)
        XCTAssertEqual(loaded.settings.extraFilaments.count, 2)

        // Duplicates share one mesh instance again; unrelated objects do not.
        XCTAssertTrue(loaded.objects[0].mesh === loaded.objects[2].mesh)
        XCTAssertFalse(loaded.objects[0].mesh === loaded.objects[1].mesh)
        XCTAssertTrue(loaded.objects[1].paint.hasSupportPaint)
        XCTAssertTrue(loaded.objects[1].paint.hasSeamPaint)

        // A second generation is byte-identical to the first.
        XCTAssertEqual(try ProjectFile.data(for: loaded), data)
    }

    func testProjectOpensAsPlain3MFWithPrintedModelsOnly() throws {
        let project = samplePlate()
        let data = try ProjectFile.data(for: project)
        let meshes = try MeshIO.load(data: data, fileExtension: "3mf", name: "plate")
        let printed = project.printedObjects
        XCTAssertEqual(meshes.count, printed.count, "modifiers, blockers, enforcers and hidden models are not build items")
        for (mesh, object) in zip(meshes, printed) {
            let world = object.worldBounds()
            XCTAssertLessThan(simd_length(mesh.bounds.min - world.min), 1e-3)
            XCTAssertLessThan(simd_length(mesh.bounds.max - world.max), 1e-3)
        }
        let zip = try ZipArchive(data: data)
        let xml = String(decoding: try zip.extract(try XCTUnwrap(zip.entry(named: "3D/3dmodel.model"))), as: UTF8.self)
        // Everything that is not printed is a helper resource without a build item.
        XCTAssertEqual(xml.components(separatedBy: "type=\"other\"").count - 1, 4)
        XCTAssertEqual(xml.components(separatedBy: "<item ").count - 1, 3)
        let types = String(decoding: try zip.extract(try XCTUnwrap(zip.entry(named: "[Content_Types].xml"))), as: UTF8.self)
        XCTAssertTrue(types.contains("Extension=\"json\""))
    }

    func testPlain3MFLoadsAsModelsOnly() throws {
        let source = samplePlate()
        let plain = try MeshIO.threeMFData(for: source)
        XCTAssertFalse(ProjectFile.isProject(plain))
        XCTAssertFalse(ProjectFile.isProject(Data("not a zip".utf8)))

        var defaults = baseSettings()
        defaults.process.wallCount = 9
        let loaded = try ProjectFile.load(plain, defaults: defaults)
        XCTAssertEqual(loaded.settings, defaults)
        XCTAssertEqual(loaded.objects.count, 3)
        for object in loaded.objects {
            XCTAssertEqual(object.role, .model)
            XCTAssertEqual(object.extruder, 0)
            XCTAssertTrue(object.overrides.isEmpty)
            XCTAssertTrue(object.paint.isEmpty)
            XCTAssertEqual(object.worldBounds().min.z, 0, accuracy: 1e-3, "imported models rest on the bed")
        }
        XCTAssertThrowsError(try ProjectFile.load(Data("not a zip".utf8), defaults: defaults))
    }

    func testEmptyProjectKeepsSettings() throws {
        let project = ProjectModel(objects: [], settings: baseSettings())
        let data = try ProjectFile.data(for: project)
        XCTAssertTrue(ProjectFile.isProject(data))
        var other = baseSettings()
        other.process.wallCount = 1
        let loaded = try ProjectFile.load(data, defaults: other)
        XCTAssertTrue(loaded.objects.isEmpty)
        XCTAssertEqual(loaded.settings, project.settings)
    }

    /// Geometry survives bit for bit, including the awkward floats.
    func testMeshIsBitExact() throws {
        var values: [Float] = [
            0, -0.0, 1, -1, 0.1, -0.1, 1.0 / 3.0, 16_777_216, 16_777_215, 9_999_999, 10_000_000, 1e7 + 1,
            123_456.79, 1e-7, 1.17549435e-38, .leastNonzeroMagnitude, -.leastNonzeroMagnitude,
            .greatestFiniteMagnitude, -.greatestFiniteMagnitude, .ulpOfOne, .pi, 0.30000001, 5.9604645e-8,
            8_388_608.5, 4_194_304.25, 1e10, 3.4e38, 2.5, -2.5, 1e-45,
        ]
        var state: UInt64 = 0xDEAD_BEEF_CAFE_F00D
        while values.count < 30_000 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let f = Float(bitPattern: UInt32(truncatingIfNeeded: state >> 32))
            if f.isFinite { values.append(f) }
        }
        var vertices: [Vec3] = []
        var i = 0
        while i + 2 < values.count {
            vertices.append(Vec3(values[i], values[i + 1], values[i + 2]))
            i += 3
        }
        var indices: [UInt32] = []
        for t in 0..<(vertices.count - 2) {
            indices.append(UInt32(t))
            indices.append(UInt32(t + 2))
            indices.append(UInt32(t + 1))
        }
        // Degenerate and repeated triangles must survive too: paint is indexed by triangle.
        indices.append(contentsOf: [0, 0, 0, 5, 5, 6, 1, 2, 3, 1, 2, 3])

        var object = SceneObject(name: "Nasty", mesh: Mesh(name: "nasty-mesh", vertices: vertices, indices: indices),
                                 position: Vec3(0.1, -1e-30, 1e-30),
                                 rotation: simd_quatf(vector: SIMD4<Float>(0.1, 0.2, 0.3, 0.9273618)),
                                 scale: Vec3(1.0 / 3.0, 2.0000002, 0.99999994))
        object.paint.set(.enforce, layer: .support, triangles: [0, object.mesh.triangleCount - 1],
                         triangleCount: object.mesh.triangleCount)
        let project = ProjectModel(objects: [object], settings: baseSettings())
        let loaded = try ProjectFile.load(try ProjectFile.data(for: project), defaults: baseSettings())
        assertSameProject(project, loaded)
        XCTAssertEqual(loaded.objects[0].mesh.name, "nasty-mesh")
    }

    func testFilesFromOtherVersionsStillLoad() throws {
        let project = samplePlate()
        let data = try ProjectFile.data(for: project)
        var defaults = baseSettings()
        defaults.extraFilaments = []
        defaults.process.layerHeight = 0.123
        defaults.printer.nozzleDiameter = 0.6

        let edited = try editManifest(data) { root in
            root["version"] = 99
            root["somethingNew"] = ["a": 1]
            // A file from before profiles were stored by reference: `settings` is all it has.
            root.removeValue(forKey: "profiles")
            var settings = root["settings"] as! [String: Any]
            var process = settings["process"] as! [String: Any]
            process.removeValue(forKey: "layerHeight")          // written before the setting existed
            process["settingFromTheFuture"] = 12.5              // written by a newer version
            settings["process"] = process
            var printer = settings["printer"] as! [String: Any]
            printer.removeValue(forKey: "nozzleDiameter")
            settings["printer"] = printer
            root["settings"] = settings

            var objects = root["objects"] as! [[String: Any]]
            objects[0]["role"] = "hologram"                     // unknown role
            objects[0]["futureField"] = [1, 2, 3]
            objects[0].removeValue(forKey: "visible")
            objects[0].removeValue(forKey: "scale")
            objects[1]["overrides"] = ["wallCount": 7, "infillPattern": "no-such-pattern", "newOverride": true]
            objects[1]["paint"] = ["support": "!!! not base64 !!!", "seam": "AQE="]   // seam: one triangle only
            objects[2].removeValue(forKey: "id")
            objects[3]["id"] = objects[4]["id"]                 // duplicate id
            objects.append(["name": "no resource"])             // unusable record
            root["objects"] = objects
        }

        let loaded = try ProjectFile.load(edited, defaults: defaults)
        XCTAssertEqual(loaded.objects.count, project.objects.count)
        XCTAssertEqual(loaded.settings.process.layerHeight, 0.123, "missing settings come from the defaults")
        XCTAssertEqual(loaded.settings.printer.nozzleDiameter, 0.6)
        XCTAssertEqual(loaded.settings.process.wallCount, 5, "settings in the file win")
        XCTAssertEqual(loaded.settings.extraFilaments, project.settings.extraFilaments)

        XCTAssertEqual(loaded.objects[0].role, .model)
        XCTAssertTrue(loaded.objects[0].isVisible)
        XCTAssertEqual(loaded.objects[0].scale, Vec3(repeating: 1))
        XCTAssertEqual(loaded.objects[0].id, project.objects[0].id)

        XCTAssertEqual(loaded.objects[1].overrides.wallCount, 7, "valid overrides survive an unknown neighbour")
        XCTAssertNil(loaded.objects[1].overrides.infillPattern)
        XCTAssertTrue(loaded.objects[1].paint.support.isEmpty, "damaged paint is dropped")
        XCTAssertTrue(loaded.objects[1].paint.seam.isEmpty, "paint of the wrong length is dropped")

        XCTAssertNotEqual(loaded.objects[2].id, project.objects[2].id)
        XCTAssertEqual(Set(loaded.objects.map(\.id)).count, loaded.objects.count, "ids stay unique")
        XCTAssertEqual(bits(loaded.objects[1].mesh.vertices), bits(project.objects[1].mesh.vertices))

        // Damaged metadata is an error, not a silent downgrade to "models only".
        let broken = try repack(data) { $0[ProjectFile.metadataPath] = Data("{ nope".utf8) }
        XCTAssertThrowsError(try ProjectFile.load(broken, defaults: defaults))
        // A record pointing at a mesh that is not in the file is an error as well.
        let dangling = try editManifest(data) { root in
            var objects = root["objects"] as! [[String: Any]]
            objects[0]["resource"] = 4242
            root["objects"] = objects
        }
        XCTAssertThrowsError(try ProjectFile.load(dangling, defaults: defaults))
    }

    func testPaintCodingIsCompact() throws {
        let n = 1_000_000
        var marks = [UInt8](repeating: 0, count: n)
        for t in 1000..<60_000 { marks[t] = 1 }
        for t in 400_000..<400_500 { marks[t] = 2 }
        marks[n - 1] = 1
        let text = ProjectFile.PaintCoding.encode(marks)
        XCTAssertLessThan(text.utf8.count, 64, "a million triangles painted in patches takes a few dozen bytes")
        XCTAssertEqual(ProjectFile.PaintCoding.decode(text, limit: n), marks)
        XCTAssertNil(ProjectFile.PaintCoding.decode(text, limit: n - 1), "longer than the mesh")
        XCTAssertNil(ProjectFile.PaintCoding.decode("AQ==", limit: n), "truncated run")
        XCTAssertNil(ProjectFile.PaintCoding.decode("AYCAgICAgICAgIAB", limit: n), "absurd run length")
        XCTAssertEqual(ProjectFile.PaintCoding.decode("", limit: n), [])

        // Worst case: every triangle differs from its neighbour.
        var noisy = [UInt8](repeating: 0, count: 10_000)
        for t in 0..<noisy.count { noisy[t] = UInt8(t % 3) }
        XCTAssertEqual(ProjectFile.PaintCoding.decode(ProjectFile.PaintCoding.encode(noisy), limit: noisy.count), noisy)
    }

    /// Writes sample files for checking with other slicers when MACSLICE_SAMPLE_DIR is set.
    func testWriteSamplesForOtherSlicers() throws {
        guard let dir = ProcessInfo.processInfo.environment["MACSLICE_SAMPLE_DIR"], !dir.isEmpty else {
            throw XCTSkip("set MACSLICE_SAMPLE_DIR to write sample files")
        }
        let folder = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let project = samplePlate()
        try ProjectFile.data(for: project).write(to: folder.appendingPathComponent("project.3mf"))
        try MeshIO.threeMFData(for: project).write(to: folder.appendingPathComponent("plain.3mf"))
    }

    func testMillionTriangleProjectSavesAndLoads() throws {
        let torus = Primitives.torus(majorRadius: 40, minorRadius: 12, segments: 1000, sides: 500).centered()
        XCTAssertEqual(torus.triangleCount, 1_000_000)
        var project = ProjectModel(objects: [], settings: baseSettings())
        var object = SceneObject(name: "Big torus", mesh: torus, position: Vec3(125, 105, 12),
                                 rotation: simd_quatf(angle: 0.4, axis: Vec3(0, 0, 1)))
        object.paint.set(.enforce, layer: .support, triangles: 10_000..<250_000, triangleCount: torus.triangleCount)
        project.objects = [object]

        var t0 = Date()
        let data = try ProjectFile.data(for: project)
        let saveSeconds = Date().timeIntervalSince(t0)

        t0 = Date()
        XCTAssertTrue(ProjectFile.isProject(data))
        let probeSeconds = Date().timeIntervalSince(t0)

        t0 = Date()
        let loaded = try ProjectFile.load(data, defaults: baseSettings())
        let loadSeconds = Date().timeIntervalSince(t0)

        print(String(format: "ProjectFile 1M triangles: save %.2f s, load %.2f s, isProject %.4f s, file %.1f MB (%d vertices)",
                     saveSeconds, loadSeconds, probeSeconds, Double(data.count) / 1_048_576, torus.vertices.count))
        XCTAssertEqual(bits(loaded.objects[0].mesh.vertices), bits(torus.vertices))
        XCTAssertEqual(loaded.objects[0].mesh.indices, torus.indices)
        XCTAssertEqual(loaded.objects[0].paint, object.paint)
        XCTAssertLessThan(saveSeconds, 20)
        XCTAssertLessThan(loadSeconds, 20)
        XCTAssertLessThan(probeSeconds, 0.05, "detecting a project only reads the ZIP directory")
    }
}
