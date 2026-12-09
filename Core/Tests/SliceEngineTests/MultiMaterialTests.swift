import XCTest
import simd
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceEngine

/// Multi-material printing: wipe tower, filament change sequence, per-slot behaviour and statistics.
final class MultiMaterialTests: XCTestCase {
    func filament(_ id: String) -> FilamentProfile { ProfileLibrary.filaments.first { $0.id == id }! }

    /// `slots.count` cubes, cube i printed by slot `slots[i]`; slots 1… are PETG, then whatever else the library has.
    func project(slots: [Int], configure: (inout PrintSettings) -> Void = { _ in }) -> ProjectModel {
        var settings = ProfileLibrary.defaultSettings
        let extra = (slots.max() ?? 0)
        let others = ProfileLibrary.filaments.filter { $0.id != settings.filament.id && $0.id != "petg" }
        settings.extraFilaments = (0..<extra).map { $0 == 0 ? filament("petg") : others[$0 - 1] }
        configure(&settings)
        var model = ProjectModel(settings: settings)
        for (i, _) in slots.enumerated() { model.addMesh(Primitives.make(id: "cube")!, name: "cube\(i)") }
        if slots.count > 1 { model.arrangeAll() }
        for (i, slot) in slots.enumerated() { model.objects[i].extruder = slot }
        return model
    }

    func slice(_ name: String, _ model: ProjectModel) throws -> (SliceResult, String) {
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let gcode = GCodeWriter.gcode(for: r)
        try gcode.write(to: EngineTests.outDir.appendingPathComponent("\(name).gcode"), atomically: true, encoding: .utf8)
        return (r, gcode)
    }

    /// Filament changes on each layer.
    func changesPerLayer(_ r: SliceResult) -> [Int] {
        var out: [Int] = []
        var last: UInt8? = nil
        for layer in r.layers {
            var n = 0
            for m in layer.moves {
                if let last, last != m.tool { n += 1 }
                last = m.tool
            }
            out.append(n)
        }
        return out
    }

    /// mm³ of tower extrusion printed straight after each change (the purge), one entry per change.
    func purgeVolumes(_ r: SliceResult) -> [Double] {
        var out: [Double] = []
        var last: UInt8? = nil
        for layer in r.layers {
            var purging = false, started = false
            var e = 0.0
            var slot = 0
            for m in layer.moves {
                if let last, last != m.tool {
                    purging = true
                    started = false
                    e = 0
                    slot = Int(m.tool)
                }
                last = m.tool
                guard purging else { continue }
                if m.feature == .wipeTower {
                    started = true
                    e += Double(m.e)
                } else if started || m.feature.isExtrusion {
                    let d = r.settings.filament(slot: slot).diameter
                    out.append(e * .pi * d * d / 4)
                    purging = false
                }
            }
            if purging {
                let d = r.settings.filament(slot: slot).diameter
                out.append(e * .pi * d * d / 4)
            }
        }
        return out
    }

    /// Every slot keeps its own retraction state: nothing extrudes while its filament is pulled back,
    /// and nothing recovers more than was retracted.
    func assertRetractionsBalance(_ r: SliceResult, file: StaticString = #filePath, line: UInt = #line) {
        var retracted = [Double](repeating: 0, count: 256)
        var bad = 0
        for layer in r.layers {
            for m in layer.moves {
                let t = Int(m.tool)
                switch m.feature {
                case .retract: retracted[t] -= Double(m.e)
                case .unretract:
                    retracted[t] -= Double(m.e)
                    if retracted[t] < -1e-4 { bad += 1 }
                case .travel: break
                default:
                    if retracted[t] > 1e-4 { bad += 1 }
                }
            }
        }
        XCTAssertEqual(bad, 0, "extrusion while retracted, or recovery without a retraction", file: file, line: line)
    }

    /// Warnings other than the two notices every PLA + PETG test print gets: the bed temperatures
    /// differ, and the tower is most of a small print. Those have tests of their own.
    func problems(_ r: SliceResult) -> [String] {
        r.warnings.filter { !$0.contains("bed temperatures") && !$0.contains("wipe tower uses") }
    }

    func tLines(_ gcode: String) -> [Substring] {
        gcode.split(separator: "\n").filter { $0.range(of: "^T[0-9]", options: .regularExpression) != nil }
    }

    // MARK: Tests

