import XCTest
import simd
import SliceKit
@testable import SliceIO

final class CalibrationKitTests: XCTestCase {
    private func project(bed: Double = 180, height: Double = 180, retract: Double = 0.8,
                         shape: BedShape = .rectangular) -> ProjectModel {
        var printer = PrinterProfile(id: "test", name: "Test", vendor: "Test")
        printer.bedWidth = bed
        printer.bedDepth = bed
        printer.maxHeight = height
        printer.retractLength = retract
        printer.bedShape = shape
        let settings = PrintSettings(printer: printer,
                                     filament: FilamentProfile(id: "pla", name: "PLA"),
                                     process: ProcessProfile(id: "std", name: "Standard"))
        var model = ProjectModel(settings: settings)
        // Something that must be gone afterwards.
        model.objects = [SceneObject(name: "Old", mesh: Primitives.box(size: Vec3(10, 10, 10)), position: Vec3(20, 20, 5))]
        return model
    }

    func testEveryTestHasTitleAndSummary() {
        XCTAssertEqual(CalibrationKit.Test.allCases.count, 6)
        for test in CalibrationKit.Test.allCases {
            XCTAssertFalse(CalibrationKit.title(test).isEmpty)
            XCTAssertGreaterThan(CalibrationKit.summary(test).count, 40, "\(test)")
        }
        XCTAssertEqual(Set(CalibrationKit.Test.allCases.map(CalibrationKit.title)).count, 6)
    }

    func testMeshesAreWatertightSolids() {
        for test in CalibrationKit.Test.allCases {
            let meshes = CalibrationKit.meshes(test, maxHeight: 180)
            XCTAssertFalse(meshes.isEmpty, "\(test)")
            for mesh in meshes {
                let stats = MeshAnalysis.stats(for: mesh)
                XCTAssertTrue(stats.isWatertight, "\(test): \(stats.openEdgeCount) open edges")
                XCTAssertGreaterThan(stats.volume, 1, "\(test) must have outward-facing triangles")
                XCTAssertLessThanOrEqual(mesh.bounds.size.x, 180, "\(test)")
                XCTAssertLessThanOrEqual(mesh.bounds.size.y, 180, "\(test)")
            }
        }
    }

    func testApplyReplacesPlateOnBedInsideSmallBuildVolume() {
        for test in CalibrationKit.Test.allCases {
            var model = project()
            CalibrationKit.apply(test, to: &model)
            XCTAssertFalse(model.objects.isEmpty, "\(test)")
            XCTAssertFalse(model.objects.contains { $0.name == "Old" }, "\(test) must replace the plate")
            var lo = Vec3(repeating: .greatestFiniteMagnitude), hi = Vec3(repeating: -.greatestFiniteMagnitude)
            for o in model.objects {
                let b = o.worldBounds()
                XCTAssertEqual(b.min.z, 0, accuracy: 1e-3, "\(test): \(o.name) must rest on the bed")
                XCTAssertTrue(model.isWithinBuildVolume(o), "\(test): \(o.name) is outside the build volume")
                XCTAssertEqual(o.role, .model)
                lo = simd_min(lo, b.min)
                hi = simd_max(hi, b.max)
            }
            XCTAssertGreaterThanOrEqual(lo.x, 0)
            XCTAssertGreaterThanOrEqual(lo.y, 0)
            XCTAssertLessThanOrEqual(hi.x, 180)
            XCTAssertLessThanOrEqual(hi.y, 180)
            XCTAssertLessThanOrEqual(hi.z, 180)
            // Objects of one test never overlap in plan.
            for (i, a) in model.objects.enumerated() {
                for b in model.objects[(i + 1)...] {
                    let ba = a.worldBounds(), bb = b.worldBounds()
                    let apart = ba.max.x <= bb.min.x + 1e-3 || bb.max.x <= ba.min.x + 1e-3
                        || ba.max.y <= bb.min.y + 1e-3 || bb.max.y <= ba.min.y + 1e-3
                    XCTAssertTrue(apart, "\(test): \(a.name) overlaps \(b.name)")
                }
            }
            XCTAssertFalse(model.settings.process.supportEnabled)
            XCTAssertFalse(model.settings.process.spiralVase)
        }
    }

