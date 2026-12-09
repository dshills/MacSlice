import XCTest
import simd
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceEngine

/// The motion planner behind the print-time estimate.
final class TimeEstimateTests: XCTestCase {
    /// X/Y 200 mm/s, 1000 mm/s², jerk 8; Z 12 mm/s, 200 mm/s², jerk 0.4; E 120 mm/s, 5000 mm/s², jerk 4.5;
    /// retract 1250 mm/s². These are the Original Prusa MK3S machine limits.
    static let mk3s = MotionLimits(maxFeed: SIMD4(200, 200, 12, 120), maxAccel: SIMD4(1000, 1000, 200, 5000),
                                   jerk: SIMD4(8, 8, 0.4, 4.5), retractAccel: 1250)

    func times(_ blocks: [MotionBlock], limits: MotionLimits = TimeEstimateTests.mk3s) -> (total: Double, each: [Float]) {
        var d: [Float] = []
        let t = MotionPlanner.plan(blocks, limits: limits, durations: &d)
        return (t, d)
    }

    func block(_ x: Float, _ y: Float, _ z: Float = 0, e: Float = 0, feed: Float, accel: Float = 1000) -> MotionBlock {
        MotionBlock(delta: SIMD4(x, y, z, e), feed: feed, accel: accel)
    }

    // MARK: Marlin model (classic jerk)

    func testStraightLineReachesCruiseSpeed() {
        // 100 mm at 50 mm/s, 1000 mm/s², starting and stopping at the 8 mm/s jerk speed:
        // 1.218 mm and 0.042 s to speed up, the same to brake, 97.564 mm at 50 mm/s between.
        let t = times([block(100, 0, feed: 50)])
        XCTAssertEqual(t.total, 2.03528, accuracy: 1e-4)
    }

    func testShortSegmentNeverReachesCruiseSpeed() {
        // 1 mm is too short for 50 mm/s: peak² = (2·1000·1 + 8² + 8²) / 2 → 32.62 mm/s.
        let t = times([block(1, 0, feed: 50)])
        XCTAssertEqual(t.total, 2 * (1064.0.squareRoot() - 8) / 1000, accuracy: 1e-5)
        XCTAssertEqual(t.total, 0.049238, accuracy: 1e-5)
    }

    func testCollinearMovesJoinAtFullSpeed() {
        let one = times([block(100, 0, feed: 50)]).total
        let two = times([block(50, 0, feed: 50), block(50, 0, feed: 50)])
        XCTAssertEqual(two.total, one, accuracy: 1e-4)
        XCTAssertEqual(Double(two.each[0]), Double(two.each[1]), accuracy: 1e-4)
    }

    func testRightAngleCornerIsLimitedByJerk() {
        // X stops and Y starts: each axis changes by the junction speed, so the corner is taken at 8 mm/s
        // and each 50 mm leg costs what a stand-alone move would.
        let t = times([block(50, 0, feed: 50), block(0, 50, feed: 50)])
        XCTAssertEqual(Double(t.each[0]), 1.03528, accuracy: 1e-4)
        XCTAssertEqual(t.total, 2.07056, accuracy: 2e-4)
    }

    func testShallowCornerCarriesMoreSpeed() {
        // 45°: Y starts at 0.7071 v, so v = 8 / 0.7071 = 11.31 mm/s through the corner.
        let r = Float(0.5).squareRoot()
        let t = times([block(50, 0, feed: 50), block(50 * r, 50 * r, feed: 50)])
        XCTAssertEqual(t.total, 2.065213, accuracy: 2e-4)
    }

    func testReversalCountsTheLargerSpeedNotTheSum() {
        // Firmware treats a reversing axis as stop-and-start: 8 mm/s, not 4.
        let t = times([block(50, 0, feed: 50), block(-50, 0, feed: 50)])
        XCTAssertEqual(t.total, 2.07056, accuracy: 2e-4)
    }

