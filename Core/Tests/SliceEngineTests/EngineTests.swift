import XCTest
import simd
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceEngine

final class EngineTests: XCTestCase {
    static let outDir: URL = {
        let u = URL(fileURLWithPath: "/private/tmp/claude-501/s/097967923584/scratchpad/engine")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    func project(_ ids: [String], configure: (inout PrintSettings) -> Void = { _ in }) -> ProjectModel {
        var settings = ProfileLibrary.defaultSettings
        configure(&settings)
        var model = ProjectModel(settings: settings)
        for id in ids {
            model.addMesh(Primitives.make(id: id)!, name: id)
        }
        if ids.count > 1 { model.arrangeAll() }
        return model
    }

    @discardableResult
    func slice(_ name: String, _ model: ProjectModel, imageLayers: [Int]? = nil, file: StaticString = #filePath, line: UInt = #line) throws -> SliceResult {
        let t = Date()
        let result = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let dt = Date().timeIntervalSince(t)
        let t2 = Date()
        let gcode = GCodeWriter.gcode(for: result)
        let dg = Date().timeIntervalSince(t2)
        try gcode.write(to: Self.outDir.appendingPathComponent("\(name).gcode"), atomically: true, encoding: .utf8)
        let s = result.stats
        print(String(format: "[%@] %d layers, %d moves, slice %.2fs, gcode %.2fs (%.1f MB), time %@, filament %.2f m / %.1f g, retracts %d, warnings %@",
                     name, s.layerCount, result.moveCount, dt, dg, Double(gcode.utf8.count) / 1e6, s.formattedTime,
                     s.filamentLength / 1000, s.filamentWeight, s.retractionCount, result.warnings.description))
        for f in FeatureType.allCases {
            if let fs = s.perFeature[f] {
                print(String(format: "    %-18@ %7.1fs  %8.1f mm filament  %9.1f mm path", f.displayName, fs.time, fs.filamentLength, fs.pathLength))
            }
        }
        sanity(result, gcode, model, file: file, line: line)
        let n = result.layers.count
        func firstLayer(with f: FeatureType, skip: Int = 0) -> Int? {
            let hits = result.layers.indices.filter { i in result.layers[i].moves.contains { $0.feature == f } }
            return hits.isEmpty ? nil : hits[min(skip, hits.count - 1)]
        }
        var pick = [0, 1, n / 2, n - 1]
        if let b = firstLayer(with: .bridge) { pick.insert(b, at: 2) }
        if let b = firstLayer(with: .supportInterface) { pick.insert(b, at: 2) }
        if let b = firstLayer(with: .support, skip: 12) { pick.insert(b, at: 2) }
        if let b = firstLayer(with: .ironing) { pick.insert(b, at: 2) }
        LayerImage.write(result, layers: imageLayers ?? Array(pick.prefix(6)),
                         to: Self.outDir.appendingPathComponent("\(name).png"))
        return result
    }

    func sanity(_ r: SliceResult, _ gcode: String, _ model: ProjectModel, file: StaticString, line: UInt) {
                XCTAssertNil(gcode.range(of: "[XYZEF]-?(inf|nan)", options: .regularExpression), "gcode contains inf", file: file, line: line)
        let bed = model.settings.printer
        var lastZ: Float = 0
        for layer in r.layers {
            XCTAssertGreaterThan(layer.z, lastZ - 1e-4, file: file, line: line)
            lastZ = layer.z
            for m in layer.moves {
                XCTAssertTrue(m.x.isFinite && m.y.isFinite && m.z.isFinite && m.e.isFinite && m.duration.isFinite, file: file, line: line)
                if m.feature.isExtrusion {
                    XCTAssertGreaterThan(m.e, 0, file: file, line: line)
                    XCTAssertGreaterThan(m.feedrate, 0, file: file, line: line)
                    XCTAssertTrue(m.x > -1 && m.x < Float(bed.bedWidth) + 1 && m.y > -1 && m.y < Float(bed.bedDepth) + 1,
                                  "extrusion outside the bed: \(m.x), \(m.y)", file: file, line: line)
                }
            }
        }
    }

    func testCube() throws {
        let model = project(["cube"])
        let r = try slice("cube", model)
        XCTAssertEqual(r.stats.layerCount, 100)
        // Filament volume must be below the solid volume and above the shell-only volume.
        let vol = r.stats.filamentVolume
        XCTAssertLessThan(vol, 8000)
        XCTAssertGreaterThan(vol, 2000)
    }

    func testSolidCubeVolume() throws {
        let model = project(["cube"]) { s in
            s.process.infillDensity = 100
            s.process.adhesionType = .none
            s.process.elephantFootCompensation = 0
            s.filament.flowRatio = 1
        }
        let r = try slice("cube-solid", model)
        // 20 mm cube = 8000 mm³; a 100 % print should land close to that.
        XCTAssertEqual(r.stats.filamentVolume, 8000, accuracy: 8000 * 0.06)
    }

    func testPatterns() throws {
        for pattern in InfillPattern.allCases {
            let model = project(["cylinder"]) { s in
                s.process.infillPattern = pattern
                s.process.infillDensity = 20
            }
            let r = try slice("pattern-\(pattern.rawValue)", model)
            let sparse = r.stats.perFeature[.sparseInfill]?.filamentLength ?? 0
            XCTAssertGreaterThan(sparse, 0, "no sparse infill for \(pattern)")
        }
    }

    func testSupports() throws {
        let off = try slice("overhang-nosupport", project(["overhang-test"]))
        XCTAssertNil(off.stats.perFeature[.support])
        let on = try slice("overhang-support", project(["overhang-test"]) { $0.process.supportEnabled = true })
        XCTAssertGreaterThan(on.stats.perFeature[.support]?.filamentLength ?? 0, 0)
        let tree = try slice("overhang-tree", project(["overhang-test"]) {
            $0.process.supportEnabled = true
            $0.process.supportStyle = .tree
        })
        XCTAssertGreaterThan(tree.stats.perFeature[.support]?.filamentLength ?? 0, 0)
    }

    func testTreeOnSphere() throws {
        let r = try slice("sphere-tree", project(["sphere"]) {
            $0.process.supportEnabled = true
            $0.process.supportStyle = .tree
        }, imageLayers: [0, 3, 8, 14, 20, 28])
        XCTAssertGreaterThan(r.stats.perFeature[.support]?.filamentLength ?? 0, 0)
        let normal = try slice("sphere-normal", project(["sphere"]) { $0.process.supportEnabled = true },
                               imageLayers: [0, 3, 8, 14, 20, 28])
        XCTAssertGreaterThan(normal.stats.perFeature[.support]?.filamentLength ?? 0, 0)
    }

    func testExportSampleSTLs() throws {
        let dir = Self.outDir.appendingPathComponent("stl")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for info in Primitives.catalog {
            try MeshIO.stlData(for: [info.make()]).write(to: dir.appendingPathComponent("\(info.id).stl"))
        }
        let big = Primitives.torus(majorRadius: 60, minorRadius: 22, segments: 1000, sides: 500)
        try MeshIO.stlData(for: [big]).write(to: dir.appendingPathComponent("big-torus.stl"))
        XCTAssertEqual(big.triangleCount, 1_000_000)
    }

    func testBridge() throws {
        let r = try slice("bridge", project(["bridge-test"]))
        XCTAssertGreaterThan(r.stats.perFeature[.bridge]?.filamentLength ?? 0, 0)
    }

    func testVase() throws {
        let r = try slice("vase", project(["twisted-vase"]) { s in
            s.process.spiralVase = true
        })
        // Above the bottom layers a vase is one continuous wall: no travel, steadily rising Z.
        let layer = r.layers[20]
        XCTAssertTrue(layer.moves.allSatisfy { $0.feature == .outerWall })
        XCTAssertGreaterThan(layer.moves.last!.z, layer.moves.first!.z)
    }

    func testAdaptiveBrimFuzzyIroning() throws {
        let r = try slice("sphere-adaptive", project(["sphere"]) { s in
            s.process.adaptiveLayers = true
            s.process.adhesionType = .brim
            s.process.supportEnabled = true
        })
        let heights = Set(r.layers.map { ($0.height * 100).rounded() })
        XCTAssertGreaterThan(heights.count, 2)
        XCTAssertGreaterThan(r.stats.perFeature[.skirtBrim]?.filamentLength ?? 0, 0)
        let r2 = try slice("cube-fuzzy-iron", project(["calibration-cube"]) { s in
            s.process.fuzzySkin = true
            s.process.ironing = true
            s.process.topSurfacePattern = .concentric
        })
        XCTAssertGreaterThan(r2.stats.perFeature[.ironing]?.pathLength ?? 0, 0)
    }

    func testMultipleObjectsAndFlavors() throws {
        for flavor in GCodeFlavor.allCases {
            let model = project(["gear", "cone", "torus", "cube"]) { s in
                s.printer.flavor = flavor
                s.filament.pressureAdvance = 0.03
            }
            try slice("multi-\(flavor.rawValue)", model)
        }
    }

    func testCancelAndErrors() {
        let model = project(["sphere"])
        XCTAssertThrowsError(try SliceEngine.slice(objects: model.objects, settings: model.settings, isCancelled: { true })) { e in
            guard case SliceError.cancelled = e else { return XCTFail("expected cancelled, got \(e)") }
        }
        XCTAssertThrowsError(try SliceEngine.slice(objects: [], settings: model.settings))
    }

    func testRegionOps() {
        let sq: [Vec2] = [Vec2(0, 0), Vec2(20, 0), Vec2(20, 20), Vec2(0, 20)]
        let hole: [Vec2] = [Vec2(5, 5), Vec2(5, 15), Vec2(15, 15), Vec2(15, 5)]
        let r = Region(polygons: [sq, hole]).normalized()
        XCTAssertEqual(r.area(), 300, accuracy: 1e-6)
        XCTAssertEqual(r.offset(-1).area(), 18 * 18 - 12 * 12, accuracy: 1e-3)
        XCTAssertEqual(r.offset(1).area(), 22 * 22 - 8 * 8, accuracy: 1e-3)
        // A clockwise outer contour must still be treated as filled.
        let cw = Region(polygons: [sq.reversed()]).normalized()
        XCTAssertEqual(cw.area(), 400, accuracy: 1e-6)
        XCTAssertEqual(cw.offset(-1).area(), 324, accuracy: 1e-3)
        let islands = buildIslands(r.polygons())
        XCTAssertEqual(islands.count, 1)
        XCTAssertEqual(islands[0].holes.count, 1)
        let rows = Fill.scan(polygons: r.polygons(), angle: 0, spacing: 1, phase: 0.5)
        let total = rows.xs.reduce(0.0) { acc, row in
            var s = acc
            var i = 0
            while i + 1 < row.count { s += row[i + 1] - row[i]; i += 2 }
            return s
        }
        XCTAssertEqual(total, 300, accuracy: 1)
    }
}