    func testTwoSlotsWithTower() throws {
        let model = project(slots: [0, 1])
        let (r, gcode) = try slice("mm-two", model)
        let p = model.settings.process
        XCTAssertEqual(problems(r), [])
        XCTAssertEqual(Set(r.layers.flatMap { $0.moves.map(\.tool) }), [0, 1])

        // At most one change per layer, and one on (nearly) every layer.
        let changes = changesPerLayer(r)
        XCTAssertLessThanOrEqual(changes.max() ?? 0, 1)
        XCTAssertGreaterThanOrEqual(changes.reduce(0, +), r.layers.count - 1)
        XCTAssertEqual(r.stats.toolChangeCount, changes.reduce(0, +))

        // A tower layer on every layer, inside the configured footprint.
        var lo = Vec2(.infinity, .infinity), hi = Vec2(-.infinity, -.infinity)
        for layer in r.layers {
            let tower = layer.moves.filter { $0.feature == .wipeTower }
            XCTAssertFalse(tower.isEmpty, "layer \(layer.index) has no tower")
            for m in tower {
                lo = simd_min(lo, Vec2(Double(m.x), Double(m.y)))
                hi = simd_max(hi, Vec2(Double(m.x), Double(m.y)))
            }
        }
        XCTAssertGreaterThan(lo.x, p.wipeTowerX - 2)
        XCTAssertGreaterThan(lo.y, p.wipeTowerY - 2)
        XCTAssertLessThan(hi.x, p.wipeTowerX + p.wipeTowerWidth + 2)
        XCTAssertLessThan(hi.y, p.wipeTowerY + 60)

        // Each change purges the configured volume.
        let purges = purgeVolumes(r)
        XCTAssertEqual(purges.count, r.stats.toolChangeCount)
        for v in purges { XCTAssertEqual(v, p.purgeVolume, accuracy: p.purgeVolume * 0.03) }

        // Per-slot statistics include the tower.
        let towerLength = r.stats.perFeature[.wipeTower]?.filamentLength ?? 0
        XCTAssertGreaterThan(towerLength, 0)
        XCTAssertEqual(r.stats.filamentLengthByTool.reduce(0, +), r.stats.filamentLength, accuracy: 0.01)
        var byTool = [0.0, 0.0]
        for layer in r.layers { for m in layer.moves where m.feature.isExtrusion { byTool[Int(m.tool)] += Double(m.e) } }
        XCTAssertEqual(r.stats.filamentLengthByTool[0], byTool[0], accuracy: 0.01)
        XCTAssertEqual(r.stats.filamentLengthByTool[1], byTool[1], accuracy: 0.01)
        // The two cubes are the same, so the slots differ only by flow ratio and their share of the tower.
        XCTAssertGreaterThan(r.stats.filamentLengthByTool[1], 500 + towerLength * 0.3)
        XCTAssertEqual(r.stats.filamentWeightByTool.count, 2)
        // Time allowance for the changes.
        XCTAssertGreaterThan(r.stats.totalTime, Double(r.stats.toolChangeCount) * ToolPlanner.toolChangeSeconds(model.settings.printer))

        assertRetractionsBalance(r)

        // G-code: T commands, temperatures switching both ways, header lines.
        let pla = model.settings.filament, petg = model.settings.extraFilaments[0]
        XCTAssertNotEqual(pla.nozzleTemp, petg.nozzleTemp)
        XCTAssertTrue(gcode.contains("\nT1\n"))
        XCTAssertTrue(gcode.contains("\nT0\n"))
        XCTAssertEqual(tLines(gcode).count, r.stats.toolChangeCount + 1)
        let hot = Swift.max(pla.nozzleTemp, petg.nozzleTemp), cool = Swift.min(pla.nozzleTemp, petg.nozzleTemp)
        XCTAssertTrue(gcode.contains("\nM109 S\(Int(hot)) ; nozzle temperature for slot"))
        XCTAssertTrue(gcode.contains("\nM104 S\(Int(cool)) ; nozzle temperature for slot"))
        XCTAssertTrue(gcode.contains("; filament slot 1: "))
        XCTAssertTrue(gcode.contains("; filament slot 2: "))
        XCTAssertTrue(gcode.contains("; filament changes = \(r.stats.toolChangeCount)"))
        XCTAssertTrue(gcode.contains(";TYPE:Prime tower"))
        if abs(pla.pressureAdvance - petg.pressureAdvance) > 1e-9 {
            XCTAssertTrue(gcode.contains("M900 K") || gcode.contains("SET_PRESSURE_ADVANCE") || gcode.contains("M572"))
        }
    }

