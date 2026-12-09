import XCTest
import simd
@testable import SliceEngine
import SliceKit
import SliceIO
import SliceProfiles

/// Cooling: the minimum layer time and the fan. The rules are PrusaSlicer's (see `LayerCooling`); the
/// PrusaSlicer 2.9.6 slices they were read from are named where a number comes from one.
final class CoolingTests: XCTestCase {
    // MARK: Helpers

    func filament(minLayerTime: Double, floor: Double = 15) -> FilamentProfile {
        var f = FilamentProfile(id: "test", name: "Test")
        f.minLayerTime = minLayerTime
        f.minPrintSpeed = floor
        return f
    }

    /// A straight move of `length` mm along X from where the last one ended.
    func line(_ moves: inout [ToolMove], _ length: Float, at speed: Float, _ feature: FeatureType, tool: UInt8 = 0) {
        let x = (moves.last?.x ?? 0) + length
        moves.append(ToolMove(x: x, y: 0, z: 0.2, e: feature.isExtrusion ? length * 0.033 : 0, feedrate: speed,
                              width: feature.isExtrusion ? 0.45 : 0, height: feature.isExtrusion ? 0.2 : 0, feature: feature, tool: tool))
    }

    /// An outer wall of 50 mm at 25 mm/s, an inner wall of 90 mm at 45, infill of 160 mm at 80 and
    /// 18 mm of travel at 180: 2 + 2 + 2 + 0.1 = 6.1 s.
    func threeSpeedLayer() -> [ToolMove] {
        var m: [ToolMove] = []
        line(&m, 50, at: 25, .outerWall)
        line(&m, 90, at: 45, .innerWall)
        line(&m, 160, at: 80, .sparseInfill)
        line(&m, 18, at: 180, .travel)
        return m
    }

    let origin = Vec3(0, 0, 0.2)

    func speeds(_ moves: [ToolMove]) -> [Double] { moves.map { Double($0.feedrate) } }

    // MARK: The time that is measured

    func testLayerTimeIsLengthOverSpeed() {
        var m = threeSpeedLayer()
        // A retraction counts by its filament length, a Z move by its height.
        m.append(ToolMove(x: m.last!.x, y: 0, z: 0.2, e: -0.8, feedrate: 35, width: 0, height: 0, feature: .retract))
        m.append(ToolMove(x: m.last!.x, y: 0, z: 0.8, e: 0, feedrate: 12, width: 0, height: 0, feature: .travel))
        let lengths = LayerCooling.lengths(m, start: origin)
        XCTAssertEqual(lengths[0], 50, accuracy: 1e-4)
        XCTAssertEqual(lengths[4], 0.8, accuracy: 1e-5)
        XCTAssertEqual(lengths[5], 0.6, accuracy: 1e-5)
        XCTAssertEqual(LayerCooling.nominalTime(m, lengths: lengths), 6.1 + 0.8 / 35 + 0.6 / 12, accuracy: 1e-5)
    }

    // MARK: Which moves are slowed, and in what order