    func testSlowerMoveSetsTheJunctionSpeed() {
        // 50 mm/s into 20 mm/s on one line: the junction runs at 20, no faster.
        let t = times([block(50, 0, feed: 50), block(50, 0, feed: 20)])
        // Leg 1: 8 → 50 (1.218 mm, 0.042 s), 50 → 20 (1.05 mm, 0.03 s), 47.732 mm at 50.
        // Leg 2: 20 → 8 (0.168 mm, 0.012 s), 49.832 mm at 20.
        XCTAssertEqual(Double(t.each[0]), 0.042 + 0.03 + 47.732 / 50, accuracy: 1e-4)
        XCTAssertEqual(Double(t.each[1]), 0.012 + 49.832 / 20, accuracy: 1e-4)
    }

    func testRetractIsLimitedByExtruderAcceleration() {
        // 0.8 mm at 35 mm/s and 1250 mm/s² from the 4.5 mm/s extruder jerk: peaks at 31.94 mm/s.
        let t = times([block(0, 0, e: -0.8, feed: 35)])
        XCTAssertEqual(t.total, 2 * (1020.25.squareRoot() - 4.5) / 1250, accuracy: 1e-5)
        XCTAssertEqual(t.total, 0.043906, accuracy: 1e-5)
    }

    func testZMovesUseTheZAxisLimits() {
        // A 0.4 mm hop: 200 mm/s² and 0.4 mm/s jerk, never reaching 12 mm/s.
        XCTAssertEqual(times([block(0, 0, 0.4, feed: 12)]).total, 0.085532, accuracy: 1e-5)
        // 10 mm asked for at 50 mm/s runs at the axis limit of 12 mm/s.
        XCTAssertEqual(times([block(0, 0, 10, feed: 50)]).total, 0.88940, accuracy: 1e-4)
    }

    func testStandstillBlocksTakeNoTime() {
        let t = times([block(0, 0, feed: 50), block(10, 0, feed: 50), block(0, 0, feed: 50)])
        XCTAssertEqual(t.each[0], 0)
        XCTAssertEqual(t.each[2], 0)
        XCTAssertEqual(t.total, times([block(10, 0, feed: 50)]).total, accuracy: 1e-6)
    }

    // MARK: Klipper model (square corner velocity)

    static let klipper = MotionLimits(maxFeed: SIMD4(300, 300, 20, 120), maxAccel: SIMD4(5000, 5000, 500, 5000),
                                      jerk: SIMD4(9, 9, 0.4, 4.5), retractAccel: 5000, squareCornerVelocity: 5)

    func testKlipperLineStartsAndStopsAtRest() {
        // 100 mm at 100 mm/s, 2000 mm/s²: 2.5 mm and 0.05 s each end, 95 mm at speed.
        let t = times([block(100, 0, feed: 100, accel: 2000)], limits: Self.klipper)
        XCTAssertEqual(t.total, 1.05, accuracy: 1e-4)
    }

    func testKlipperShortMoveCruisesHalfItsLength() {
        // minimum_cruise_ratio 0.5: a 1 mm move peaks at √(1 · 2000 / 2) = 31.6 mm/s and holds it for 0.5 mm.
        let t = times([block(1, 0, feed: 100, accel: 2000)], limits: Self.klipper)
        XCTAssertEqual(t.total, 3 * 0.0158114, accuracy: 1e-5)
    }

    func testKlipperRightAngleCornerRunsAtSquareCornerVelocity() {
        // Each 50 mm leg: 0 ↔ 100 mm/s at one end (2.5 mm, 0.05 s), 5 ↔ 100 mm/s at the corner (2.49375 mm, 0.0475 s).
        let t = times([block(50, 0, feed: 100, accel: 2000), block(0, 50, feed: 100, accel: 2000)], limits: Self.klipper)
        // 45.00625 mm at 100 mm/s between: 0.05 + 0.0475 + 0.4500625 s a leg.
        XCTAssertEqual(t.total, 2 * 0.5475625, accuracy: 2e-4)
    }

    func testKlipperReversalStops() {
        let t = times([block(50, 0, feed: 100, accel: 2000), block(-50, 0, feed: 100, accel: 2000)], limits: Self.klipper)
        XCTAssertEqual(t.total, 2 * 0.55, accuracy: 2e-4)
    }

