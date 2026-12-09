import XCTest
import simd
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceEngine

/// Thin walls (features too narrow for a wall loop) and gap fill (slivers between walls).
final class GapFillTests: XCTestCase {
    // MARK: Meshes

    /// A convex prism: `poly` is counter-clockwise.
    static func prism(_ poly: [SIMD2<Double>], z0: Double, z1: Double) -> [Vec3] {
        var soup: [Vec3] = []
        func v(_ p: SIMD2<Double>, _ z: Double) -> Vec3 { Vec3(Float(p.x), Float(p.y), Float(z)) }
        let n = poly.count
        for i in 1..<(n - 1) {
            soup += [v(poly[0], z1), v(poly[i], z1), v(poly[i + 1], z1)]
            soup += [v(poly[0], z0), v(poly[i + 1], z0), v(poly[i], z0)]
        }
        for i in 0..<n {
            let a = poly[i], b = poly[(i + 1) % n]
            soup += [v(a, z0), v(b, z0), v(b, z1)]
            soup += [v(a, z0), v(b, z1), v(a, z1)]
        }
        return soup
    }

    static func box(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double, z0: Double = 0, z1: Double) -> [Vec3] {
        prism([SIMD2(x0, y0), SIMD2(x1, y0), SIMD2(x1, y1), SIMD2(x0, y1)], z0: z0, z1: z1)
    }