    func testFastestMovesAreCappedFirst() {
        // 8 s wanted: the target is 8.008 s, 1.908 s more. Capping the 250 mm of inner wall and infill
        // at one speed c gives 250 / c = 4 + 1.908, c = 42.32 mm/s. The outer wall at 25 is not reached.
        var m = threeSpeedLayer()
        let t = LayerCooling.slowDown(&m, start: origin, slots: [filament(minLayerTime: 8)])
        XCTAssertEqual(Double(m[0].feedrate), 25)
        XCTAssertEqual(Double(m[1].feedrate), 250 / 5.908, accuracy: 0.01)
        XCTAssertEqual(m[1].feedrate, m[2].feedrate)
        XCTAssertEqual(Double(m[3].feedrate), 180)
        XCTAssertEqual(t, 8.008, accuracy: 0.004)
        XCTAssertEqual(t, LayerCooling.nominalTime(m, lengths: LayerCooling.lengths(m, start: origin)), accuracy: 1e-4)
        // Feedrates are whole mm/min, as they are written.
        XCTAssertEqual(Double(m[1].feedrate) * 60, (Double(m[1].feedrate) * 60).rounded(), accuracy: 1e-3)

        // 12 s: 250 / c = 12.012 - 2 - 0.1, c = 25.22. Still just above the outer wall.
        m = threeSpeedLayer()
        LayerCooling.slowDown(&m, start: origin, slots: [filament(minLayerTime: 12)])
        XCTAssertEqual(speeds(m)[0], 25)
        XCTAssertEqual(speeds(m)[1], 250 / 9.912, accuracy: 0.01)
        XCTAssertEqual(speeds(m)[2], 250 / 9.912, accuracy: 0.01)

        // 14 s: the lid reaches the outer wall too. 300 / c = 14.014 - 0.1, c = 21.56 for all three.
        m = threeSpeedLayer()
        let t14 = LayerCooling.slowDown(&m, start: origin, slots: [filament(minLayerTime: 14)])
        for k in 0..<3 { XCTAssertEqual(speeds(m)[k], 300 / 13.914, accuracy: 0.01) }
        XCTAssertEqual(t14, 14.014, accuracy: 0.007)
    }

    func testLayerThatIsLongEnoughIsLeftAlone() {
        var m = threeSpeedLayer()
        let t = LayerCooling.slowDown(&m, start: origin, slots: [filament(minLayerTime: 6)])
        XCTAssertEqual(speeds(m), [25, 45, 80, 180])
        XCTAssertEqual(t, 6.1, accuracy: 1e-5)
        // No minimum layer time: nothing is slowed however short the layer.
        m = threeSpeedLayer()
        LayerCooling.slowDown(&m, start: origin, slots: [filament(minLayerTime: 0)])
        XCTAssertEqual(speeds(m), [25, 45, 80, 180])
    }

    func testFloorIsTheMinimumPrintSpeedAndTheLayerStaysShort() {
        // 30 s wanted, but at 15 mm/s the 300 mm take 20 s: every extrusion goes to the floor and the
        // layer ends after 20.1 s. (PrusaSlicer, 10 mm cylinder: layers of 5.8 s with all at 15.)
        var m = threeSpeedLayer()
        let t = LayerCooling.slowDown(&m, start: origin, slots: [filament(minLayerTime: 30)])
        XCTAssertEqual(speeds(m), [15, 15, 15, 180])
        XCTAssertEqual(t, 20.1, accuracy: 1e-4)
    }

    func testMovesBelowTheFloorKeepTheirSpeed() {
        // Floor 30: the outer wall at 25 is already under it and stays. (PrusaSlicer, cylinder with
        // min_print_speed 30: perimeters stay at 25.)
        var m = threeSpeedLayer()
        LayerCooling.slowDown(&m, start: origin, slots: [filament(minLayerTime: 30, floor: 30)])
        XCTAssertEqual(speeds(m), [25, 30, 30, 180])
    }

    func testBridgesTravelAndRetractionsAreNeverSlowed() {
        // (PrusaSlicer, bridge test with a 200 s minimum and a 5 mm/s floor: everything at 5 except
        // bridge infill at 25 and overhang perimeters at 15.)
        var m: [ToolMove] = []
        line(&m, 60, at: 25, .bridge)
        line(&m, 60, at: 40, .solidInfill)
        line(&m, 60, at: 30, .support)
        line(&m, 60, at: 30, .supportInterface)
        line(&m, 60, at: 20, .skirtBrim)
        line(&m, 60, at: 40, .gapFill)
        line(&m, 60, at: 15, .ironing)
        line(&m, 60, at: 40, .topSurface)
        line(&m, 60, at: 60, .wipeTower)
        line(&m, 60, at: 180, .travel)
        m.append(ToolMove(x: m.last!.x, y: 0, z: 0.2, e: -0.8, feedrate: 35, width: 0, height: 0, feature: .retract))
        m.append(ToolMove(x: m.last!.x, y: 0, z: 0.2, e: 0.8, feedrate: 35, width: 0, height: 0, feature: .unretract))
        LayerCooling.slowDown(&m, start: origin, slots: [filament(minLayerTime: 500, floor: 5)])
        XCTAssertEqual(speeds(m), [25, 5, 5, 5, 5, 5, 5, 5, 60, 180, 35, 35])
        XCTAssertFalse(LayerCooling.mayBeSlowed(.bridge))
        XCTAssertFalse(LayerCooling.mayBeSlowed(.travel))
        XCTAssertTrue(LayerCooling.mayBeSlowed(.outerWall))
        XCTAssertTrue(LayerCooling.mayBeSlowed(.ironing))
    }

