import XCTest
import simd
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceEngine

/// Sparse infill anchored to the walls, and solid fill that adds up to the area it fills.
final class InfillAnchorTests: XCTestCase {
    // MARK: Helpers

    /// A box `length` × `width` × `height`, turned by `degrees` about Z.
    static func box(length: Double, width: Double, height: Double, degrees: Double = 0) -> [Vec3] {
        let a = degrees * .pi / 180
        func turn(_ x: Double, _ y: Double) -> SIMD2<Double> {
            SIMD2(x * cos(a) - y * sin(a), x * sin(a) + y * cos(a))
        }
        return GapFillTests.prism([turn(0, 0), turn(length, 0), turn(length, width), turn(0, width)], z0: 0, z1: height)
    }

    func model(_ soup: [Vec3], name: String, configure: (inout PrintSettings) -> Void = { _ in }) -> ProjectModel {
        var settings = ProfileLibrary.defaultSettings
        settings.process.adhesionType = .none
        settings.process.elephantFootCompensation = 0
        settings.process.wallCount = 2
        settings.process.lineWidth = 0.45
        settings.process.outerWallLineWidth = 0.45
        settings.process.firstLayerLineWidth = 0.45
        settings.process.infillLineWidth = 0.45
        settings.filament.flowRatio = 1
        configure(&settings)
        var m = ProjectModel(settings: settings)
        m.addMesh(Mesh.welded(triangleSoup: soup, name: name), name: name)
        return m
    }

    static func length(_ paths: [[Vec2]]) -> Double {
        paths.reduce(0) { $0 + openLength($1) }
    }

    static func perimeter(_ polygons: [[Vec2]]) -> Double {
        polygons.reduce(0) { $0 + openLength($1 + [$1[0]]) }
    }

    /// A disc with square notches cut into its rim and a round hole: narrow teeth, concave corners and
    /// an inner boundary. Outer loop counter-clockwise, hole clockwise.
    static func cog() -> Region {
        var outer: [Vec2] = []
        let teeth = 10
        for k in 0..<teeth {
            let a0 = Double(k) / Double(teeth) * 2 * .pi
            let step = 2 * .pi / Double(teeth)
            for (f, r) in [(0.0, 20.0), (0.55, 20.0), (0.55, 14.0), (1.0, 14.0)] {
                let a = a0 + f * step
                outer.append(Vec2(r * cos(a), r * sin(a)))
            }
        }
        var hole: [Vec2] = []
        for k in 0..<48 {
            let a = -Double(k) / 48 * 2 * .pi
            hole.append(Vec2(5 * cos(a), 5 * sin(a)))
        }
        return Region(polygons: [outer, hole])
    }

    // MARK: Boundary lookup

    func testContourIndexLocatesAndWalks() {
        let square: [Vec2] = [Vec2(0, 0), Vec2(10, 0), Vec2(10, 10), Vec2(0, 10)]
        let index = ContourIndex(contours: [square])
        XCTAssertEqual(index.total(0), 40, accuracy: 1e-9)
        let bottom = index.locate(Vec2(5, 0), tolerance: 0.05)
        XCTAssertEqual(bottom?.contour, 0)
        XCTAssertEqual(bottom?.t ?? -1, 5, accuracy: 1e-9)
        XCTAssertEqual(index.locate(Vec2(10, 3), tolerance: 0.05)?.t ?? -1, 13, accuracy: 1e-9)
        XCTAssertEqual(index.locate(Vec2(0.02, 6), tolerance: 0.05)?.t ?? -1, 34, accuracy: 1e-9)
        XCTAssertNil(index.locate(Vec2(5, 5), tolerance: 0.05))
        XCTAssertNil(index.locate(Vec2(5, 0.2), tolerance: 0.05))

        // An arc that runs through the start of the loop.
        let arc = index.arc(0, from: 38, to: 42)
        XCTAssertEqual(openLength(arc), 4, accuracy: 1e-9)
        XCTAssertEqual(dist(arc[0], Vec2(0, 2)), 0, accuracy: 1e-9)
        XCTAssertEqual(dist(arc[arc.count - 1], Vec2(2, 0)), 0, accuracy: 1e-9)
        XCTAssertTrue(arc.contains { dist($0, Vec2(0, 0)) < 1e-9 }, "the corner is part of the arc")
    }

    // MARK: Anchoring

