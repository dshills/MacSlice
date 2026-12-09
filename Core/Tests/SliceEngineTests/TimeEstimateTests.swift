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
        XCTAssertEqual(MotionLimits(printer: ProfileLibrary.printer(id: "voron-v02")!).squareCornerVelocity, 6)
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
        // A 20 mm cube prints a layer in about 10 s; Prusament PLA asks for 12 s. The minimum is measured
        // as path length over speed (see `LayerCooling`); the printer needs its acceleration time on
        // top, so a slowed layer lasts a little longer than the minimum, never less.
        var model = ProjectModel(settings: mk3sSettings())
        model.addMesh(Primitives.make(id: "cube")!, name: "cube")
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let minTime = model.settings.filament.minLayerTime
        XCTAssertEqual(minTime, 12)
        var cooled = 0
        for layer in r.layers.dropFirst() {
            let floor = Float(model.settings.filament.minPrintSpeed)
            let atFloor = layer.moves.allSatisfy { !$0.feature.isExtrusion || $0.feedrate <= floor + 0.01 }
            if !atFloor { XCTAssertGreaterThanOrEqual(Double(layer.duration), minTime, "layer \(layer.index)") }
            if Double(layer.duration) < minTime * 1.1 { cooled += 1 }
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

    // MARK: Start and end G-code

    func gcodeSeconds(_ text: String, limits: MotionLimits = TimeEstimateTests.mk3s, accel: Float = 1000) -> GCodeMotion {
        var m = GCodeMotion(limits: limits, accel: accel)
        m.run(text)
        m.finish()
        return m
    }

    func testGCodeMovesAreTimedLikePlannerBlocks() {
        // The MK3S purge line: Z to 0.2, out to Y-3, then two extruding moves along X.
        let g = gcodeSeconds("""
        G90
        M83
        G1 Z0.2 F720
        G1 Y-3 F1000 ; go outside print area
        G92 E0
        G1 X60 E9 F1000 ; intro line
        G1 X100 E12.5 F1000
        G92 E0
        """)
        let expected = times([block(0, 0, 0.2, feed: 12), block(0, -3, feed: 1000.0 / 60),
                              block(60, 0, e: 9, feed: 1000.0 / 60), block(40, 0, e: 12.5, feed: 1000.0 / 60)])
        XCTAssertEqual(g.moveCount, 4)
        XCTAssertEqual(g.seconds, expected.total, accuracy: 1e-5)
        XCTAssertEqual(g.position, SIMD3(100, -3, 0.2))
        XCTAssertGreaterThan(g.seconds, 100 / (1000.0 / 60))   // at least the 100 mm of line at 16.7 mm/s
    }

    func testDwellIsCountedAndStopsTheMachine() {
        let moves = "G1 X50 F3000\nG1 X100 F3000"
        let straight = gcodeSeconds(moves).seconds
        // Two 50 mm moves joined at speed, against the same moves with a stop and a 2.5 s wait between.
        let split = times([block(50, 0, feed: 50)]).total * 2
        XCTAssertEqual(gcodeSeconds("G1 X50 F3000\nG4 P2500\nG1 X100 F3000").seconds, split + 2.5, accuracy: 1e-4)
        XCTAssertEqual(gcodeSeconds("G1 X50 F3000\nG4 S2\nG1 X100 F3000").seconds, split + 2, accuracy: 1e-4)
        XCTAssertEqual(gcodeSeconds("G1 X50 F3000\nG4 S2\nG1 X100 F3000").dwellSeconds, 2, accuracy: 1e-6)
        // `G4` with no time only waits for the moves to finish.
        XCTAssertEqual(gcodeSeconds("G1 X50 F3000\nG4 ; wait\nG1 X100 F3000").seconds, split, accuracy: 1e-4)
        XCTAssertLessThan(straight, split)
    }

    func testHomingLevellingAndHeatingTakeNoTime() {
        let g = gcodeSeconds("""
        M862.3 P "MK3S" ; printer model check
        M140 S60
        M104 S215
        M190 S60 ; wait for bed temp
        M109 S215 ; wait for extruder temp
        G28 W ; home all without mesh bed level
        G80 ; mesh bed levelling
        G29
        QUAD_GANTRY_LEVEL
        BED_MESH_CALIBRATE PROFILE=default
        PRINT_START BED=60 EXTRUDER=215
        M84
        """)
        XCTAssertEqual(g.seconds, 0)
        XCTAssertEqual(g.moveCount, 0)
        // Homing leaves the homed axes at zero, so the move after it is measured from there.
        let after = gcodeSeconds("G1 X80 Y40 Z10 F3000\nG28 X Y\nG1 X30 F3000")
        XCTAssertEqual(after.position, SIMD3(30, 0, 10))
        let first = times([block(80, 40, 10, feed: 50)]).total, second = times([block(30, 0, feed: 50)]).total
        XCTAssertEqual(after.seconds, first + second, accuracy: 1e-4)
    }

    func testGCodeModesAndAccelerationCommands() {
        // Relative positioning, absolute extrusion, and M204 before a move.
        let g = gcodeSeconds("""
        G91
        G1 Z5 F600
        G90
        M82
        G92 E10
        M204 S500
        G1 X100 E13 F3000
        G1 E12.2 F2100
        """)
        let expected = times([block(0, 0, 5, feed: 10), block(100, 0, e: 3, feed: 50, accel: 500), block(0, 0, e: -0.8, feed: 35)])
        XCTAssertEqual(g.seconds, expected.total, accuracy: 1e-5)
        // Klipper: SET_VELOCITY_LIMIT sets the acceleration of the moves after it.
        let k = gcodeSeconds("SET_VELOCITY_LIMIT ACCEL=2000\nG1 X100 F6000", limits: Self.klipper, accel: 5000)
        XCTAssertEqual(k.seconds, 1.05, accuracy: 1e-4)
    }

    func testPrintTimeIncludesStartAndEndGCode() throws {
        var model = ProjectModel(settings: mk3sSettings())
        model.addMesh(Primitives.make(id: "cube")!, name: "cube")
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let moves = r.layers.reduce(0.0) { sum, layer in sum + layer.moves.reduce(0.0) { $0 + Double($1.duration) } }
        // Start: Z to 0.2 mm, 3 mm out in Y, 100 mm of intro line at 1000 mm/min. About 6 s.
        XCTAssertEqual(r.stats.startGCodeTime, 6.2, accuracy: 0.3)
        // End: retract, lift 1 mm, park at X0 Y200, lift to 49 mm above the print at 12 mm/s. About 7 s.
        XCTAssertGreaterThan(r.stats.endGCodeTime, 4.5)
        XCTAssertLessThan(r.stats.endGCodeTime, 9)
        // The total is the moves plus those two, and nothing else.
        XCTAssertEqual(r.stats.totalTime, moves + r.stats.startGCodeTime + r.stats.endGCodeTime, accuracy: 0.01)
        // The timed text is the text that is written.
        let custom = GCodeEmitter.customGCode(settings: r.settings, layers: r.layers, stats: r.stats)
        let text = GCodeWriter.gcode(for: r)
        XCTAssertTrue(text.contains(custom.start.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertTrue(text.contains(custom.end))
        XCTAssertTrue(custom.end.contains("G1 Z21 F720"))   // {lift_z}: 1 mm above the 20 mm cube

        // A dwell in custom start G-code is counted; a homing move is not.
        var dwell = model.settings
        dwell.printer.startGCode += "\nG28 X\nG4 S30\n"
        let slow = try SliceEngine.slice(objects: model.objects, settings: dwell)
        XCTAssertEqual(slow.stats.startGCodeTime, r.stats.startGCodeTime + 30, accuracy: 0.01)
        XCTAssertEqual(slow.stats.totalTime, r.stats.totalTime + 30, accuracy: 0.05)

        // No end G-code: the built-in sequence (retract, 5 mm lift at 10 mm/s) is timed instead.
        var bare = model.settings
        bare.printer.startGCode = ""
        bare.printer.endGCode = ""
        let plain = try SliceEngine.slice(objects: model.objects, settings: bare)
        XCTAssertEqual(plain.stats.startGCodeTime, 0)
        XCTAssertEqual(plain.stats.endGCodeTime, 0.55, accuracy: 0.1)
    }

    // MARK: Per-printer limits

    func testZAndExtruderLimitsComeFromThePrinter() {
        // Prusa's own profiles: Z jerk 0.4 and E jerk 4.5 on the MK3S, 2 and 10 on the MK4S.
        let mk4s = MotionLimits(printer: ProfileLibrary.printer(id: "prusa-mk4s")!)
        XCTAssertEqual(mk4s.jerk, SIMD4(8, 8, 2, 10))
        XCTAssertEqual(mk4s.maxFeed, SIMD4(300, 300, 40, 100))
        XCTAssertEqual(mk4s.maxAccel, SIMD4(4000, 4000, 200, 2500))
        XCTAssertEqual(mk4s.retractAccel, 2500)
        let a1 = MotionLimits(printer: ProfileLibrary.printer(id: "bambu-a1")!)
        XCTAssertEqual(a1.jerk, SIMD4(9, 9, 3, 3))
        XCTAssertEqual(a1.maxFeed.z, 30)
        XCTAssertEqual(a1.maxAccel.z, 1500)
        XCTAssertEqual(a1.maxFeed.w, 30)

        // A changed profile changes the plan: a retraction after a line brakes to the extruder's jerk speed.
        var printer = ProfileLibrary.printer(id: "prusa-mk3s")!
        let line = [block(100, 0, e: 3.3, feed: 50), block(0, 0, e: -0.8, feed: 35)]
        let base = times(line, limits: MotionLimits(printer: printer))
        XCTAssertEqual(Double(base.each[0]), 0.042 + 0.0455 + 97.5421 / 50, accuracy: 2e-4)   // 8 → 50 → 4.5 mm/s
        printer.eJerk = 10
        let loose = times(line, limits: MotionLimits(printer: printer))
        XCTAssertEqual(Double(loose.each[0]), 0.042 + 0.040 + 97.582 / 50, accuracy: 2e-4)    // 8 → 50 → 10 mm/s
        // Z jerk: a 0.2 mm hop at 12 mm/s and 200 mm/s² starts and stops at the Z jerk speed.
        let hop = [block(0, 0, 0.2, feed: 12)]
        let slowHop = times(hop, limits: MotionLimits(printer: printer)).total
        printer.zJerk = 2
        let fastHop = times(hop, limits: MotionLimits(printer: printer)).total
        // From 0.4 mm/s it peaks at √(0.4² + 200 · 0.2) = 6.337 mm/s; from 2 mm/s at √(2² + 40) = 6.633 mm/s.
        XCTAssertEqual(slowHop, 2 * (6.3372 - 0.4) / 200, accuracy: 1e-4)
        XCTAssertEqual(fastHop, 2 * (6.6332 - 2) / 200, accuracy: 1e-4)
        // Extruder speed and acceleration limits bound a retraction.
        printer.maxExtruderSpeed = 20
        printer.maxRetractAcceleration = 5000
        printer.maxExtruderAcceleration = 800
        let l = MotionLimits(printer: printer)
        XCTAssertEqual(l.maxFeed.w, 20)
        XCTAssertEqual(l.maxAccel.w, 800)
        // 5 mm at 20 mm/s and 800 mm/s² from and to 10 mm/s: 0.1875 mm and 0.0125 s each end.
        XCTAssertEqual(times([block(0, 0, e: -5, feed: 60)], limits: l).total, 0.025 + 4.625 / 20, accuracy: 1e-4)
    }

    func testEveryPrinterCarriesMachineLimits() {
        for p in ProfileLibrary.printers {
            XCTAssertGreaterThan(p.jerk, 0, p.id)
            XCTAssertGreaterThan(p.zJerk, 0, p.id)
            XCTAssertGreaterThan(p.eJerk, 0, p.id)
            XCTAssertGreaterThan(p.maxExtruderSpeed, 0, p.id)
            XCTAssertGreaterThan(p.maxExtruderAcceleration, 0, p.id)
            XCTAssertGreaterThanOrEqual(p.maxTravelSpeed, p.maxPrintSpeed, p.id)
        }
        // The settings can be read and written by name.
        var s = mk3sSettings()
        for key in ["zJerk", "eJerk", "maxExtruderSpeed", "maxExtruderAcceleration"] {
            XCTAssertNotNil(SettingsSchema.all.first { $0.key == key || $0.key.hasSuffix("." + key) }, key)
        }
        let zJerkKey = SettingsSchema.all.first { $0.key == "zJerk" || $0.key.hasSuffix(".zJerk") }?.key ?? "zJerk"
        XCTAssertNoThrow(try SettingsSchema.set(zJerkKey, json: 2.0, in: &s))
        XCTAssertEqual(s.printer.zJerk, 2)
    }

    // MARK: Klipper model against the Python reference

    /// Values from `klipper_ref.py`, an independent Python reading of Klipper's `toolhead.py`,
    /// `kinematics/extruder.py` and `kinematics/cartesian.py`, run on the same moves. Limits as below:
    /// max_velocity 300, Z 20 mm/s and 500 mm/s², extruder 120 mm/s and 5000 mm/s², corner velocity 5.
    func testKlipperMatchesThePythonReference() {
        // 1. A wall with a z-hop travel: lift, travel, drop, unretract, three sides of a square, retract.
        let hop = times([
            block(0, 0, 0.4, feed: 10, accel: 5000),
            block(30, 20, feed: 200, accel: 5000),
            block(0, 0, -0.4, feed: 10, accel: 5000),
            block(0, 0, e: 0.8, feed: 35, accel: 5000),
            block(20, 0, e: 0.66, feed: 60, accel: 3000),
            block(0, 20, e: 0.66, feed: 60, accel: 3000),
            block(-20, 0, e: 0.66, feed: 60, accel: 3000),
            block(0, 0, e: -0.8, feed: 35, accel: 3000),
        ], limits: Self.klipper)
        XCTAssertEqual(hop.total, 1.447314, accuracy: 2e-4)
        let each1: [Double] = [0.057088, 0.219648, 0.057088, 0.029857, 0.351736, 0.350139, 0.351736, 0.030022]
        for (k, t) in each1.enumerated() { XCTAssertEqual(Double(hop.each[k]), t, accuracy: 1e-4, "move \(k)") }

        // 2. A curve of short segments at changing accelerations, a shallow corner into a long
        // line, and a run of braking-only moves at its end.
        var curve: [MotionBlock] = []
        for k in 0..<24 {
            let a0 = Float(k) * .pi / 24, a1 = Float(k + 1) * .pi / 24
            curve.append(block(10 * (cos(a1) - cos(a0)), 10 * (sin(a1) - sin(a0)), e: 0.043, feed: 120, accel: k < 12 ? 2000 : 4000))
        }
        curve.append(block(-60, -8, e: 2, feed: 150, accel: 4000))
        for _ in 0..<6 { curve.append(block(-0.5, 0, e: 0.016, feed: 150, accel: 4000)) }
        curve.append(block(0, 0.4, 0.2, feed: 150, accel: 4000))
        let c = times(curve, limits: Self.klipper)
        XCTAssertEqual(c.total, 0.936745, accuracy: 5e-4)
        let each2: [Int: Double] = [0: 0.036182, 5: 0.017201, 11: 0.017201, 12: 0.015980, 23: 0.025873, 24: 0.426354, 25: 0.006181, 28: 0.005475, 30: 0.015164, 31: 0.037775]
        for (k, t) in each2 { XCTAssertEqual(Double(c.each[k]), t, accuracy: 1e-4, "move \(k)") }
    }

    /// Slices the given models for the Voron 2.4 and prints what the engine reports next to the planner
    /// run over the emitted G-code; the files are written so `klipper_ref.py` can time the same moves.
    /// `MACSLICE_KLIPPER_STL=/a.stl,/b.stl MACSLICE_KLIPPER_OUT=/dir swift test --filter testKlipperReferenceHarness`
    func testKlipperReferenceHarness() throws {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["MACSLICE_KLIPPER_STL"], !list.isEmpty, let out = env["MACSLICE_KLIPPER_OUT"] else {
            throw XCTSkip("set MACSLICE_KLIPPER_STL and MACSLICE_KLIPPER_OUT to compare with klipper_ref.py")
        }
        let printer = ProfileLibrary.printer(id: env["MACSLICE_KLIPPER_PRINTER"] ?? "voron-24-350")!
        let settings = PrintSettings(printer: printer,
                                     filament: ProfileLibrary.filaments.first { $0.id == "pla" }!,
                                     process: ProfileLibrary.processes.first { $0.id == "std-020" }!)
        for path in list.split(separator: ",") {
            let url = URL(fileURLWithPath: String(path))
            var model = ProjectModel(settings: settings)
            for mesh in try MeshIO.load(url: url) { model.addMesh(mesh, name: mesh.name) }
            let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
            let text = GCodeWriter.gcode(for: r)
            let name = url.deletingPathExtension().lastPathComponent
            try text.write(toFile: out + "/klipper-\(name).gcode", atomically: true, encoding: .utf8)
            let limits = MotionLimits(printer: printer)
            let whole = GCodeMotion.seconds(of: text, limits: limits, accel: Float(printer.maxAcceleration))
            let body = r.stats.totalTime - r.stats.startGCodeTime - r.stats.endGCodeTime
            print(String(format: "KLIPPER %@ reported=%.3f start=%.3f body=%.3f end=%.3f planner-on-gcode=%.3f layers=%d",
                         name, r.stats.totalTime, r.stats.startGCodeTime, body, r.stats.endGCodeTime, whole, r.layers.count))
            print(String(format: "KLIPPERARGS %@ --max-velocity %.0f --max-accel %.0f --max-z-velocity %.0f --max-z-accel %.0f --max-e-velocity %.0f --max-e-accel %.0f",
                         name, limits.maxFeed.x, limits.maxAccel.x, limits.maxFeed.z, limits.maxAccel.z, limits.maxFeed.w,
                         Swift.min(limits.retractAccel, limits.maxAccel.w)))
        }
    }

    // MARK: Arcs

    /// The chords of an arc about `centre`, as `count` equal turns: what the firmware queues.
    func chords(from a: SIMD2<Double>, centre c: SIMD2<Double>, sweep: Double, count: Int, z: Float = 0, e: Float = 0,
                feed: Float, accel: Float = 1000) -> [MotionBlock] {
        var out: [MotionBlock] = []
        var from = a
        for i in 1...count {
            let t = sweep * Double(i) / Double(count)
            let r = a - c
            let p = c + SIMD2(r.x * cos(t) - r.y * sin(t), r.x * sin(t) + r.y * cos(t))
            out.append(block(Float(p.x - from.x), Float(p.y - from.y), z / Float(count), e: e / Float(count), feed: feed, accel: accel))
            from = p
        }
        return out
    }

    func testFirmwareSegmentCounts() {
        let full = 2 * Double.pi
        // Radius 10: 62.83 mm round. Marlin's 72-per-circle minimum wins over 1 mm segments; Prusa's
        // 20-per-circle would give 3.14 mm, capped at 1 mm, rounded up; Klipper rounds 1 mm segments down.
        XCTAssertEqual(ArcSegmentation.marlinStock.count(radius: 10, sweep: full, linear: 0), 72)
        XCTAssertEqual(ArcSegmentation.prusaMK3Stock.count(radius: 10, sweep: -full, linear: 0), 63)
        XCTAssertEqual(ArcSegmentation.klipperStock.count(radius: 10, sweep: full, linear: 0), 62)
        // A quarter of it: 15.71 mm. Marlin: 18 (a quarter of 72); Prusa: 16; Klipper: 15.
        XCTAssertEqual(ArcSegmentation.marlinStock.count(radius: 10, sweep: full / 4, linear: 0), 18)
        XCTAssertEqual(ArcSegmentation.prusaMK3Stock.count(radius: 10, sweep: full / 4, linear: 0), 16)
        XCTAssertEqual(ArcSegmentation.klipperStock.count(radius: 10, sweep: -full / 4, linear: 0), 15)
        // Radius 50: 314.16 mm round, 1 mm segments everywhere. Marlin and Prusa round up so that none is
        // over 1 mm (315); Klipper rounds down (314).
        XCTAssertEqual(ArcSegmentation.marlinStock.count(radius: 50, sweep: full, linear: 0), 315)
        XCTAssertEqual(ArcSegmentation.prusaMK3Stock.count(radius: 50, sweep: full, linear: 0), 315)
        XCTAssertEqual(ArcSegmentation.klipperStock.count(radius: 50, sweep: full, linear: 0), 314)
        // Radius 1: 6.28 mm round. Marlin's 72 would be 0.087 mm each, under its 0.1 mm floor: 62.
        // Prusa: 20 per circle is 0.31 mm, raised to its 0.5 mm floor: 13. Klipper: 6.
        XCTAssertEqual(ArcSegmentation.marlinStock.count(radius: 1, sweep: full, linear: 0), 62)
        XCTAssertEqual(ArcSegmentation.prusaMK3Stock.count(radius: 1, sweep: full, linear: 0), 13)
        XCTAssertEqual(ArcSegmentation.klipperStock.count(radius: 1, sweep: full, linear: 0), 6)
        // Shorter than one segment: a single straight move.
        XCTAssertEqual(ArcSegmentation.klipperStock.count(radius: 5, sweep: 0.1, linear: 0), 1)
        // A helix: Klipper and Prusa count the rise (hypot(15.71, 12) = 19.77), Marlin does not.
        XCTAssertEqual(ArcSegmentation.klipperStock.count(radius: 10, sweep: full / 4, linear: 12), 19)
        XCTAssertEqual(ArcSegmentation.prusaMK3Stock.count(radius: 10, sweep: full / 4, linear: 12), 20)
        XCTAssertEqual(ArcSegmentation.marlinStock.count(radius: 10, sweep: full / 4, linear: 12), 18)
        // Which rule a printer gets.
        XCTAssertEqual(ArcSegmentation.of(ProfileLibrary.printer(id: "prusa-mk3s")!), .prusaMK3Stock)
        XCTAssertEqual(ArcSegmentation.of(ProfileLibrary.printer(id: "prusa-mk4s")!), .marlinStock)
        XCTAssertEqual(ArcSegmentation.of(ProfileLibrary.printer(id: "voron-24-350")!), .klipperStock)
    }

    func testQuarterCircleIsTimedAlongTheArc() {
        // Counter-clockwise from (10, 0) to (0, 10) about the origin at 10 mm/s: 15.708 mm of arc.
        let g = gcodeSeconds("G92 X10 Y0\nG3 X0 Y10 I-10 J0 F600")
        XCTAssertEqual(g.arcCount, 1)
        XCTAssertEqual(g.arcLength, 5 * Double.pi, accuracy: 1e-4)
        XCTAssertEqual(g.position, SIMD3(0, 10, 0))
        // Marlin runs it as 18 chords of 5° (0.8724 mm each, 15.703 mm together). The corners are too
        // shallow to slow down for: from the 8 mm/s jerk speed up to 10 mm/s and back takes 0.002 s and
        // 0.018 mm at each end, the rest runs at 10 mm/s.
        let chord = 2 * 10 * sin(Double.pi / 72)
        let byHand = 2 * 0.002 + (18 * chord - 2 * 0.018) / 10
        XCTAssertEqual(g.seconds, byHand, accuracy: 1e-4)
        XCTAssertEqual(g.seconds, 1.5707, accuracy: 2e-4)
        let queued = times(chords(from: SIMD2(10, 0), centre: SIMD2(0, 0), sweep: Double.pi / 2, count: 18, feed: 10))
        XCTAssertEqual(g.seconds, queued.total, accuracy: 1e-5)
        // The straight line between the ends is 14.142 mm: timing the arc as its chord would be 10 % short.
        XCTAssertGreaterThan(g.seconds, 1.1 * gcodeSeconds("G92 X10 Y0\nG1 X0 Y10 F600").seconds)

        // The same arc clockwise the long way round is three quarters of the circle.
        let long = gcodeSeconds("G92 X10 Y0\nG2 X0 Y10 I-10 J0 F600")
        XCTAssertEqual(long.arcLength, 15 * Double.pi, accuracy: 1e-4)
        XCTAssertEqual(long.seconds, 4.7104, accuracy: 2e-3)
    }

    func testFullCircleIsTimedAlongTheArc() {
        // Start and end at the same point: a whole circle of radius 10, 62.832 mm, at 20 mm/s.
        let g = gcodeSeconds("G92 X10 Y0\nG2 X10 Y0 I-10 J0 F1200")
        XCTAssertEqual(g.arcCount, 1)
        XCTAssertEqual(g.arcLength, 20 * Double.pi, accuracy: 1e-4)
        XCTAssertEqual(g.position, SIMD3(10, 0, 0))
        // 72 chords of 0.8724 mm; 8 → 20 mm/s takes 0.012 s and 0.168 mm at each end.
        let byHand = 2 * 0.012 + (72 * 2 * 10 * sin(Double.pi / 72) - 2 * 0.168) / 20
        XCTAssertEqual(g.seconds, byHand, accuracy: 2e-4)
        XCTAssertEqual(g.seconds, 3.1478, accuracy: 5e-4)
        // As a chord it would have no length at all.
        XCTAssertEqual(gcodeSeconds("G92 X10 Y0\nG1 X10 Y0 F1200").seconds, 0)

        // Klipper cuts the same circle into 62 chords and starts and stops it at rest.
        let k = gcodeSeconds("G92 X10 Y0\nG2 X10 Y0 I-10 J0 F1200", limits: Self.klipper, accel: 5000)
        let queued = times(chords(from: SIMD2(10, 0), centre: SIMD2(0, 0), sweep: -2 * Double.pi, count: 62, feed: 20, accel: 5000),
                           limits: Self.klipper)
        XCTAssertEqual(k.seconds, queued.total, accuracy: 1e-5)
        XCTAssertGreaterThan(k.seconds, 20 * Double.pi / 20 * 0.99)

        // Prusa's MK3 firmware: 63 chords.
        var p = GCodeMotion(limits: Self.mk3s, accel: 1000)
        p.arcs = .prusaMK3Stock
        p.run("G92 X10 Y0\nG2 X10 Y0 I-10 J0 F1200")
        p.finish()
        XCTAssertEqual(p.seconds, times(chords(from: SIMD2(10, 0), centre: SIMD2(0, 0), sweep: -2 * Double.pi, count: 63, feed: 20)).total,
                       accuracy: 1e-5)
    }

    func testRadiusFormFindsTheCentre() {
        // Clockwise from (0, 0) to (10, 10) with R10: the centre is (10, 0) and the arc a quarter turn.
        let short = ArcPath(from: SIMD2(0, 0), to: SIMD2(10, 10), radius: 10, clockwise: true)!
        XCTAssertEqual(short.centre.x, 10, accuracy: 1e-9)
        XCTAssertEqual(short.centre.y, 0, accuracy: 1e-9)
        XCTAssertEqual(short.sweep, -Double.pi / 2, accuracy: 1e-9)
        // A negative radius takes the long way round the other centre, (0, 10): three quarters.
        let long = ArcPath(from: SIMD2(0, 0), to: SIMD2(10, 10), radius: -10, clockwise: true)!
        XCTAssertEqual(long.centre.x, 0, accuracy: 1e-9)
        XCTAssertEqual(long.centre.y, 10, accuracy: 1e-9)
        XCTAssertEqual(long.sweep, -1.5 * Double.pi, accuracy: 1e-9)
        // Counter-clockwise mirrors it.
        let ccw = ArcPath(from: SIMD2(0, 0), to: SIMD2(10, 10), radius: 10, clockwise: false)!
        XCTAssertEqual(ccw.centre.x, 0, accuracy: 1e-9)
        XCTAssertEqual(ccw.centre.y, 10, accuracy: 1e-9)
        XCTAssertEqual(ccw.sweep, Double.pi / 2, accuracy: 1e-9)
        // A radius too short to span the ends becomes a half circle on the chord.
        let tight = ArcPath(from: SIMD2(0, 0), to: SIMD2(10, 0), radius: 2, clockwise: false)!
        XCTAssertEqual(tight.radius, 5, accuracy: 1e-9)
        XCTAssertEqual(abs(tight.sweep), Double.pi, accuracy: 1e-9)

        // Through the interpreter the R and I/J forms of one arc take the same time.
        let r = gcodeSeconds("G1 X0 Y0 F600\nG2 X10 Y10 R10 E1")
        let ij = gcodeSeconds("G1 X0 Y0 F600\nG2 X10 Y10 I10 J0 E1")
        XCTAssertEqual(r.arcLength, 5 * Double.pi, accuracy: 1e-4)
        XCTAssertEqual(r.seconds, ij.seconds, accuracy: 1e-5)
        XCTAssertEqual(r.seconds, 1.5707, accuracy: 2e-4)
        // Neither a radius nor a centre: the firmware rejects the line and the head stays put.
        let bad = gcodeSeconds("G2 X10 Y10 F600")
        XCTAssertEqual(bad.seconds, 0)
        XCTAssertEqual(bad.position, SIMD3(0, 0, 0))
    }

    func testHelicalArcSharesTheRiseAmongItsSegments() {
        // A quarter turn of radius 10 that climbs 2 mm and feeds 1 mm of filament, at 10 mm/s.
        let g = gcodeSeconds("G92 X10 Y0 Z1\nM83\nG3 X0 Y10 Z3 I-10 J0 E1 F600")
        XCTAssertEqual(g.position, SIMD3(0, 10, 3))
        XCTAssertEqual(g.arcLength, 5 * Double.pi, accuracy: 1e-4)
        // Marlin: 18 segments whatever the rise, each with a 1/18 share of Z and E.
        let queued = times(chords(from: SIMD2(10, 0), centre: SIMD2(0, 0), sweep: Double.pi / 2, count: 18, z: 2, e: 1, feed: 10))
        XCTAssertEqual(g.seconds, queued.total, accuracy: 1e-5)
        // The path is hypot(15.70, 2) = 15.83 mm long, and the Z axis (0.4 mm/s jerk) makes it start
        // and stop slower than a flat arc does.
        XCTAssertGreaterThan(g.seconds, 15.83 / 10)
        XCTAssertGreaterThan(g.seconds, gcodeSeconds("G92 X10 Y0\nG3 X0 Y10 I-10 J0 F600").seconds)
        // Klipper counts the rise: 15 segments.
        let k = gcodeSeconds("G92 X10 Y0 Z1\nM83\nG3 X0 Y10 Z3 I-10 J0 E1 F600", limits: Self.klipper, accel: 5000)
        let kq = times(chords(from: SIMD2(10, 0), centre: SIMD2(0, 0), sweep: Double.pi / 2, count: 15, z: 2, e: 1, feed: 10, accel: 5000),
                       limits: Self.klipper)
        XCTAssertEqual(k.seconds, kq.total, accuracy: 1e-5)
    }

    /// The chords of an arc that turns in the axes `p`, `q` (0 = X, 1 = Y, 2 = Z) and travels `along`
    /// mm on the third, `l`: what the firmware queues for an arc outside the XY plane.
    func planeChords(from a: SIMD2<Double>, centre c: SIMD2<Double>, sweep: Double, count: Int,
                     axes: (p: Int, q: Int, l: Int), along: Float = 0, feed: Float, accel: Float) -> [MotionBlock] {
        var out: [MotionBlock] = []
        var from = a
        let r = a - c
        for i in 1...count {
            let t = sweep * Double(i) / Double(count)
            let point = c + SIMD2(r.x * cos(t) - r.y * sin(t), r.x * sin(t) + r.y * cos(t))
            var d = SIMD3<Float>(0, 0, 0)
            d[axes.p] = Float(point.x - from.x)
            d[axes.q] = Float(point.y - from.y)
            d[axes.l] = along / Float(count)
            out.append(block(d.x, d.y, d.z, feed: feed, accel: accel))
            from = point
        }
        return out
    }

    func testArcsInTheOtherPlanesOnKlipper() {
        // Klipper has G17, G18 and G19 whenever it has arcs at all. A quarter turn of radius 10 in each
        // plane at 10 mm/s is 15.708 mm of arc, cut into 15 segments.
        let quarter = 5 * Double.pi
        let chordSum = 15 * 2 * 10 * sin(Double.pi / 60)

        // G18: X and Z, centre from I and K. G3 turns from +X towards +Z.
        let xz = gcodeSeconds("G18\nG92 X10 Y0 Z0\nG3 X0 Z10 I-10 K0 F600", limits: Self.klipper, accel: 5000)
        XCTAssertEqual(xz.arcCount, 1)
        XCTAssertEqual(xz.arcLength, quarter, accuracy: 1e-4)
        XCTAssertEqual(xz.position, SIMD3(0, 0, 10))
        let xzQueued = times(planeChords(from: SIMD2(10, 0), centre: SIMD2(0, 0), sweep: Double.pi / 2, count: 15,
                                         axes: (0, 2, 1), feed: 10, accel: 5000), limits: Self.klipper)
        XCTAssertEqual(xz.seconds, xzQueued.total, accuracy: 1e-5)
        // By hand: the chords add up to 15.701 mm; at 10 mm/s that is 1.570 s, plus the start and the
        // stop (the Z axis accelerates at 500 mm/s², so each costs about 0.01 s).
        XCTAssertGreaterThan(xz.seconds, chordSum / 10)
        XCTAssertLessThan(xz.seconds, chordSum / 10 + 0.05)
        // Its chord is 14.142 mm: 10 % shorter.
        XCTAssertGreaterThan(xz.seconds, 1.08 * gcodeSeconds("G92 X10 Y0 Z0\nG1 X0 Z10 F600", limits: Self.klipper, accel: 5000).seconds)

        // G19: Y and Z, centre from J and K.
        let yz = gcodeSeconds("G19\nG92 X0 Y10 Z0\nG3 Y0 Z10 J-10 K0 F600", limits: Self.klipper, accel: 5000)
        XCTAssertEqual(yz.arcLength, quarter, accuracy: 1e-4)
        XCTAssertEqual(yz.position, SIMD3(0, 0, 10))
        // X and Y have the same limits, so it takes exactly as long as the G18 one.
        XCTAssertEqual(yz.seconds, xz.seconds, accuracy: 1e-5)

        // The third axis travels evenly: a G19 arc that also moves 6 mm along X. Klipper counts that
        // travel in the length it cuts up: hypot(15.708, 6) = 16.81 mm, 16 segments.
        let helix = gcodeSeconds("G19\nG92 X0 Y10 Z0\nG3 X6 Y0 Z10 J-10 K0 F600", limits: Self.klipper, accel: 5000)
        XCTAssertEqual(helix.position, SIMD3(6, 0, 10))
        let helixQueued = times(planeChords(from: SIMD2(10, 0), centre: SIMD2(0, 0), sweep: Double.pi / 2, count: 16,
                                            axes: (1, 2, 0), along: 6, feed: 10, accel: 5000), limits: Self.klipper)
        XCTAssertEqual(helix.seconds, helixQueued.total, accuracy: 1e-5)
        XCTAssertGreaterThan(helix.seconds, 16.8 / 10)

        // Back in G17 an arc turns in XY again and reads I and J.
        let back = gcodeSeconds("G18\nG92 X10 Y0 Z0\nG3 X0 Z10 I-10 K0 F600\nG4 P1\nG17\nG92 X10 Y0 Z0\nG3 X0 Y10 I-10 J0",
                                limits: Self.klipper, accel: 5000)
        let flat = gcodeSeconds("G92 X10 Y0\nG3 X0 Y10 I-10 J0 F600", limits: Self.klipper, accel: 5000)
        XCTAssertEqual(back.arcCount, 2)
        XCTAssertEqual(back.position, SIMD3(0, 10, 0))
        XCTAssertEqual(back.seconds, xz.seconds + 0.001 + flat.seconds, accuracy: 1e-5)
    }

    func testDirectionOfAG18ArcDependsOnTheFirmware() {
        // From (X10, Z0) to (X0, Z10) about the origin, as G2.
        let text = "G18\nG92 X10 Y0 Z0\nG2 X0 Z10 I-10 K0 F600"
        // Klipper reads the plane as (X, Z) and turns G2 the same way it does in XY: clockwise from +X
        // to +Z is the long way round, three quarters of the circle.
        let klipper = gcodeSeconds(text, limits: Self.klipper, accel: 5000)
        XCTAssertEqual(klipper.arcLength, 15 * Double.pi, accuracy: 1e-4)
        // Marlin built with CNC_WORKSPACE_PLANES reads it as (Z, X), the CNC convention: there +X to +Z
        // is clockwise, a quarter turn. So the same line is three times as long on Klipper.
        var marlin = GCodeMotion(limits: Self.mk3s, accel: 1000)
        marlin.marlinWorkspacePlanes = true
        marlin.run(text)
        marlin.finish()
        XCTAssertEqual(marlin.arcCount, 1)
        XCTAssertEqual(marlin.arcLength, 5 * Double.pi, accuracy: 1e-4)
        XCTAssertEqual(marlin.position, SIMD3(0, 0, 10))
        // 18 segments in Z and X, the centre taken from K (along Z) and I (along X).
        let queued = times(planeChords(from: SIMD2(0, 10), centre: SIMD2(0, 0), sweep: -Double.pi / 2, count: 18,
                                       axes: (2, 0, 1), feed: 10, accel: 1000))
        XCTAssertEqual(marlin.seconds, queued.total, accuracy: 1e-5)
        // G3 is the mirror image on both.
        let g3 = "G18\nG92 X10 Y0 Z0\nG3 X0 Z10 I-10 K0 F600"
        XCTAssertEqual(gcodeSeconds(g3, limits: Self.klipper, accel: 5000).arcLength, 5 * Double.pi, accuracy: 1e-4)
        var marlin3 = GCodeMotion(limits: Self.mk3s, accel: 1000)
        marlin3.marlinWorkspacePlanes = true
        marlin3.run(g3)
        marlin3.finish()
        XCTAssertEqual(marlin3.arcLength, 15 * Double.pi, accuracy: 1e-4)
        // In G19 the two agree: (Y, Z) on both.
        let g19 = "G19\nG92 X0 Y10 Z0\nG2 Y0 Z10 J-10 K0 F600"
        var marlin19 = GCodeMotion(limits: Self.mk3s, accel: 1000)
        marlin19.marlinWorkspacePlanes = true
        marlin19.run(g19)
        marlin19.finish()
        XCTAssertEqual(marlin19.arcLength, 15 * Double.pi, accuracy: 1e-4)
        XCTAssertEqual(gcodeSeconds(g19, limits: Self.klipper, accel: 5000).arcLength, 15 * Double.pi, accuracy: 1e-4)
    }

    func testStockMarlinHasNoOtherPlanes() {
        // Stock Marlin and the Prusa MK3 firmware have no G18 / G19: the line is an unknown command and
        // the arc after it turns in XY from I and J as always.
        let plain = gcodeSeconds("G92 X10 Y0\nG3 X0 Y10 I-10 J0 F600")
        for plane in ["G18", "G19"] {
            let g = gcodeSeconds("\(plane)\nG92 X10 Y0\nG3 X0 Y10 I-10 J0 F600")
            XCTAssertEqual(g.arcCount, 1, plane)
            XCTAssertEqual(g.arcLength, 5 * Double.pi, accuracy: 1e-4, plane)
            XCTAssertEqual(g.position, SIMD3(0, 10, 0), plane)
            XCTAssertEqual(g.seconds, plain.seconds, accuracy: 1e-6, plane)
        }
        var prusa = GCodeMotion(limits: Self.mk3s, accel: 1000)
        prusa.arcs = .prusaMK3Stock
        prusa.run("G18\nG92 X10 Y0\nG3 X0 Y10 I-10 J0 K5 F600")
        prusa.finish()
        XCTAssertEqual(prusa.arcLength, 5 * Double.pi, accuracy: 1e-4)
        XCTAssertEqual(prusa.position, SIMD3(0, 10, 0))
    }

    func testArcFittedEstimateDescribesTheArcsThatAreWritten() throws {
        for id in ["prusa-mk3s", "voron-24-350", "creality-ender3-v3-se"] {
            var settings = Self.arcSettings(printer: id)
            settings.process.arcFitting = true
            var model = ProjectModel(settings: settings)
            model.addMesh(Primitives.cylinder(radius: 12, height: 6, segments: 96), name: "cylinder")
            let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
            let text = GCodeWriter.gcode(for: r)
            let whole = Self.interpret(text, printer: settings.printer)
            XCTAssertGreaterThan(whole.arcCount, 100, id)
            // The reported time is the time of the file as the firmware runs it, arcs included.
            XCTAssertEqual(r.stats.totalTime, whole.seconds, accuracy: whole.seconds * 0.001, id)
            // Every move still carries its share, and the shares add up to the total.
            let moves = r.layers.reduce(0.0) { sum, layer in sum + layer.moves.reduce(0.0) { $0 + Double($1.duration) } }
            XCTAssertEqual(r.stats.totalTime, moves + r.stats.startGCodeTime + r.stats.endGCodeTime, accuracy: 0.05, id)
            for layer in r.layers {
                for m in layer.moves where m.feature.isExtrusion { XCTAssertGreaterThanOrEqual(m.duration, 0) }
            }
            // The polyline the arcs replace is not what is timed: with fitting off the walls of a
            // 96-sided cylinder run as 0.79 mm facets, not as the firmware's own segments.
            settings.process.arcFitting = false
            var plain = ProjectModel(settings: settings)
            plain.addMesh(Primitives.cylinder(radius: 12, height: 6, segments: 96), name: "cylinder")
            let p = try SliceEngine.slice(objects: plain.objects, settings: plain.settings)
            let plainWhole = Self.interpret(GCodeWriter.gcode(for: p), printer: settings.printer)
            XCTAssertEqual(plainWhole.arcCount, 0, id)
            XCTAssertEqual(p.stats.totalTime, plainWhole.seconds, accuracy: plainWhole.seconds * 0.001, id)
        }
    }

    /// Prints what the engine reports for arc-fitted slices next to the planner run over the emitted
    /// G-code. `MACSLICE_ARC_STL=/a.stl,/b.stl [MACSLICE_ARC_PRINTERS=prusa-mk3s,voron-24-350] swift test --filter testArcFittingHarness`
    func testArcFittingHarness() throws {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["MACSLICE_ARC_STL"], !list.isEmpty else {
            throw XCTSkip("set MACSLICE_ARC_STL to compare arc-fitted estimates with the planner run on the G-code")
        }
        for id in (env["MACSLICE_ARC_PRINTERS"] ?? "prusa-mk3s,voron-24-350").split(separator: ",") {
            for path in list.split(separator: ",") {
                let url = URL(fileURLWithPath: String(path))
                for fitted in [false, true] {
                    var settings = Self.arcSettings(printer: String(id))
                    settings.process.arcFitting = fitted
                    var model = ProjectModel(settings: settings)
                    for mesh in try MeshIO.load(url: url) { model.addMesh(mesh, name: mesh.name) }
                    let t0 = Date()
                    let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
                    let took = Date().timeIntervalSince(t0)
                    let whole = Self.interpret(GCodeWriter.gcode(for: r), printer: settings.printer)
                    print(String(format: "ARC %@ %@ fitted=%d reported=%.3f on-gcode=%.3f diff=%+.3f%% arcs=%d arc-mm=%.0f slice=%.2fs",
                                 String(id), url.deletingPathExtension().lastPathComponent, fitted ? 1 : 0, r.stats.totalTime,
                                 whole.seconds, (r.stats.totalTime / whole.seconds - 1) * 100, whole.arcCount, whole.arcLength, took))
                }
            }
        }
    }

    static func arcSettings(printer id: String) -> PrintSettings {
        let mk3s = id == "prusa-mk3s"
        return PrintSettings(printer: ProfileLibrary.printer(id: id)!,
                             filament: ProfileLibrary.filaments.first { $0.id == (mk3s ? "prusament-pla" : "pla") }!,
                             process: ProfileLibrary.processes.first { $0.id == (mk3s ? "mk3s-quality-020" : "std-020") }!)
    }

    /// The whole G-code file through the planner, as the printer's firmware would run it.
    static func interpret(_ text: String, printer: PrinterProfile) -> GCodeMotion {
        var m = GCodeMotion(limits: MotionLimits(printer: printer), accel: Float(printer.maxAcceleration))
        m.arcs = ArcSegmentation.of(printer)
        m.run(text)
        m.finish()
        return m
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
            // The whole file, start and end G-code included, through the interpreter that times MacSlice's
            // own start and end sequences. PrusaSlicer caps M204 at its machine_max_acceleration_extruding
            // (1250) and _travel (1500) for this printer.
            func interpret(_ gcode: String) -> GCodeMotion {
                var m = GCodeMotion(limits: Self.mk3s, accel: 1250)
                m.maxPrintAccel = 1250
                m.maxTravelAccel = 1500
                m.run(gcode)
                m.finish()
                return m
            }
            let all = interpret(text)
            // Start: up to the first layer change. End: from PrusaSlicer's end marker on.
            let startText = text.range(of: ";LAYER_CHANGE").map { String(text[..<$0.lowerBound]) } ?? ""
            let endText = text.range(of: "; Filament-specific end gcode", options: .backwards).map { String(text[$0.lowerBound...]) } ?? ""
            let startOnly = interpret(startText)
            print(String(format: "WHOLEFILE %@ embedded=%.0fs interpreter=%.1fs (%@) moves=%d  start block alone=%.1fs (%d moves)  end marker found=%@",
                         URL(fileURLWithPath: String(path)).lastPathComponent, ref, all.seconds, pct(all.seconds), all.moveCount,
                         startOnly.seconds, startOnly.moveCount, endText.isEmpty ? "no" : "yes"))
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