    func testIdleTimeCountsTowardsTheLayer() {
        // A filament change of 3 s leaves 8.008 - 3 - 6.1 < 0 to gain: nothing is slowed.
        var m = threeSpeedLayer()
        let t = LayerCooling.slowDown(&m, start: origin, slots: [filament(minLayerTime: 8)], idle: 3)
        XCTAssertEqual(speeds(m), [25, 45, 80, 180])
        XCTAssertEqual(t, 9.1, accuracy: 1e-5)
    }

    func testSpeedLidSolvesTheGainExactly() {
        let groups = [LayerCooling.SpeedGroup(speed: 80, floor: 15, length: 160),
                      LayerCooling.SpeedGroup(speed: 45, floor: 15, length: 90),
                      LayerCooling.SpeedGroup(speed: 25, floor: 15, length: 50)]
        // 1 s: the 80 mm/s group alone, 160 / c = 3, c = 53.33.
        XCTAssertEqual(LayerCooling.speedLid(groups, gaining: 1)!, 160.0 / 3, accuracy: 1e-5)
        // 2 s: the 80 mm/s group alone would have to come down to 40, under the 45 mm/s group, which
        // therefore gives way as well: 250 / c = 4 + 2, c = 41.67.
        XCTAssertEqual(LayerCooling.speedLid(groups, gaining: 2)!, 250.0 / 6, accuracy: 1e-5)
        // More than the floors allow: the lid is the floor.
        XCTAssertEqual(LayerCooling.speedLid(groups, gaining: 100)!, 15)
        XCTAssertNil(LayerCooling.speedLid(groups, gaining: 0))
        XCTAssertNil(LayerCooling.speedLid([], gaining: 5))
    }

    func testEachFilamentKeepsItsOwnMinimumAndFloor() {
        // Slot 0 wants 8 s with a 15 mm/s floor, slot 1 wants 20 s with a 20 mm/s floor. 100 mm at
        // 50 mm/s each: 4 s.
        var m: [ToolMove] = []
        line(&m, 100, at: 50, .innerWall, tool: 0)
        line(&m, 100, at: 50, .innerWall, tool: 1)
        let t = LayerCooling.slowDown(&m, start: origin, slots: [filament(minLayerTime: 8), filament(minLayerTime: 20, floor: 20)])
        // First to 8.008 s with both giving way: 200 / c = 8.008, c = 24.98 (1499 mm/min). Slot 0 is then
        // settled; slot 1 goes on towards 20.02 s on its own and stops at its floor: 100 / 20 = 5 s.
        XCTAssertEqual(speeds(m)[0], 1499.0 / 60, accuracy: 1e-3)
        XCTAssertEqual(speeds(m)[1], 20, accuracy: 1e-4)
        XCTAssertEqual(t, 100 / (1499.0 / 60) + 5, accuracy: 1e-3)
    }

    // MARK: Fan

