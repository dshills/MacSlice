import XCTest
import simd
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceEngine

/// Sparse infill patterns: they belong to the object they fill, come out symmetric in a symmetric
/// part, have the density their geometry says they should, and (concentric) bond to the wall.
final class SparsePatternTests: XCTestCase {
    static let patterns: [InfillPattern] = [.lines, .grid, .triangles, .cubic, .gyroid, .honeycomb, .concentric]

    // MARK: Helpers

    func settings(_ pattern: InfillPattern) -> PrintSettings {
        var s = ProfileLibrary.defaultSettings
        s.process.adhesionType = .none
        s.process.elephantFootCompensation = 0
        s.process.wallCount = 2
        s.process.lineWidth = 0.45
        s.process.outerWallLineWidth = 0.45
        s.process.firstLayerLineWidth = 0.45
        s.process.infillLineWidth = 0.45
        s.process.infillDensity = 15
        s.process.infillPattern = pattern
        s.filament.flowRatio = 1
        return s
    }

    /// Centre distance of fused infill lines for these settings (0.45 wide, 0.2 high).
    static let lane = 0.45 - 0.2 * (1 - Double.pi / 4)

    /// A project with one box per entry, each moved by its offset from where the bed put it.
    func project(_ pattern: InfillPattern, size: SIMD2<Double>, height: Double = 6,
                 offsets: [SIMD2<Double>]) -> ProjectModel {
        var m = ProjectModel(settings: settings(pattern))
        for (k, offset) in offsets.enumerated() {
            m.addMesh(Mesh.welded(triangleSoup: GapFillTests.box(0, 0, size.x, size.y, z1: height), name: "box\(k)"),
                      name: "box\(k)")
            m.objects[k].position.x += Float(offset.x)
            m.objects[k].position.y += Float(offset.y)
        }
        return m
    }

    func centre(_ object: SceneObject) -> SIMD2<Double> {
        let b = object.worldBounds()
        return SIMD2(Double(b.min.x + b.max.x) / 2, Double(b.min.y + b.max.y) / 2)
    }

    struct Cell: Hashable {
        var x: Int32, y: Int32
    }

    static let cellSize = 0.2

    /// The cells a set of polylines passes through, where `keep` says so.
    static func cells(_ paths: [[Vec2]], keep: (Vec2) -> Bool = { _ in true }) -> Set<Cell> {
        var out = Set<Cell>()
        for path in paths where path.count >= 2 {
            for k in 1..<path.count {
                let a = path[k - 1], b = path[k]
                let steps = Swift.max(1, Int((dist(a, b) / 0.05).rounded(.up)))
                for i in 0...steps {
                    let p = a + (b - a) * (Double(i) / Double(steps))
                    if keep(p) {
                        out.insert(Cell(x: Int32((p.x / cellSize).rounded()), y: Int32((p.y / cellSize).rounded())))
                    }
                }
            }
        }
        return out
    }

    /// Sparse infill of every layer as polylines relative to `centre`, keeping only what lies within
    /// `reach` of it in X and Y.
    func sparse(_ r: SliceResult, around centre: SIMD2<Double>, reach: Double) -> [[[Vec2]]] {
        var out: [[[Vec2]]] = []
        for layer in r.layers {
            var paths: [[Vec2]] = []
            var prev = Vec2(Double(layer.start.x), Double(layer.start.y)) - Vec2(centre.x, centre.y)
            var open = false
            for m in layer.moves {
                let p = Vec2(Double(m.x), Double(m.y)) - Vec2(centre.x, centre.y)
                if m.feature == .sparseInfill, m.e > 0, abs(p.x) <= reach, abs(p.y) <= reach {
                    if open {
                        paths[paths.count - 1].append(p)
                    } else {
                        paths.append([prev, p])
                    }
                    open = true
                } else {
                    open = false
                }
                prev = p
            }
            out.append(paths)
        }
        return out
    }

    /// Share of the cells of `a` and `b` that have no cell of the other set on them or next to them.
    static func mismatch(_ a: Set<Cell>, _ b: Set<Cell>) -> Double {
        func missing(_ from: Set<Cell>, in other: Set<Cell>) -> Int {
            var n = 0
            for c in from {
                var found = false
                search: for dx in Int32(-1)...1 {
                    for dy in Int32(-1)...1 where other.contains(Cell(x: c.x + dx, y: c.y + dy)) {
                        found = true
                        break search
                    }
                }
                if !found { n += 1 }
            }
            return n
        }
        let total = a.count + b.count
        return total == 0 ? 0 : Double(missing(a, in: b) + missing(b, in: a)) / Double(total)
    }

