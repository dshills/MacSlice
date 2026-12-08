import XCTest
import Compression
import simd
import SliceKit
@testable import SliceIO

// MARK: - Test helpers

/// Writes a minimal ZIP archive (stored or raw-deflate entries).
private func makeZip(_ files: [(name: String, data: Data)], deflate: Bool) -> Data {
    func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
    func le32(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)] }
    var out = Data()
    var central = Data()
    for f in files {
        var payload = f.data
        var method = 0
        if deflate {
            var dst = [UInt8](repeating: 0, count: f.data.count + 1024)
            let n = f.data.withUnsafeBytes { src in
                compression_encode_buffer(&dst, dst.count, src.bindMemory(to: UInt8.self).baseAddress!, f.data.count, nil, COMPRESSION_ZLIB)
            }
            precondition(n > 0)
            payload = Data(dst[0..<n])
            method = 8
        }
        let name = Array(f.name.utf8)
        let offset = out.count
        out.append(contentsOf: le32(0x0403_4b50) + le16(20) + le16(0) + le16(method) + le16(0) + le16(0)
                   + le32(0) + le32(payload.count) + le32(f.data.count) + le16(name.count) + le16(0))
        out.append(contentsOf: name)
        out.append(payload)
        central.append(contentsOf: le32(0x0201_4b50) + le16(20) + le16(20) + le16(0) + le16(method) + le16(0) + le16(0)
                       + le32(0) + le32(payload.count) + le32(f.data.count) + le16(name.count) + le16(0) + le16(0)
                       + le16(0) + le16(0) + le32(0) + le32(offset))
        central.append(contentsOf: name)
    }
    let cdOffset = out.count
    out.append(central)
    out.append(contentsOf: le32(0x0605_4b50) + le16(0) + le16(0) + le16(files.count) + le16(files.count)
               + le32(central.count) + le32(cdOffset) + le16(0))
    return out
}

/// 3MF `<mesh>` body for an axis-aligned box from the origin.
private func boxMeshXML(_ sx: Float, _ sy: Float, _ sz: Float) -> String {
    let v: [(Float, Float, Float)] = [(0, 0, 0), (sx, 0, 0), (sx, sy, 0), (0, sy, 0), (0, 0, sz), (sx, 0, sz), (sx, sy, sz), (0, sy, sz)]
    let t = [(0, 2, 1), (0, 3, 2), (4, 5, 6), (4, 6, 7), (0, 1, 5), (0, 5, 4), (1, 2, 6), (1, 6, 5), (2, 3, 7), (2, 7, 6), (3, 0, 4), (3, 4, 7)]
    var s = "<mesh><vertices>\n"
    for p in v { s += "<vertex x=\"\(p.0)\" y=\"\(p.1)\" z=\"\(p.2)\" />\n" }
    s += "</vertices><triangles>\n"
    for q in t { s += "<triangle v1=\"\(q.0)\" v2=\"\(q.1)\" v3=\"\(q.2)\"/>\n" }
    s += "</triangles></mesh>"
    return s
}

private func settings(bed: Double = 220) -> PrintSettings {
    var printer = PrinterProfile(id: "test", name: "Test", vendor: "Test")
    printer.bedWidth = bed
    printer.bedDepth = bed
    return PrintSettings(printer: printer, filament: FilamentProfile(id: "pla", name: "PLA"),
                         process: ProcessProfile(id: "std", name: "Standard"))
}

private func footprintsOverlap(_ a: BoundingBox, _ b: BoundingBox, gap: Float = 0) -> Bool {
    a.min.x < b.max.x + gap && a.max.x > b.min.x - gap && a.min.y < b.max.y + gap && a.max.y > b.min.y - gap
}

// MARK: - File formats