    func testFanFollowsTheLayerTime() {
        // PrusaSlicer, cube with min fan 30, max fan 80, slowdown below 10 s, more fan below 30 s, fan
        // off for 2 layers, no ramp: 19.62 s gave 55 %, 15.72 s gave 65 %, a layer slowed to 10.01 s
        // gave 79 %, and 36.02 s gave 30 %.
        var f = FilamentProfile(id: "test", name: "Test")
        f.fanSpeed = 30
        f.maxFanSpeed = 80
        f.minLayerTime = 10
        f.fanBelowLayerTime = 30
        f.disableFanFirstLayers = 2
        f.bridgeFanSpeed = 90
        XCTAssertEqual(LayerCooling.fan(f, layer: 0, layerTime: 61.76).normal, 0)
        XCTAssertEqual(LayerCooling.fan(f, layer: 1, layerTime: 19.89).normal, 0)
        XCTAssertEqual(LayerCooling.fan(f, layer: 1, layerTime: 19.89).bridge, 0)
        XCTAssertEqual(LayerCooling.fan(f, layer: 2, layerTime: 19.62).normal, 55)
        XCTAssertEqual(LayerCooling.fan(f, layer: 3, layerTime: 15.72).normal, 65)
        XCTAssertEqual(LayerCooling.fan(f, layer: 4, layerTime: 10.01).normal, 79)
        XCTAssertEqual(LayerCooling.fan(f, layer: 95, layerTime: 36.02).normal, 30)
        XCTAssertEqual(LayerCooling.fan(f, layer: 95, layerTime: 36.02).bridge, 90)
        // A layer that could not be slowed enough gets everything.
        XCTAssertEqual(LayerCooling.fan(f, layer: 9, layerTime: 5.8).normal, 80)
        // The bridge fan never falls under the fan.
        f.bridgeFanSpeed = 50
        XCTAssertEqual(LayerCooling.fan(f, layer: 9, layerTime: 5.8).bridge, 80)
    }

    func testFanIsConstantWithoutAShortLayerSpeed() {
        // The defaults (no short-layer speed, no ramp): the fan is the fan speed on every layer it runs.
        var f = FilamentProfile(id: "test", name: "Test")
        f.fanSpeed = 60
        f.bridgeFanSpeed = 100
        f.disableFanFirstLayers = 1
        f.minLayerTime = 8
        XCTAssertEqual(f.maxFanSpeed, 0)
        XCTAssertEqual(f.fanBelowLayerTime, 0)
        XCTAssertEqual(f.fullFanSpeedLayer, 0)
        XCTAssertEqual(LayerCooling.fan(f, layer: 0, layerTime: 3).normal, 0)
        for time in [1.0, 8.0, 50.0] {
            XCTAssertEqual(LayerCooling.fan(f, layer: 1, layerTime: time).normal, 60)
            XCTAssertEqual(LayerCooling.fan(f, layer: 1, layerTime: time).bridge, 100)
        }
        // A short-layer speed with no "more fan below" time applies under the minimum layer time only.
        f.maxFanSpeed = 90
        XCTAssertEqual(LayerCooling.fan(f, layer: 1, layerTime: 7.9).normal, 90)
        XCTAssertEqual(LayerCooling.fan(f, layer: 1, layerTime: 8.1).normal, 60)
    }

    func testFanGrowsToTheFullFanLayer() {
        // Prusament PLA: off for 1 layer, full at layer 4 (counted from 1). PrusaSlicer writes
        // M106 S84.15 (33 %), S170.85 (67 %) and S255 for the second, third and fourth layers.
        let pla = ProfileLibrary.filaments.first { $0.id == "prusament-pla" }!
        XCTAssertEqual((0..<5).map { LayerCooling.fan(pla, layer: $0, layerTime: 12.01).normal }, [0, 33, 67, 100, 100])
        XCTAssertEqual((0..<5).map { LayerCooling.fan(pla, layer: $0, layerTime: 12.01).bridge }, [0, 33, 67, 100, 100])
        // PrusaSlicer, bridge test with min fan 40, max 60, bridge fan 100, full at layer 101: on the
        // 51st layer (83.84 s) bridges get 50 % and the rest 22 %; the layers around it, 12.01 s and
        // 33.90 s long, get 29 % and 28 %.
        var f = FilamentProfile(id: "test", name: "Test")
        f.fanSpeed = 40
        f.maxFanSpeed = 60
        f.bridgeFanSpeed = 100
        f.minLayerTime = 12
        f.fanBelowLayerTime = 100
        f.disableFanFirstLayers = 1
        f.fullFanSpeedLayer = 101
        let mid = LayerCooling.fan(f, layer: 50, layerTime: 83.84)
        XCTAssertEqual(mid.bridge, 50)
        XCTAssertEqual(mid.normal, 22)
        XCTAssertEqual(LayerCooling.fan(f, layer: 49, layerTime: 12.01).normal, 29)
        XCTAssertEqual(LayerCooling.fan(f, layer: 51, layerTime: 33.90).normal, 28)
        // With the fan never switched off the ramp still starts from a first layer without fan
        // (PrusaSlicer, cylinder with disable_fan_first_layers 0: M107, then 33 %, 67 %, 100 %).
        var always = pla
        always.disableFanFirstLayers = 0
        XCTAssertEqual((0..<4).map { LayerCooling.fan(always, layer: $0, layerTime: 12.01).normal }, [0, 33, 67, 100])
    }