    func testTowerParameters() {
        var model = project()
        model.settings.filament.nozzleTemp = 215
        CalibrationKit.apply(.temperatureTower, to: &model)
        var p = model.settings.process
        XCTAssertEqual(p.calibration, .temperatureTower)
        XCTAssertEqual(p.calibrationStart, 230)
        XCTAssertEqual(p.calibrationStep, -5)
        XCTAssertEqual(p.calibrationBandHeight, 10)
        XCTAssertEqual(p.calibrationValue(atZ: 0.2) ?? 0, 230, accuracy: 1e-9)
        XCTAssertEqual(p.calibrationValue(atZ: 25) ?? 0, 220, accuracy: 1e-9)
        let towerHeight = Double(model.objects[0].worldBounds().max.z)
        XCTAssertEqual(towerHeight, Double(CalibrationKit.bandCount(.temperatureTower, maxHeight: 180)) * 10, accuracy: 1e-3)

        CalibrationKit.apply(.pressureAdvance, to: &model)
        p = model.settings.process
        XCTAssertEqual(p.calibration, .pressureAdvanceTower)
        XCTAssertEqual(p.calibrationStart, 0)
        XCTAssertEqual(p.calibrationStep, 0.01)
        XCTAssertEqual(p.infillDensity, 0)
        XCTAssertEqual(p.wallCount, 2)
        XCTAssertEqual(model.objects.count, 1)

        CalibrationKit.apply(.retraction, to: &model)
        p = model.settings.process
        XCTAssertEqual(p.calibration, .retractionTower)
        XCTAssertEqual(p.calibrationStep, 0.2)

        CalibrationKit.apply(.maxFlow, to: &model)
        p = model.settings.process
        XCTAssertEqual(p.calibration, .flowTower)
        XCTAssertEqual(p.calibrationStart, 4)
        XCTAssertEqual(p.calibrationStep, 2)
        XCTAssertEqual(p.wallCount, 1)
    }

    func testBowdenPrintersGetLargerSteps() {
        var model = project(retract: 5)
        CalibrationKit.apply(.pressureAdvance, to: &model)
        XCTAssertEqual(model.settings.process.calibrationStep, 0.1)
        CalibrationKit.apply(.retraction, to: &model)
        XCTAssertEqual(model.settings.process.calibrationStep, 1)
    }

    func testFlowTilesCarryPerObjectFlow() {
        var model = project()
        CalibrationKit.apply(.flowRate, to: &model)
        XCTAssertEqual(model.settings.process.calibration, .none)
        XCTAssertEqual(model.objects.map { $0.overrides.flowMultiplier ?? 0 }, [0.90, 0.95, 1.00, 1.05, 1.10])
        XCTAssertEqual(model.objects.map(\.name), ["Flow 90 %", "Flow 95 %", "Flow 100 %", "Flow 105 %", "Flow 110 %"])
        let xs = model.objects.map { $0.position.x }
        XCTAssertEqual(xs, xs.sorted(), "tiles run left to right in order of flow")
        // More notches means less volume.
        let volumes = model.objects.map { $0.mesh.volume() }
        XCTAssertEqual(volumes, volumes.sorted(by: >))
    }

    func testFirstLayerPatchesAreOneLayerAndSpreadOut() {
        var model = project(bed: 250)
        model.settings.process.firstLayerHeight = 0.24
        CalibrationKit.apply(.firstLayer, to: &model)
        XCTAssertEqual(model.settings.process.calibration, .none)
        XCTAssertEqual(model.objects.count, 9)
        for o in model.objects {
            XCTAssertEqual(o.worldBounds().size.z, 0.24, accuracy: 1e-4)
            XCTAssertTrue(model.isWithinBuildVolume(o))
        }
        let xs = model.objects.map { $0.position.x }
        XCTAssertGreaterThan((xs.max() ?? 0) - (xs.min() ?? 0), 150, "patches must reach towards the bed edges")

        var round = project(bed: 200, shape: .circular)
        CalibrationKit.apply(.firstLayer, to: &round)
        for o in round.objects {
            let b = o.worldBounds()
            let far = max(abs(b.min.x - 100), abs(b.max.x - 100))
            let farY = max(abs(b.min.y - 100), abs(b.max.y - 100))
            XCTAssertLessThan((far * far + farY * farY).squareRoot(), 100, "\(o.name) is off the round bed")
        }
    }

    func testLowPrintersGetFewerBands() {
        XCTAssertEqual(CalibrationKit.bandCount(.temperatureTower, maxHeight: 55), 5)
        XCTAssertEqual(CalibrationKit.bandCount(.pressureAdvance, maxHeight: 250), 10)
        XCTAssertEqual(CalibrationKit.bandCount(.flowRate), 0)
        let mesh = CalibrationKit.meshes(.temperatureTower, maxHeight: 55)[0]
        XCTAssertEqual(mesh.bounds.size.z, 50, accuracy: 1e-3)
        XCTAssertTrue(MeshAnalysis.stats(for: mesh).isWatertight)
    }
}
