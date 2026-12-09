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

    func tLines(_ gcode: String) -> [Substring] {
        gcode.split(separator: "\n").filter { $0.range(of: "^T[0-9]", options: .regularExpression) != nil }
    }

    // MARK: Tests

    func testTwoSlotsWithTower() throws {
        let model = project(slots: [0, 1])
        let (r, gcode) = try slice("mm-two", model)
        let p = model.settings.process
        XCTAssertEqual(r.warnings, [])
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
        XCTAssertGreaterThan(r.stats.totalTime, Double(r.stats.toolChangeCount) * ToolPlanner.toolChangeSeconds)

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
        XCTAssertEqual(r.warnings, [])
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
        XCTAssertEqual(r.warnings, [])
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
}