final class MeshIOTests: XCTestCase {
    func testBinarySTLRoundTrip() throws {
        let box = Primitives.box(size: Vec3(10, 20, 30))
        let data = MeshIO.stlData(for: [box])
        XCTAssertEqual(data.count, 84 + 12 * 50)
        let loaded = try MeshIO.load(data: data, fileExtension: "STL", name: "box")
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].name, "box")
        XCTAssertEqual(loaded[0].triangleCount, 12)
        XCTAssertEqual(loaded[0].vertices.count, 8)
        XCTAssertEqual(loaded[0].volume(), 6000, accuracy: 0.5)
        XCTAssertTrue(MeshAnalysis.stats(for: loaded[0]).isWatertight)
    }

    func testBinarySTLWhoseHeaderStartsWithSolid() throws {
        var data = MeshIO.stlData(for: [Primitives.box(size: Vec3(repeating: 10))])
        let header = Array("solid sneaky binary file with facet in header".utf8)
        data.replaceSubrange(0..<header.count, with: header)
        let mesh = try MeshIO.load(data: data, fileExtension: "stl", name: "b")[0]
        XCTAssertEqual(mesh.triangleCount, 12)
        XCTAssertEqual(mesh.volume(), 1000, accuracy: 0.1)
    }

    func testASCIISTL() throws {
        let box = Primitives.box(size: Vec3(4, 5, 6))
        var text = "solid test\n"
        for t in 0..<box.triangleCount {
            let (a, b, c) = box.triangle(t)
            text += " facet normal 0 0 0\n  outer loop\n"
            for v in [a, b, c] { text += "   vertex \(v.x) \(v.y) \(v.z)\n" }
            text += "  endloop\n endfacet\n"
        }
        text += "endsolid test\n"
        let mesh = try MeshIO.load(data: Data(text.utf8), fileExtension: "stl", name: "ascii")[0]
        XCTAssertEqual(mesh.triangleCount, 12)
        XCTAssertEqual(mesh.vertices.count, 8)
        XCTAssertEqual(mesh.volume(), 120, accuracy: 0.01)
    }

    func testASCIISTLWithScientificNotationAndCRLF() throws {
        let text = "solid t\r\nfacet normal 0 0 1\r\nouter loop\r\nvertex 0.0e+00 0 0\r\nvertex 1.0E1 0 0\r\nvertex 0 1.0e1 0\r\nendloop\r\nendfacet\r\nendsolid t\r\n"
        let mesh = try MeshIO.load(data: Data(text.utf8), fileExtension: "stl", name: "sci")[0]
        XCTAssertEqual(mesh.triangleCount, 1)
        XCTAssertEqual(mesh.bounds.max.x, 10, accuracy: 1e-5)
        XCTAssertEqual(mesh.bounds.max.y, 10, accuracy: 1e-5)
    }

    func testOBJQuadsSlashesAndNegativeIndices() throws {
        let obj = """
        # unit cube scaled to 10
        o cube
        v 0 0 0
        v 10 0 0
        v 10 10 0
        v 0 10 0
        v 0 0 10
        v 10 0 10
        v 10 10 10
        v 0 10 10
        vn 0 0 1
        vt 0 0
        f 4/1/1 3/1/1 2/1/1 1/1/1
        f 5//1 6//1 7//1 8//1
        f 1 2 6 5
        f 2 3 7 6
        f 3 4 8 7
        f -5 -8 -4 -1
        """
        let mesh = try MeshIO.load(data: Data(obj.utf8), fileExtension: "obj", name: "cube")[0]
        XCTAssertEqual(mesh.triangleCount, 12)
        XCTAssertEqual(mesh.vertices.count, 8)
        XCTAssertEqual(mesh.volume(), 1000, accuracy: 0.01)
        XCTAssertTrue(MeshAnalysis.stats(for: mesh).isWatertight)
    }

    func test3MFStoredWithUnitsAndTransform() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <model unit="centimeter" xml:lang="en-US" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
          <!-- a comment with <tags> inside -->
          <resources>
            <object id="1" type="model" name="Box &amp; Co">\(boxMeshXML(1, 2, 3))</object>
          </resources>
          <build>
            <item objectid="1" transform="1 0 0 0 1 0 0 0 1 5 0 0" />
          </build>
        </model>
        """
        let zip = makeZip([("[Content_Types].xml", Data("<Types/>".utf8)), ("3D/3dmodel.model", Data(xml.utf8))], deflate: false)
        let meshes = try MeshIO.load(data: zip, fileExtension: "3mf", name: "part")
        XCTAssertEqual(meshes.count, 1)
        let m = meshes[0]
        XCTAssertEqual(m.name, "part")
        XCTAssertEqual(m.triangleCount, 12)
        // centimetres → millimetres, translated 5 cm in X.
        XCTAssertEqual(m.bounds.min.x, 50, accuracy: 1e-3)
        XCTAssertEqual(m.bounds.max.x, 60, accuracy: 1e-3)
        XCTAssertEqual(m.bounds.size.y, 20, accuracy: 1e-3)
        XCTAssertEqual(m.bounds.size.z, 30, accuracy: 1e-3)
        XCTAssertEqual(m.volume(), 6000, accuracy: 1)
    }

    func test3MFDeflatedMultipleItemsAndComponents() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
          <resources>
            <object id="1" name="Small">\(boxMeshXML(10, 10, 10))</object>
            <object id="2" name="Pair">
              <components>
                <component objectid="1" />
                <component objectid="1" transform="1 0 0 0 1 0 0 0 1 20 0 0" />
              </components>
            </object>
          </resources>
          <build>
            <item objectid="1" />
            <item objectid="2" transform="0 1 0 -1 0 0 0 0 1 0 0 100" />
          </build>
        </model>
        """
        let zip = makeZip([("3D/3dmodel.model", Data(xml.utf8))], deflate: true)
        let meshes = try MeshIO.load(data: zip, fileExtension: "3mf", name: "multi")
        XCTAssertEqual(meshes.count, 2)
        XCTAssertEqual(meshes[0].name, "Small")
        XCTAssertEqual(meshes[0].volume(), 1000, accuracy: 0.1)
        XCTAssertEqual(meshes[1].name, "Pair")
        XCTAssertEqual(meshes[1].triangleCount, 24)
        XCTAssertEqual(meshes[1].volume(), 2000, accuracy: 0.1)
        // Rotated 90° about Z (x→y) and lifted 100 mm: 30 mm long in Y, 10 mm in X.
        XCTAssertEqual(meshes[1].bounds.size.x, 10, accuracy: 1e-3)
        XCTAssertEqual(meshes[1].bounds.size.y, 30, accuracy: 1e-3)
        XCTAssertEqual(meshes[1].bounds.min.z, 100, accuracy: 1e-3)
    }

    func test3MFProductionExtensionPath() throws {
        let part = """
        <model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
          <resources><object id="7" type="model">\(boxMeshXML(5, 5, 5))</object></resources>
        </model>
        """
        let root = """
        <model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02" xmlns:p="http://schemas.microsoft.com/3dmanufacturing/production/2015/06">
          <resources>
            <object id="2" type="model"><components><component p:path="/3D/Objects/object_1.model" objectid="7" /></components></object>
          </resources>
          <build><item objectid="2" transform="1 0 0 0 1 0 0 0 1 100 100 0" /></build>
        </model>
        """
        let zip = makeZip([("3D/Objects/object_1.model", Data(part.utf8)), ("3D/3dmodel.model", Data(root.utf8))], deflate: true)
        let meshes = try MeshIO.load(data: zip, fileExtension: "3mf", name: "prod")
        XCTAssertEqual(meshes.count, 1)
        XCTAssertEqual(meshes[0].volume(), 125, accuracy: 0.01)
        XCTAssertEqual(meshes[0].bounds.min.x, 100, accuracy: 1e-3)
    }

    func testLoadFromURL() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("macslice-test-\(UUID().uuidString).stl")
        defer { try? FileManager.default.removeItem(at: url) }
        try MeshIO.stlData(for: [Primitives.sphere(radius: 5)]).write(to: url)
        let meshes = try MeshIO.load(url: url)
        XCTAssertEqual(meshes.count, 1)
        XCTAssertEqual(meshes[0].name, url.deletingPathExtension().lastPathComponent)
        XCTAssertTrue(MeshAnalysis.stats(for: meshes[0]).isWatertight)
    }

    func testErrors() {
        XCTAssertThrowsError(try MeshIO.load(data: Data(), fileExtension: "step", name: "x")) { error in
            guard case MeshIOError.unsupportedFormat = error else { return XCTFail("wrong error \(error)") }
        }
        XCTAssertThrowsError(try MeshIO.load(data: Data("solid".utf8), fileExtension: "stl", name: "x"))
        XCTAssertThrowsError(try MeshIO.load(data: Data("v 0 0 0\n".utf8), fileExtension: "obj", name: "x"))
        XCTAssertThrowsError(try MeshIO.load(data: Data(repeating: 7, count: 400), fileExtension: "3mf", name: "x"))
    }

    func testLargeBinarySTLIsFast() throws {
        // ~1.3 M triangles.
        let sphere = Primitives.sphere(radius: 40, segments: 1150)
        XCTAssertGreaterThan(sphere.triangleCount, 1_000_000)
        let data = MeshIO.stlData(for: [sphere])
        let start = Date()
        let mesh = try MeshIO.load(data: data, fileExtension: "stl", name: "big")[0]
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(mesh.triangleCount, sphere.triangleCount)
        XCTAssertLessThan(elapsed, 20, "debug-build parse of 1.3 M triangles took \(elapsed)s")
    }
}

