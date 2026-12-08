import XCTest
import AppKit
import simd
import SliceKit
@testable import SliceRender

@MainActor
final class RenderSnapshotTests: XCTestCase {
    static let outDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SLICERENDER_SNAPSHOT_DIR"]
                            ?? NSTemporaryDirectory()).appendingPathComponent("slicerender-snapshots")

    // MARK: Fixtures

    static func box(_ s: Vec3) -> Mesh {
        let h = s * 0.5
        let v: [Vec3] = [
            Vec3(-h.x, -h.y, -h.z), Vec3(h.x, -h.y, -h.z), Vec3(h.x, h.y, -h.z), Vec3(-h.x, h.y, -h.z),
            Vec3(-h.x, -h.y, h.z), Vec3(h.x, -h.y, h.z), Vec3(h.x, h.y, h.z), Vec3(-h.x, h.y, h.z),
        ]
        let i: [UInt32] = [
            0, 2, 1, 0, 3, 2,  4, 5, 6, 4, 6, 7,
            0, 1, 5, 0, 5, 4,  1, 2, 6, 1, 6, 5,
            2, 3, 7, 2, 7, 6,  3, 0, 4, 3, 4, 7,
        ]
        return Mesh(name: "box", vertices: v, indices: i)
    }

    static func sphere(_ r: Float, _ seg: Int = 48) -> Mesh {
        var v: [Vec3] = []
        var idx: [UInt32] = []
        let rings = seg / 2
        for j in 0...rings {
            let phi = Float(j) / Float(rings) * .pi
            for i in 0...seg {
                let th = Float(i) / Float(seg) * 2 * .pi
                v.append(Vec3(r * sin(phi) * cos(th), r * sin(phi) * sin(th), r * cos(phi)))
            }
        }
        for j in 0..<rings {
            for i in 0..<seg {
                let a = UInt32(j * (seg + 1) + i), b = a + 1
                let c = a + UInt32(seg + 1), d = c + 1
                idx += [a, c, b, b, c, d]
            }
        }
        var soup: [Vec3] = []
        for k in idx { soup.append(v[Int(k)]) }
        return Mesh.welded(triangleSoup: soup, name: "sphere")
    }

    /// A "T" shape with big overhangs, built from two boxes.
    static func tee() -> Mesh {
        let stem = box(Vec3(12, 12, 30)).transformed(by: simd_float4x4(translation: Vec3(0, 0, -5)))
        let top = box(Vec3(50, 16, 10)).transformed(by: simd_float4x4(translation: Vec3(0, 0, 15)))
        var soup: [Vec3] = []
        for m in [stem, top] { for k in m.indices { soup.append(m.vertices[Int(k)]) } }
        return Mesh.welded(triangleSoup: soup, name: "tee")
    }

    static func settings() -> PrintSettings {
        PrintSettings(printer: PrinterProfile(id: "p", name: "P", vendor: "V"),
                      filament: FilamentProfile(id: "f", name: "F"),
                      process: ProcessProfile(id: "s", name: "S"))
    }

    static func syntheticResult(layers layerCount: Int, center: Vec2 = Vec2(110, 110), radius: Float = 26,
                                infillSpacing: Float = 3.0) -> SliceResult {
        var layers: [SlicedLayer] = []
        var pos = Vec3(0, 0, 0.2)
        let cx = Float(center.x), cy = Float(center.y)
        for li in 0..<layerCount {
            let z = Float(li + 1) * 0.2
            var moves: [ToolMove] = []
            let start = pos
            func travel(_ x: Float, _ y: Float) {
                moves.append(ToolMove(x: x, y: y, z: z, e: 0, feedrate: 200, width: 0, height: 0, feature: .travel, fan: 0))
                pos = Vec3(x, y, z)
            }
            func extrude(_ x: Float, _ y: Float, _ f: FeatureType, speed: Float, width: Float = 0.45) {
                moves.append(ToolMove(x: x, y: y, z: z, e: 0.03, feedrate: speed, width: width, height: 0.2, feature: f,
                                      fan: UInt8(min(100, li * 4))))
                pos = Vec3(x, y, z)
            }
            // gentle vase-like profile so layers are visible
            let prof = 1 + 0.18 * sin(Float(li) / Float(max(layerCount, 1)) * 2.2 * .pi)
            let r = radius * prof
            func loop(_ rad: Float, _ f: FeatureType, _ speed: Float) {
                let seg = 96
                travel(cx + rad, cy)
                for i in 1...seg {
                    let a = Float(i) / Float(seg) * 2 * .pi
                    // rounded square-ish superellipse
                    let c = cos(a), s = sin(a)
                    let k = powf(powf(abs(c), 4) + powf(abs(s), 4), -0.25)
                    extrude(cx + rad * k * c, cy + rad * k * s, f, speed: speed)
                }
            }
            if li == 0 {
                loop(r + 6, .skirtBrim, 30)
                loop(r + 6.5, .skirtBrim, 30)
            }
            loop(r - 0.45, .innerWall, 100)
            loop(r - 0.9, .innerWall, 100)
            loop(r, .outerWall, 60)
            // infill
            let solid = li < 4 || li >= layerCount - 4
            let feature: FeatureType = solid ? (li < 4 ? .bottomSurface : .topSurface) : .sparseInfill
            let spacing: Float = solid ? 0.45 : infillSpacing
            let inner = r - 1.4
            let diag: Float = li % 2 == 0 ? 1 : -1
            var u = -inner * 1.2
            var flip = false
            while u <= inner * 1.2 {
                // line: points p = u * n + t * d, clipped to a circle of radius `inner` (approximation of the outline)
                let half = (inner * inner - u * u * 0.72)
                if half > 0 {
                    let hl = sqrt(half) * 0.92
                    let nx: Float = 0.7071, ny: Float = 0.7071 * diag
                    let dx: Float = -ny, dy: Float = nx
                    let ax = cx + u * 0.85 * nx - hl * dx, ay = cy + u * 0.85 * ny - hl * dy
                    let bx = cx + u * 0.85 * nx + hl * dx, by = cy + u * 0.85 * ny + hl * dy
                    if flip {
                        travel(bx, by); extrude(ax, ay, feature, speed: solid ? 80 : 150)
                    } else {
                        travel(ax, ay); extrude(bx, by, feature, speed: solid ? 80 : 150)
                    }
                    flip.toggle()
                }
                u += spacing
            }
            layers.append(SlicedLayer(index: li, z: z, height: 0.2, start: start, moves: moves))
        }
        var stats = PrintStats()
        stats.layerCount = layerCount
        return SliceResult(layers: layers, stats: stats, settings: settings())
    }

    func write(_ data: Data?, _ name: String) throws {
        let data = try XCTUnwrap(data, "snapshot \(name) returned nil")
        try FileManager.default.createDirectory(at: Self.outDir, withIntermediateDirectories: true)
        try data.write(to: Self.outDir.appendingPathComponent(name))
        XCTAssertGreaterThan(data.count, 5000)
    }

    func makePrepareController(dark: Bool) -> ViewportController {
        let c = ViewportController()
        c.prefersDarkAppearance = dark
        c.setBed(BedConfig(width: 220, depth: 220, height: 250))
        let blue = srgbToLinear(SIMD3<Float>(0.18, 0.61, 1.0))
        let objs: [RenderObject] = [
            RenderObject(id: UUID(), mesh: Self.box(Vec3(40, 40, 30)), transform: simd_float4x4(translation: Vec3(60, 70, 15)),
                         color: blue, isSelected: true),
            RenderObject(id: UUID(), mesh: Self.sphere(22), transform: simd_float4x4(translation: Vec3(135, 120, 22)), color: blue),
            RenderObject(id: UUID(), mesh: Self.tee(), transform: simd_float4x4(translation: Vec3(150, 50, 20)), color: blue),
            RenderObject(id: UUID(), mesh: Self.box(Vec3(30, 50, 20)),
                         transform: simd_float4x4(translation: Vec3(215, 170, 10)) * simd_float4x4(rotation: simd_quatf(angle: 0.5, axis: Vec3(0, 0, 1))),
                         color: blue, isOutOfBounds: true),
        ]
        c.setObjects(objs)
        return c
    }

    // MARK: Tests

    func testPrepareSnapshots() throws {
        let c = makePrepareController(dark: false)
        try write(c.snapshotPNG(width: 1600, height: 1000), "prepare-light.png")
        c.setOverhangHighlight(enabled: true, angle: 45)
        c.prefersDarkAppearance = true
        try write(c.snapshotPNG(width: 1600, height: 1000), "prepare-dark-overhang.png")
        c.scene.camera.pitch = -12 * .pi / 180
        c.scene.camera.yaw = -75 * .pi / 180
        try write(c.snapshotPNG(width: 1600, height: 1000), "prepare-overhang-low.png")
        c.prefersDarkAppearance = false
        try write(c.snapshotPNG(width: 1600, height: 1000), "prepare-overhang-low-light.png")
        c.setCamera(.top, animated: false)
        try write(c.snapshotPNG(width: 1000, height: 1000), "prepare-top.png")
        c.setCamera(.front, animated: false)
        try write(c.snapshotPNG(width: 1200, height: 800), "prepare-front.png")
        c.frameAll(objectsOnly: true, animated: false)
        try write(c.snapshotPNG(width: 1200, height: 800), "prepare-framed.png")
    }

    func testPreviewSnapshots() throws {
        let c = ViewportController()
        c.setBed(BedConfig(width: 220, depth: 220, height: 250))
        c.setMode(.preview)
        let result = Self.syntheticResult(layers: 120)
        c.setToolpath(result)
        c.frameAll(objectsOnly: true, animated: false)
        try write(c.snapshotPNG(width: 1600, height: 1000), "preview-feature.png")
        XCTAssertFalse(c.isBuildingToolpath)

        c.setLayerRange(0...60)
        c.setTopLayerProgress(0.55)
        c.setVisibleFeatures(Set(FeatureType.allCases))
        try write(c.snapshotPNG(width: 1600, height: 1000), "preview-partial-travel.png")

        c.setVisibleFeatures(Set(FeatureType.allCases.filter { $0.isExtrusion }))
        c.setTopLayerProgress(1)
        c.setColorMode(.speed)
        XCTAssertEqual(c.scalarRange.lowerBound, 30, accuracy: 0.01)
        XCTAssertEqual(c.scalarRange.upperBound, 150, accuracy: 0.01)
        c.prefersDarkAppearance = true
        try write(c.snapshotPNG(width: 1600, height: 1000), "preview-speed-dark.png")

        c.setColorMode(.feature)
        c.setLayerRange(0...2)
        c.zoom(by: 0.28, animated: false)
        try write(c.snapshotPNG(width: 1600, height: 1000), "preview-closeup.png")
        c.prefersDarkAppearance = false
        c.setLayerRange(0...40)
        c.scene.camera.target = Vec3(110 + 20, 110 - 20, 8)
        c.scene.camera.distance = 22
        c.scene.camera.pitch = 28 * .pi / 180
        try write(c.snapshotPNG(width: 1600, height: 1000), "preview-macro.png")
    }

    func testPickingAndDrag() {
        let c = makePrepareController(dark: false)
        var selected: [(UUID?, Bool)] = []
        var moves: [(Vec3, Bool)] = []
        c.onSelect = { selected.append(($0, $1)) }
        c.onMoveSelection = { moves.append(($0, $1)) }
        c.viewSize = CGSize(width: 1200, height: 800)
        c.setCamera(.top, animated: false)

        // Find the view point of the sphere centre (135, 120) by projecting.
        func viewPoint(_ w: Vec3) -> CGPoint {
            let vp = c.scene.viewProjection(aspect: c.aspect)
            let p = vp * SIMD4<Float>(w.x, w.y, w.z, 1)
            return CGPoint(x: CGFloat((p.x / p.w + 1) * 0.5) * 1200, y: CGFloat((p.y / p.w + 1) * 0.5) * 800)
        }
        let sp = viewPoint(Vec3(135, 120, 44))
        let hit = c.pick(at: sp)
        XCTAssertNotNil(hit)
        XCTAssertEqual(hit?.point.z ?? 0, 44, accuracy: 0.6)

        // Click without movement: select only, no move.
        c.mouseDown(at: sp, button: 0, modifiers: [], clickCount: 1)
        c.mouseUp(at: sp)
        XCTAssertEqual(selected.count, 1)
        XCTAssertEqual(selected.first?.0, hit?.id)
        XCTAssertTrue(moves.isEmpty)

        // Drag: emits moves with matching world delta and a final `finished`.
        c.mouseDown(at: sp, button: 0, modifiers: [], clickCount: 1)
        let target = viewPoint(Vec3(155, 130, 44))
        c.mouseDragged(to: CGPoint(x: (sp.x + target.x) / 2, y: (sp.y + target.y) / 2))
        c.mouseDragged(to: target)
        c.mouseUp(at: target)
        XCTAssertEqual(moves.last?.1, true)
        XCTAssertEqual(moves.last?.0.x ?? 0, 20, accuracy: 0.5)
        XCTAssertEqual(moves.last?.0.y ?? 0, 10, accuracy: 0.5)
        XCTAssertEqual(moves.last?.0.z ?? 1, 0, accuracy: 1e-6)

        // Click on empty space deselects.
        selected.removeAll()
        let empty = viewPoint(Vec3(20, 200, 0))
        c.mouseDown(at: empty, button: 0, modifiers: [], clickCount: 1)
        c.mouseUp(at: empty)
        XCTAssertEqual(selected.count, 1)
        XCTAssertNil(selected.first?.0)
    }

    func testCameraGestures() {
        let c = makePrepareController(dark: false)
        c.viewSize = CGSize(width: 1200, height: 800)
        func project(_ w: Vec3) -> CGPoint {
            let vp = c.scene.viewProjection(aspect: c.aspect)
            let p = vp * SIMD4<Float>(w.x, w.y, w.z, 1)
            return CGPoint(x: CGFloat((p.x / p.w + 1) * 0.5) * 1200, y: CGFloat((p.y / p.w + 1) * 0.5) * 800)
        }
        // Zooming keeps the point under the cursor fixed.
        let cursor = CGPoint(x: 300, y: 250)
        let r0 = c.ray(at: cursor)
        let anchor = r0.at(simd_dot(c.scene.camera.target - r0.origin, c.scene.camera.forward) / simd_dot(r0.direction, c.scene.camera.forward))
        let before = c.scene.camera.distance
        c.scroll(dx: 0, dy: 3, precise: false, modifiers: [], at: cursor)
        XCTAssertLessThan(c.scene.camera.distance, before)
        let after = project(anchor)
        XCTAssertEqual(after.x, cursor.x, accuracy: 1.0)
        XCTAssertEqual(after.y, cursor.y, accuracy: 1.0)
        c.magnify(by: 0.5, at: cursor)
        XCTAssertEqual(project(anchor).x, cursor.x, accuracy: 1.0)

        // Orbit clamps pitch and never produces NaNs.
        c.scroll(dx: 40, dy: 100000, precise: true, modifiers: [], at: cursor)
        XCTAssertLessThanOrEqual(abs(c.scene.camera.pitch), OrbitCamera.maxPitch + 1e-5)
        c.scroll(dx: 25, dy: -8, precise: true, modifiers: [.shift], at: cursor)
        let e = c.scene.camera.eye
        XCTAssertTrue(e.x.isFinite && e.y.isFinite && e.z.isFinite)

        // Right-drag pans: the world moves with the cursor.
        c.setCamera(.top, animated: false)
        let t0 = c.scene.camera.target
        c.mouseDown(at: CGPoint(x: 600, y: 400), button: 1, modifiers: [], clickCount: 1)
        c.mouseDragged(to: CGPoint(x: 650, y: 400))
        c.mouseUp(at: CGPoint(x: 650, y: 400))
        XCTAssertLessThan(c.scene.camera.target.x, t0.x)
        XCTAssertEqual(c.scene.camera.target.y, t0.y, accuracy: 0.01)
        for preset in [CameraPreset.isometric, .top, .bottom, .front, .back, .left, .right] {
            c.setCamera(preset, animated: false)
            XCTAssertNotNil(c.snapshotPNG(width: 320, height: 200))
        }
    }

    func testOnScreenDrawPath() {
        let c = makePrepareController(dark: true)
        let view = c.makeView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        XCTAssertEqual(c.viewSize.width, 800)
        guard let mtk = view as? ViewportMTKView else { return XCTFail("expected a Metal view") }
        mtk.draw()
        c.setMode(.preview)
        c.setToolpath(Self.syntheticResult(layers: 20))
        c.frameAll(objectsOnly: true, animated: false)
        c.setTopLayerProgress(0.4)
        mtk.draw()
        c.setToolpath(nil)
        c.setObjects([])
        mtk.draw()
        window.contentView = nil
    }

    func testCircularBedAndEmptyScene() throws {
        let c = ViewportController()
        c.setBed(BedConfig(width: 180, depth: 180, height: 300, isCircular: true))
        try write(c.snapshotPNG(width: 1200, height: 800), "bed-circular.png")
        c.setMode(.preview)
        c.setToolpath(SliceResult(layers: [], stats: PrintStats(), settings: Self.settings()))
        XCTAssertNotNil(c.snapshotPNG(width: 400, height: 300))
        XCTAssertEqual(c.scalarRange, 0...1)
    }

    func testPaletteAndGradient() {
        var seen = Set<String>()
        for f in FeatureType.allCases {
            let c = ToolpathPalette.color(for: f)
            seen.insert("\(c.x),\(c.y),\(c.z)")
        }
        XCTAssertEqual(seen.count, FeatureType.allCases.count)
        XCTAssertGreaterThan(ToolpathPalette.gradient(0).z, ToolpathPalette.gradient(0).x)
        XCTAssertGreaterThan(ToolpathPalette.gradient(1).x, ToolpathPalette.gradient(1).z)
    }

    func testLargeToolpathPerformance() throws {
        // ~1M moves.
        let result = Self.syntheticResult(layers: 1900, infillSpacing: 0.55)
        let moveCount = result.moveCount
        let c = ViewportController()
        let device = try XCTUnwrap(c.renderer?.device)
        let t0 = CFAbsoluteTimeGetCurrent()
        let built = ToolpathBuilder.build(result: result, device: device)
        let buildTime = CFAbsoluteTimeGetCurrent() - t0
        print("PERF moves=\(moveCount) instances=\(built.instanceCount) build=\(String(format: "%.1f", buildTime * 1000)) ms")
        XCTAssertGreaterThan(built.instanceCount, 900_000)
        XCTAssertEqual(built.layerCount, 1900)

        c.setBed(BedConfig(width: 220, depth: 220, height: 400))
        c.setMode(.preview)
        c.setToolpath(result)
        c.frameAll(objectsOnly: true, animated: false)
        _ = c.snapshotPNG(width: 2560, height: 1600)   // warm up (pipelines, buffers)
        let frames = 10
        let t1 = CFAbsoluteTimeGetCurrent()
        for i in 0..<frames {
            c.setLayerRange(0...(1899 - i))
            guard let r = c.renderer else { break }
            _ = r.snapshot(scene: c.scene, width: 2560, height: 1600)
        }
        let frameTime = (CFAbsoluteTimeGetCurrent() - t1) / Double(frames)
        print("PERF frame(2560x1600 offscreen incl. readback)=\(String(format: "%.1f", frameTime * 1000)) ms")
        try write(c.snapshotPNG(width: 1600, height: 1000), "preview-1M.png")
    }

    func testLargeMeshBuild() throws {
        let m = Self.sphere(40, 1000)    // ~1M triangles
        let t0 = CFAbsoluteTimeGetCurrent()
        let built = MeshVertexBuilder.build(mesh: m)
        built.bytes.deallocate()
        let dt = CFAbsoluteTimeGetCurrent() - t0
        print("PERF mesh tris=\(m.triangleCount) vertexBuild=\(String(format: "%.1f", dt * 1000)) ms")
        let t1 = CFAbsoluteTimeGetCurrent()
        _ = ViewportController.intersect(mesh: m, origin: Vec3(0, 0, 100), direction: Vec3(0.01, 0.02, -1))
        print("PERF pick=\(String(format: "%.2f", (CFAbsoluteTimeGetCurrent() - t1) * 1000)) ms")
    }
}