    // MARK: Engine

    func mk3sSettings() -> PrintSettings {
        PrintSettings(printer: ProfileLibrary.printer(id: "prusa-mk3s")!,
                      filament: ProfileLibrary.filaments.first { $0.id == "prusament-pla" }!,
                      process: ProfileLibrary.processes.first { $0.id == "mk3s-quality-020" }!)
    }

    func testPrinterProfileBecomesMachineLimits() {
        let mk3s = MotionLimits(printer: ProfileLibrary.printer(id: "prusa-mk3s")!)
        XCTAssertEqual(mk3s.maxFeed, SIMD4(200, 200, 12, 120))
        XCTAssertEqual(mk3s.maxAccel, SIMD4(1000, 1000, 200, 5000))
        XCTAssertEqual(mk3s.jerk, SIMD4(8, 8, 0.4, 4.5))
        XCTAssertEqual(mk3s.retractAccel, 1250)
        XCTAssertNil(mk3s.squareCornerVelocity)
        XCTAssertEqual(MotionLimits(printer: ProfileLibrary.printer(id: "voron-24-350")!).squareCornerVelocity, 5)
    }

    func testEstimateRunsMovesThroughThePlanner() {
        let cfg = Cfg(mk3sSettings())
        // Layer 1, sparse infill at 1000 mm/s²: a 100 mm line, a retraction, a travel back.
        var moves = [
            ToolMove(x: 100, y: 0, z: 0.4, e: 3.3, feedrate: 50, width: 0.45, height: 0.2, feature: .sparseInfill),
            ToolMove(x: 100, y: 0, z: 0.4, e: -0.8, feedrate: 35, width: 0, height: 0, feature: .retract),
            ToolMove(x: 0, y: 0, z: 0.4, e: 0, feedrate: 180, width: 0, height: 0, feature: .travel),
        ]
        let total = ToolPlanner.estimate(&moves, start: Vec3(0, 0, 0.4), cfg: cfg, layer: 1)
        let expected = times([block(100, 0, e: 3.3, feed: 50), block(0, 0, e: -0.8, feed: 35), block(-100, 0, feed: 180)])
        XCTAssertEqual(total, expected.total, accuracy: 1e-5)
        XCTAssertEqual(total, Double(moves.reduce(0) { $0 + $1.duration }), accuracy: 1e-4)
        // The line brakes to the extruder's 4.5 mm/s jerk speed for the retraction (8 → 50 → 4.5 mm/s),
        // and the retraction hands over to the travel at the travel's 8 mm/s start speed.
        XCTAssertEqual(Double(moves[0].duration), 0.042 + 0.0455 + 97.5421 / 50, accuracy: 2e-4)
        XCTAssertEqual(Double(moves[1].duration), 0.041651, accuracy: 1e-4)
    }

    func testMinimumLayerTimeIsMet() throws {
        // A 20 mm cube prints a layer in about 10 s; Prusament PLA asks for 12 s.
        var model = ProjectModel(settings: mk3sSettings())
        model.addMesh(Primitives.make(id: "cube")!, name: "cube")
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let minTime = model.settings.filament.minLayerTime
        XCTAssertEqual(minTime, 12)
        var cooled = 0
        for layer in r.layers.dropFirst() {
            let floor = Float(model.settings.filament.minPrintSpeed)
            let atFloor = layer.moves.allSatisfy { !$0.feature.isExtrusion || $0.feedrate <= floor + 0.01 }
            if !atFloor { XCTAssertGreaterThanOrEqual(Double(layer.duration), minTime * 0.99, "layer \(layer.index)") }
            if Double(layer.duration) < minTime * 1.02 { cooled += 1 }
        }
        XCTAssertGreaterThan(cooled, r.layers.count / 2)
        // Slowed layers land on the minimum, not far beyond it.
        var free = model.settings
        free.filament.minLayerTime = 0
        let fast = try SliceEngine.slice(objects: model.objects, settings: free)
        XCTAssertGreaterThan(r.stats.totalTime, fast.stats.totalTime * 1.05)
        XCTAssertLessThan(r.stats.totalTime, fast.stats.totalTime * 1.35)
    }