// MARK: - Primitives

final class PrimitivesTests: XCTestCase {
    func testCatalogIsWatertightCentredAndPositive() {
        let ids = Primitives.catalog.map(\.id)
        for required in ["cube", "cylinder", "cone", "sphere", "torus", "calibration-cube", "overhang-test", "bridge-test", "twisted-vase", "gear"] {
            XCTAssertTrue(ids.contains(required), "missing \(required)")
        }
        XCTAssertEqual(Set(ids).count, ids.count)
        for info in Primitives.catalog {
            let mesh = info.make()
            let stats = MeshAnalysis.stats(for: mesh)
            XCTAssertTrue(stats.isWatertight, "\(info.id) has \(stats.openEdgeCount) open edges")
            XCTAssertGreaterThan(stats.volume, 0, info.id)
            XCTAssertLessThan(simd_length(mesh.bounds.center), 1e-3, "\(info.id) not centred")
            XCTAssertFalse(mesh.name.isEmpty)
            XCTAssertNotNil(Primitives.make(id: info.id))
        }
        XCTAssertNil(Primitives.make(id: "nope"))
    }

    func testVolumes() {
        XCTAssertEqual(Primitives.box(size: Vec3(repeating: 20)).volume(), 8000, accuracy: 0.5)
        let pi = Float.pi
        XCTAssertEqual(Primitives.cylinder(radius: 10, height: 20).volume(), pi * 100 * 20, accuracy: pi * 100 * 20 * 0.01)
        XCTAssertEqual(Primitives.cone(radius: 10, height: 20).volume(), pi * 100 * 20 / 3, accuracy: pi * 100 * 20 / 3 * 0.01)
        let sphere = 4 / 3 * pi * 1000
        XCTAssertEqual(Primitives.sphere(radius: 10).volume(), sphere, accuracy: sphere * 0.02)
        let torus = 2 * pi * pi * 12 * 16
        XCTAssertEqual(Primitives.torus(majorRadius: 12, minorRadius: 4).volume(), torus, accuracy: torus * 0.02)
    }