    func testThreeSlots() throws {
        let model = project(slots: [0, 1, 2])
        let (r, gcode) = try slice("mm-three", model)
        XCTAssertEqual(Set(r.layers.flatMap { $0.moves.map(\.tool) }), [0, 1, 2])
        let changes = changesPerLayer(r)
        XCTAssertLessThanOrEqual(changes.max() ?? 0, 2)
        XCTAssertEqual(r.stats.filamentLengthByTool.count, 3)
        for v in r.stats.filamentLengthByTool { XCTAssertGreaterThan(v, 500) }
        let p = model.settings.process
        let purges = purgeVolumes(r)
        XCTAssertEqual(purges.count, r.stats.toolChangeCount)
        for v in purges { XCTAssertEqual(v, p.purgeVolume, accuracy: p.purgeVolume * 0.03) }
        for layer in r.layers { XCTAssertTrue(layer.moves.contains { $0.feature == .wipeTower }) }
        assertRetractionsBalance(r)
        XCTAssertTrue(gcode.contains("\nT2\n"))
        XCTAssertTrue(gcode.contains("; filament slot 3: "))
    }

    func testOneSlotUsedIsUnchanged() throws {
        // Slots are set up but everything prints with slot 1: same output as a single-filament print.
        var plain = project(slots: [0, 0])
        plain.settings.extraFilaments = []
        var spare = project(slots: [0, 0])
        spare.settings.extraFilaments = [filament("petg")]
        let (r0, g0) = try slice("mm-one-plain", plain)
        let (r1, g1) = try slice("mm-one-spare", spare)
        XCTAssertEqual(g0, g1)
        XCTAssertEqual(r0.stats.filamentLength, r1.stats.filamentLength, accuracy: 1e-9)
        XCTAssertNil(r1.stats.perFeature[.wipeTower])
        XCTAssertEqual(r1.stats.toolChangeCount, 0)
        XCTAssertTrue(tLines(g1).isEmpty)
        XCTAssertFalse(g1.contains("filament change"))
        XCTAssertEqual(r1.warnings, [])
    }

    func testManualSwapUsesTemplateAndNoToolCommands() throws {
        let model = project(slots: [0, 1]) { $0.printer.toolChangeGCode = "M600" }
        let (r, gcode) = try slice("mm-m600", model)
        XCTAssertGreaterThan(r.stats.toolChangeCount, 0)
        XCTAssertTrue(tLines(gcode).isEmpty, "manual swap must not emit T commands")
        let swaps = gcode.split(separator: "\n").filter { $0 == "M600" }.count
        XCTAssertEqual(swaps, r.stats.toolChangeCount)
        assertRetractionsBalance(r)
    }

    func testTemplatePlaceholders() throws {
        let model = project(slots: [0, 1]) { $0.printer.toolChangeGCode = "; swap {previous_tool}>{tool} at {nozzle_temp}\nT{tool}" }
        let (_, gcode) = try slice("mm-template", model)
        let petg = model.settings.extraFilaments[0]
        XCTAssertTrue(gcode.contains("; swap 0>1 at \(Int(petg.nozzleTempFirstLayer))") || gcode.contains("; swap 0>1 at \(Int(petg.nozzleTemp))"))
        XCTAssertTrue(gcode.contains("; swap 1>0 at "))
        XCTAssertFalse(gcode.contains("{"))
    }

    func testTowerOffAndWarnings() throws {
        // Switched off: changes still happen, no tower.
        let off = project(slots: [0, 1]) { $0.process.wipeTower = false }
        let (r, _) = try slice("mm-no-tower", off)
        XCTAssertNil(r.stats.perFeature[.wipeTower])
        XCTAssertGreaterThan(r.stats.toolChangeCount, 0)
        XCTAssertLessThanOrEqual(changesPerLayer(r).max() ?? 0, 1)
        assertRetractionsBalance(r)

        // Off the bed.
        let outside = project(slots: [0, 1]) { $0.process.wipeTowerX = $0.printer.bedWidth - 10 }
        let ro = try SliceEngine.slice(objects: outside.objects, settings: outside.settings)
        XCTAssertTrue(ro.warnings.contains { $0.contains("does not fit on the bed") }, "\(ro.warnings)")

        // On top of a model.
        var onModel = project(slots: [0, 1])
        let c = onModel.objects[0].position
        onModel.settings.process.wipeTowerX = Double(c.x) - 5
        onModel.settings.process.wipeTowerY = Double(c.y) - 5
        let rm = try SliceEngine.slice(objects: onModel.objects, settings: onModel.settings)
        XCTAssertTrue(rm.warnings.contains { $0.contains("overlaps the models") }, "\(rm.warnings)")
    }