    func testPrusamentPresetsCarryPrusasCoolingValues() {
        // PrusaResearch.ini, [filament:*PLA*] and [filament:*PET*] over [filament:*common*].
        let pla = ProfileLibrary.filaments.first { $0.id == "prusament-pla" }!
        XCTAssertEqual([pla.fanSpeed, pla.maxFanSpeed, pla.bridgeFanSpeed], [100, 100, 100])
        XCTAssertEqual([pla.minLayerTime, pla.fanBelowLayerTime, pla.minPrintSpeed], [12, 100, 15])
        XCTAssertEqual([pla.disableFanFirstLayers, pla.fullFanSpeedLayer], [1, 4])
        let petg = ProfileLibrary.filaments.first { $0.id == "prusament-petg" }!
        XCTAssertEqual([petg.fanSpeed, petg.maxFanSpeed, petg.bridgeFanSpeed], [30, 50, 50])
        XCTAssertEqual([petg.minLayerTime, petg.fanBelowLayerTime, petg.minPrintSpeed], [15, 20, 15])
        XCTAssertEqual([petg.disableFanFirstLayers, petg.fullFanSpeedLayer], [3, 5])
        // Every other filament keeps one fan speed and switches it on at once.
        for f in ProfileLibrary.filaments where !f.id.hasPrefix("prusament") {
            XCTAssertEqual(f.maxFanSpeed, 0, f.id)
            XCTAssertEqual(f.fanBelowLayerTime, 0, f.id)
            XCTAssertEqual(f.fullFanSpeedLayer, 0, f.id)
        }
    }

    // MARK: Through the engine

    func mk3s(_ configure: (inout PrintSettings) -> Void = { _ in }) -> PrintSettings {
        var s = PrintSettings(printer: ProfileLibrary.printer(id: "prusa-mk3s")!,
                              filament: ProfileLibrary.filaments.first { $0.id == "prusament-pla" }!,
                              process: ProfileLibrary.processes.first { $0.id == "mk3s-quality-020" }!)
        configure(&s)
        return s
    }

    func slice(_ mesh: Mesh, _ settings: PrintSettings) throws -> SliceResult {
        var model = ProjectModel(settings: settings)
        model.addMesh(mesh, name: "part")
        return try SliceEngine.slice(objects: model.objects, settings: model.settings)
    }

    /// Length-over-speed time of a sliced layer, from where the layer before it ended.
    func nominalTimes(_ r: SliceResult) -> [Double] {
        var out: [Double] = []
        var start: Vec3? = nil
        for layer in r.layers {
            let from = start ?? layer.moves.first.map { Vec3($0.x, $0.y, $0.z) } ?? Vec3(0, 0, 0)
            out.append(LayerCooling.nominalTime(layer.moves, lengths: LayerCooling.lengths(layer.moves, start: from)))
            if let last = layer.moves.last { start = Vec3(last.x, last.y, last.z) }
        }
        return out
    }

