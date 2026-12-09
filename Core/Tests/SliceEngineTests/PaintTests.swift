import XCTest
import simd
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceEngine

/// Painted supports and painted seams (`SceneObject.paint`).
final class PaintTests: XCTestCase {
    // MARK: Helpers

    func filament(_ r: SliceResult, _ f: FeatureType) -> Double { r.stats.perFeature[f]?.filamentLength ?? 0 }

    func worldTriangle(_ obj: SceneObject, _ t: Int) -> (Vec3, Vec3, Vec3) {
        let (a, b, c) = obj.mesh.triangle(t)
        let m = obj.transform
        return (m.transformPoint(a), m.transformPoint(b), m.transformPoint(c))
    }

    /// Triangles of `obj` whose world-space centroid and normal satisfy `pick`.
    func triangles(_ obj: SceneObject, where pick: (_ centroid: Vec3, _ normal: Vec3) -> Bool) -> [Int] {
        (0..<obj.mesh.triangleCount).filter { t in
            let (a, b, c) = worldTriangle(obj, t)
            let n = simd_cross(b - a, c - a)
            let len = simd_length(n)
            guard len > 1e-9 else { return false }
            return pick((a + b + c) / 3, n / len)
        }
    }

    /// Filament (mm) laid as support whose move midpoint satisfies `inside`.
    func supportFilament(_ r: SliceResult, where inside: (Vec3) -> Bool) -> Double {
        var total = 0.0
        for layer in r.layers {
            var prev = layer.start
            for m in layer.moves {
                let end = Vec3(m.x, m.y, m.z)
                if m.e > 0, m.feature == .support || m.feature == .supportInterface, inside((prev + end) * 0.5) {
                    total += Double(m.e)
                }
                prev = end
            }
        }
        return total
    }

    /// Start point of every outer-wall loop on a layer.
    func outerSeams(_ layer: SlicedLayer) -> [Vec2] {
        var out: [Vec2] = []
        var prev = Vec2(Double(layer.start.x), Double(layer.start.y))
        var inRun = false
        for m in layer.moves {
            let outer = m.feature == .outerWall && m.e > 0
            if outer && !inRun { out.append(prev) }
            inRun = outer
            prev = Vec2(Double(m.x), Double(m.y))
        }
        return out
    }

    /// A box whose faces are split into `n` × `n` cells, so paint can cover part of a face.
    func gridBox(size: Float = 20, n: Int = 20) -> Mesh {
        var soup: [Vec3] = []
        let h = size / 2
        // origin, u, v with u × v pointing outwards
        let faces: [(Vec3, Vec3, Vec3)] = [
            (Vec3(h, -h, -h), Vec3(0, 1, 0), Vec3(0, 0, 1)),
            (Vec3(-h, h, -h), Vec3(0, -1, 0), Vec3(0, 0, 1)),
            (Vec3(h, h, -h), Vec3(-1, 0, 0), Vec3(0, 0, 1)),
            (Vec3(-h, -h, -h), Vec3(1, 0, 0), Vec3(0, 0, 1)),
            (Vec3(-h, -h, h), Vec3(1, 0, 0), Vec3(0, 1, 0)),
            (Vec3(-h, h, -h), Vec3(1, 0, 0), Vec3(0, -1, 0)),
        ]
        let step = size / Float(n)
        for (o, u, v) in faces {
            for i in 0..<n {
                for j in 0..<n {
                    let p00 = o + u * (Float(i) * step) + v * (Float(j) * step)
                    let p10 = p00 + u * step, p01 = p00 + v * step, p11 = p10 + v * step
                    soup.append(contentsOf: [p00, p10, p11, p00, p11, p01])
                }
            }
        }
        return Mesh.welded(triangleSoup: soup, name: "grid box")
    }

    func overhangProject() -> ProjectModel {
        var model = ProjectModel(settings: ProfileLibrary.defaultSettings)
        model.addMesh(Primitives.make(id: "overhang-test")!, name: "overhang")
        return model
    }

    /// Underside triangles of fin `index` on the overhang test (fins lean towards +X at 20…70°),
    /// and the world X range that face covers.
    func finUnderside(_ obj: SceneObject, fin index: Int) -> (tris: [Int], x0: Float, x1: Float) {
        let angles: [Float] = [20, 30, 40, 50, 60, 70]
        let originX = obj.transform.transformPoint(obj.mesh.bounds.min).x
        let x0 = originX + 4 + Float(index) * 9 + 3
        let x1 = x0 + 10 * tan(angles[index] * .pi / 180)
        let tris = triangles(obj) { c, n in n.z < -0.05 && c.z > 3.2 && c.x > x0 && c.x < x1 }
        return (tris, x0, x1)
    }