    func testTowerStopsAfterLastChange() throws {
        // Slot 2 prints a half-height cube: above it there is nothing to purge and no tower.
        var model = project(slots: [0, 1])
        model.objects[1].scale = Vec3(1, 1, 0.5)
        model.objects[1].position.z = model.objects[0].position.z - 5
        let (r, _) = try slice("mm-short", model)
        XCTAssertEqual(problems(r), [])
        let changes = changesPerLayer(r)
        let last = changes.lastIndex { $0 > 0 }!
        XCTAssertLessThan(last, r.layers.count * 6 / 10)
        XCTAssertGreaterThan(last, r.layers.count * 4 / 10)
        for (i, layer) in r.layers.enumerated() {
            XCTAssertEqual(layer.moves.contains { $0.feature == .wipeTower }, i <= last, "layer \(i)")
        }
        assertRetractionsBalance(r)
    }

    func testRaftLayersGetSparseTower() throws {
        let model = project(slots: [0, 1]) { $0.process.raftLayers = 3 }
        let plain = try SliceEngine.slice(objects: model.objects, settings: project(slots: [0, 1]).settings)
        let (r, _) = try slice("mm-raft", model)
        try XCTSkipIf(r.layers.count == plain.layers.count, "raft not implemented yet")
        let raft = r.layers.count - plain.layers.count
        var sparse = 0.0, dense = 0.0
        for (i, layer) in r.layers.enumerated() {
            let tower = layer.moves.filter { $0.feature == .wipeTower }
            XCTAssertFalse(tower.isEmpty, "layer \(i) has no tower")
            if i < raft {
                // No change on a raft layer: one slot prints it, tower included.
                XCTAssertEqual(Set(layer.moves.map(\.tool)).count, 1)
                if i > 0 { sparse += tower.reduce(0) { $0 + Double($1.e) } }
            } else if i == raft + 2 {
                dense = tower.reduce(0) { $0 + Double($1.e) }
            }
        }
        XCTAssertLessThan(sparse / Double(Swift.max(1, raft - 1)), dense * 0.6)
        XCTAssertLessThanOrEqual(changesPerLayer(r).max() ?? 0, 1)
        assertRetractionsBalance(r)
    }

    func testPrusaMK3SManualSwap() throws {
        // The single-extruder case this is for: an MK3S, PLA and PETG swapped by hand with M600.
        var settings = PrintSettings(printer: ProfileLibrary.printer(id: "prusa-mk3s")!,
                                     filament: filament("prusament-pla"),
                                     process: ProfileLibrary.processes.first { $0.id == "mk3s-quality-020" }!)
        settings.extraFilaments = [filament("prusament-petg")]
        settings.printer.toolChangeGCode = "M600"
        var model = ProjectModel(settings: settings)
        model.addMesh(Primitives.make(id: "cube")!, name: "a")
        model.addMesh(Primitives.make(id: "cube")!, name: "b")
        model.arrangeAll()
        model.objects[1].extruder = 1
        let (r, gcode) = try slice("mm-mk3s", model)
        // Two things worth knowing, and nothing else: the bed temperatures disagree (PLA 60, PETG 90),
        // and a swap on every layer is a lot of swapping.
        XCTAssertEqual(r.warnings.count, 2, "\(r.warnings)")
        XCTAssertTrue(r.warnings.contains { $0.contains("bed temperatures") && $0.contains("60 °C") && $0.contains("90 °C") })
        XCTAssertTrue(r.warnings.contains { $0.contains("pauses \(r.stats.toolChangeCount) times") })
        XCTAssertTrue(tLines(gcode).isEmpty)
        XCTAssertEqual(gcode.split(separator: "\n").filter { $0 == "M600" }.count, r.stats.toolChangeCount)
        XCTAssertLessThanOrEqual(changesPerLayer(r).max() ?? 0, 1)
        // Linear advance follows the filament: both values appear.
        XCTAssertTrue(gcode.contains("M900 K0.05 ;"))
        XCTAssertTrue(gcode.contains("M900 K0.08 ;"))
        // PETG retracts 1.0 mm on this profile, PLA the printer's 0.8 mm.
        for layer in r.layers {
            for m in layer.moves where m.feature == .retract {
                XCTAssertEqual(Double(-m.e), m.tool == 1 ? 1.0 : 0.8, accuracy: 1e-4)
            }
        }
        assertRetractionsBalance(r)
        let bed = settings.printer
        for layer in r.layers {
            for m in layer.moves where m.feature == .wipeTower {
                XCTAssertTrue(m.x > 0 && Double(m.x) < bed.bedWidth && m.y > 0 && Double(m.y) < bed.bedDepth)
            }
        }
    }