    func testCubeLayersAreSlowedLikePrusaSlicers() throws {
        // A 20 mm cube with Prusament PLA on the MK3S. PrusaSlicer brings its sparse layers to 12.01 s by
        // taking perimeters (45 mm/s) and infill (80) down to about 26 mm/s and leaving the external
        // perimeter at its 25.
        let settings = mk3s()
        let r = try slice(Primitives.make(id: "cube")!, settings)
        let times = nominalTimes(r)
        let outer = Float(settings.process.outerWallSpeed)
        XCTAssertEqual(outer, 25)
        var slowed = 0
        for layer in r.layers.dropFirst(5).dropLast(8) {
            let k = layer.index
            XCTAssertEqual(times[k], 12.012, accuracy: 0.03, "layer \(k)")
            let walls = layer.moves.filter { $0.feature == .outerWall }.map(\.feedrate)
            let rest = layer.moves.filter { $0.feature == .innerWall || $0.feature == .sparseInfill }.map(\.feedrate)
            guard let lid = rest.max(), let slowest = rest.min(), let wall = walls.max() else { return XCTFail("layer \(k)") }
            // One lid over everything that was faster.
            XCTAssertEqual(lid, slowest, accuracy: 0.01, "layer \(k)")
            XCTAssertGreaterThan(lid, 23, "layer \(k)")
            XCTAssertLessThan(lid, 31, "layer \(k)")
            // The outer wall keeps its speed unless the lid came down past it.
            XCTAssertEqual(wall, Swift.min(outer, lid), accuracy: 0.01, "layer \(k)")
            // The printer takes a little longer than the bare figure, never less.
            XCTAssertGreaterThan(Double(layer.duration), times[k])
            XCTAssertLessThan(Double(layer.duration), times[k] * 1.12)
            slowed += 1
        }
        XCTAssertGreaterThan(slowed, 80)
        // The fan comes up over the layers after the first: 0, 33 %, 67 %, 100 %.
        let fans = r.layers.prefix(5).map { layer in layer.moves.first { $0.feature.isExtrusion && $0.feature != .bridge }!.fan }
        XCTAssertEqual(fans, [0, 33, 67, 100, 100])
    }

    func testFirstLayerIsSlowedToo() throws {
        // PrusaSlicer, 10 mm cylinder with a 30 s minimum: the first layer goes from 20 to 15 mm/s like
        // the others.
        let r = try slice(Primitives.cylinder(radius: 5, height: 2, segments: 64), mk3s { $0.filament.minLayerTime = 30 })
        let first = r.layers[0].moves.filter { $0.feature.isExtrusion && $0.feature != .bridge }
        XCTAssertFalse(first.isEmpty)
        for m in first { XCTAssertEqual(m.feedrate, 15, accuracy: 0.01) }
        // With the stock 12 s the first layer (13 s at 20 mm/s) is long enough as it is.
        let stock = try slice(Primitives.cylinder(radius: 5, height: 2, segments: 64), mk3s())
        XCTAssertEqual(stock.layers[0].moves.filter { $0.feature.isExtrusion }.map(\.feedrate).max(), 20)
    }

    func testCoolingOffLeavesEverySpeedAlone() throws {
        let cube = Primitives.make(id: "cube")!
        let off = try slice(cube, mk3s {
            $0.filament.minLayerTime = 0
            $0.filament.fullFanSpeedLayer = 0
        })
        let process = mk3s().process
        for layer in off.layers.dropFirst() {
            for m in layer.moves where m.feature == .innerWall { XCTAssertEqual(Double(m.feedrate), process.innerWallSpeed, accuracy: 0.01) }
            for m in layer.moves where m.feature.isExtrusion { XCTAssertEqual(m.fan, 100) }
        }
        // And the reported time is shorter than with cooling.
        let on = try slice(cube, mk3s())
        XCTAssertGreaterThan(on.stats.totalTime, off.stats.totalTime * 1.05)
    }

    func testReportedTimeIsTheTimeOfTheWrittenFile() throws {
        // Slowed feedrates are settled in whole mm/min before the layer is timed, so the estimate and
        // the G-code describe the same print.
        let settings = mk3s()
        let r = try slice(Primitives.cylinder(radius: 5, height: 6, segments: 64), settings)
        let text = GCodeWriter.gcode(for: r)
        let whole = TimeEstimateTests.interpret(text, printer: settings.printer)
        XCTAssertEqual(r.stats.totalTime, whole.seconds, accuracy: whole.seconds * 0.001)
        for layer in r.layers {
            for m in layer.moves where LayerCooling.mayBeSlowed(m.feature) {
                XCTAssertEqual(Double(m.feedrate) * 60, (Double(m.feedrate) * 60).rounded(), accuracy: 0.02, "layer \(layer.index)")
            }
        }
    }