    // MARK: Supports

    func testEnforcePaintAddsSupportOnlyUnderThePaint() throws {
        var model = overhangProject()
        model.settings.process.supportEnabled = false
        let base = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        XCTAssertEqual(supportFilament(base) { _ in true }, 0)

        // 40° from vertical: below the automatic threshold, so only paint can put support here.
        let fin = finUnderside(model.objects[0], fin: 2)
        XCTAssertFalse(fin.tris.isEmpty)
        model.objects[0].paint.set(.enforce, layer: .support, triangles: fin.tris,
                                   triangleCount: model.objects[0].mesh.triangleCount)
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        try LayerImage.write(r, layers: [20, 40, 60], to: EngineTests.outDir.appendingPathComponent("paint-enforce.png"))

        let all = supportFilament(r) { _ in true }
        let under = supportFilament(r) { $0.x > fin.x0 - 2.5 && $0.x < fin.x1 + 2.5 }
        XCTAssertGreaterThan(all, 30, "painted underside should be supported")
        XCTAssertEqual(under, all, accuracy: 1e-6, "support must stay under the painted face")
        // The whole height of the face is supported, not just a patch.
        let supportedLayers = r.layers.filter { l in l.moves.contains { $0.feature == .support || $0.feature == .supportInterface } }
        XCTAssertGreaterThan(supportedLayers.count, 40)
    }

    func testBlockPaintRemovesSupportThereOnly() throws {
        var model = overhangProject()
        model.settings.process.supportEnabled = true
        let base = try SliceEngine.slice(objects: model.objects, settings: model.settings)

        // 50° fin: the first one the automatic supports pick up. The space just right of its foot holds
        // only its own support; the 60° and 70° fins' supports start further right.
        let fin = finUnderside(model.objects[0], fin: 3)
        XCTAssertFalse(fin.tris.isEmpty)
        let own: (Vec3) -> Bool = { $0.x > fin.x0 + 0.3 && $0.x < fin.x0 + 5.5 }
        let elsewhere: (Vec3) -> Bool = { $0.x > fin.x1 + 2 }
        XCTAssertGreaterThan(supportFilament(base, where: own), 5)

        model.objects[0].paint.set(.block, layer: .support, triangles: fin.tris,
                                   triangleCount: model.objects[0].mesh.triangleCount)
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        try LayerImage.write(r, layers: [20, 40, 60], to: EngineTests.outDir.appendingPathComponent("paint-block.png"))

        XCTAssertEqual(supportFilament(r, where: own), 0, accuracy: 1e-6, "blocked underside must not be supported")
        let before = supportFilament(base, where: elsewhere), after = supportFilament(r, where: elsewhere)
        XCTAssertGreaterThan(before, 50)
        XCTAssertEqual(after, before, accuracy: before * 0.02, "supports elsewhere must not change")
        XCTAssertLessThan(supportFilament(r) { _ in true }, supportFilament(base) { _ in true })
    }

    // MARK: Seams

    func testEnforcedSeamFollowsThePaintedStrip() throws {
        var model = ProjectModel(settings: ProfileLibrary.defaultSettings)
        model.addMesh(gridBox(), name: "box")
        let obj = model.objects[0]
        let centre = obj.transform.transformPoint(obj.mesh.bounds.center)
        let faceX = Double(centre.x) + 10
        // A 2 mm wide vertical strip in the middle of the +X face, far from every corner.
        let strip = triangles(obj) { c, n in n.x > 0.9 && abs(c.y - centre.y) < 1 }
        XCTAssertEqual(strip.count, 80)
        model.objects[0].paint.set(.enforce, layer: .seam, triangles: strip, triangleCount: obj.mesh.triangleCount)

        for policy in [SeamPosition.aligned, .rear, .random, .nearest, .sharpestCorner] {
            model.settings.process.seamPosition = policy
            let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
            XCTAssertGreaterThan(r.layers.count, 90)
            for layer in r.layers {
                let seams = outerSeams(layer)
                XCTAssertFalse(seams.isEmpty, "layer \(layer.index) has no outer wall")
                for s in seams {
                    let dy = Swift.max(0, abs(s.y - Double(centre.y)) - 1)
                    let d = (dy * dy + (s.x - faceX) * (s.x - faceX)).squareRoot()
                    XCTAssertLessThan(d, 1.0, "\(policy) layer \(layer.index): seam \(s) is off the painted strip")
                }
            }
        }
    }

