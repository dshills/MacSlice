import XCTest
import AppKit
import ImageIO
import simd
import SliceKit
@testable import SliceRender

/// Picking (BVH + brush queries), paint tinting, helper volumes and the filament colour mode.
@MainActor
final class PaintAndHelperTests: XCTestCase {
    static let width = 900, height = 600
    static let orange = srgbToLinear(SIMD3<Float>(1.0, 0.55, 0.10))

    // MARK: Helpers

    struct Image {
        let width: Int, height: Int
        let pixels: [UInt8]

        /// sRGB 0…1 at pixel (x, y), origin top-left.
        func rgb(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let cx = max(0, min(width - 1, x)), cy = max(0, min(height - 1, y))
            let i = (cy * width + cx) * 4
            return SIMD3(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2])) / 255
        }
    }

    func decode(_ data: Data?) throws -> Image {
        let data = try XCTUnwrap(data)
        let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        let w = cg.width, h = cg.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try pixels.withUnsafeMutableBytes { raw in
            let ctx = try XCTUnwrap(CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                              space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return Image(width: w, height: h, pixels: pixels)
    }

    func save(_ data: Data?, _ name: String) {
        guard let data else { return }
        try? FileManager.default.createDirectory(at: RenderSnapshotTests.outDir, withIntermediateDirectories: true)
        try? data.write(to: RenderSnapshotTests.outDir.appendingPathComponent(name))
    }

    func makeController() -> ViewportController {
        let c = ViewportController()
        c.prefersDarkAppearance = false
        c.setBed(BedConfig(width: 220, depth: 220, height: 250))
        c.viewSize = CGSize(width: Self.width, height: Self.height)
        c.setCamera(.top, animated: false)
        return c
    }

    /// View coordinates (points, origin bottom-left) of a world point.
    func viewPoint(_ c: ViewportController, _ w: Vec3) -> CGPoint {
        let p = c.scene.viewProjection(aspect: c.aspect) * SIMD4<Float>(w.x, w.y, w.z, 1)
        return CGPoint(x: CGFloat((p.x / p.w + 1) * 0.5) * c.viewSize.width,
                       y: CGFloat((p.y / p.w + 1) * 0.5) * c.viewSize.height)
    }

    /// Snapshot pixel (origin top-left) of a world point.
    func pixel(_ c: ViewportController, _ w: Vec3) -> (Int, Int) {
        let v = viewPoint(c, w)
        return (Int(v.x.rounded()), Self.height - 1 - Int(v.y.rounded()))
    }

    func snapshot(_ c: ViewportController, _ name: String) throws -> Image {
        let data = c.snapshotPNG(width: Self.width, height: Self.height)
        save(data, name)
        return try decode(data)
    }

    static func torus(major: Int, minor: Int, R: Float = 40, r: Float = 14) -> Mesh {
        var v: [Vec3] = []
        v.reserveCapacity(major * minor)
        for i in 0..<major {
            let a = Float(i) / Float(major) * 2 * .pi
            for j in 0..<minor {
                let b = Float(j) / Float(minor) * 2 * .pi
                let d = R + r * cos(b)
                v.append(Vec3(d * cos(a), d * sin(a), r * sin(b)))
            }
        }
        var idx: [UInt32] = []
        idx.reserveCapacity(major * minor * 6)
        for i in 0..<major {
            let i1 = (i + 1) % major
            for j in 0..<minor {
                let j1 = (j + 1) % minor
                let a = UInt32(i * minor + j), b = UInt32(i1 * minor + j)
                let c = UInt32(i1 * minor + j1), d = UInt32(i * minor + j1)
                idx += [a, b, c, a, c, d]
            }
        }
        return Mesh(name: "torus", vertices: v, indices: idx)
    }

    // MARK: Picking

    func testBVHMatchesBruteForce() {
        let mesh = Self.torus(major: 96, minor: 48)
        let bvh = MeshBVH(mesh: mesh)
        XCTAssertEqual(bvh.triangleCount, mesh.triangleCount)
        var rng = SystemRandomNumberGenerator()
        var hits = 0
        for _ in 0..<400 {
            let o = Vec3(Float.random(in: -80...80, using: &rng), Float.random(in: -80...80, using: &rng),
                         Float.random(in: 30...90, using: &rng))
            let target = Vec3(Float.random(in: -60...60, using: &rng), Float.random(in: -60...60, using: &rng),
                              Float.random(in: -10...10, using: &rng))
            let d = target - o
            let brute = ViewportController.intersect(mesh: mesh, origin: o, direction: d)
            let fast = bvh.nearestHit(origin: o, direction: d)
            XCTAssertEqual(brute == nil, fast == nil)
            if let brute, let fast {
                hits += 1
                XCTAssertEqual(brute, fast.t, accuracy: 1e-4)
                // The reported triangle really contains the hit point.
                let (a, b, c) = mesh.triangle(fast.triangle)
                let p = o + d * fast.t
                XCTAssertLessThan(simd_length(closestPointOnTriangle(p, a, b, c) - p), 1e-2)
            }
        }
        XCTAssertGreaterThan(hits, 100)
        // Axis-parallel rays (zero direction components) must not break the slab test.
        let down = bvh.nearestHit(origin: Vec3(40, 0, 100), direction: Vec3(0, 0, -1))
        XCTAssertEqual(down?.t ?? 0, 100 - 14, accuracy: 0.05)
        XCTAssertNil(bvh.nearestHit(origin: Vec3(0, 0, 100), direction: Vec3(0, 0, -1)))   // through the hole
    }

    func testPickTrianglesOnBox() throws {
        let c = makeController()
        let id = UUID()
        c.setObjects([RenderObject(id: id, mesh: RenderSnapshotTests.box(Vec3(40, 40, 30)),
                                   transform: simd_float4x4(translation: Vec3(60, 70, 15)), color: Self.orange)])
        // Centre of the top face lies on the diagonal shared by the two top triangles (indices 2 and 3).
        let pick = try XCTUnwrap(c.pickTriangles(at: viewPoint(c, Vec3(60, 70, 30)), radius: 3))
        XCTAssertEqual(pick.objectID, id)
        XCTAssertEqual(pick.point.z, 30, accuracy: 0.05)
        XCTAssertEqual(pick.point.x, 60, accuracy: 0.3)
        XCTAssertEqual(pick.normal.z, 1, accuracy: 1e-4)
        XCTAssertEqual(Set(pick.triangles), [2, 3])
        XCTAssertTrue(pick.triangles.contains(pick.hitTriangle))
        XCTAssertEqual(pick.triangles.count, Set(pick.triangles).count, "no duplicates")

        // Off the diagonal with a tiny brush: only the triangle under the cursor.
        let single = try XCTUnwrap(c.pickTriangles(at: viewPoint(c, Vec3(70, 62, 30)), radius: 0.5))
        XCTAssertEqual(single.triangles.count, 1)

        // A brush big enough to reach the walls still returns only faces turned towards the camera:
        // from straight above that excludes the bottom (0, 1).
        let big = try XCTUnwrap(c.pickTriangles(at: viewPoint(c, Vec3(60, 70, 30)), radius: 60))
        XCTAssertFalse(big.triangles.contains(0))
        XCTAssertFalse(big.triangles.contains(1))
        XCTAssertTrue(big.triangles.contains(2) && big.triangles.contains(3))

        // Nothing under the cursor, or preview mode: no pick.
        XCTAssertNil(c.pickTriangles(at: viewPoint(c, Vec3(180, 180, 0)), radius: 3))
        c.setMode(.preview)
        XCTAssertNil(c.pickTriangles(at: viewPoint(c, Vec3(60, 70, 30)), radius: 3))
    }

    func testPickTrianglesMatchesBruteForceUnderTransform() throws {
        let c = makeController()
        c.setCamera(.isometric, animated: false)
        let mesh = RenderSnapshotTests.sphere(20, 64)
        // Non-uniform scale + rotation: the brush is a sphere in world space, not in mesh space.
        let m = simd_float4x4(translation: Vec3(110, 110, 30))
            * simd_float4x4(rotation: simd_quatf(angle: 0.7, axis: simd_normalize(Vec3(0.3, 1, 0.2))))
            * simd_float4x4(scale: Vec3(1.6, 0.7, 1.1))
        c.setObjects([RenderObject(id: UUID(), mesh: mesh, transform: m, color: Self.orange)])
        let radius: Float = 6
        let pick = try XCTUnwrap(c.pickTriangles(at: viewPoint(c, Vec3(110, 110, 30)), radius: radius))
        XCTAssertGreaterThan(pick.triangles.count, 20)

        let eye = c.scene.camera.eye
        var expected = Set<Int>([pick.hitTriangle])
        for t in 0..<mesh.triangleCount {
            let (la, lb, lc) = mesh.triangle(t)
            let a = m.transformPoint(la), b = m.transformPoint(lb), cc = m.transformPoint(lc)
            guard simd_dot(simd_cross(b - a, cc - a), eye - a) > 0 else { continue }
            if simd_length(closestPointOnTriangle(pick.point, a, b, cc) - pick.point) <= radius { expected.insert(t) }
        }
        XCTAssertEqual(Set(pick.triangles), expected)
        // The hit point is on the surface facing the camera, and the normal points at the viewer.
        XCTAssertGreaterThan(simd_dot(pick.normal, eye - pick.point), 0)
    }

    func testHelperVolumesDoNotBlockModelSelection() {
        let c = makeController()
        let model = UUID(), blocker = UUID(), loose = UUID()
        func objects(blockerSelected: Bool) -> [RenderObject] {
            [RenderObject(id: model, mesh: RenderSnapshotTests.box(Vec3(30, 30, 20)),
                          transform: simd_float4x4(translation: Vec3(60, 70, 10)), color: Self.orange),
             // Encloses the model completely.
             RenderObject(id: blocker, mesh: RenderSnapshotTests.box(Vec3(50, 50, 40)),
                          transform: simd_float4x4(translation: Vec3(60, 70, 20)), color: Self.orange,
                          isSelected: blockerSelected, role: .supportBlocker),
             RenderObject(id: loose, mesh: RenderSnapshotTests.box(Vec3(30, 30, 20)),
                          transform: simd_float4x4(translation: Vec3(160, 150, 10)), color: Self.orange, role: .modifier)]
        }
        c.setObjects(objects(blockerSelected: false))
        // Through the blocker onto the model: the model is picked, at its own surface.
        let hit = c.pick(at: viewPoint(c, Vec3(60, 70, 20)))
        XCTAssertEqual(hit?.id, model)
        XCTAssertEqual(hit?.point.z ?? 0, 20, accuracy: 0.1)
        // Part of the blocker with nothing printable behind it: the blocker.
        XCTAssertEqual(c.pick(at: viewPoint(c, Vec3(60 + 22, 70, 40)))?.id, blocker)
        // A helper on its own is selectable.
        XCTAssertEqual(c.pick(at: viewPoint(c, Vec3(160, 150, 20)))?.id, loose)
        // Once selected, the blocker can be grabbed even where it covers the model.
        c.setObjects(objects(blockerSelected: true))
        XCTAssertEqual(c.pick(at: viewPoint(c, Vec3(60, 70, 20)))?.id, blocker)
        // The brush ignores helper volumes entirely.
        XCTAssertEqual(c.pickTriangles(at: viewPoint(c, Vec3(60, 70, 20)), radius: 2)?.objectID, model)
        XCTAssertNil(c.pickTriangles(at: viewPoint(c, Vec3(160, 150, 20)), radius: 2))
    }

    // MARK: Strokes and navigation

    func testPaintStrokeEventsAndNavigation() {
        let c = makeController()
        let id = UUID()
        c.setObjects([RenderObject(id: id, mesh: RenderSnapshotTests.sphere(22, 48),
                                   transform: simd_float4x4(translation: Vec3(110, 110, 22)), color: Self.orange)])
        var events: [String] = []
        var painted = Set<Int>()
        var selects = 0, moves = 0
        c.onSelect = { _, _ in selects += 1 }
        c.onMoveSelection = { _, _ in moves += 1 }
        c.onPaint = { event in
            switch event {
            case .began: events.append("began")
            case .paint(let object, let triangles):
                XCTAssertEqual(object, id)
                XCTAssertFalse(triangles.isEmpty)
                painted.formUnion(triangles)
                events.append("paint")
            case .ended: events.append("ended")
            }
        }
        c.setPaintBrush(PaintBrush(layer: .support, mark: .enforce, radius: 3))
        XCTAssertEqual(c.paintBrush?.radius, 3)

        let a = viewPoint(c, Vec3(100, 110, 44)), b = viewPoint(c, Vec3(122, 112, 44))
        c.mouseDown(at: a, button: 0, modifiers: [], clickCount: 1)
        XCTAssertEqual(events, ["began", "paint"])
        let afterDab = painted.count
        c.mouseDragged(to: b)
        c.mouseUp(at: b)
        XCTAssertEqual(events.first, "began")
        XCTAssertEqual(events.last, "ended")
        XCTAssertEqual(events.filter { $0 == "ended" }.count, 1)
        XCTAssertGreaterThan(painted.count, afterDab * 2, "the drag paints a swath, not just its end points")
        XCTAssertEqual(selects, 0, "painting must not change the selection")
        XCTAssertEqual(moves, 0, "painting must not move objects")
        XCTAssertNotNil(c.scene.brush, "brush ring follows the stroke")
        XCTAssertEqual(c.scene.brush?.objectID, id)

        // Dragging from empty space orbits and leaves the selection alone.
        events.removeAll()
        let empty = viewPoint(c, Vec3(20, 200, 0))
        let yaw0 = c.scene.camera.yaw
        c.mouseDown(at: empty, button: 0, modifiers: [], clickCount: 1)
        c.mouseDragged(to: CGPoint(x: empty.x + 40, y: empty.y + 10))
        c.mouseUp(at: CGPoint(x: empty.x + 40, y: empty.y + 10))
        XCTAssertNotEqual(c.scene.camera.yaw, yaw0)
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(selects, 0)

        // Right-drag orbits while painting, even over the model…
        c.setCamera(.top, animated: false)
        let over = viewPoint(c, Vec3(110, 110, 44))
        let yaw1 = c.scene.camera.yaw, target1 = c.scene.camera.target
        c.mouseDown(at: over, button: 1, modifiers: [], clickCount: 1)
        c.mouseDragged(to: CGPoint(x: over.x + 40, y: over.y))
        c.mouseUp(at: CGPoint(x: over.x + 40, y: over.y))
        XCTAssertNotEqual(c.scene.camera.yaw, yaw1)
        XCTAssertEqual(c.scene.camera.target, target1)
        XCTAssertTrue(events.isEmpty)

        // …and goes back to panning, and left-drag to moving, once the brush is put away.
        c.setPaintBrush(nil)
        XCTAssertNil(c.scene.brush)
        c.setCamera(.top, animated: false)
        let over2 = viewPoint(c, Vec3(110, 110, 44))
        let yaw2 = c.scene.camera.yaw
        c.mouseDown(at: over2, button: 1, modifiers: [], clickCount: 1)
        c.mouseDragged(to: CGPoint(x: over2.x + 40, y: over2.y))
        c.mouseUp(at: CGPoint(x: over2.x + 40, y: over2.y))
        XCTAssertEqual(c.scene.camera.yaw, yaw2)
        XCTAssertNotEqual(c.scene.camera.target, target1)
        c.setCamera(.top, animated: false)
        let over3 = viewPoint(c, Vec3(110, 110, 44))
        c.mouseDown(at: over3, button: 0, modifiers: [], clickCount: 1)
        c.mouseDragged(to: CGPoint(x: over3.x + 30, y: over3.y))
        c.mouseUp(at: CGPoint(x: over3.x + 30, y: over3.y))
        XCTAssertGreaterThan(moves, 0)
        XCTAssertTrue(events.isEmpty)
    }

    // MARK: Rendering

    func testPaintedTrianglesAreTinted() throws {
        let c = makeController()
        let id = UUID()
        let mesh = RenderSnapshotTests.box(Vec3(40, 40, 30))
        func object(_ paint: MeshPaint) -> RenderObject {
            RenderObject(id: id, mesh: mesh, transform: simd_float4x4(translation: Vec3(60, 70, 15)),
                         color: Self.orange, paint: paint)
        }
        let (px, py) = pixel(c, Vec3(60, 70, 30))

        c.setObjects([object(MeshPaint())])
        let plain = try snapshot(c, "paint-none.png").rgb(px, py)
        XCTAssertGreaterThan(plain.x, plain.z + 0.3, "unpainted face shows the object colour (orange)")

        var paint = MeshPaint()
        paint.set(.enforce, layer: .support, triangles: [2, 3], triangleCount: mesh.triangleCount)
        c.setObjects([object(paint)])
        let enforce = try snapshot(c, "paint-support-enforce.png").rgb(px, py)
        XCTAssertGreaterThan(enforce.z, enforce.x + 0.3, "support enforcer paint is blue")

        paint.set(.block, layer: .support, triangles: [2], triangleCount: mesh.triangleCount)
        c.setObjects([object(paint)])
        let mixed = try snapshot(c, "paint-support-mixed.png")
        // Triangle 2 (4,5,6) covers the +x/-y half of the top face, triangle 3 (4,6,7) the other half.
        let (bx, by) = pixel(c, Vec3(70, 62, 30)), (ex, ey) = pixel(c, Vec3(50, 78, 30))
        let block = mixed.rgb(bx, by), still = mixed.rgb(ex, ey)
        XCTAssertGreaterThan(block.x, block.z + 0.3, "support blocker paint is red")
        XCTAssertGreaterThan(block.x, block.y + 0.3, "…and clearly not the orange of the object")
        XCTAssertGreaterThan(still.z, still.x + 0.3, "the other triangle keeps its enforcer paint")

        var seam = MeshPaint()
        seam.set(.enforce, layer: .seam, triangles: [2, 3], triangleCount: mesh.triangleCount)
        c.setObjects([object(seam)])
        let seamOn = try snapshot(c, "paint-seam-enforce.png").rgb(px, py)
        XCTAssertGreaterThan(seamOn.y, seamOn.x + 0.25, "seam enforce paint is green")
        XCTAssertGreaterThan(seamOn.y, seamOn.z + 0.15)
        seam.set(.block, layer: .seam, triangles: [2, 3], triangleCount: mesh.triangleCount)
        c.setObjects([object(seam)])
        let seamOff = try snapshot(c, "paint-seam-block.png").rgb(px, py)
        XCTAssertGreaterThan(seamOff.z, seamOff.y + 0.25, "seam block paint is purple")
        XCTAssertGreaterThan(seamOff.x, seamOff.y + 0.15)

        // Both layers on the same triangles: the active brush's layer is the one shown.
        var both = paint
        both.set(.enforce, layer: .support, triangles: [2, 3], triangleCount: mesh.triangleCount)
        both.set(.enforce, layer: .seam, triangles: [2, 3], triangleCount: mesh.triangleCount)
        c.setObjects([object(both)])
        let supportOnTop = try snapshot(c, "paint-both-support.png").rgb(px, py)
        XCTAssertGreaterThan(supportOnTop.z, supportOnTop.y + 0.2)
        c.setPaintBrush(PaintBrush(layer: .seam, mark: .enforce, radius: 2))
        let seamOnTop = try snapshot(c, "paint-both-seam.png").rgb(px, py)
        XCTAssertGreaterThan(seamOnTop.y, seamOnTop.z + 0.15)
        c.setPaintBrush(nil)

        // Stale paint (wrong triangle count) is ignored rather than misdrawn, and clearing restores the colour.
        var stale = MeshPaint()
        stale.support = [1, 1, 1]
        c.setObjects([object(stale)])
        let ignored = try snapshot(c, "paint-stale.png").rgb(px, py)
        XCTAssertEqual(ignored.x, plain.x, accuracy: 0.02)
        XCTAssertEqual(ignored.z, plain.z, accuracy: 0.02)

        // Painted faces are not shown in preview mode (nothing but the bed is drawn there).
        c.setObjects([object(paint)])
        c.setMode(.preview)
        let preview = try snapshot(c, "paint-preview.png").rgb(px, py)
        XCTAssertLessThan(abs(preview.x - preview.z), 0.1)
    }

    func testBrushCursorRing() throws {
        let c = makeController()
        let id = UUID()
        c.setObjects([RenderObject(id: id, mesh: RenderSnapshotTests.box(Vec3(60, 60, 30)),
                                   transform: simd_float4x4(translation: Vec3(110, 110, 15)), color: Self.orange)])
        let centre = viewPoint(c, Vec3(110, 110, 30))
        c.setPaintBrush(PaintBrush(layer: .support, mark: .enforce, radius: 10))
        _ = c.pickTriangles(at: centre, radius: 10)          // make sure the picking structure is built
        c.mouseMoved(to: centre)
        let cursor = try XCTUnwrap(c.scene.brush)
        XCTAssertEqual(cursor.objectID, id)
        XCTAssertEqual(cursor.center.z, 30, accuracy: 0.05)
        XCTAssertEqual(cursor.radius, 10)

        let img = try snapshot(c, "brush-cursor.png")
        let (rx, ry) = pixel(c, Vec3(120, 110, 30))
        // The ring is a pixel or two wide; take the brightest blue channel in a small neighbourhood.
        var ring: Float = 0
        for dx in -2...2 { ring = max(ring, img.rgb(rx + dx, ry).z) }
        let (ox, oy) = pixel(c, Vec3(132, 110, 30))
        let outside = img.rgb(ox, oy)
        let (ix, iy) = pixel(c, Vec3(113, 113, 30))
        let inside = img.rgb(ix, iy)
        XCTAssertGreaterThan(ring, 0.75, "bright ring at the brush radius")
        XCTAssertLessThan(outside.z, 0.45, "plain object colour outside the brush")
        XCTAssertGreaterThan(inside.z, outside.z + 0.04, "faint brush tint inside the ring")
        XCTAssertGreaterThan(inside.x, inside.z, "…but the surface stays readable")

        c.mouseExited()
        XCTAssertNil(c.scene.brush)
        c.mouseMoved(to: centre)
        XCTAssertNotNil(c.scene.brush)
        c.setPaintBrush(nil)
        XCTAssertNil(c.scene.brush)
        let off = try snapshot(c, "brush-cursor-off.png")
        var ringOff: Float = 0
        for dx in -2...2 { ringOff = max(ringOff, off.rgb(rx + dx, ry).z) }
        XCTAssertLessThan(ringOff, 0.45)
    }

    func testHelperVolumesAreTranslucentAndOutlined() throws {
        let c = makeController()
        let helperMesh = RenderSnapshotTests.box(Vec3(40, 40, 24))
        func helper(_ role: ObjectRole, at p: Vec3) -> RenderObject {
            RenderObject(id: UUID(), mesh: helperMesh, transform: simd_float4x4(translation: p), color: Self.orange, role: role)
        }
        let enforcerAt = Vec3(60, 150, 12), blockerAt = Vec3(160, 150, 12), modifierAt = Vec3(160, 60, 12)
        let inner = RenderObject(id: UUID(), mesh: RenderSnapshotTests.box(Vec3(16, 16, 10)),
                                 transform: simd_float4x4(translation: Vec3(60, 150, 5)), color: Self.orange)
        c.setOverhangHighlight(enabled: true, angle: 45)

        c.setObjects([helper(.supportEnforcer, at: enforcerAt), helper(.supportBlocker, at: blockerAt),
                      helper(.modifier, at: modifierAt)])
        let img = try snapshot(c, "helpers.png")
        let (bedX, bedY) = pixel(c, Vec3(110, 110, 0))
        let bed = img.rgb(bedX, bedY)
        let (ex, ey) = pixel(c, Vec3(60, 150, 24)), (kx, ky) = pixel(c, Vec3(160, 150, 24)), (mx, my) = pixel(c, Vec3(160, 60, 24))
        let enforcer = img.rgb(ex, ey), blocker = img.rgb(kx, ky), modifier = img.rgb(mx, my)

        // Tinted in the role's colour…
        XCTAssertGreaterThan(enforcer.z - enforcer.x, (bed.z - bed.x) + 0.12, "support enforcer reads blue")
        XCTAssertGreaterThan(blocker.x - blocker.z, (bed.x - bed.z) + 0.12, "support blocker reads red")
        XCTAssertLessThan(abs(modifier.x - modifier.z), 0.08, "modifier reads grey")
        XCTAssertLessThan(modifier.y, bed.y - 0.03, "…and is visibly there")
        // …but see-through: the bed still contributes most of the colour.
        XCTAssertGreaterThan(enforcer.x, 0.35)
        XCTAssertGreaterThan(blocker.z, 0.35)

        // Outline: somewhere along a scan line across the volume's edge the colour is nearly the pure role colour.
        func strongest(_ y: Int, from x0: Int, to x1: Int, _ score: (SIMD3<Float>) -> Float) -> Float {
            var best: Float = -1
            for x in x0...x1 { best = max(best, score(img.rgb(x, y))) }
            return best
        }
        let (el, _) = pixel(c, Vec3(60 - 28, 150, 24)), (er, _) = pixel(c, Vec3(60, 150, 24))
        XCTAssertGreaterThan(strongest(ey, from: el, to: er) { $0.z - $0.x }, (enforcer.z - enforcer.x) + 0.25,
                             "enforcer outline is much more saturated than its translucent faces")
        let (kl, _) = pixel(c, Vec3(160 - 28, 150, 24)), (kr, _) = pixel(c, Vec3(160, 150, 24))
        XCTAssertGreaterThan(strongest(ky, from: kl, to: kr) { $0.x - $0.z }, (blocker.x - blocker.z) + 0.25)

        // A model inside a helper volume stays visible through it.
        c.setObjects([helper(.supportEnforcer, at: enforcerAt), inner])
        let withModel = try snapshot(c, "helpers-with-model.png").rgb(ex, ey)
        XCTAssertGreaterThan(withModel.x - withModel.z, enforcer.x - enforcer.z + 0.15, "orange model shows through the blue volume")

        // Helpers take no overhang tint: seen from below, the underside of a floating model is flagged,
        // the same box as a helper volume is not.
        c.setCamera(.front, animated: false)
        c.scene.camera.pitch = -70 * .pi / 180
        let floating = simd_float4x4(translation: Vec3(110, 110, 40))
        c.setObjects([RenderObject(id: UUID(), mesh: helperMesh, transform: floating, color: Self.orange)])
        let (ux, uy) = pixel(c, Vec3(110, 110, 28))
        let modelUnder = try snapshot(c, "helpers-overhang-model.png").rgb(ux, uy)
        c.setObjects([RenderObject(id: UUID(), mesh: helperMesh, transform: floating, color: Self.orange, role: .modifier)])
        let helperUnder = try snapshot(c, "helpers-overhang-helper.png").rgb(ux, uy)
        XCTAssertGreaterThan(modelUnder.x, modelUnder.z + 0.15, "model underside gets the overhang warning colour")
        XCTAssertLessThan(abs(helperUnder.x - helperUnder.z), 0.06, "helper underside stays neutral grey")
    }

    func testFilamentColourMode() throws {
        let c = ViewportController()
        c.prefersDarkAppearance = false
        c.setBed(BedConfig(width: 220, depth: 220, height: 250))
        c.viewSize = CGSize(width: Self.width, height: Self.height)
        var result = RenderSnapshotTests.syntheticResult(layers: 12, infillSpacing: 0.45)
        for li in result.layers.indices {
            for mi in result.layers[li].moves.indices { result.layers[li].moves[mi].tool = 1 }
        }
        c.setMode(.preview)
        c.setToolpath(result)
        c.setCamera(.top, animated: false)
        c.frameAll(objectsOnly: true, animated: false)
        c.setColorMode(.filament)
        XCTAssertEqual(c.scalarRange, 0...1)
        XCTAssertFalse(ToolpathColorMode.filament.isScalar)

        func counts(_ img: Image) -> (red: Int, green: Int) {
            var r = 0, g = 0
            for y in stride(from: 0, to: img.height, by: 3) {
                for x in stride(from: 0, to: img.width, by: 3) {
                    let p = img.rgb(x, y)
                    if p.x > 0.45 && p.x > p.y * 2 && p.x > p.z * 2 { r += 1 }
                    if p.y > 0.35 && p.y > p.x * 2 && p.y > p.z * 2 { g += 1 }
                }
            }
            return (r, g)
        }
        let red = srgbToLinear(SIMD3<Float>(0.9, 0.1, 0.1)), green = srgbToLinear(SIMD3<Float>(0.1, 0.8, 0.15))
        c.setToolColors([red, green])
        let a = counts(try snapshot(c, "filament-mode-slot1-green.png"))
        XCTAssertGreaterThan(a.green, 1500, "moves of tool 1 take slot 1's colour")
        XCTAssertLessThan(a.red, 20)
        c.setToolColors([green, red])
        let b = counts(try snapshot(c, "filament-mode-slot1-red.png"))
        XCTAssertGreaterThan(b.red, 1500)
        XCTAssertLessThan(b.green, 20)
        // Feature colouring is unaffected by the tool id packed next to the feature.
        c.setColorMode(.feature)
        let f = counts(try snapshot(c, "filament-mode-feature.png"))
        XCTAssertLessThan(f.green, 20)
    }

    func testLegendOrderCoversEveryExtrusionFeature() {
        let order = ToolpathPalette.legendOrder
        XCTAssertEqual(Set(order), Set(FeatureType.allCases.filter(\.isExtrusion)))
        XCTAssertEqual(order.count, Set(order).count)
        let gap = order.firstIndex(of: .gapFill)!, inner = order.firstIndex(of: .innerWall)!
        XCTAssertEqual(gap, inner + 1, "gap fill sits with the walls")
        XCTAssertEqual(order.last, .wipeTower)
        // New features are drawn by default.
        XCTAssertTrue(SceneState().visibleFeatures.contains(.gapFill))
        XCTAssertTrue(SceneState().visibleFeatures.contains(.wipeTower))
    }

    // MARK: Performance

    func testBrushPickingOnMillionTriangles() throws {
        let mesh = Self.torus(major: 1000, minor: 500)
        XCTAssertEqual(mesh.triangleCount, 1_000_000)
        let t0 = CFAbsoluteTimeGetCurrent()
        let bvh = MeshBVH(mesh: mesh)
        let build = CFAbsoluteTimeGetCurrent() - t0
        print("PERF bvh tris=\(mesh.triangleCount) nodes=\(bvh.nodeCount) build=\(String(format: "%.0f", build * 1000)) ms")

        let c = ViewportController()
        c.setBed(BedConfig(width: 220, depth: 220, height: 250))
        c.viewSize = CGSize(width: 1200, height: 800)
        c.setCamera(.isometric, animated: false)
        c.setObjects([RenderObject(id: UUID(), mesh: mesh, transform: simd_float4x4(translation: Vec3(110, 110, 14)),
                                   color: Self.orange)])
        c.frameAll(objectsOnly: true, animated: false)
        // First pick pays for the build.
        let t1 = CFAbsoluteTimeGetCurrent()
        XCTAssertNotNil(c.pickTriangles(at: viewPoint(c, Vec3(150, 110, 28)), radius: 3))
        print("PERF first pick (incl. build)=\(String(format: "%.0f", (CFAbsoluteTimeGetCurrent() - t1) * 1000)) ms")

        let samples = 400
        var hits = 0, touched = 0
        let t2 = CFAbsoluteTimeGetCurrent()
        for i in 0..<samples {
            let a = Float(i) / Float(samples) * 2 * .pi
            let p = viewPoint(c, Vec3(110 + 40 * cos(a), 110 + 40 * sin(a), 28))
            if let pick = c.pickTriangles(at: p, radius: 3) {
                hits += 1
                touched += pick.triangles.count
            }
        }
        let per = (CFAbsoluteTimeGetCurrent() - t2) / Double(samples)
        print("PERF brush sample=\(String(format: "%.3f", per * 1000)) ms hits=\(hits)/\(samples) avgTriangles=\(touched / max(hits, 1))")
        XCTAssertEqual(hits, samples)
        XCTAssertGreaterThan(touched / hits, 100, "a 3 mm brush covers hundreds of triangles on this mesh")
        XCTAssertLessThan(per, 0.005, "a brush sample must stay within a few milliseconds")

        // Painting everything the brush touched and drawing it works at this size too.
        var paint = MeshPaint()
        let pick = try XCTUnwrap(c.pickTriangles(at: viewPoint(c, Vec3(150, 110, 28)), radius: 8))
        paint.set(.enforce, layer: .support, triangles: pick.triangles, triangleCount: mesh.triangleCount)
        var o = c.scene.objects[0]
        o.paint = paint
        let t3 = CFAbsoluteTimeGetCurrent()
        c.setObjects([o])
        let data = c.snapshotPNG(width: 900, height: 600)
        print("PERF repaint+frame(1M)=\(String(format: "%.0f", (CFAbsoluteTimeGetCurrent() - t3) * 1000)) ms")
        save(data, "paint-1M.png")
        XCTAssertNotNil(data)

        // A later dab only re-uploads the marks (the mesh itself is already on the GPU).
        let pick2 = try XCTUnwrap(c.pickTriangles(at: viewPoint(c, Vec3(110, 150, 28)), radius: 8))
        paint.set(.block, layer: .support, triangles: pick2.triangles, triangleCount: mesh.triangleCount)
        o.paint = paint
        let t4 = CFAbsoluteTimeGetCurrent()
        c.setObjects([o])
        let again = c.snapshotPNG(width: 450, height: 300)
        print("PERF next dab: marks upload+frame(1M)=\(String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - t4) * 1000)) ms")
        XCTAssertNotNil(again)
    }
}