    // MARK: Harness

    /// Applies the cooling slowdown to PrusaSlicer's own paths and prints how the result compares with
    /// what PrusaSlicer made of them: the same model sliced there with cooling off and with cooling on.
    /// `MACSLICE_COOLING_GCODE=/off.gcode,/on.gcode[,/off2.gcode,/on2.gcode…] swift test --filter testCoolingHarness`
    /// Optional `MACSLICE_COOLING_MIN_TIME` (default 12) and `MACSLICE_COOLING_FLOOR` (default 15).
    func testCoolingHarness() throws {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["MACSLICE_COOLING_GCODE"], !list.isEmpty else {
            throw XCTSkip("set MACSLICE_COOLING_GCODE to an uncooled and a cooled PrusaSlicer file of one model")
        }
        let paths = list.split(separator: ",").map(String.init)
        let slot = filament(minLayerTime: env["MACSLICE_COOLING_MIN_TIME"].flatMap(Double.init) ?? 12,
                            floor: env["MACSLICE_COOLING_FLOOR"].flatMap(Double.init) ?? 15)
        for pair in stride(from: 0, to: paths.count - 1, by: 2) {
            let plain = TimeEstimateTests.parse(try String(contentsOfFile: paths[pair], encoding: .utf8))
            let cooled = TimeEstimateTests.parse(try String(contentsOfFile: paths[pair + 1], encoding: .utf8))
            let n = Swift.min(plain.moves.count, cooled.moves.count)
            var worstTime = 0.0, worstFast = 0.0, worstSlow = 0.0, slowedLayers = 0, worstLayer = 0
            // Chunk 0 is the start G-code; the last layer carries the end G-code, which PrusaSlicer does not count.
            for k in 1..<(n - 1) {
                var moves = plain.moves[k]
                guard moves.count == cooled.moves[k].count else { continue }
                let before = speeds(moves)
                let ours = LayerCooling.slowDown(&moves, start: plain.starts[k], slots: [slot])
                let theirs = LayerCooling.nominalTime(cooled.moves[k], lengths: LayerCooling.lengths(cooled.moves[k], start: cooled.starts[k]))
                func range(_ m: [ToolMove]) -> (Double, Double) {
                    let v = m.filter { LayerCooling.mayBeSlowed($0.feature) }.map { Double($0.feedrate) }
                    return (v.min() ?? 0, v.max() ?? 0)
                }
                let a = range(moves), b = range(cooled.moves[k])
                if speeds(cooled.moves[k]) != before { slowedLayers += 1 }
                let dt = abs(ours / theirs - 1)
                if dt > worstTime { worstTime = dt; worstLayer = k - 1 }
                if b.1 > 0 { worstFast = Swift.max(worstFast, abs(a.1 / b.1 - 1)) }
                if b.0 > 0 { worstSlow = Swift.max(worstSlow, abs(a.0 / b.0 - 1)) }
                if k <= 6 || k % Swift.max(1, n / 10) == 0 {
                    print(String(format: "  LAYER %3d  time ours %7.3f theirs %7.3f   slowest ours %6.2f theirs %6.2f   fastest ours %6.2f theirs %6.2f",
                                 k - 1, ours, theirs, a.0, b.0, a.1, b.1))
                }
            }
            print(String(format: "COOLING %@: %d layers, %d slowed by PrusaSlicer; worst differences: time %.3f %% (layer %d), fastest feedrate %.3f %%, slowest feedrate %.3f %%",
                         URL(fileURLWithPath: paths[pair + 1]).lastPathComponent, n - 2, slowedLayers,
                         worstTime * 100, worstLayer, worstFast * 100, worstSlow * 100))
        }
    }
}