    func testParserReadsMovesAndLimits() {
        let g = Self.parse("""
        M201 X1000 Y1000 Z200 E5000
        M203 X200 Y200 Z12 E120
        M204 S1250 T1250
        M205 X8.00 Y8.00 Z0.40 E4.50
        M83
        G1 Z0.2 F720
        ;LAYER_CHANGE
        ;TYPE:External perimeter
        M204 S800
        G1 X100 Y0 E3.3 F3000 ; a line
        G1 E-0.8 F2100
        G0 X0 Y0 F10800
        ; estimated printing time (normal mode) = 1h 2m 3s
        """)
        XCTAssertEqual(g.embedded, 3723)
        XCTAssertEqual(g.blocks.count, 4)
        XCTAssertEqual(g.labels, ["Z move", "External perimeter", "Retract", "Travel"])
        XCTAssertEqual(g.blocks[1].delta, SIMD4(100, 0, 0, 3.3))
        XCTAssertEqual(g.blocks[1].feed, 50)
        XCTAssertEqual(g.blocks[1].accel, 800)
        XCTAssertEqual(g.blocks[3].feed, 180)
        XCTAssertEqual(g.limits.jerk, SIMD4(8, 8, 0.4, 4.5))
        XCTAssertEqual(g.limits.retractAccel, 1250)
    }

    // MARK: Comparison harness

    struct ParsedGCode {
        var blocks: [MotionBlock] = []
        var limits = TimeEstimateTests.mk3s
        /// Seconds from the slicer's own `estimated printing time (normal mode)` comment.
        var embedded: Double?
        var moves: [[ToolMove]] = []
        var starts: [Vec3] = []
        /// Per block: the slicer's `;TYPE:` label for extrusions, else Travel / Z move / Retract / Unretract.
        var labels: [String] = []
        /// Per block: how many `;LAYER_CHANGE` markers came before it (0 = start G-code).
        var layerOf: [Int] = []
    }