    func testPerSlotFanRetractionAndCooling() throws {
        let model = project(slots: [0, 1]) {
            $0.filament.fanSpeed = 100
            $0.filament.retractLengthOverride = nil
            $0.extraFilaments[0].fanSpeed = 40
            $0.extraFilaments[0].bridgeFanSpeed = 40
            $0.extraFilaments[0].retractLengthOverride = 1.7
            $0.extraFilaments[0].disableFanFirstLayers = 3
            $0.filament.disableFanFirstLayers = 1
        }
        let (r, _) = try slice("mm-per-slot", model)
        let base = model.settings.printer.retractLength
        XCTAssertNotEqual(base, 1.7)
        var seen = [0, 0]
        for layer in r.layers {
            for m in layer.moves {
                let t = Int(m.tool)
                if m.feature == .retract {
                    XCTAssertEqual(Double(-m.e), t == 1 ? 1.7 : Swift.max(0.5, base), accuracy: 1e-4)
                    seen[t] += 1
                }
                guard m.feature.isExtrusion, m.feature != .bridge else { continue }
                if t == 0 {
                    XCTAssertEqual(m.fan, layer.index >= 1 ? 100 : 0)
                } else {
                    XCTAssertEqual(m.fan, layer.index >= 3 ? 40 : 0)
                }
            }
        }
        XCTAssertGreaterThan(seen[0], 0)
        XCTAssertGreaterThan(seen[1], 0)
    }

    func testSkirtAndSupportsDoNotAddChanges() throws {
        // Slot 2 prints the only object on the bed's first layers: the skirt goes with it, no change.
        var model = project(slots: [1])
        model.settings.process.adhesionType = .skirt
        let (r, gcode) = try slice("mm-slot2-only", model)
        XCTAssertEqual(Set(r.layers.flatMap { $0.moves.map(\.tool) }), [1])
        XCTAssertEqual(r.stats.toolChangeCount, 0)
        XCTAssertNil(r.stats.perFeature[.wipeTower])
        XCTAssertGreaterThan(r.stats.perFeature[.skirtBrim]?.filamentLength ?? 0, 0)
        // The printer is told which slot to use, once, and heats for that filament.
        XCTAssertEqual(tLines(gcode).map(String.init), ["T1 ; first filament slot"])
        XCTAssertTrue(gcode.contains("; filament slot 2: "))

        // Two slots with supports: still one change per layer at most.
        var sup = ProjectModel(settings: project(slots: [0, 1]).settings)
        sup.addMesh(Primitives.make(id: "cube")!, name: "cube")
        sup.addMesh(Primitives.make(id: "overhang-test") ?? Primitives.make(id: "bridge-test")!, name: "overhang")
        sup.arrangeAll()
        sup.objects[1].extruder = 1
        sup.settings.process.supportEnabled = true
        let rs = try SliceEngine.slice(objects: sup.objects, settings: sup.settings)
        XCTAssertLessThanOrEqual(changesPerLayer(rs).max() ?? 0, 1)
        assertRetractionsBalance(rs)
    }

    // MARK: Cost of the tower, manual swaps, bed temperature, slot order

    /// Slots that print model paths on each layer (walls and fills, not skirt, supports or tower).
    func modelSlotsPerLayer(_ r: SliceResult) -> [Set<UInt8>] {
        let other: Set<FeatureType> = [.wipeTower, .skirtBrim, .support, .supportInterface, .travel, .retract, .unretract]
        return r.layers.map { layer in Set(layer.moves.filter { !other.contains($0.feature) }.map(\.tool)) }
    }