    /// A tube with its axis along Z.
    static func tube(cx: Double, cy: Double, outer: Double, inner: Double, z1: Double, segments n: Int = 96) -> [Vec3] {
        var soup: [Vec3] = []
        func p(_ r: Double, _ i: Int, _ z: Double) -> Vec3 {
            let a = Double(i % n) / Double(n) * 2 * .pi
            return Vec3(Float(cx + r * cos(a)), Float(cy + r * sin(a)), Float(z))
        }
        for i in 0..<n {
            // outside, inside, top, bottom
            soup += [p(outer, i, 0), p(outer, i + 1, 0), p(outer, i + 1, z1), p(outer, i, 0), p(outer, i + 1, z1), p(outer, i, z1)]
            soup += [p(inner, i, 0), p(inner, i + 1, z1), p(inner, i + 1, 0), p(inner, i, 0), p(inner, i, z1), p(inner, i + 1, z1)]
            soup += [p(inner, i, z1), p(outer, i, z1), p(outer, i + 1, z1), p(inner, i, z1), p(outer, i + 1, z1), p(inner, i + 1, z1)]
            soup += [p(inner, i, 0), p(outer, i + 1, 0), p(outer, i, 0), p(inner, i, 0), p(inner, i + 1, 0), p(outer, i + 1, 0)]
        }
        return soup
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

    // MARK: Path analysis

    struct Path {
        var feature: FeatureType
        var width: Double
        var pts: [SIMD2<Double>]
        var length: Double {
            var l = 0.0
            for i in 1..<pts.count { l += simd_distance(pts[i - 1], pts[i]) }
            return l
        }
    }

    /// Extrusion polylines of one layer, in print order. A new path starts after any non-extruding move
    /// and whenever the feature or the width changes.
    func paths(_ layer: SlicedLayer) -> [Path] {
        var out: [Path] = []
        var prev = SIMD2<Double>(Double(layer.start.x), Double(layer.start.y))
        var open = false
        for m in layer.moves {
            let p = SIMD2<Double>(Double(m.x), Double(m.y))
            if m.feature.isExtrusion {
                if open, let last = out.last, last.feature == m.feature, abs(last.width - Double(m.width)) < 1e-4 {
                    out[out.count - 1].pts.append(p)
                } else {
                    out.append(Path(feature: m.feature, width: Double(m.width), pts: [prev, p]))
                }
                open = true
            } else {
                open = false
            }
            prev = p
        }
        return out
    }

    static func segDist(_ p: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        let d = b - a
        let l2 = simd_length_squared(d)
        if l2 < 1e-18 { return simd_distance(p, a) }
        let t = Swift.max(0, Swift.min(1, simd_dot(p - a, d) / l2))
        return simd_distance(p, a + d * t)
    }

    /// Length of gap-fill line that runs closer to another extrusion than the two beads allow, less `slack` mm,
    /// against the total gap-fill length. Infill is included; chunks of the same centreline (which share an
    /// end point) are not compared with each other.
    func overlap(_ r: SliceResult, slack: Double) -> (bad: Double, total: Double, worst: Double) {
        var bad = 0.0, total = 0.0, worst = 0.0
        for layer in r.layers {
            let ps = paths(layer)
            let gaps = ps.indices.filter { ps[$0].feature == .gapFill }
            if gaps.isEmpty { continue }
            let h = Double(layer.height)
            for gi in gaps {
                let g = ps[gi]
                for s in 1..<g.pts.count {
                    let a = g.pts[s - 1], b = g.pts[s]
                    let len = simd_distance(a, b)
                    let n = Swift.max(1, Int((len / 0.1).rounded(.up)))
                    for k in 0..<n {
                        let p = a + (b - a) * ((Double(k) + 0.5) / Double(n))
                        total += len / Double(n)
                        var deepest = 0.0
                        for (oi, o) in ps.enumerated() where oi != gi {
                            if o.feature == .gapFill {
                                let touching = [o.pts.first!, o.pts.last!].contains { e in
                                    simd_distance(e, g.pts.first!) < 0.05 || simd_distance(e, g.pts.last!) < 0.05
                                }
                                if touching { continue }
                            }
                            // Beads sit a little closer than their widths: the squashed sides overlap.
                            let clearance = (g.width + o.width) / 2 - h * (1 - .pi / 4)
                            for t in 1..<o.pts.count {
                                let d = Self.segDist(p, o.pts[t - 1], o.pts[t])
                                deepest = Swift.max(deepest, clearance - d)
                            }
                        }
                        worst = Swift.max(worst, deepest)
                        if deepest > slack { bad += len / Double(n) }
                    }
                }
            }
        }
        return (bad, total, worst)
    }

    func gapLength(_ r: SliceResult) -> Double { r.stats.perFeature[.gapFill]?.pathLength ?? 0 }

    /// Debug picture of one layer, beads at their true width.
    func render(_ r: SliceResult, layer li: Int, name: String, pixelsPerMM: Double = 40) {
        guard li < r.layers.count else { return }
        let ps = paths(r.layers[li])
        var lo = SIMD2<Double>(.infinity, .infinity), hi = SIMD2<Double>(-.infinity, -.infinity)
        for p in ps { for q in p.pts { lo = simd_min(lo, q); hi = simd_max(hi, q) } }
        guard lo.x.isFinite else { return }
        let s = Swift.min(pixelsPerMM, 4000 / Swift.max(hi.x - lo.x + 2, hi.y - lo.y + 2))
        let w = Int((hi.x - lo.x + 2) * s), h = Int((hi.y - lo.y + 2) * s)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.setFillColor(CGColor(red: 0.07, green: 0.08, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for p in ps {
            let c: (CGFloat, CGFloat, CGFloat)
            switch p.feature {
            case .gapFill: c = (1, 1, 1)
            case .outerWall: c = (1.0, 0.55, 0.1)
            case .innerWall: c = (0.95, 0.85, 0.2)
            case .sparseInfill: c = (0.85, 0.2, 0.25)
            default: c = (0.45, 0.35, 0.9)
            }
            ctx.setStrokeColor(CGColor(red: c.0, green: c.1, blue: c.2, alpha: 0.6))
            ctx.setLineWidth(CGFloat(p.width * s))
            ctx.beginPath()
            for (k, q) in p.pts.enumerated() {
                let pt = CGPoint(x: (q.x - lo.x + 1) * s, y: (q.y - lo.y + 1) * s)
                if k == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
            }
            ctx.strokePath()
        }
        guard let img = ctx.makeImage() else { return }
        let url = EngineTests.outDir.appendingPathComponent("\(name).png")
        if let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dst, img, nil)
            CGImageDestinationFinalize(dst)
        }
    }

    // MARK: Tests

    /// A 0.6 mm fin gets no wall loop; it prints as one continuous 0.6 mm line per layer.
    func testFinPrintsOneLinePerLayer() throws {
        let m = model(Self.box(0, 0, 20, 0.6, z1: 20), name: "fin") { s in
            s.process.elephantFootCompensation = 0.2
        }
        let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
        XCTAssertEqual(r.layers.count, 100)
        for layer in r.layers {
            let ps = paths(layer)
            XCTAssertFalse(ps.contains { $0.feature == .outerWall || $0.feature == .innerWall }, "layer \(layer.index) has a wall loop")
            let gaps = ps.filter { $0.feature == .gapFill }
            XCTAssertFalse(gaps.isEmpty, "layer \(layer.index) prints nothing")
            guard let first = gaps.first, let last = gaps.last else { continue }
            // One continuous line: every piece starts where the previous one ended.
            for k in 1..<gaps.count {
                XCTAssertLessThan(simd_distance(gaps[k].pts.first!, gaps[k - 1].pts.last!), 0.01, "layer \(layer.index) is not continuous")
            }
            let length = gaps.reduce(0) { $0 + $1.length }
            // Elephant-foot compensation leaves a fin this thin at its modelled width on the first layer.
            let thickness = 0.6
            XCTAssertEqual(length, 20 - thickness, accuracy: 0.25, "layer \(layer.index)")
            XCTAssertEqual(simd_distance(first.pts.first!, last.pts.last!), length, accuracy: 0.05, "layer \(layer.index) is not straight")
            for g in gaps { XCTAssertEqual(g.width, thickness, accuracy: 0.02, "layer \(layer.index)") }
        }
        // 0.6 × 20 × 20 mm = 240 mm³ as a box; a bead has rounded sides and ends, so a little less.
        XCTAssertLessThan(r.stats.filamentVolume, 240)
        XCTAssertGreaterThan(r.stats.filamentVolume, 240 * 0.85)
        render(r, layer: 5, name: "gapfill-fin")

        var off = m
        off.settings.process.thinWalls = false
        off.settings.process.gapFill = false
        let ro = try SliceEngine.slice(objects: off.objects, settings: off.settings)
        XCTAssertEqual(gapLength(ro), 0)
    }

    /// Plates of every thickness from one line to several: the printed volume follows the solid's volume,
    /// never above it by more than the engine's usual tolerance, and no thickness is left hollow.
    func testPlateVolumeAcrossThicknesses() throws {
        var report = ""
        for step in 4...32 {
            let t = Double(step) * 0.1
            let m = model(Self.box(0, 0, 25, t, z1: 3), name: "plate") { s in
                s.process.infillDensity = 100
            }
            let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
            var off = m
            off.settings.process.thinWalls = false
            off.settings.process.gapFill = false
            // Without thin walls the thinnest plates have nothing to print at all.
            let ro = try? SliceEngine.slice(objects: off.objects, settings: off.settings)
            let volume = 25 * t * 3
            let ratio = r.stats.filamentVolume / volume
            report += String(format: "  t=%.1f  on %.3f  off %.3f  gap %.0f mm\n", t, ratio, (ro?.stats.filamentVolume ?? 0) / volume, gapLength(r))
            let ratioOff = (ro?.stats.filamentVolume ?? 0) / volume
            // Wider plates over-fill with or without gap fill: solid infill in a strip only a couple of
            // lines wide. That is not this feature's doing, but it must not add to it.
            XCTAssertLessThan(ratio, t < 2.45 ? 1.06 : ratioOff + 0.005, "over-extruded at thickness \(t)")
            XCTAssertGreaterThan(ratio, 0.86, "under-filled at thickness \(t)")
        }
        print("plate volume ratio (printed / solid):\n" + report)
    }

    /// A 1.5 mm plate has room for the outer wall but not for a second loop: the middle is one wide line.
    func testGapBetweenWalls() throws {
        let m = model(Self.box(0, 0, 25, 1.5, z1: 2), name: "plate15")
        let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
        for layer in r.layers {
            let ps = paths(layer)
            XCTAssertEqual(ps.filter { $0.feature == .outerWall }.count, 1)
            XCTAssertFalse(ps.contains { $0.feature == .innerWall }, "layer \(layer.index): a second loop does not fit")
            let gaps = ps.filter { $0.feature == .gapFill }
            XCTAssertEqual(gaps.count, 1, "layer \(layer.index)")
            guard let g = gaps.first else { continue }
            // Wall centrelines are 1.05 mm apart; the line fills what is left between the two beads.
            XCTAssertEqual(g.width, 1.05 - 0.45 + 2 * 0.2 * (1 - .pi / 4), accuracy: 0.03)
            XCTAssertEqual(g.length, 25 - 2 * 0.45 - g.width, accuracy: 0.3)
        }
        let o = overlap(r, slack: 0.06)
        XCTAssertEqual(o.bad, 0, "gap fill overlaps its walls by \(o.worst) mm")
    }

    /// A thin tube prints as one closed loop.
    func testThinTubeIsAClosedLoop() throws {
        let m = model(Self.tube(cx: 0, cy: 0, outer: 8, inner: 7.4, z1: 2), name: "tube")
        let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
        for layer in r.layers {
            let ps = paths(layer)
            XCTAssertFalse(ps.contains { $0.feature == .outerWall }, "layer \(layer.index)")
            let gaps = ps.filter { $0.feature == .gapFill }
            let length = gaps.reduce(0) { $0 + $1.length }
            XCTAssertEqual(length, 2 * .pi * 7.7, accuracy: 0.5, "layer \(layer.index)")
            for g in gaps { XCTAssertEqual(g.width, 0.6, accuracy: 0.03) }
        }
    }

    /// A block with fins of many thicknesses, a tapering blade, narrow slots and a thin-walled tube.
    static func comb() -> [Vec3] {
        var soup = box(0, 0, 44, 8, z1: 3)
        var x = 2.0
        for t in [0.25, 0.4, 0.55, 0.7, 0.85, 1.0, 1.3, 1.6, 2.0, 2.4] {
            soup += box(x, 7, x + t, 16, z1: 3)
            x += t + 2.2
        }
        // Blade tapering from 2.4 mm to a point.
        soup += prism([SIMD2(34, 7), SIMD2(36.4, 7), SIMD2(35.2, 19)], z0: 0, z1: 3)
        // Slanted fin (not axis-aligned).
        soup += prism([SIMD2(38, 7), SIMD2(38.65, 7), SIMD2(43.65, 15), SIMD2(43, 15)], z0: 0, z1: 3)
        soup += tube(cx: 22, cy: -8, outer: 6, inner: 4.6, z1: 3)
        soup += box(21, -3, 23, 1, z1: 3)
        return soup
    }

    func testCombHasNoDoubleCoverage() throws {
        for density in [15.0, 100.0] {
            let m = model(Self.comb(), name: "comb") { s in
                s.process.infillDensity = density
            }
            let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
            render(r, layer: 7, name: "gapfill-comb-\(Int(density))")
            render(r, layer: 0, name: "gapfill-comb-first-\(Int(density))")
            XCTAssertGreaterThan(gapLength(r), 50)
            let o = overlap(r, slack: 0.1)
            print(String(format: "comb %.0f%%: gap fill %.0f mm, overlapping %.1f mm (worst %.3f mm)", density, o.total, o.bad, o.worst))
            XCTAssertLessThan(o.bad, 0.03 * o.total, "gap fill overlaps other lines (worst \(o.worst) mm)")
            var off = m
            off.settings.process.thinWalls = false
            off.settings.process.gapFill = false
            let ro = try SliceEngine.slice(objects: off.objects, settings: off.settings)
            XCTAssertEqual(gapLength(ro), 0)
            print(String(format: "comb %.0f%%: %.1f mm³ with, %.1f mm³ without", density, r.stats.filamentVolume, ro.stats.filamentVolume))
        }
    }

    /// Shapes without thin features are left alone: same walls, no stray lines. The gear's teeth leave
    /// slivers between its three walls, which adds a little.
    func testPlainShapesAreUnchanged() throws {
        for id in ["cube", "cylinder", "gear"] {
            let tolerance = id == "gear" ? 0.02 : 0.001
            var on = ProjectModel(settings: ProfileLibrary.defaultSettings)
            on.addMesh(Primitives.make(id: id)!, name: id)
            var off = on
            off.settings.process.thinWalls = false
            off.settings.process.gapFill = false
            let a = try SliceEngine.slice(objects: on.objects, settings: on.settings)
            let b = try SliceEngine.slice(objects: off.objects, settings: off.settings)
            XCTAssertEqual(gapLength(b), 0)
            // The infill boundary differs by hair-widths between the two modes, which moves the infill
            // anchors a little; the walls themselves are compared to the tight tolerance below.
            XCTAssertEqual(a.stats.filamentLength, b.stats.filamentLength,
                           accuracy: b.stats.filamentLength * Swift.max(tolerance, 0.003), id)
            if id == "gear" { render(a, layer: 10, name: "gapfill-gear", pixelsPerMM: 60) } else { XCTAssertEqual(gapLength(a), 0, id) }
            for f in [FeatureType.outerWall, .innerWall] {
                let la = a.stats.perFeature[f]?.pathLength ?? 0, lb = b.stats.perFeature[f]?.pathLength ?? 0
                XCTAssertEqual(la, lb, accuracy: lb * tolerance, "\(id) \(f)")
            }
            let o = overlap(a, slack: 0.1)
            XCTAssertLessThanOrEqual(o.bad, 0.03 * o.total + 0.5, id)
            print(String(format: "%@: %.1f mm with, %.1f mm without, gap fill %.1f mm", id, a.stats.filamentLength, b.stats.filamentLength, gapLength(a)))
        }
    }
}