    func testBlockedSeamMovesAway() throws {
        var model = ProjectModel(settings: ProfileLibrary.defaultSettings)
        model.addMesh(gridBox(), name: "box")
        model.settings.process.seamPosition = .aligned
        let obj = model.objects[0]
        let base = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let corner = try XCTUnwrap(outerSeams(base.layers[10]).first)
        // Unpainted, the aligned seam sits on that corner on every layer.
        for layer in base.layers {
            for s in outerSeams(layer) { XCTAssertLessThan(dist(s, corner), 0.5) }
        }

        let near = triangles(obj) { c, n in
            abs(n.z) < 0.1 && dist(Vec2(Double(c.x), Double(c.y)), corner) < 1.8
        }
        XCTAssertGreaterThan(near.count, 60)
        model.objects[0].paint.set(.block, layer: .seam, triangles: near, triangleCount: obj.mesh.triangleCount)
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        var seen: [Vec2] = []
        for layer in r.layers {
            let seams = outerSeams(layer)
            XCTAssertFalse(seams.isEmpty)
            for s in seams {
                XCTAssertGreaterThan(dist(s, corner), 5, "layer \(layer.index): seam still on the blocked corner")
                seen.append(s)
            }
        }
        // Still an aligned seam: it settles on one other corner.
        for s in seen { XCTAssertLessThan(dist(s, seen[0]), 0.5) }

        // A policy with no corner preference steps to the closest vertex outside the paint.
        model.objects[0].paint.clear(.seam)
        model.settings.process.seamPosition = .rear
        let rearBase = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let rearCorner = try XCTUnwrap(outerSeams(rearBase.layers[10]).first)
        let nearRear = triangles(obj) { c, n in
            abs(n.z) < 0.1 && dist(Vec2(Double(c.x), Double(c.y)), rearCorner) < 1.8
        }
        model.objects[0].paint.set(.block, layer: .seam, triangles: nearRear, triangleCount: obj.mesh.triangleCount)
        let rear = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        for layer in rear.layers {
            let seams = outerSeams(layer)
            XCTAssertFalse(seams.isEmpty)
            for s in seams { XCTAssertGreaterThan(dist(s, rearCorner), 5) }
        }
    }

    // MARK: No paint

    func testNoPaintChangesNothing() throws {
        var model = overhangProject()
        model.settings.process.supportEnabled = true
        let plain = GCodeWriter.gcode(for: try SliceEngine.slice(objects: model.objects, settings: model.settings))

        // Arrays that exist but hold no marks (what the brush leaves after an erase).
        let count = model.objects[0].mesh.triangleCount
        model.objects[0].paint.support = [UInt8](repeating: 0, count: count)
        model.objects[0].paint.seam = [UInt8](repeating: 0, count: count)
        let erased = GCodeWriter.gcode(for: try SliceEngine.slice(objects: model.objects, settings: model.settings))
        XCTAssertEqual(plain, erased)

        let meshes = model.objects.map { $0.worldMesh() }
        let zs = LayerPlanner.plan(objects: meshes, settings: model.settings)
        let none = PaintProjection.project(models: model.objects, zs: zs) { false }
        XCTAssertNil(none.supportEnforce)
        XCTAssertNil(none.supportBlock)
        XCTAssertNil(none.seamEnforce)
        XCTAssertNil(none.seamBlock)

        // Paint of the wrong length (mesh replaced after painting) is ignored rather than misapplied.
        model.objects[0].paint.support = [1, 1, 1]
        let stale = PaintProjection.project(models: model.objects, zs: zs) { false }
        XCTAssertNil(stale.supportEnforce)
    }

    // MARK: Projection

    func testProjectionShape() throws {
        var model = overhangProject()
        let obj = model.objects[0]
        let zs = LayerPlanner.plan(objects: [obj.worldMesh()], settings: model.settings)
        let fin = finUnderside(obj, fin: 4)
        model.objects[0].paint.set(.enforce, layer: .support, triangles: fin.tris, triangleCount: obj.mesh.triangleCount)
        model.objects[0].paint.set(.block, layer: .seam, triangles: fin.tris, triangleCount: obj.mesh.triangleCount)
        let p = PaintProjection.project(models: model.objects, zs: zs) { false }
        let enforce = try XCTUnwrap(p.supportEnforce)
        let seams = try XCTUnwrap(p.seamBlock)
        XCTAssertNil(p.supportBlock)
        XCTAssertNil(p.seamEnforce)
        XCTAssertEqual(enforce.count, zs.count)
        XCTAssertEqual(seams.count, zs.count)

        // The face runs from z = 3 to z = 13; layers below it carry nothing.
        let y = Double(obj.transform.transformPoint(obj.mesh.bounds.center).y)
        let slope = Double(tan(Float(60) * .pi / 180))
        for (i, z) in zs.enumerated() {
            if z.sliceZ < 2.8 || z.bottom > 13.3 {
                XCTAssertTrue(enforce[i].isEmpty, "layer \(i)")
                XCTAssertTrue(seams[i].isEmpty, "layer \(i)")
            } else if z.sliceZ > 3.4 && z.sliceZ < 12.8 {
                // The strip of the face between the previous slice plane and this one.
                let x = Double(fin.x0) + (z.sliceZ - 3) * slope
                XCTAssertTrue(enforce[i].contains(Vec2(x - 0.1, y)), "layer \(i)")
                XCTAssertFalse(enforce[i].contains(Vec2(x + 1.5, y)), "layer \(i)")
                XCTAssertFalse(enforce[i].contains(Vec2(x - z.height * slope - 1.5, y)), "layer \(i)")
                XCTAssertFalse(seams[i].isEmpty)
                for s in seams[i] { XCTAssertEqual(s.x, x, accuracy: 0.01) }
            }
        }

        // Cancelling yields nothing rather than a half-built answer.
        let cancelled = PaintProjection.project(models: model.objects, zs: zs) { true }
        XCTAssertTrue(cancelled.supportEnforce?.allSatisfy { $0.isEmpty } ?? true)
    }