    /// Cubes of different heights, cube i printed by slot i and `heights[i]` mm tall.
    func stairs(heights: [Double], configure: (inout PrintSettings) -> Void = { _ in }) -> ProjectModel {
        var model = project(slots: Array(heights.indices), configure: configure)
        for (i, h) in heights.enumerated() {
            model.objects[i].scale.z = Float(h / 20)
            model.objects[i].dropToBed()
        }
        return model
    }

    func testManualSwapOnlyPrimes() throws {
        // With M600 the printer's own routine flushes the old filament, so the tower gets the small
        // prime, not the full purge, and the estimate allows for a person doing the swap.
        let manual = project(slots: [0, 1]) { $0.printer.toolChangeGCode = "M600" }
        let auto = project(slots: [0, 1])
        let (rm, gm) = try slice("mm-manual-prime", manual)
        let ra = try SliceEngine.slice(objects: auto.objects, settings: auto.settings)
        let p = manual.settings.process
        XCTAssertEqual(p.manualPurgeVolume, 15)
        let purges = purgeVolumes(rm)
        XCTAssertEqual(purges.count, rm.stats.toolChangeCount)
        for v in purges { XCTAssertEqual(v, p.manualPurgeVolume, accuracy: 0.5) }
        XCTAssertTrue(tLines(gm).isEmpty)
        // Same number of changes, a fraction of the tower filament.
        XCTAssertEqual(rm.stats.toolChangeCount, ra.stats.toolChangeCount)
        let towerManual = rm.stats.perFeature[.wipeTower]?.filamentLength ?? 0
        let towerAuto = ra.stats.perFeature[.wipeTower]?.filamentLength ?? 0
        XCTAssertGreaterThan(towerManual, 0)
        XCTAssertLessThan(towerManual, towerAuto * 0.25)
        // 90 s per swap by default against 15 s for an automatic change.
        let pr = manual.settings.printer
        XCTAssertEqual(ToolPlanner.toolChangeSeconds(pr), pr.manualFilamentChangeTime)
        XCTAssertEqual(ToolPlanner.toolChangeSeconds(auto.settings.printer), auto.settings.printer.filamentChangeTime)
        XCTAssertGreaterThan(rm.stats.totalTime, Double(rm.stats.toolChangeCount) * pr.manualFilamentChangeTime)
        XCTAssertTrue(rm.warnings.contains { $0.contains("manual filament swap") })
        assertRetractionsBalance(rm)

        // A purge volume below the prime wins: the prime never exceeds what an automatic change would purge.
        let tiny = project(slots: [0, 1]) {
            $0.printer.toolChangeGCode = "M600"
            $0.process.purgeVolume = 6
        }
        let rt = try SliceEngine.slice(objects: tiny.objects, settings: tiny.settings)
        for v in purgeVolumes(rt) { XCTAssertEqual(v, 6, accuracy: 0.3) }
    }

    func testChangeTimeSettingDrivesTheEstimate() throws {
        let a = project(slots: [0, 1]) { $0.printer.filamentChangeTime = 15 }
        let b = project(slots: [0, 1]) { $0.printer.filamentChangeTime = 45 }
        let ra = try SliceEngine.slice(objects: a.objects, settings: a.settings)
        let rb = try SliceEngine.slice(objects: b.objects, settings: b.settings)
        XCTAssertEqual(ra.stats.toolChangeCount, rb.stats.toolChangeCount)
        XCTAssertGreaterThan(ra.stats.toolChangeCount, 50)
        // Every layer is long enough that cooling does not interfere: the difference is the allowance.
        XCTAssertEqual(rb.stats.totalTime - ra.stats.totalTime, 30 * Double(ra.stats.toolChangeCount),
                       accuracy: 0.02 * rb.stats.totalTime)
    }

    func testPurgeRunsAtTheFilamentsMaximumFlow() throws {
        // A profile with slow infill: the purge is not held to that speed, it runs as fast as the
        // filament melts (above the first layer), which is what limits a purge.
        let model = project(slots: [0, 1]) {
            $0.process.sparseInfillSpeed = 40
            $0.printer.maxPrintSpeed = 300
        }
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        var checked = 0
        for layer in r.layers.dropFirst() {
            var last: UInt8? = nil
            var purging = false
            for m in layer.moves {
                if let last, last != m.tool { purging = true }
                last = m.tool
                guard purging, m.feature == .wipeTower, m.e > 0 else {
                    if purging, m.feature.isExtrusion, m.feature != .wipeTower { purging = false }
                    continue
                }
                let fil = model.settings.filament(slot: Int(m.tool))
                // The purge is the solid zigzag: its lines are the long ones.
                let flowLimit = fil.maxVolumetricSpeed
                let area = Double(m.width) * Double(m.height)
                guard area > 0 else { continue }
                let flow = Double(m.feedrate) * area
                XCTAssertLessThanOrEqual(flow, flowLimit * 1.15, "layer \(layer.index)")
                if Double(m.feedrate) > 41 { checked += 1 }
                purging = Double(m.feedrate) > 41
            }
        }
        // Most purge lines run faster than the 40 mm/s infill speed.
        XCTAssertGreaterThan(checked, r.stats.toolChangeCount * 10)
    }