    /// Reads the moves of a Marlin-flavoured G-code file the way a firmware planner sees them:
    /// G0/G1 with absolute XYZ, relative or absolute E, `M204` acceleration and `M201`/`M203`/`M205` limits.
    static func parse(_ text: String) -> ParsedGCode {
        var out = ParsedGCode()
        var pos = SIMD3<Float>(0, 0, 0)
        var eAbs: Float = 0
        var relativeE = false
        var feed: Float = 0
        var accelPrint: Float = 1250, accelTravel: Float = 1250
        let maxPrintAccel: Float = 1250, maxTravelAccel: Float = 1500
        var feature = FeatureType.travel
        var label = "Custom"
        var layerCount = 0
        var layerMoves: [ToolMove] = []
        var layerStart = Vec3(0, 0, 0)
        func words(_ s: Substring) -> [(Character, Float)] {
            s.split(separator: " ").compactMap { w in
                guard let c = w.first, let v = Float(w.dropFirst()) else { return nil }
                return (c, v)
            }
        }
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if raw.hasPrefix(";") {
                if raw.hasPrefix(";TYPE:") {
                    label = String(raw.dropFirst(6))
                    switch raw.dropFirst(6) {
                    case "Perimeter": feature = .innerWall
                    case "External perimeter": feature = .outerWall
                    case "Overhang perimeter", "Bridge infill": feature = .bridge
                    case "Internal infill": feature = .sparseInfill
                    case "Solid infill": feature = .solidInfill
                    case "Top solid infill": feature = .topSurface
                    case "Skirt/Brim": feature = .skirtBrim
                    case "Support material": feature = .support
                    case "Support material interface": feature = .supportInterface
                    case "Gap fill": feature = .gapFill
                    default: feature = .sparseInfill
                    }
                } else if raw.hasPrefix(";LAYER_CHANGE") {
                    layerCount += 1
                    if !layerMoves.isEmpty {
                        out.moves.append(layerMoves)
                        out.starts.append(layerStart)
                    }
                    layerMoves = []
                    layerStart = Vec3(pos.x, pos.y, pos.z)
                } else if raw.hasPrefix("; estimated printing time (normal mode) = ") {
                    var seconds = 0.0
                    for part in raw.dropFirst("; estimated printing time (normal mode) = ".count).split(separator: " ") {
                        guard let unit = part.last, let v = Double(part.dropLast()) else { continue }
                        seconds += v * (unit == "d" ? 86400 : unit == "h" ? 3600 : unit == "m" ? 60 : 1)
                    }
                    out.embedded = seconds
                }
                continue
            }
            let line = raw.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? raw
            guard let cmd = line.split(separator: " ").first else { continue }
            let args = words(line.dropFirst(cmd.count))
            switch cmd {
            case "G0", "G1":
                var target = pos
                var de: Float = 0
                for (c, v) in args {
                    switch c {
                    case "X": target.x = v
                    case "Y": target.y = v
                    case "Z": target.z = v
                    case "E":
                        de = relativeE ? v : v - eAbs
                        if !relativeE { eAbs = v }
                    case "F": feed = v / 60
                    default: break
                    }
                }
                let d = target - pos
                let moving = simd_length(d) > 1e-6
                guard moving || abs(de) > 1e-6 else { continue }
                // PrusaSlicer: a move with XYZ travel and no forward extrusion is a travel.
                let travel = moving && de <= 0
                out.blocks.append(MotionBlock(delta: SIMD4(d.x, d.y, d.z, de), feed: feed, accel: travel ? accelTravel : accelPrint))
                out.layerOf.append(layerCount)
                out.labels.append(!moving ? (de < 0 ? "Retract" : "Unretract")
                                  : de > 0 ? label : (abs(d.x) + abs(d.y) < 1e-6 ? "Z move" : (de < 0 ? "Wipe" : "Travel")))
                let f: FeatureType = !moving ? (de < 0 ? .retract : .unretract) : (de > 0 ? feature : .travel)
                layerMoves.append(ToolMove(x: target.x, y: target.y, z: target.z, e: moving && de < 0 ? 0 : de, feedrate: feed,
                                           width: 0.45, height: 0.2, feature: f))
                pos = target
            case "G92":
                for (c, v) in args where c == "E" { eAbs = v }
            case "M82": relativeE = false
            case "M83": relativeE = true
            case "M201":
                for (c, v) in args {
                    switch c {
                    case "X": out.limits.maxAccel.x = v
                    case "Y": out.limits.maxAccel.y = v
                    case "Z": out.limits.maxAccel.z = v
                    case "E": out.limits.maxAccel.w = v
                    default: break
                    }
                }
            case "M203":
                for (c, v) in args {
                    switch c {
                    case "X": out.limits.maxFeed.x = v
                    case "Y": out.limits.maxFeed.y = v
                    case "Z": out.limits.maxFeed.z = v
                    case "E": out.limits.maxFeed.w = v
                    default: break
                    }
                }
            case "M204":
                // Legacy Marlin form, as Prusa firmware reads it: S = print and travel, T = retract.
                var hasS = false
                for (c, v) in args where c == "S" {
                    hasS = true
                    accelPrint = Swift.min(v, maxPrintAccel)
                    accelTravel = Swift.min(v, maxTravelAccel)
                }
                for (c, v) in args {
                    if c == "T" { if hasS { out.limits.retractAccel = v } else { accelTravel = Swift.min(v, maxTravelAccel) } }
                    if c == "P" { accelPrint = Swift.min(v, maxPrintAccel) }
                    if c == "R" { out.limits.retractAccel = v }
                }
            case "M205":
                for (c, v) in args {
                    switch c {
                    case "X": out.limits.jerk.x = v
                    case "Y": out.limits.jerk.y = v
                    case "Z": out.limits.jerk.z = v
                    case "E": out.limits.jerk.w = v
                    default: break
                    }
                }
            default:
                break
            }
        }
        if !layerMoves.isEmpty {
            out.moves.append(layerMoves)
            out.starts.append(layerStart)
        }
        return out
    }

    /// Runs the estimator over G-code another slicer produced and prints both estimates.
    /// `MACSLICE_ESTIMATE_GCODE=/path/a.gcode,/path/b.gcode swift test --filter testCompareWithEmbeddedEstimate`
    func testCompareWithEmbeddedEstimate() throws {
        guard let list = ProcessInfo.processInfo.environment["MACSLICE_ESTIMATE_GCODE"], !list.isEmpty else {
            throw XCTSkip("set MACSLICE_ESTIMATE_GCODE to compare against another slicer's G-code")
        }
        let settings = PrintSettings(printer: ProfileLibrary.printer(id: "prusa-mk3s")!,
                                     filament: ProfileLibrary.filaments.first { $0.id == "prusament-pla" }!,
                                     process: ProfileLibrary.processes.first { $0.id == "mk3s-quality-020" }!)
        let cfg = Cfg(settings)
        for path in list.split(separator: ",") {
            let text = try String(contentsOfFile: String(path), encoding: .utf8)
            let g = Self.parse(text)
            var d: [Float] = []
            let whole = MotionPlanner.plan(g.blocks, limits: g.limits, durations: &d)
            var perLayer = 0.0
            for (k, var moves) in g.moves.enumerated() {
                perLayer += ToolPlanner.estimate(&moves, start: g.starts[k], cfg: cfg, layer: Swift.max(0, k - 1))
            }
            let ref = g.embedded ?? 0
            func pct(_ v: Double) -> String { ref > 0 ? String(format: "%+.1f%%", (v / ref - 1) * 100) : "n/a" }
            print(String(format: "ESTIMATE %@ embedded=%.0fs planner=%.0fs (%@) engine=%.0fs (%@) blocks=%d",
                         URL(fileURLWithPath: String(path)).lastPathComponent, ref, whole, pct(whole), perLayer, pct(perLayer), g.blocks.count))
            if ProcessInfo.processInfo.environment["MACSLICE_ESTIMATE_LAYERS"] != nil {
                var perLayerTime = [Double](repeating: 0, count: (g.layerOf.max() ?? 0) + 1)
                var naive = perLayerTime
                var speeds = [[String: Float]](repeating: [:], count: perLayerTime.count)
                for (k, b) in g.blocks.enumerated() {
                    perLayerTime[g.layerOf[k]] += Double(d[k])
                    let xyz = (b.delta.x * b.delta.x + b.delta.y * b.delta.y + b.delta.z * b.delta.z).squareRoot()
                    naive[g.layerOf[k]] += Double((xyz > 1e-6 ? xyz : abs(b.delta.w)) / Swift.max(0.01, b.feed))
                    if b.delta.w > 0, xyz > 1e-6 { speeds[g.layerOf[k]][g.labels[k]] = Swift.max(speeds[g.layerOf[k]][g.labels[k]] ?? 0, b.feed) }
                }
                for k in stride(from: 1, to: perLayerTime.count, by: Swift.max(1, perLayerTime.count / 12)) {
                    let sp = speeds[k].sorted { $0.key < $1.key }.map { String(format: "%@=%.0f", $0.key, $0.value) }.joined(separator: " ")
                    print(String(format: "  LAYER %3d planner=%5.1fs length/feed=%5.1fs  %@", k, perLayerTime[k], naive[k], sp))
                }
            }
            if ProcessInfo.processInfo.environment["MACSLICE_ESTIMATE_DETAIL"] != nil {
                var time: [String: Double] = [:], length: [String: Double] = [:], count: [String: Int] = [:]
                for (k, b) in g.blocks.enumerated() {
                    let xyz = Double((b.delta.x * b.delta.x + b.delta.y * b.delta.y + b.delta.z * b.delta.z).squareRoot())
                    time[g.labels[k], default: 0] += Double(d[k])
                    length[g.labels[k], default: 0] += xyz
                    count[g.labels[k], default: 0] += 1
                }
                for key in time.keys.sorted() {
                    print(String(format: "  DETAIL %-28@ %7.1fs %8.1fmm %6d blocks", key as NSString, time[key]!, length[key]!, count[key]!))
                }
            }
        }
    }
}