    func testTestPartDimensions() {
        let cube = Primitives.make(id: "calibration-cube")!
        XCTAssertEqual(cube.bounds.size.x, 20, accuracy: 1e-3)
        XCTAssertEqual(cube.bounds.size.y, 20, accuracy: 1e-3)
        XCTAssertEqual(cube.bounds.size.z, 20, accuracy: 1e-3)
        XCTAssertLessThan(cube.volume(), 8000)
        XCTAssertGreaterThan(cube.volume(), 7850)

        // Pillars 5 × (4 × 10 × 8) plus beam 100 × 2 × 8.
        let bridge = Primitives.make(id: "bridge-test")!
        XCTAssertEqual(bridge.volume(), 5 * 4 * 10 * 8 + 100 * 2 * 8, accuracy: 1)
        XCTAssertEqual(bridge.bounds.size.x, 100, accuracy: 1e-3)

        let gear = Primitives.make(id: "gear")!
        XCTAssertEqual(gear.bounds.size.z, 8, accuracy: 1e-3)
        XCTAssertEqual(gear.bounds.size.x, 36, accuracy: 0.5)
    }
}

// MARK: - Analysis

final class MeshAnalysisTests: XCTestCase {
    func testStatsDetectOpenMesh() {
        let box = Primitives.box(size: Vec3(repeating: 10))
        let open = Mesh(vertices: box.vertices, indices: Array(box.indices.dropLast(3)))
        let stats = MeshAnalysis.stats(for: open)
        XCTAssertFalse(stats.isWatertight)
        XCTAssertEqual(stats.openEdgeCount, 3)
        XCTAssertEqual(stats.triangleCount, 11)
        let closed = MeshAnalysis.stats(for: box)
        XCTAssertTrue(closed.isWatertight)
        XCTAssertEqual(closed.surfaceArea, 600, accuracy: 0.1)
    }