    func testTowerCostWarning() throws {
        // Two small cubes that change filament on every layer: the tower is most of the print, and says so.
        let model = project(slots: [0, 1])
        let r = try SliceEngine.slice(objects: model.objects, settings: model.settings)
        let tower = r.stats.perFeature[.wipeTower]?.filamentLength ?? 0
        XCTAssertGreaterThan(tower, 0.5 * r.stats.filamentLength)
        XCTAssertTrue(r.warnings.contains { $0.contains("wipe tower uses") && $0.contains("\(r.stats.toolChangeCount) filament changes") },
                      "\(r.warnings)")
        // A small purge volume keeps the tower a minor part of the print: no warning.
        let lean = project(slots: [0, 1]) { $0.process.purgeVolume = 20 }
        let rl = try SliceEngine.slice(objects: lean.objects, settings: lean.settings)
        XCTAssertLessThan(rl.stats.perFeature[.wipeTower]?.filamentLength ?? 0, 0.5 * rl.stats.filamentLength)
        XCTAssertFalse(rl.warnings.contains { $0.contains("wipe tower uses") })
    }

    func testBedTemperatureFollowsTheFirstLayer() throws {
        // PLA (60 °C bed) in slot 1, PETG (80 °C) in slot 2. The bed cannot follow filament changes, so
        // it takes the temperature of whichever filament prints most of the first layer.
        func bedCommands(_ gcode: String) -> [String] {
            gcode.split(separator: "\n").filter { $0.hasPrefix("M140 S") || $0.hasPrefix("M190 S") }.map(String.init)
        }
        let pla = filament("pla"), petg = filament("petg")
        XCTAssertGreaterThan(petg.bedTempFirstLayer - pla.bedTempFirstLayer, 10)

        // PETG cube twice as wide and deep as the PLA one: PETG wins the first layer.
        var big = project(slots: [0, 1])
        big.objects[1].scale.x = 2
        big.objects[1].scale.y = 2
        big.arrangeAll()
        let (rb, gb) = try slice("mm-bed-petg", big)
        XCTAssertEqual(MultiMaterial.bedSlot(layers: rb.layers, settings: big.settings), 1)
        XCTAssertTrue(gb.contains("M190 S\(Int(petg.bedTempFirstLayer))"), "\(bedCommands(gb))")
        XCTAssertFalse(gb.contains("M190 S\(Int(pla.bedTempFirstLayer)) "))
        XCTAssertTrue(rb.warnings.contains {
            $0.contains("bed temperatures") && $0.contains("\(Int(petg.bedTempFirstLayer)) °C for the whole print") && $0.contains(petg.name)
        }, "\(rb.warnings)")

        // The other way round: PLA wins, and the bed never goes to the PETG temperature.
        var small = project(slots: [0, 1])
        small.objects[0].scale.x = 2
        small.objects[0].scale.y = 2
        small.arrangeAll()
        let (rs, gs) = try slice("mm-bed-pla", small)
        XCTAssertEqual(MultiMaterial.bedSlot(layers: rs.layers, settings: small.settings), 0)
        XCTAssertTrue(gs.contains("M190 S\(Int(pla.bedTempFirstLayer))"))
        XCTAssertFalse(gs.contains("S\(Int(petg.bedTempFirstLayer)) ; "), "bed must not follow the PETG slot")
        XCTAssertTrue(rs.warnings.contains { $0.contains("bed temperatures") && $0.contains(pla.name) })
        // No bed command inside the print apart from the start and end sequences' own.
        let body = gs.components(separatedBy: ";LAYER:1\n").last ?? ""
        XCTAssertFalse(body.contains("M190"))

        // Filaments that agree to within 10 °C: no warning.
        let close = project(slots: [0, 1]) { $0.extraFilaments[0].bedTemp = 65; $0.extraFilaments[0].bedTempFirstLayer = 65 }
        let rc = try SliceEngine.slice(objects: close.objects, settings: close.settings)
        XCTAssertFalse(rc.warnings.contains { $0.contains("bed temperatures") })
    }

