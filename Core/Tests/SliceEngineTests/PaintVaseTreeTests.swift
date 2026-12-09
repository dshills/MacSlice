import XCTest
import simd
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceEngine

/// Painted seams in vase mode, and painted supports with the tree style.
final class PaintVaseTreeTests: XCTestCase {
    let helper = PaintTests()

    // MARK: Vase mode

    /// Start of the spiral: the first outer-wall start on the first spiral layer.
    func spiralStart(_ r: SliceResult, bottomLayers: Int) -> Vec2? {
        guard r.layers.count > bottomLayers else { return nil }
        return helper.outerSeams(r.layers[bottomLayers]).first
    }

    func vaseProject() -> ProjectModel {
        var model = ProjectModel(settings: ProfileLibrary.defaultSettings)
        model.settings.process.spiralVase = true
        model.addMesh(helper.gridBox(), name: "box")
        return model
    }

    /// A spiral has no seam, but it has one start mark. "Enforce" seam paint places it.
    func testVaseSpiralStartsOnEnforcedPaint() throws {
        var model = vaseProject()
        let bottom = model.settings.process.bottomLayers
        let obj = model.objects[0]
        let centre = obj.transform.transformPoint(obj.mesh.bounds.center)
        let base = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let baseStart = try XCTUnwrap(spiralStart(base, bottomLayers: bottom))

        // Paint a 2 mm strip up the middle of whichever X face is further from the unpainted start.
        let side: Float = baseStart.x > Double(centre.x) ? -1 : 1
        let faceX = Double(centre.x) + Double(side) * 10
        let strip = helper.triangles(obj) { c, n in n.x * side > 0.9 && abs(c.y - centre.y) < 1 }
        XCTAssertEqual(strip.count, 80)
        let unpaintedDistance = simd_distance(baseStart, Vec2(faceX, Double(centre.y)))
        XCTAssertGreaterThan(unpaintedDistance, 5, "the unpainted start is already on the strip")

        model.objects[0].paint.set(.enforce, layer: .seam, triangles: strip, triangleCount: obj.mesh.triangleCount)
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let start = try XCTUnwrap(spiralStart(r, bottomLayers: bottom))
        XCTAssertLessThan(abs(start.x - faceX), 1.0, "spiral start \(start) is not on the painted face")
        XCTAssertLessThan(abs(start.y - Double(centre.y)), 1.2, "spiral start \(start) is off the painted strip")

        // The spiral itself is untouched: same number of layers, still one continuous wall above the bottom.
        XCTAssertEqual(r.layers.count, base.layers.count)
        for layer in r.layers[(bottom + 1)...] {
            XCTAssertFalse(layer.moves.contains { $0.feature == .travel }, "layer \(layer.index) breaks the spiral")
        }
        XCTAssertEqual(r.stats.filamentLength, base.stats.filamentLength, accuracy: base.stats.filamentLength * 0.01)
    }

    /// "Block" seam paint moves the spiral's start mark off the painted area.
    func testVaseSpiralStartAvoidsBlockedPaint() throws {
        var model = vaseProject()
        let bottom = model.settings.process.bottomLayers
        let obj = model.objects[0]
        let base = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let baseStart = try XCTUnwrap(spiralStart(base, bottomLayers: bottom))

        // Block everything within 4 mm (in XY) of where the spiral would start.
        let blocked = helper.triangles(obj) { c, n in
            abs(n.z) < 0.5 && simd_distance(Vec2(Double(c.x), Double(c.y)), baseStart) < 4
        }
        XCTAssertFalse(blocked.isEmpty)
        model.objects[0].paint.set(.block, layer: .seam, triangles: blocked, triangleCount: obj.mesh.triangleCount)
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let start = try XCTUnwrap(spiralStart(r, bottomLayers: bottom))
        XCTAssertGreaterThan(simd_distance(start, baseStart), 2.0, "spiral still starts on the blocked paint")
    }

    // MARK: Tree supports

    func testEnforcePaintWithTreeSupports() throws {
        var model = helper.overhangProject()
        model.settings.process.supportStyle = .tree
        model.settings.process.supportEnabled = false
        let base = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        XCTAssertEqual(helper.supportFilament(base) { _ in true }, 0)

        // 40° from vertical: below the automatic threshold, so only paint can put support here.
        let fin = helper.finUnderside(model.objects[0], fin: 2)
        XCTAssertFalse(fin.tris.isEmpty)
        model.objects[0].paint.set(.enforce, layer: .support, triangles: fin.tris,
                                   triangleCount: model.objects[0].mesh.triangleCount)
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let all = helper.supportFilament(r) { _ in true }
        XCTAssertGreaterThan(all, 10, "painted underside should get tree support")
        // Branches may lean, but the support belongs to the painted fin, not to its neighbours.
        let near = helper.supportFilament(r) { $0.x > fin.x0 - 6 && $0.x < fin.x1 + 6 }
        XCTAssertEqual(near, all, accuracy: all * 0.02, "tree support strays from the painted face")
        // No support passes through the model.
        XCTAssertTrue(r.warnings.allSatisfy { !$0.lowercased().contains("support") || !$0.lowercased().contains("fail") })
    }

    func testBlockPaintWithTreeSupports() throws {
        var model = helper.overhangProject()
        model.settings.process.supportStyle = .tree
        model.settings.process.supportEnabled = true
        let base = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let baseAll = helper.supportFilament(base) { _ in true }
        XCTAssertGreaterThan(baseAll, 20)

        // Block every fin's underside: nothing is left to support.
        var tris: [Int] = []
        for i in 0..<6 { tris += helper.finUnderside(model.objects[0], fin: i).tris }
        model.objects[0].paint.set(.block, layer: .support, triangles: tris,
                                   triangleCount: model.objects[0].mesh.triangleCount)
        let none = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        XCTAssertEqual(helper.supportFilament(none) { _ in true }, 0, accuracy: 1e-6)

        // Block only the 50° fin: less support than before, the steeper fins keep theirs.
        let fin = helper.finUnderside(model.objects[0], fin: 3)
        model.objects[0].paint.set(.none, layer: .support, triangles: tris, triangleCount: model.objects[0].mesh.triangleCount)
        model.objects[0].paint.set(.block, layer: .support, triangles: fin.tris,
                                   triangleCount: model.objects[0].mesh.triangleCount)
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let all = helper.supportFilament(r) { _ in true }
        XCTAssertLessThan(all, baseAll)
        XCTAssertGreaterThan(helper.supportFilament(r) { $0.x > fin.x1 + 2 }, 10)
        print("tree paint: base \(baseAll) blocked-one \(all)")
    }
}