    static func length(_ paths: [[Vec2]]) -> Double {
        paths.reduce(0) { $0 + openLength($1) }
    }

    /// Length of the parts of the polylines that lie inside the square |x|, |y| < half about `centre`.
    static func length(_ paths: [[Vec2]], within half: Double, of centre: Vec2) -> Double {
        var total = 0.0
        for path in paths where path.count >= 2 {
            for k in 1..<path.count {
                let a = path[k - 1] - centre, d = path[k] - path[k - 1]
                // Clip the segment a + t·d, 0 ≤ t ≤ 1, to the square.
                var t0 = 0.0, t1 = 1.0
                for (p, q) in [(-d.x, a.x + half), (d.x, half - a.x), (-d.y, a.y + half), (d.y, half - a.y)] {
                    if abs(p) < 1e-12 {
                        if q < 0 { t1 = -1 }
                    } else if p < 0 {
                        t0 = Swift.max(t0, q / p)
                    } else {
                        t1 = Swift.min(t1, q / p)
                    }
                }
                if t1 > t0 { total += (t1 - t0) * (d.x * d.x + d.y * d.y).squareRoot() }
            }
        }
        return total
    }

    static func square(half: Double, centre: Vec2) -> [Vec2] {
        [Vec2(centre.x - half, centre.y - half), Vec2(centre.x + half, centre.y - half),
         Vec2(centre.x + half, centre.y + half), Vec2(centre.x - half, centre.y + half)]
    }

    /// The raw pattern in a square, anchored the way the slicer anchors it.
    static func pattern(_ pattern: InfillPattern, half: Double, centre: Vec2, spacing: Double,
                        layer: Int, z: Double, origin: Vec2? = nil) -> [[Vec2]] {
        let polygons = [square(half: half, centre: centre)]
        return Fill.sparse(pattern: pattern, region: Region(polygons: polygons), polygons: polygons,
                           edges: EdgeSet(polygons: polygons), lineSpacing: spacing, baseAngle: .pi / 4,
                           layerIndex: layer, z: z, anchorWidth: 0.45, lane: lane, origin: origin ?? centre)
    }

    // MARK: The pattern belongs to the object