    func testAnchorJoinsNeighboursIntoOnePath() {
        let square: [Vec2] = [Vec2(0, 0), Vec2(10, 0), Vec2(10, 10), Vec2(0, 10)]
        let lines: [[Vec2]] = [2, 5, 8].map { [Vec2($0, 0), Vec2($0, 10)] }

        // Three lines, 3 mm apart: joined bottom, top, with a hook at each loose end.
        let joined = Fill.anchor(lines, contours: [square], lane: 0.4, maxConnect: 50, hook: 2)
        XCTAssertEqual(joined.count, 1)
        XCTAssertEqual(Self.length(joined), 30 + 2 * 3 + 2 * 2, accuracy: 1e-6)
        let path = joined[0]
        XCTAssertGreaterThan(dist(path[0], path[path.count - 1]), 1, "a joined path is never a closed loop")
        for p in path {
            XCTAssertTrue(p.x > -1e-9 && p.x < 10 + 1e-9 && p.y > -1e-9 && p.y < 10 + 1e-9, "point \(p) left the contour")
        }
        for line in lines {
            XCTAssertTrue(path.contains { dist($0, line[0]) < 1e-9 } && path.contains { dist($0, line[1]) < 1e-9 },
                          "every line is part of the path")
        }

        // Joints longer than the cap are not made: each line keeps to itself and is hooked at both ends.
        // The middle line's hooks stop short of its neighbours'.
        let apart = Fill.anchor(lines, contours: [square], lane: 0.4, maxConnect: 2, hook: 2)
        XCTAssertEqual(apart.count, 3)
        XCTAssertEqual(Self.length(apart), 30 + 4 * 2 + 2 * 1.3, accuracy: 1e-6)

        // Lines that do not touch the boundary are passed through untouched.
        let loose: [[Vec2]] = [[Vec2(3, 3), Vec2(7, 7)]]
        let kept = Fill.anchor(loose, contours: [square], lane: 0.4, maxConnect: 50, hook: 2)
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(Self.length(kept), Self.length(loose), accuracy: 1e-9)
    }

    /// Every anchored pattern stays inside the area it fills, keeps all of its lines, adds no more than
    /// one pass of the boundary, and comes out as fewer and longer paths than the same lines unjoined.
    func testAnchoredPatternsStayInsideAndJoinUp() {
        let area = Self.cog()
        let width = 0.45, lane = 0.407
        let lanes = area.offset(-lane / 2).polygons(minArea: 0.2)
        XCTAssertFalse(lanes.isEmpty)
        let edges = EdgeSet(polygons: lanes)
        let grown = area.offset(0.02)
        let boundary = Self.perimeter(lanes)
        var report = ""
        for pattern in InfillPattern.allCases where pattern != .concentric {
            for layer in 0..<3 {
                func fill(anchored: Bool) -> [[Vec2]] {
                    Fill.sparse(pattern: pattern, region: area, polygons: lanes, edges: edges, lineSpacing: width / 0.15,
                                baseAngle: .pi / 4, layerIndex: layer, z: 0.2 * Double(layer + 1),
                                anchorWidth: anchored ? width : 0, lane: anchored ? lane : 0)
                }
                let plain = fill(anchored: false), anchored = fill(anchored: true)
                let tag = "\(pattern) layer \(layer)"
                XCTAssertFalse(anchored.isEmpty, tag)
                XCTAssertLessThan(anchored.count, plain.count, "\(tag): not joined up")
                let meanPlain = Self.length(plain) / Double(plain.count)
                let meanAnchored = Self.length(anchored) / Double(anchored.count)
                XCTAssertGreaterThan(meanAnchored, meanPlain * 1.5, "\(tag): paths are not longer")

                var outside = 0
                for path in anchored {
                    for k in 1..<path.count {
                        let a = path[k - 1], b = path[k]
                        let steps = Swift.max(1, Int((dist(a, b) / 0.1).rounded(.up)))
                        for j in 0...steps where !grown.contains(a + (b - a) * (Double(j) / Double(steps))) {
                            outside += 1
                        }
                    }
                }
                XCTAssertEqual(outside, 0, "\(tag): infill outside the area")

                // Lines and grid without anchors are already zig-zags; the others are the bare lines,
                // so there the anchored fill is exactly those lines plus stretches of boundary.
                if pattern != .lines && pattern != .grid {
                    let added = Self.length(anchored) - Self.length(plain)
                    XCTAssertGreaterThan(added, 0, tag)
                    XCTAssertLessThan(added, boundary + 1e-6, "\(tag): more anchor than there is boundary")
                }
                report += String(format: "  %@: paths %d -> %d, mean length %.1f -> %.1f mm, total %.0f -> %.0f mm (boundary %.0f)\n",
                                 tag, plain.count, anchored.count, meanPlain, meanAnchored,
                                 Self.length(plain), Self.length(anchored), boundary)
            }
        }
        print("anchored sparse infill:\n" + report)
    }