    func testSlotOrderPlanIsMinimal() {
        // Fewest changes over a print = every layer's (slots − 1) plus one for each pair of neighbouring
        // layers where the first cannot end on the slot the second starts with. Check the planner
        // against an exhaustive search on small prints, including sets that do not nest.
        func cost(_ orders: [[Int]], loaded: Int?) -> Int {
            var cur = loaded
            var n = 0
            for o in orders {
                for t in o {
                    if let c = cur, c != t { n += 1 }
                    cur = t
                }
            }
            return n
        }
        func permutations(_ a: [Int]) -> [[Int]] {
            guard a.count > 1 else { return [a] }
            var out: [[Int]] = []
            for i in a.indices {
                var rest = a
                let x = rest.remove(at: i)
                for p in permutations(rest) { out.append([x] + p) }
            }
            return out
        }
        func bruteForce(_ sets: [[Int]], loaded: Int?) -> Int {
            var best = Int.max
            func go(_ k: Int, _ acc: [[Int]]) {
                if k == sets.count {
                    best = Swift.min(best, cost(acc, loaded: loaded))
                    return
                }
                for p in permutations(sets[k]) { go(k + 1, acc + [p]) }
            }
            go(0, [])
            return best
        }
        var rng = SystemRandomNumberGenerator()
        var cases: [([[Int]], Int?)] = [
            ([[0, 1, 2], [0, 1, 2], [1, 2], [1, 2], [2]], nil),
            ([[0, 1, 2, 3], [0, 1, 3], [0, 3], [3]], nil),
            ([[0, 1], [], [1, 2], [0], [0, 2]], 1),
            ([[2], [0, 1, 2], [0], [1, 2]], 0),
            ([[0], [0], [0]], nil),
        ]
        for _ in 0..<200 {
            let layers = Int.random(in: 1...5, using: &rng)
            let sets = (0..<layers).map { _ in (0..<4).filter { _ in Int.random(in: 0...2, using: &rng) > 0 } }
            cases.append((sets, Bool.random(using: &rng) ? Int.random(in: 0..<4, using: &rng) : nil))
        }
        for (sets, loaded) in cases {
            let orders = ToolPlanner.toolOrders(for: sets, loaded: loaded)
            XCTAssertEqual(orders.count, sets.count)
            for (o, s) in zip(orders, sets) { XCTAssertEqual(o.sorted(), s.sorted(), "\(sets)") }
            XCTAssertEqual(cost(orders, loaded: loaded), bruteForce(sets, loaded: loaded), "sets \(sets) loaded \(String(describing: loaded))")
        }
    }

    func testThreeAndFourSlotsChangeAsLittleAsPossible() throws {
        // Objects of different heights, the tallest on the highest slot: each layer needs (slots − 1)
        // changes and, because the slots a layer uses always include the next layer's, nothing more.
        for (name, heights) in [("mm-stairs3", [4.0, 8.0, 12.0]), ("mm-stairs4", [6.0, 10.0, 4.0, 12.0])] {
            let model = stairs(heights: heights)
            let (r, _) = try slice(name, model)
            let slots = modelSlotsPerLayer(r)
            XCTAssertEqual(Set(slots.map(\.count)).count, heights.count, "\(name): every step of the stairs is sliced")
            let minimum = slots.reduce(0) { $0 + Swift.max(0, $1.count - 1) }
            XCTAssertEqual(r.stats.toolChangeCount, minimum, name)
            let changes = changesPerLayer(r)
            XCTAssertEqual(changes.reduce(0, +), minimum, name)
            for (i, n) in changes.enumerated() {
                XCTAssertLessThanOrEqual(n, slots[i].count, "\(name) layer \(i)")
            }
            // Every change still purges on the tower, and the tower ends with the last change.
            let purges = purgeVolumes(r)
            XCTAssertEqual(purges.count, minimum, name)
            for v in purges { XCTAssertEqual(v, model.settings.process.purgeVolume, accuracy: model.settings.process.purgeVolume * 0.03) }
            assertRetractionsBalance(r)
        }
    }
}