    func testLargeMeshTiming() throws {
        // A sphere of about one million triangles with a few thousand of them painted.
        let rings = 708, segs = 708
        let radius: Float = 50
        var verts: [Vec3] = []
        verts.reserveCapacity((rings + 1) * segs)
        for i in 0...rings {
            let phi = Float.pi * Float(i) / Float(rings)
            for j in 0..<segs {
                let th = 2 * Float.pi * Float(j) / Float(segs)
                verts.append(Vec3(radius * sin(phi) * cos(th), radius * sin(phi) * sin(th), -radius * cos(phi)))
            }
        }
        var idx: [UInt32] = []
        idx.reserveCapacity(rings * segs * 6)
        for i in 0..<rings {
            for j in 0..<segs {
                let a = UInt32(i * segs + j), b = UInt32(i * segs + (j + 1) % segs)
                let c = UInt32((i + 1) * segs + j), d = UInt32((i + 1) * segs + (j + 1) % segs)
                idx.append(contentsOf: [a, b, d, a, d, c])
            }
        }
        let mesh = Mesh(name: "sphere", vertices: verts, indices: idx)
        XCTAssertGreaterThan(mesh.triangleCount, 1_000_000)
        var obj = SceneObject(name: "sphere", mesh: mesh, position: Vec3(125, 105, radius))

        // Support paint: a patch on the lower hemisphere. Seam paint: a vertical band.
        var support: [Int] = [], seam: [Int] = []
        for i in 150..<190 { for j in 100..<150 { support.append((i * segs + j) * 2); support.append((i * segs + j) * 2 + 1) } }
        for i in 100..<600 { for j in 300..<303 { seam.append((i * segs + j) * 2); seam.append((i * segs + j) * 2 + 1) } }
        obj.paint.set(.enforce, layer: .support, triangles: support, triangleCount: mesh.triangleCount)
        obj.paint.set(.enforce, layer: .seam, triangles: seam, triangleCount: mesh.triangleCount)
        XCTAssertEqual(support.count, 4000)
        XCTAssertEqual(seam.count, 3000)

        var zs: [LayerPlanner.LayerZ] = []
        var z = 0.0
        while z < 100 - 1e-9 {
            zs.append(LayerPlanner.LayerZ(bottom: z, top: z + 0.2))
            z += 0.2
        }

        var best = Double.infinity
        var result = PaintProjection.Result()
        for _ in 0..<5 {
            let t0 = CFAbsoluteTimeGetCurrent()
            result = PaintProjection.project(models: [obj], zs: zs) { false }
            best = Swift.min(best, CFAbsoluteTimeGetCurrent() - t0)
        }
        print(String(format: "PAINT-TIMING painted 1M-triangle mesh: %.1f ms", best * 1000))
        let enforce = try XCTUnwrap(result.supportEnforce)
        XCTAssertEqual(enforce.count, zs.count)
        XCTAssertGreaterThan(enforce.filter { !$0.isEmpty }.count, 20)
        XCTAssertGreaterThan(try XCTUnwrap(result.seamEnforce).filter { !$0.isEmpty }.count, 300)

        // Unpainted: the early exit only scans the mark bytes.
        obj.paint = MeshPaint()
        obj.paint.support = [UInt8](repeating: 0, count: mesh.triangleCount)
        let t0 = CFAbsoluteTimeGetCurrent()
        _ = PaintProjection.project(models: [obj], zs: zs) { false }
        print(String(format: "PAINT-TIMING unpainted 1M-triangle mesh: %.2f ms", (CFAbsoluteTimeGetCurrent() - t0) * 1000))
        #if !DEBUG
        XCTAssertLessThan(best, 0.1)
        #endif
    }
}