    /// A sliced box: each sparse layer prints as a path or two, well inside the walls.
    func testSlicedSparseInfillIsContinuous() throws {
        let m = model(Self.box(length: 30, width: 30, height: 6), name: "box") { s in
            s.process.infillPattern = .gyroid
            s.process.infillDensity = 15
        }
        let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
        var layers = 0, paths = 0
        for layer in r.layers {
            var lo = SIMD2<Double>(.infinity, .infinity), hi = -lo
            var slo = lo, shi = hi
            var prev = SIMD2<Double>(Double(layer.start.x), Double(layer.start.y))
            var open = false, count = 0
            var ledge = false
            for mv in layer.moves {
                let p = SIMD2<Double>(Double(mv.x), Double(mv.y))
                if mv.feature == .solidInfill { ledge = true }
                if mv.feature == .outerWall {
                    lo = simd_min(lo, p)
                    hi = simd_max(hi, p)
                }
                if mv.feature == .sparseInfill {
                    if !open { count += 1 }
                    open = true
                    slo = simd_min(slo, simd_min(p, prev))
                    shi = simd_max(shi, simd_max(p, prev))
                } else {
                    open = false
                }
                prev = p
            }
            guard count > 0 else { continue }
            layers += 1
            paths += count
            // Two 0.45 mm walls: the anchor runs about 0.75 mm inside the outer wall's centre line.
            XCTAssertGreaterThan(slo.x, lo.x + 0.6)
            XCTAssertGreaterThan(slo.y, lo.y + 0.6)
            XCTAssertLessThan(shi.x, hi.x - 0.6)
            XCTAssertLessThan(shi.y, hi.y - 0.6)
            XCTAssertLessThan(shi.x - slo.x, hi.x - lo.x - 1.2)
            // …and reaches the walls on every side. (The layer under the first solid layer has a solid
            // line along the wall, the ledge for the bridge infill above; its infill starts behind that.)
            let reach = ledge ? 1.45 : 1.0
            XCTAssertLessThan(slo.x, lo.x + reach)
            XCTAssertGreaterThan(shi.x, hi.x - reach)
        }
        XCTAssertGreaterThan(layers, 10)
        XCTAssertLessThanOrEqual(Double(paths) / Double(layers), 2.0, "sparse infill is in \(paths) paths over \(layers) layers")
    }

    // MARK: Solid fill volume

    /// Zig-zag fill of a rectangle: the lines and their turns together cover the area once, whatever the
    /// width of the rectangle and the direction of the lines. Without lanes the turns come on top.
    /// (Lines that run along the rectangle have no turns to speak of; there the cover depends on how
    /// many whole rows fit across it, with or without lanes.)
    func testSolidFillCoversTheAreaOnce() {
        let spacing = 0.407
        var report = ""
        for width in [1.7, 2.5, 4.0, 10.0] {
            for degrees in [0.0, 30, 45, 90] {
                let rect: [Vec2] = [Vec2(0, 0), Vec2(40, 0), Vec2(40, width), Vec2(0, width)]
                let area = Region(polygons: [rect])
                let lanes = area.offset(-spacing / 2).polygons(minArea: 0.02)
                let angle = degrees * .pi / 180
                let fitted = Fill.solid(polygons: [rect], lanes: lanes, angle: angle, spacing: spacing)
                let plain = Fill.solid(polygons: [rect], angle: angle, spacing: spacing)
                let cover = Self.length(fitted) * spacing / (40 * width)
                let coverPlain = Self.length(plain) * spacing / (40 * width)
                report += String(format: "  width %.1f at %2.0f°: %.3f (without lanes %.3f)\n", width, degrees, cover, coverPlain)
                if degrees == 0 {
                    XCTAssertEqual(cover, 1, accuracy: spacing / width / 2 + 0.01, "width \(width) along the strip")
                } else {
                    XCTAssertEqual(cover, 1, accuracy: 0.01, "width \(width) at \(degrees)°")
                    XCTAssertGreaterThan(coverPlain, cover + 0.03, "width \(width) at \(degrees)°: the turns used to come on top")
                }
                XCTAssertLessThanOrEqual(cover, coverPlain + 1e-9)
                for path in fitted {
                    for p in path {
                        XCTAssertTrue(p.x > -1e-6 && p.x < 40 + 1e-6 && p.y > -1e-6 && p.y < width + 1e-6, "point \(p) outside")
                    }
                }
            }
        }
        print("solid fill cover (line length × spacing / area):\n" + report)
    }

    /// Solid boxes only a few lines wide: the printed volume is the volume of the box. A box turned so
    /// that the fill lines of every other layer run along it gets a looser bound: there the number of
    /// whole rows that fit across the strip decides, a few percent either way.
    func testSolidStripsMatchTheirVolume() throws {
        var report = ""
        for width in [2.5, 3.0, 4.0, 6.0, 30.0] {
            for degrees in (width > 10 ? [0.0] : [0.0, 20, 45]) {
                let m = model(Self.box(length: 40, width: width, height: 5, degrees: degrees), name: "strip") { s in
                    s.process.infillDensity = 100
                }
                let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
                let ratio = r.stats.filamentVolume / (40 * width * 5)
                report += String(format: "  %.1f mm at %2.0f°: %.3f\n", width, degrees, ratio)
                XCTAssertEqual(ratio, 1, accuracy: 0.03, "strip \(width) mm wide at \(degrees)°")
            }
        }
        print("solid strip volume (printed / solid):\n" + report)
    }
}
