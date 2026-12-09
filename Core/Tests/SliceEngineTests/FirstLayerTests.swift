import XCTest
import simd
import SliceKit
@testable import SliceEngine

/// Elephant-foot compensation shrinks the first layer without erasing thin features or sharp tips.
final class FirstLayerTests: XCTestCase {
    func rect(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> [Vec2] {
        [Vec2(x0, y0), Vec2(x1, y0), Vec2(x1, y1), Vec2(x0, y1)]
    }

    /// A plain box shrinks by the compensation on every side, with nothing put back at its corners.
    func testPlainBoxIsShrunkEvenly() {
        let outline = Region(polygons: [rect(0, 0, 20, 20)])
        let r = SlicePipeline.compensateElephantFoot(outline, by: 0.2, minWidth: 0.4)
        XCTAssertEqual(r.area(), 19.6 * 19.6, accuracy: 0.05)
        let b = r.bounds
        XCTAssertEqual(Double(b.minX), 0.2, accuracy: 0.01)
        XCTAssertEqual(Double(b.maxX), 19.8, accuracy: 0.01)
        XCTAssertEqual(Double(b.minY), 0.2, accuracy: 0.01)
        XCTAssertEqual(Double(b.maxY), 19.8, accuracy: 0.01)
        XCTAssertFalse(r.contains(Vec2(0.1, 0.1)))
    }

    /// A 0.3 mm fin on a body used to disappear from the first layer; it stays, joined to the body.
    func testThinFinOnABodySurvives() {
        // Body 20 × 20 with a fin 0.3 wide and 10 long sticking out of its right side.
        let poly: [Vec2] = [Vec2(0, 0), Vec2(20, 0), Vec2(20, 9.85), Vec2(30, 9.85), Vec2(30, 10.15),
                            Vec2(20, 10.15), Vec2(20, 20), Vec2(0, 20)]
        let outline = Region(polygons: [poly])
        let plain = outline.offset(-0.2)
        XCTAssertFalse(plain.contains(Vec2(25, 10)), "a plain offset keeps the fin, so this test proves nothing")

        let r = SlicePipeline.compensateElephantFoot(outline, by: 0.2, minWidth: 0.4)
        XCTAssertTrue(r.contains(Vec2(25, 10)), "the fin is missing")
        XCTAssertTrue(r.contains(Vec2(29.9, 10)), "the fin's end is missing")
        XCTAssertTrue(r.contains(Vec2(19.9, 10)), "the fin is not joined to the body")
        // The body is still compensated away from the fin.
        XCTAssertFalse(r.contains(Vec2(19.9, 3)))
        XCTAssertFalse(r.contains(Vec2(10, 0.1)))
        XCTAssertTrue(r.contains(Vec2(19.7, 3)))
        // One connected piece.
        XCTAssertEqual(buildIslands(r.polygons(minArea: 0.001)).count, 1)
        // The fin is not wider than modelled.
        XCTAssertFalse(r.contains(Vec2(25, 10.2)))
        XCTAssertFalse(r.contains(Vec2(25, 9.8)))
    }

    /// A feature that would be left thinner than a printable line keeps its modelled width instead.
    func testFeatureIsNotLeftThinnerThanALine() {
        // 0.6 mm tab: a plain offset leaves 0.2 mm, which a 0.4 mm nozzle cannot print.
        let poly: [Vec2] = [Vec2(0, 0), Vec2(20, 0), Vec2(20, 9.7), Vec2(30, 9.7), Vec2(30, 10.3),
                            Vec2(20, 10.3), Vec2(20, 20), Vec2(0, 20)]
        let r = SlicePipeline.compensateElephantFoot(Region(polygons: [poly]), by: 0.2, minWidth: 0.4)
        XCTAssertTrue(r.contains(Vec2(25, 9.75)))
        XCTAssertTrue(r.contains(Vec2(25, 10.25)))
        // A 2 mm tab is wide enough: it is compensated like the body.
        let wide: [Vec2] = [Vec2(0, 0), Vec2(20, 0), Vec2(20, 9), Vec2(30, 9), Vec2(30, 11),
                            Vec2(20, 11), Vec2(20, 20), Vec2(0, 20)]
        let w = SlicePipeline.compensateElephantFoot(Region(polygons: [wide]), by: 0.2, minWidth: 0.4)
        XCTAssertFalse(w.contains(Vec2(25, 9.1)))
        XCTAssertFalse(w.contains(Vec2(29.9, 10)))
        XCTAssertTrue(w.contains(Vec2(25, 9.3)))
    }

    /// A sharp point is not cut back by several times the compensation.
    func testSharpTipIsKept() {
        // 20° tip at (40, 0).
        let half = 40 * tan(10 * Double.pi / 180)
        let tri: [Vec2] = [Vec2(0, -half), Vec2(40, 0), Vec2(0, half)]
        let outline = Region(polygons: [tri])
        let plain = outline.offset(-0.2)
        XCTAssertLessThan(Double(plain.bounds.maxX), 39.0, "a plain offset keeps the tip, so this test proves nothing")
        let r = SlicePipeline.compensateElephantFoot(outline, by: 0.2, minWidth: 0.4)
        XCTAssertGreaterThan(Double(r.bounds.maxX), 39.7)
        XCTAssertLessThanOrEqual(Double(r.bounds.maxX), 40.01)
    }

    /// A feature thinner than the compensation everywhere is left alone rather than deleted.
    func testWhollyThinOutlineIsUnchanged() {
        let outline = Region(polygons: [rect(0, 0, 20, 0.3)])
        let r = SlicePipeline.compensateElephantFoot(outline, by: 0.2, minWidth: 0.4)
        XCTAssertEqual(r.area(), outline.area(), accuracy: 1e-6)
    }

    /// Holes are compensated too (they grow), and round outlines stay clean.
    func testHolesAndCurves() {
        func circle(_ r: Double, _ n: Int = 96, reversed: Bool = false) -> [Vec2] {
            let pts = (0..<n).map { i -> Vec2 in
                let a = Double(i) / Double(n) * 2 * .pi
                return Vec2(r * cos(a), r * sin(a))
            }
            return reversed ? pts.reversed() : pts
        }
        let outline = Region(polygons: [circle(10), circle(4, reversed: true)])
        let r = SlicePipeline.compensateElephantFoot(outline, by: 0.2, minWidth: 0.4)
        let expected = Double.pi * (9.8 * 9.8 - 4.2 * 4.2)
        XCTAssertEqual(r.area(), expected, accuracy: expected * 0.005)
        XCTAssertFalse(r.contains(Vec2(4.1, 0)))
        XCTAssertFalse(r.contains(Vec2(9.9, 0)))
    }
}
