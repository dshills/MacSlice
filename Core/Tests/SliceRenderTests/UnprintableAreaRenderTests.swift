import XCTest
import AppKit
import ImageIO
import simd
import SliceKit
@testable import SliceRender

/// The parts of the bed that cannot be printed on are drawn on the plate, in the red of an object
/// that is out of bounds.
@MainActor
final class UnprintableAreaRenderTests: XCTestCase {
    static let width = 900, height = 900

    private func decode(_ data: Data?) throws -> (w: Int, h: Int, px: [UInt8]) {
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
        return (w, h, pixels)
    }

    private func controller(_ bed: BedConfig, dark: Bool = false) -> ViewportController {
        let c = ViewportController()
        c.prefersDarkAppearance = dark
        c.setBed(bed)
        c.viewSize = CGSize(width: Self.width, height: Self.height)
        c.setCamera(.top, animated: false)
        return c
    }

    /// Snapshot pixel (origin top-left) of a point on the bed.
    private func pixel(_ c: ViewportController, _ x: Float, _ y: Float) -> (Int, Int) {
        let p = c.scene.viewProjection(aspect: c.aspect) * SIMD4<Float>(x, y, 0, 1)
        let vx = (p.x / p.w + 1) * 0.5 * Float(Self.width), vy = (p.y / p.w + 1) * 0.5 * Float(Self.height)
        return (Int(vx.rounded()), Self.height - 1 - Int(vy.rounded()))
    }

    /// Mean of red − (green + blue) / 2 over the bed rectangle x0…x1 × y0…y1, 0…1: how red it is.
    private func redness(_ c: ViewportController, _ img: (w: Int, h: Int, px: [UInt8]), _ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float) -> Float {
        let a = pixel(c, x0, y0), b = pixel(c, x1, y1)
        var sum: Float = 0
        var n = 0
        for py in Swift.min(a.1, b.1)...Swift.max(a.1, b.1) {
            for px in Swift.min(a.0, b.0)...Swift.max(a.0, b.0) where px >= 0 && py >= 0 && px < img.w && py < img.h {
                let i = (py * img.w + px) * 4
                sum += (Float(img.px[i]) - (Float(img.px[i + 1]) + Float(img.px[i + 2])) / 2) / 255
                n += 1
            }
        }
        return n > 0 ? sum / Float(n) : 0
    }

    func testAreasAreDrawnRedOnTheBed() throws {
        let corner = BedRect(x: 0, y: 0, width: 18, depth: 28)
        for dark in [false, true] {
            let plain = controller(BedConfig(width: 256, depth: 256, height: 256), dark: dark)
            let marked = controller(BedConfig(width: 256, depth: 256, height: 256, unprintable: [corner]), dark: dark)
            let before = try decode(plain.snapshotPNG(width: Self.width, height: Self.height))
            let data = marked.snapshotPNG(width: Self.width, height: Self.height)
            try FileManager.default.createDirectory(at: RenderSnapshotTests.outDir, withIntermediateDirectories: true)
            try data?.write(to: RenderSnapshotTests.outDir.appendingPathComponent("unprintable-corner-\(dark ? "dark" : "light").png"))
            let after = try decode(data)

            // Inside the area the plate turns red; without areas it is not red there.
            XCTAssertLessThan(abs(redness(plain, before, 2, 2, 16, 26)), 0.05, "dark \(dark)")
            XCTAssertGreaterThan(redness(marked, after, 2, 2, 16, 26), 0.15, "dark \(dark)")
            // Beside the area nothing changes.
            XCTAssertEqual(redness(marked, after, 30, 2, 60, 26), redness(plain, before, 30, 2, 60, 26), accuracy: 0.01, "dark \(dark)")
            XCTAssertEqual(redness(marked, after, 2, 40, 16, 80), redness(plain, before, 2, 40, 16, 80), accuracy: 0.01, "dark \(dark)")
            XCTAssertEqual(redness(marked, after, 100, 100, 160, 160), redness(plain, before, 100, 100, 160, 160), accuracy: 0.01)
        }
    }

    /// An object standing on the plate hides the area under it; the area shows around it.
    func testAnObjectCoversTheAreaAndIsFlagged() throws {
        let corner = BedRect(x: 0, y: 0, width: 40, depth: 40)
        let c = controller(BedConfig(width: 220, depth: 220, height: 250, unprintable: [corner]))
        let blue = srgbToLinear(SIMD3<Float>(0.18, 0.61, 1.0))
        c.setObjects([RenderObject(id: UUID(), mesh: RenderSnapshotTests.box(Vec3(20, 20, 10)),
                                   transform: simd_float4x4(translation: Vec3(20, 20, 5)), color: blue)])
        let clean = try decode(c.snapshotPNG(width: Self.width, height: Self.height))
        // Unflagged, the object is its own colour over the area: not red.
        XCTAssertLessThan(redness(c, clean, 14, 14, 26, 26), 0)
        XCTAssertGreaterThan(redness(c, clean, 2, 2, 8, 38), 0.15)
        // Flagged the way an object outside the build volume is, it turns red too.
        c.setObjects([RenderObject(id: UUID(), mesh: RenderSnapshotTests.box(Vec3(20, 20, 10)),
                                   transform: simd_float4x4(translation: Vec3(20, 20, 5)), color: blue, isOutOfBounds: true)])
        let data = c.snapshotPNG(width: Self.width, height: Self.height)
        try FileManager.default.createDirectory(at: RenderSnapshotTests.outDir, withIntermediateDirectories: true)
        try data?.write(to: RenderSnapshotTests.outDir.appendingPathComponent("unprintable-object-flagged.png"))
        let flagged = try decode(data)
        XCTAssertGreaterThan(redness(c, flagged, 14, 14, 26, 26), 0.3)
    }

    func testGeometryStaysInsideEachArea() {
        let areas = [BedRect(x: 0, y: 0, width: 18, depth: 28), BedRect(x: 0, y: 302, width: 35, depth: 3),
                     BedRect(x: 253, y: 0, width: 2, depth: 255)]
        for area in areas {
            let bed = BedConfig(width: 305, depth: 305, height: 280, unprintable: [area])
            let verts = HelperGeometry.unprintableAreas(bed: bed, fill: SIMD4(1, 0, 0, 0.3), line: SIMD4(1, 0, 0, 0.8))
            XCTAssertGreaterThan(verts.count, 6 * 5, area.label)
            XCTAssertEqual(verts.count % 3, 0)
            for v in verts {
                XCTAssertGreaterThanOrEqual(Double(v.position.x), area.minX - 1e-3, area.label)
                XCTAssertLessThanOrEqual(Double(v.position.x), area.maxX + 1e-3, area.label)
                XCTAssertGreaterThanOrEqual(Double(v.position.y), area.minY - 1e-3, area.label)
                XCTAssertLessThanOrEqual(Double(v.position.y), area.maxY + 1e-3, area.label)
                XCTAssertLessThan(v.position.z, 0)
                XCTAssertGreaterThan(v.position.z, -0.03)
            }
        }
        XCTAssertTrue(HelperGeometry.unprintableAreas(bed: BedConfig(width: 220, depth: 220, height: 250),
                                                      fill: .zero, line: .zero).isEmpty)
    }
}