    /// The same box at three places on the bed: the same amount of infill, laid out the same way
    /// relative to the box.
    func testEveryPatternIsIndependentOfBedPosition() throws {
        let size = SIMD2<Double>(20, 20)
        let offsets: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(-63.7, 47.3), SIMD2(58.37, -63.09)]
        for pattern in Self.patterns {
            var filament: [Double] = []
            var layouts: [[Set<Cell>]] = []
            for offset in offsets {
                let m = project(pattern, size: size, offsets: [offset])
                let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
                XCTAssertTrue(r.warnings.isEmpty, "\(pattern) \(offset): \(r.warnings)")
                filament.append(r.stats.perFeature[.sparseInfill]?.filamentLength ?? 0)
                layouts.append(sparse(r, around: centre(m.objects[0]), reach: 12).map { Self.cells($0) })
            }
            XCTAssertGreaterThan(filament[0], 20, "\(pattern)")
            var worst = 0.0
            for k in 1..<offsets.count {
                XCTAssertEqual(filament[k], filament[0], accuracy: filament[0] * 0.001, "\(pattern) at \(offsets[k])")
                XCTAssertEqual(layouts[k].count, layouts[0].count)
                for (a, b) in zip(layouts[0], layouts[k]) { worst = Swift.max(worst, Self.mismatch(a, b)) }
            }
            XCTAssertLessThan(worst, 0.005, "\(pattern): layout differs between bed positions")
            print(String(format: "%@: sparse filament %.2f / %.2f / %.2f mm, worst layout mismatch %.3f %%",
                         "\(pattern)", filament[0], filament[1], filament[2], worst * 100))
        }
    }

    /// Three boxes that share a slot are sliced together as one part. Each still gets the pattern of
    /// a box printed alone, laid out from its own centre.
    func testObjectsOfOnePartEachCarryTheirOwnPattern() throws {
        let size = SIMD2<Double>(20, 20)
        let offsets: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(-41.3, 17.9), SIMD2(33.7, -3.1)]
        for pattern in Self.patterns {
            let single = project(pattern, size: size, offsets: [SIMD2(0, 0)])
            let alone = try SliceEngine.slice(objects: single.objects, settings: single.settings)
            let reference = sparse(alone, around: centre(single.objects[0]), reach: 12).map { Self.cells($0) }
            let one = alone.stats.perFeature[.sparseInfill]?.filamentLength ?? 0

            let m = project(pattern, size: size, offsets: offsets)
            let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
            let all = r.stats.perFeature[.sparseInfill]?.filamentLength ?? 0
            XCTAssertEqual(all, 3 * one, accuracy: 3 * one * 0.001, "\(pattern)")
            var worst = 0.0
            for object in m.objects {
                let layout = sparse(r, around: centre(object), reach: 12).map { Self.cells($0) }
                XCTAssertEqual(layout.count, reference.count)
                for (a, b) in zip(reference, layout) { worst = Swift.max(worst, Self.mismatch(a, b)) }
            }
            XCTAssertLessThan(worst, 0.005, "\(pattern): a box in a group is filled differently from a box alone")
        }
    }

    /// Which model an island of a multi-model part is filled from.
    func testFootprintOwner() {
        func check(shift: Vec2) {
            func f(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> Footprint {
                Footprint(min: Vec2(x0, y0) + shift, max: Vec2(x1, y1) + shift)
            }
            func owner(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double, _ among: [Footprint]) -> Int? {
                Footprint.owner(of: Vec2(x0, y0) + shift, Vec2(x1, y1) + shift, among: among)
            }
            XCTAssertNil(owner(0, 0, 1, 1, []))
            XCTAssertEqual(owner(500, 500, 501, 501, [f(0, 0, 10, 10)]), 0)
            // Apart: the one the island lies in.
            let apart = [f(0, 0, 20, 20), f(30, 0, 50, 20), f(0, 30, 20, 50)]
            XCTAssertEqual(owner(1, 1, 19, 19, apart), 0)
            XCTAssertEqual(owner(31, 1, 49, 19, apart), 1)
            XCTAssertEqual(owner(3, 33, 9, 41, apart), 2)
            // A small model inside the bounding box of a large one: the small one owns what lies in it.
            let nested = [f(0, 0, 100, 100), f(40, 40, 60, 60)]
            XCTAssertEqual(owner(45, 45, 55, 55, nested), 1)
            XCTAssertEqual(owner(5, 5, 30, 30, nested), 0)
            XCTAssertEqual(owner(41, 41, 59, 59, nested.reversed()), 0)
            // Overlapping models: the one that covers more of the island, and the first when they tie.
            let overlapping = [f(0, 0, 50, 50), f(40, 0, 90, 50)]
            XCTAssertEqual(owner(10, 10, 45, 40, overlapping), 0)
            XCTAssertEqual(owner(44, 10, 80, 40, overlapping), 1)
            XCTAssertEqual(owner(42, 10, 48, 40, overlapping), 0)
        }
        check(shift: Vec2(0, 0))
        check(shift: Vec2(123.4, -56.7))
    }

    // MARK: Symmetry

    /// A square box is the same after half a turn about its centre, and so is its infill: lines, grid
    /// and triangles put a line of every direction through the centre, the honeycomb a hexagon, and
    /// concentric loops follow the outline. (Cubic and gyroid are cuts through a solid pattern that
    /// drifts with height, so a single layer of theirs has no such symmetry.) The joints along the
    /// wall are free to differ, so the comparison leaves out a band next to the wall.
    func testSymmetricPartGetsSymmetricInfill() throws {
        for pattern in [InfillPattern.lines, .grid, .triangles, .honeycomb, .concentric] {
            let m = project(pattern, size: SIMD2(24, 24), offsets: [SIMD2(-37.3, 21.9)])
            let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
            let layers = sparse(r, around: centre(m.objects[0]), reach: 13)
            var worstHalf = 0.0, worstQuarter = 0.0
            var filled = 0
            for paths in layers where !paths.isEmpty {
                let cells = Self.cells(paths) { abs($0.x) < 9.5 && abs($0.y) < 9.5 }
                guard cells.count > 50 else { continue }
                filled += 1
                worstHalf = Swift.max(worstHalf, Self.mismatch(cells, Set(cells.map { Cell(x: -$0.x, y: -$0.y) })))
                worstQuarter = Swift.max(worstQuarter, Self.mismatch(cells, Set(cells.map { Cell(x: -$0.y, y: $0.x) })))
            }
            XCTAssertGreaterThan(filled, 10, "\(pattern)")
            XCTAssertLessThan(worstHalf, 0.01, "\(pattern): infill is not symmetric about the centre of the box")
            // A square is also the same after a quarter turn; so are the grid and the loops.
            if pattern == .grid || pattern == .concentric {
                XCTAssertLessThan(worstQuarter, 0.01, "\(pattern): infill changes under a quarter turn")
            }
        }
    }

    // MARK: Density

    /// Line length per area in the middle of a large square, against what the geometry of each
    /// pattern gives for a line spacing `s`:
    /// - lines, grid, triangles, cubic: n directions, each `n·s` apart → 1/s;
    /// - concentric: loops `s` apart → 1/s;
    /// - honeycomb: hexagons 2·s across the flats (area 2√3·s²), each with one wall two lines thick
    ///   and two walls one line thick to itself;
    /// - gyroid: a plane cuts a surface of area S per volume in π/4·S of line per area, and the gyroid
    ///   has S = 3.0915 / period.
    func testDensityMatchesTheGeometry() {
        let s = 2.0, half = 60.0, window = 43.0
        let centre = Vec2(37, -12)
        for pattern in Self.patterns {
            var expected = 1 / s
            var samples: [(layer: Int, z: Double)] = [(0, 0.2), (1, 0.4), (2, 0.6)]
            switch pattern {
            case .honeycomb:
                let side = 2 * s / 3.0.squareRoot()
                let xo = Self.lane / 2, yo = xo / 3.0.squareRoot()
                let slanted = ((s - 2 * xo) * (s - 2 * xo) + (side / 2 - 2 * yo) * (side / 2 - 2 * yo)).squareRoot()
                expected = (2 * (side + 2 * yo) + 2 * slanted) / (2 * 3.0.squareRoot() * s * s)
            case .gyroid:
                let period = s * Fill.gyroidPeriodFactor
                expected = Double.pi / 4 * 3.0915 / period
                samples = (0..<16).map { ($0, (Double($0) + 0.5) / 16 * period) }
            case .cubic:
                samples = [(0, 0.2), (1, 1.7), (2, 3.3), (3, 7.9)]
            default:
                break
            }
            var total = 0.0
            for sample in samples {
                let lines = Self.pattern(pattern, half: half, centre: centre, spacing: s, layer: sample.layer, z: sample.z)
                total += Self.length(lines, within: window, of: centre)
            }
            let density = total / Double(samples.count) / (4 * window * window)
            XCTAssertEqual(density, expected, accuracy: expected * 0.02, "\(pattern)")
            print(String(format: "%@: %.4f mm/mm², nominal %.4f (%+.2f %%)", "\(pattern)", density, expected,
                         (density / expected - 1) * 100))
        }
    }

    /// 100 % is solid whatever the pattern of straight lines: the spacing is that of fused lines.
    func testFullDensityIsSolid() {
        let centre = Vec2(-8, 51)
        for pattern in [InfillPattern.lines, .grid, .triangles, .cubic] {
            let lines = Self.pattern(pattern, half: 40, centre: centre, spacing: Self.lane, layer: 1, z: 2.2)
            let density = Self.length(lines, within: 30, of: centre) / (60 * 60)
            XCTAssertEqual(density * Self.lane, 1, accuracy: 0.02, "\(pattern)")
        }
    }

    // MARK: Solid patterns stay whole

    /// Cubic and gyroid are cuts through a pattern that fills space, so one layer's lines lie on or
    /// next to the lines of the layer below, wherever the pattern is laid out from.
    func testSolidPatternsContinueFromLayerToLayer() {
        let centre = Vec2(40, 25), s = 0.45 / 0.15
        for pattern in [InfillPattern.cubic, .gyroid] {
            var worst = 1.0
            for k in 0..<30 {
                let z0 = 0.2 * Double(k + 1), z1 = z0 + 0.2
                let below = Self.cells(Self.pattern(pattern, half: 30, centre: centre, spacing: s, layer: k, z: z0)) {
                    abs($0.x - centre.x) < 28 && abs($0.y - centre.y) < 28
                }
                let above = Self.cells(Self.pattern(pattern, half: 30, centre: centre, spacing: s, layer: k + 1, z: z1)) {
                    abs($0.x - centre.x) < 26 && abs($0.y - centre.y) < 26
                }
                // Share of the upper layer's cells with a lower-layer cell within two cells (0.4 mm).
                var supported = 0
                for c in above {
                    var found = false
                    search: for dx in Int32(-2)...2 {
                        for dy in Int32(-2)...2 where below.contains(Cell(x: c.x + dx, y: c.y + dy)) {
                            found = true
                            break search
                        }
                    }
                    if found { supported += 1 }
                }
                XCTAssertGreaterThan(above.count, 200, "\(pattern) layer \(k)")
                worst = Swift.min(worst, Double(supported) / Double(Swift.max(1, above.count)))
            }
            // Cubic lines move 0.14 mm a layer. The gyroid's waves swing faster where they change
            // direction, so a small share of a layer there bridges a little further.
            XCTAssertGreaterThan(worst, pattern == .cubic ? 0.99 : 0.85, "\(pattern)")
            print(String(format: "%@: at least %.1f %% of a layer lies on the one below", "\(pattern)", worst * 100))
        }
    }

    /// The pattern as a whole moves with its origin: the same lines, shifted.
    func testPatternFollowsItsOrigin() {
        let s = 0.45 / 0.15
        let a = Vec2(0, 0), b = Vec2(71.23, -18.61)
        for pattern in Self.patterns {
            for (layer, z) in [(4, 1.0), (5, 1.2), (6, 1.4)] {
                let first = Self.pattern(pattern, half: 15, centre: a, spacing: s, layer: layer, z: z)
                let second = Self.pattern(pattern, half: 15, centre: b, spacing: s, layer: layer, z: z)
                XCTAssertFalse(first.isEmpty, "\(pattern)")
                XCTAssertEqual(Self.length(first), Self.length(second), accuracy: Self.length(first) * 0.001, "\(pattern)")
                let ca = Self.cells(first), cb = Self.cells(second.map { $0.map { $0 - b } })
                XCTAssertLessThan(Self.mismatch(ca, cb), 0.005, "\(pattern) layer \(layer)")
            }
        }
    }

    // MARK: Concentric

    /// Concentric infill is closed loops with no ends to hook, so its outermost loop has to do the
    /// bonding: it runs against the inner wall, close enough to fuse with it, and the loops inside
    /// step in by the line spacing of the density.
    // MARK: Travel

    struct TravelTally {
        /// Travel into, between and out of sparse infill paths, mm, and the retractions on those moves.
        var travel = 0.0
        var retractions = 0
        /// Sparse infill printed, mm.
        var line = 0.0
        /// The same travel if every layer's infill paths were taken nearest end first.
        var nearestFirst = 0.0
        var moves = 0
    }

    /// All travel that sparse infill causes: a travel move counts when the extrusion before it or the
    /// one after it is sparse infill.
    static func infillTravel(_ r: SliceResult) -> TravelTally {
        var t = TravelTally()
        struct Block {
            var entry: Vec2
            var paths: [(a: Vec2, b: Vec2)] = []
            var exit: Vec2?
        }
        var blocks: [Block] = []
        var prev = Vec2(0, 0)
        var lastExtruded = Vec2(0, 0)
        var pending = 0.0, pendingRetractions = 0, pendingMoves = 0
        var wasSparse = false, travelled = true
        for layer in r.layers {
            for m in layer.moves {
                let p = Vec2(Double(m.x), Double(m.y))
                defer { prev = p }
                if m.feature == .retract {
                    pendingRetractions += 1
                } else if m.feature == .travel {
                    pending += dist(prev, p)
                    if dist(prev, p) > 1e-6 { pendingMoves += 1 }
                    travelled = true
                } else if m.feature.isExtrusion, m.e > 0 {
                    let sparse = m.feature == .sparseInfill
                    if sparse || wasSparse {
                        t.travel += pending
                        t.retractions += pendingRetractions
                        t.moves += pendingMoves
                    }
                    if sparse {
                        t.line += dist(prev, p)
                        if !wasSparse { blocks.append(Block(entry: lastExtruded)) }
                        if !wasSparse || travelled {
                            blocks[blocks.count - 1].paths.append((prev, p))
                        } else {
                            blocks[blocks.count - 1].paths[blocks[blocks.count - 1].paths.count - 1].b = p
                        }
                    } else if wasSparse {
                        blocks[blocks.count - 1].exit = prev
                    }
                    pending = 0
                    pendingRetractions = 0
                    pendingMoves = 0
                    wasSparse = sparse
                    travelled = false
                    lastExtruded = p
                }
            }
        }
        for block in blocks {
            var left = block.paths
            var at = block.entry
            while !left.isEmpty {
                var best = 0, flip = false, bestD = Double.infinity
                for (k, path) in left.enumerated() {
                    if dist(at, path.a) < bestD { bestD = dist(at, path.a); best = k; flip = false }
                    if dist(at, path.b) < bestD { bestD = dist(at, path.b); best = k; flip = true }
                }
                let path = left.remove(at: best)
                t.nearestFirst += bestD
                at = flip ? path.a : path.b
            }
            if let exit = block.exit { t.nearestFirst += dist(at, exit) }
        }
        return t
    }

    /// Travel per metre of sparse infill on a gear, whose infill comes in several pieces per layer:
    /// the figures stay under what was measured when this was written. (There the order of the
    /// pieces also avoids moves across the gaps between teeth, which need a retraction.)
    func testInfillTravelStaysShort() throws {
        // Travel mm and retractions per metre of infill on the gear: as measured, plus a tenth.
        let bounds: [InfillPattern: (travel: Double, retractions: Double)] = [
            .grid: (385, 9.0), .lines: (190, 13.8), .triangles: (162, 4.8),
            .cubic: (292, 9.6), .gyroid: (250, 6.8), .honeycomb: (298, 1.5),
            .concentric: (118, 4.4),
        ]
        var report = ""
        for pattern in InfillPattern.allCases {
            var m = ProjectModel(settings: settings(pattern))
            m.addMesh(Mesh.welded(triangleSoup: InfillAnchorTests.starPrism(InfillAnchorTests.gearOutline(), height: 6), name: "gear"),
                      name: "gear")
            let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
            let t = Self.infillTravel(r)
            XCTAssertGreaterThan(t.line, 1000, "\(pattern)")
            let metres = t.line / 1000
            let perMetre = t.travel / metres, retractions = Double(t.retractions) / metres
            if let bound = bounds[pattern] {
                XCTAssertLessThan(perMetre, bound.travel, "\(pattern): travel per metre of infill")
                XCTAssertLessThan(retractions, bound.retractions, "\(pattern): retractions per metre of infill")
            }
            report += String(format: "  %@: %.2f m infill, %d travel moves, %.0f mm travel, %.1f mm/m, %d retractions, %.2f /m\n",
                             "\(pattern)", metres, t.moves, t.travel, perMetre, t.retractions, retractions)
        }
        print("infill travel on a gear:\n" + report)
    }

    /// In a box no move between infill paths crosses a wall, so only the distance counts: the order
    /// the paths are printed in needs less travel than taking the nearest end first.
    func testInfillPathsAreOrderedForTheLeastTravel() throws {
        var report = ""
        var actual = 0.0, greedy = 0.0
        for pattern in InfillPattern.allCases where pattern != .concentric {
            let m = project(pattern, size: SIMD2(40, 25), offsets: [SIMD2(0, 0)])
            let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
            let t = Self.infillTravel(r)
            XCTAssertGreaterThan(t.line, 1000, "\(pattern)")
            XCTAssertLessThan(t.travel, t.nearestFirst * 1.02 + 1, "\(pattern): more travel than nearest first")
            actual += t.travel
            greedy += t.nearestFirst
            report += String(format: "  %@: %d travel moves, %.0f mm travel, nearest first %.0f mm\n",
                             "\(pattern)", t.moves, t.travel, t.nearestFirst)
        }
        print("infill travel in a box:\n" + report)
        // Most layers of a box hold a single path, where there is nothing to choose; cubic has several.
        XCTAssertLessThan(actual, greedy * 0.99, "ordering the infill paths saves no travel over nearest first")
    }

    /// A concentric loop starts at its point nearest the nozzle: the move into the infill is a step
    /// off the wall, and the moves from loop to loop are no longer than loop corner to loop corner.
    func testConcentricLoopsStartNearTheNozzle() throws {
        // A box turned a little, so that no loop starts at a vertex by chance.
        var m = ProjectModel(settings: settings(.concentric))
        m.addMesh(Mesh.welded(triangleSoup: InfillAnchorTests.box(length: 30, width: 24, height: 6, degrees: 17), name: "box"),
                  name: "box")
        let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
        let spacing = Self.lane / 0.15
        var hops = 0, entries = 0
        for layer in r.layers {
            var prev = Vec2(Double(layer.start.x), Double(layer.start.y))
            var pending = 0.0
            var before: FeatureType?
            for mv in layer.moves {
                let p = Vec2(Double(mv.x), Double(mv.y))
                defer { prev = p }
                if mv.feature == .travel {
                    pending += dist(prev, p)
                } else if mv.feature.isExtrusion, mv.e > 0 {
                    if mv.feature == .sparseInfill, pending > 0, let before {
                        if before == .sparseInfill {
                            hops += 1
                            // From a corner the nearest point of the next loop is its corner.
                            XCTAssertLessThan(pending, spacing * 1.45, "layer \(layer.index): step between loops")
                        } else {
                            entries += 1
                            XCTAssertLessThan(pending, 1.5, "layer \(layer.index): move into the infill")
                        }
                    }
                    pending = 0
                    before = mv.feature
                }
            }
        }
        XCTAssertGreaterThan(hops, 30)
        XCTAssertGreaterThan(entries, 10)
    }

    func testConcentricOuterLoopBondsToTheWall() throws {
        let m = project(.concentric, size: SIMD2(24, 24), offsets: [SIMD2(12.5, -7.5)])
        let r = try SliceEngine.slice(objects: m.objects, settings: m.settings)
        let c = centre(m.objects[0])
        var checked = 0
        for layer in r.layers {
            // Half-size of every closed path of the layer, by feature.
            var prev = Vec2(Double(layer.start.x), Double(layer.start.y))
            var paths: [(feature: FeatureType, pts: [Vec2])] = []
            var open = false
            for mv in layer.moves {
                let p = Vec2(Double(mv.x), Double(mv.y))
                if mv.feature.isExtrusion, mv.e > 0 {
                    if open, paths[paths.count - 1].feature == mv.feature {
                        paths[paths.count - 1].pts.append(p)
                    } else {
                        paths.append((mv.feature, [prev, p]))
                    }
                    open = true
                } else {
                    open = false
                }
                prev = p
            }
            func halfSize(_ pts: [Vec2]) -> Double {
                pts.reduce(0) { Swift.max($0, Swift.max(abs($1.x - c.x), abs($1.y - c.y))) }
            }
            let loops = paths.filter { $0.feature == .sparseInfill }
            // The layer under the first solid layer has one solid line along the wall (the ledge that
            // the bridge infill above rests on); there the loops bond to that line.
            guard !loops.isEmpty,
                  let wall = paths.filter({ $0.feature == .innerWall || $0.feature == .solidInfill })
                      .map({ halfSize($0.pts) }).min() else { continue }
            checked += 1
            for loop in loops {
                XCTAssertLessThan(dist(loop.pts[0], loop.pts[loop.pts.count - 1]), 0.05, "layer \(layer.index): open loop")
            }
            let sizes = loops.map { halfSize($0.pts) }.sorted(by: >)
            // Centre line of the outermost loop to centre line of the inner wall.
            let gap = wall - sizes[0]
            XCTAssertLessThanOrEqual(gap, Self.lane, "layer \(layer.index): the outer loop does not reach the wall")
            XCTAssertGreaterThanOrEqual(gap, Self.lane * 0.5, "layer \(layer.index): the outer loop lies on the wall")
            XCTAssertGreaterThanOrEqual(sizes.count, 3)
            for k in 1..<sizes.count {
                XCTAssertEqual(sizes[k - 1] - sizes[k], Self.lane / 0.15, accuracy: 0.03, "layer \(layer.index)")
            }
        }
        XCTAssertGreaterThan(checked, 10)
    }
}