    func testLayFlatOnTiltedBox() {
        let box = Primitives.box(size: Vec3(40, 30, 10))
        let tilted = simd_quatf(eulerDegrees: Vec3(35, 20, 10))
        let q = MeshAnalysis.layFlatRotation(for: box, current: tilted)
        let flat = box.transformed(by: simd_float4x4(rotation: q))
        XCTAssertEqual(flat.bounds.size.z, 10, accuracy: 0.01)
        // Already flat: unchanged.
        let again = MeshAnalysis.layFlatRotation(for: box, current: q)
        XCTAssertEqual(abs(simd_dot(again.vector, q.vector)), 1, accuracy: 1e-4)
    }

    func testLayFlatPrefersLargestFaceAndLeastOverhang() {
        // A cone resting on its tip: the only flat face is the base.
        let cone = Primitives.cone(radius: 10, height: 20)
        let upsideDown = simd_quatf(angle: .pi, axis: Vec3(1, 0, 0))
        let q = MeshAnalysis.layFlatRotation(for: cone, current: upsideDown)
        let m = cone.transformed(by: simd_float4x4(rotation: q))
        XCTAssertEqual(m.bounds.size.z, 20, accuracy: 0.01)
        // The apex (single extreme vertex) must be on top.
        let apex = m.vertices.max { $0.z < $1.z }!
        XCTAssertEqual(apex.x, 0, accuracy: 0.01)
        XCTAssertEqual(apex.y, 0, accuracy: 0.01)
    }

    func testOverhangArea() {
        XCTAssertEqual(MeshAnalysis.overhangArea(worldMesh: Primitives.box(size: Vec3(repeating: 20)), angle: 45), 0, accuracy: 1e-3)
        // Undersides of the four spans: (8 + 16 + 24 + 32) × 8 mm.
        let bridge = Primitives.make(id: "bridge-test")!
        XCTAssertEqual(MeshAnalysis.overhangArea(worldMesh: bridge, angle: 45), 640, accuracy: 0.5)
        // Fins lean 20°…70°: a 45° threshold flags only the 50°, 60° and 70° fins.
        let fins = Primitives.make(id: "overhang-test")!
        let at45 = MeshAnalysis.overhangArea(worldMesh: fins, angle: 45)
        let at15 = MeshAnalysis.overhangArea(worldMesh: fins, angle: 15)
        let at75 = MeshAnalysis.overhangArea(worldMesh: fins, angle: 75)
        XCTAssertGreaterThan(at15, at45)
        XCTAssertGreaterThan(at45, at75)
        XCTAssertEqual(at75, 0, accuracy: 1e-3)
    }
}

// MARK: - Arrange / project

final class ArrangeTests: XCTestCase {
    func testArrangeWithoutOverlaps() {
        var objects: [SceneObject] = []
        for i in 0..<9 {
            let size = Vec3(Float(20 + i * 5), Float(30 - i * 2), 10)
            var o = SceneObject(name: "o\(i)", mesh: Primitives.box(size: size), position: Vec3(50, 50, 5))
            if i % 2 == 1 { o.rotation = simd_quatf(angle: .pi / 4, axis: Vec3(0, 0, 1)) }
            objects.append(o)
        }
        let zBefore = objects.map(\.position.z)
        XCTAssertTrue(Arranger.arrange(&objects, bedWidth: 220, bedDepth: 220, spacing: 6))
        XCTAssertEqual(objects.map(\.position.z), zBefore)
        let bounds = objects.map { $0.worldBounds() }
        for b in bounds {
            XCTAssertGreaterThanOrEqual(b.min.x, -0.01)
            XCTAssertGreaterThanOrEqual(b.min.y, -0.01)
            XCTAssertLessThanOrEqual(b.max.x, 220.01)
            XCTAssertLessThanOrEqual(b.max.y, 220.01)
        }
        for i in 0..<bounds.count {
            for j in (i + 1)..<bounds.count {
                XCTAssertFalse(footprintsOverlap(bounds[i], bounds[j], gap: 5.9), "objects \(i) and \(j) too close")
            }
        }
        // The largest object sits at the centre.
        let largest = bounds.max { $0.size.x * $0.size.y < $1.size.x * $1.size.y }!
        XCTAssertEqual(largest.center.x, 110, accuracy: 0.01)
        XCTAssertEqual(largest.center.y, 110, accuracy: 0.01)
    }

    func testArrangeOverflowIsReportedAndNotOverlapping() {
        var objects = (0..<6).map { SceneObject(name: "o\($0)", mesh: Primitives.box(size: Vec3(60, 60, 10))) }
        XCTAssertFalse(Arranger.arrange(&objects, bedWidth: 150, bedDepth: 150, spacing: 6))
        let bounds = objects.map { $0.worldBounds() }
        for i in 0..<bounds.count {
            for j in (i + 1)..<bounds.count {
                XCTAssertFalse(footprintsOverlap(bounds[i], bounds[j]), "objects \(i) and \(j) overlap")
            }
        }
        let onBed = bounds.filter { $0.min.x >= -0.01 && $0.max.x <= 150.01 && $0.min.y >= -0.01 && $0.max.y <= 150.01 }
        XCTAssertEqual(onBed.count, 4)
    }

    func testAddMeshPlacement() {
        var project = ProjectModel(settings: settings(bed: 200))
        // Deliberately off-centre source mesh.
        let source = Primitives.box(size: Vec3(20, 20, 30)).transformed(by: simd_float4x4(translation: Vec3(500, -40, 12)), name: "Widget")
        let first = project.addMesh(source)
        let a = project.object(first)!
        XCTAssertEqual(a.name, "Widget")
        let ab = a.worldBounds()
        XCTAssertEqual(ab.center.x, 100, accuracy: 0.01)
        XCTAssertEqual(ab.center.y, 100, accuracy: 0.01)
        XCTAssertEqual(ab.min.z, 0, accuracy: 0.001)
        XCTAssertEqual(ab.max.z, 30, accuracy: 0.001)
        XCTAssertLessThan(simd_length(a.mesh.bounds.center), 1e-3)

        let second = project.addMesh(source, name: "Second")
        let third = project.addMesh(Primitives.sphere(radius: 15))
        XCTAssertEqual(project.objects.count, 3)
        XCTAssertEqual(project.object(second)!.name, "Second")
        let all = project.objects.map { $0.worldBounds() }
        for i in 0..<all.count {
            XCTAssertEqual(all[i].min.z, 0, accuracy: 0.001)
            XCTAssertTrue(project.isWithinBuildVolume(project.objects[i]))
            for j in (i + 1)..<all.count {
                XCTAssertFalse(footprintsOverlap(all[i], all[j], gap: 5.9))
            }
        }
        _ = third
    }

    func testDuplicateRemoveLayFlatArrange() {
        var project = ProjectModel(settings: settings())
        let id = project.addMesh(Primitives.box(size: Vec3(40, 30, 10)), name: "Plate")
        let copy = project.duplicateObject(id)
        XCTAssertNotNil(copy)
        XCTAssertNil(project.duplicateObject(UUID()))
        XCTAssertEqual(project.objects.count, 2)
        XCTAssertEqual(project.object(copy!)!.name, "Plate copy")
        XCTAssertFalse(footprintsOverlap(project.objects[0].worldBounds(), project.objects[1].worldBounds(), gap: 5.9))

        // Stand the copy on edge, then lay it flat again.
        let i = project.index(of: copy!)!
        project.objects[i].rotation = simd_quatf(eulerDegrees: Vec3(80, 15, 0))
        project.objects[i].dropToBed()
        XCTAssertGreaterThan(project.objects[i].worldSize.z, 20)
        project.layFlat(copy!)
        let flat = project.objects[i].worldBounds()
        XCTAssertEqual(flat.size.z, 10, accuracy: 0.01)
        XCTAssertEqual(flat.min.z, 0, accuracy: 0.001)

        XCTAssertTrue(project.arrangeAll())
        XCTAssertFalse(footprintsOverlap(project.objects[0].worldBounds(), project.objects[1].worldBounds(), gap: 5.9))

        project.removeObject(id)
        XCTAssertEqual(project.objects.map(\.id), [copy!])
    }

    func testOversizedObjectStillAdded() {
        var project = ProjectModel(settings: settings(bed: 100))
        let id = project.addMesh(Primitives.box(size: Vec3(300, 300, 10)))
        XCTAssertFalse(project.isWithinBuildVolume(project.object(id)!))
        XCTAssertFalse(project.arrangeAll())
    }
}
