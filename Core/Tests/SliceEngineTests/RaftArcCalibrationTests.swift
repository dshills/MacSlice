import XCTest
import simd
import SliceKit
import SliceIO
import SliceProfiles
@testable import SliceEngine

/// Raft, arc fitting (G2 / G3) and calibration sweeps.
final class RaftArcCalibrationTests: XCTestCase {
    // MARK: Helpers

    func project(_ ids: [String], configure: (inout PrintSettings) -> Void = { _ in }) -> ProjectModel {
        var model = ProjectModel(settings: ProfileLibrary.defaultSettings)
        for id in ids { model.addMesh(Primitives.make(id: id)!, name: id) }
        if ids.count > 1 { model.arrangeAll() }
        configure(&model.settings)
        return model
    }

    func slice(_ model: ProjectModel) throws -> SliceResult {
        try SliceEngine.slice(objects: model.objects, settings: model.settings)
    }

    func save(_ gcode: String, _ name: String) {
        try? FileManager.default.createDirectory(at: EngineTests.outDir, withIntermediateDirectories: true)
        try? gcode.write(to: EngineTests.outDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    func filament(_ r: SliceResult, _ f: FeatureType) -> Double { r.stats.perFeature[f]?.filamentLength ?? 0 }

    /// XY bounding box of a layer's extrusion moves with one of the given features.
    func bounds(_ layer: SlicedLayer, _ features: Set<FeatureType>) -> (min: Vec2, max: Vec2)? {
        var lo = Vec2(.infinity, .infinity), hi = Vec2(-.infinity, -.infinity)
        var px = Double(layer.start.x), py = Double(layer.start.y)
        var any = false
        for m in layer.moves {
            let x = Double(m.x), y = Double(m.y)
            if features.contains(m.feature) {
                lo = Vec2(Swift.min(lo.x, x, px), Swift.min(lo.y, y, py))
                hi = Vec2(Swift.max(hi.x, x, px), Swift.max(hi.y, y, py))
                any = true
            }
            if m.feature != .retract && m.feature != .unretract {
                px = x
                py = y
            }
        }
        return any ? (lo, hi) : nil
    }

    struct GStats {
        var lines = 0
        var arcs = 0
        var linearExtrusions = 0
        var e = 0.0
        var maxRadiusMismatch = 0.0
        var maxSweep = 0.0
        var problems: [String] = []
    }

    /// Walks G-code, checking every arc: both endpoints on the circle its I / J give, a sweep below a
    /// full turn, and extrusion on it. Sums all extrusion that comes with XY motion.
    func analyse(_ gcode: String) -> GStats {
        var st = GStats()
        var x = 0.0, y = 0.0
        for (n, raw) in gcode.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            st.lines += 1
            let code = raw.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let words = code.split(separator: " ")
            guard let cmd = words.first, ["G0", "G1", "G2", "G3"].contains(String(cmd)) else { continue }
            var a: [Character: Double] = [:]
            for w in words.dropFirst() {
                guard let k = w.first, let v = Double(w.dropFirst()) else {
                    st.problems.append("line \(n + 1): bad word \(w)")
                    continue
                }
                a[k] = v
            }
            let nx = a["X"] ?? x, ny = a["Y"] ?? y
            let moved = a["X"] != nil || a["Y"] != nil
            let e = a["E"] ?? 0
            if cmd == "G2" || cmd == "G3" {
                st.arcs += 1
                guard let i = a["I"], let j = a["J"] else {
                    st.problems.append("line \(n + 1): arc without I/J")
                    continue
                }
                let cx = x + i, cy = y + j
                let r0 = hypot(x - cx, y - cy), r1 = hypot(nx - cx, ny - cy)
                st.maxRadiusMismatch = Swift.max(st.maxRadiusMismatch, abs(r0 - r1))
                if abs(r0 - r1) > 0.003 { st.problems.append("line \(n + 1): endpoints off the circle (\(r0) vs \(r1))") }
                let a0 = atan2(y - cy, x - cx), a1 = atan2(ny - cy, nx - cx)
                var sweep = (cmd == "G2" ? a0 - a1 : a1 - a0).truncatingRemainder(dividingBy: 2 * .pi)
                if sweep < 0 { sweep += 2 * .pi }
                if sweep < 1e-9 { sweep = 2 * .pi }
                st.maxSweep = Swift.max(st.maxSweep, sweep)
                if sweep > 1.95 * .pi { st.problems.append("line \(n + 1): arc sweeps a full turn") }
                if e <= 0 { st.problems.append("line \(n + 1): arc without extrusion") }
                if a["Z"] != nil { st.problems.append("line \(n + 1): arc with Z") }
                st.e += e
            } else if moved && e > 0 {
                st.linearExtrusions += 1
                st.e += e
            }
            x = nx
            y = ny
        }
        return st
    }

    /// Lines of the G-code grouped under the `;Z:` of the layer they belong to.
    func byLayer(_ gcode: String) -> [(z: Double, lines: [String])] {
        var out: [(z: Double, lines: [String])] = []
        for raw in gcode.split(separator: "\n") {
            if raw.hasPrefix(";Z:"), let z = Double(raw.dropFirst(3)) {
                out.append((z, []))
            } else if !out.isEmpty {
                out[out.count - 1].lines.append(String(raw))
            }
        }
        return out
    }

    // MARK: Raft

    func testRaftLiftsThePrint() throws {
        let base = try slice(project(["cube"]))
        let model = project(["cube"]) { $0.process.raftLayers = 3 }
        let r = try slice(model)
        let cfg = Cfg(model.settings)
        let specs = Raft.specs(cfg)
        XCTAssertEqual(specs.count, 3)
        let raftH = specs.reduce(0) { $0 + $1.height }
        let lift = raftH + model.settings.process.raftGap

        XCTAssertEqual(r.layers.count, base.layers.count + 3)
        XCTAssertEqual(r.layers.map(\.index), Array(0..<r.layers.count))
        // The first object layer sits on the raft plus the air gap; every layer above moves up with it.
        for (i, l) in base.layers.enumerated() {
            XCTAssertEqual(Double(r.layers[i + 3].z), Double(l.z) + lift, accuracy: 1e-4)
        }
        XCTAssertEqual(r.stats.maxZ, base.stats.maxZ + lift, accuracy: 1e-3)
        // Raft layers stack up from the bed.
        var z = 0.0
        for k in 0..<3 {
            z += specs[k].height
            XCTAssertEqual(Double(r.layers[k].z), z, accuracy: 1e-5)
            XCTAssertEqual(Double(r.layers[k].height), specs[k].height, accuracy: 1e-5)
            let features = Set(r.layers[k].moves.filter { $0.feature.isExtrusion }.map(\.feature))
            XCTAssertEqual(features, k == 0 ? [.support, .skirtBrim] : (k == 2 ? [.supportInterface] : [.support]))
        }
        // Base: wider and thicker than a normal line. Top: packed solid.
        XCTAssertGreaterThan(specs[0].width, cfg.lineW * 1.5)
        XCTAssertGreaterThan(specs[0].spacing, specs[0].width * 1.5)
        XCTAssertTrue(specs[2].dense)
        XCTAssertLessThan(specs[2].spacing, specs[2].width)

        // The object itself is unchanged; the raft is extra support material.
        XCTAssertEqual(filament(r, .outerWall), filament(base, .outerWall), accuracy: 0.5)
        XCTAssertEqual(filament(r, .sparseInfill), filament(base, .sparseInfill), accuracy: 0.5)
        XCTAssertGreaterThan(filament(r, .support), 50)
        XCTAssertGreaterThan(filament(r, .supportInterface), 50)
        XCTAssertGreaterThan(r.stats.filamentLength, base.stats.filamentLength + 100)
        // Roughly the raft's volume: the dense top is one solid layer of a (20 + 2·3) mm rounded square.
        let fa = Double.pi * 1.75 * 1.75 / 4
        XCTAssertEqual(filament(r, .supportInterface), 26 * 26 * specs[2].height / fa, accuracy: 26 * 26 * specs[2].height / fa * 0.15)

        // Footprint: the object grown by the margin, with the skirt outside it on the first raft layer.
        let obj = try XCTUnwrap(bounds(base.layers[0], [.outerWall]))
        let raft = try XCTUnwrap(bounds(r.layers[0], [.support]))
        let margin = model.settings.process.raftMargin
        XCTAssertEqual(raft.min.x, obj.min.x - margin, accuracy: 0.8)
        XCTAssertEqual(raft.max.y, obj.max.y + margin, accuracy: 0.8)
        let skirt = try XCTUnwrap(bounds(r.layers[0], [.skirtBrim]))
        XCTAssertLessThan(skirt.min.x, raft.min.x - 1)
        XCTAssertGreaterThan(skirt.max.x, raft.max.x + 1)
        XCTAssertNil(bounds(r.layers[3], [.skirtBrim]))
        // Top interface covers the object's first layer.
        let top = try XCTUnwrap(bounds(r.layers[2], [.supportInterface]))
        XCTAssertLessThan(top.min.x, obj.min.x - margin + 1)
        XCTAssertGreaterThan(top.max.x, obj.max.x + margin - 1)

        // First-layer rules follow the layer that touches the bed: the raft base is slow, fan off.
        let p = model.settings.process
        XCTAssertTrue(r.layers[0].moves.filter { $0.feature.isExtrusion }.allSatisfy { Double($0.feedrate) <= p.firstLayerSpeed + 0.01 })
        XCTAssertTrue(r.layers[0].moves.allSatisfy { $0.fan == 0 })

        let gcode = GCodeWriter.gcode(for: r)
        XCTAssertTrue(gcode.contains("; total layers count = \(r.layers.count)"))
        XCTAssertTrue(analyse(gcode).problems.isEmpty)
        save(gcode, "raft-cube.gcode")
    }

    func testRaftCoversSupports() throws {
        let configure: (inout PrintSettings) -> Void = { $0.process.supportEnabled = true }
        let base = try slice(project(["overhang-test"], configure: configure))
        let model = project(["overhang-test"]) {
            $0.process.supportEnabled = true
            $0.process.raftLayers = 2
        }
        let r = try slice(model)
        XCTAssertEqual(r.layers.count, base.layers.count + 2)
        // The first object layer's support and walls both rest on raft.
        let first = base.layers[0]
        let sup = try XCTUnwrap(bounds(first, [.support, .supportInterface]), "the test model needs support on its first layer")
        let obj = try XCTUnwrap(bounds(first, [.outerWall]))
        let lo = Vec2(Swift.min(sup.min.x, obj.min.x), Swift.min(sup.min.y, obj.min.y))
        let hi = Vec2(Swift.max(sup.max.x, obj.max.x), Swift.max(sup.max.y, obj.max.y))
        for k in 0..<2 {
            let raft = try XCTUnwrap(bounds(r.layers[k], [.support, .supportInterface]))
            XCTAssertLessThan(raft.min.x, lo.x - 1.5)
            XCTAssertLessThan(raft.min.y, lo.y - 1.5)
            XCTAssertGreaterThan(raft.max.x, hi.x + 1.5)
            XCTAssertGreaterThan(raft.max.y, hi.y + 1.5)
        }
        // The footprint is wider than the object alone would give.
        XCTAssertTrue(sup.min.x < obj.min.x - 1 || sup.max.x > obj.max.x + 1 || sup.min.y < obj.min.y - 1 || sup.max.y > obj.max.y + 1)
        save(GCodeWriter.gcode(for: r), "raft-support.gcode")
    }

    func testRaftSingleLayerAndOff() throws {
        let base = try slice(project(["cube"]))
        let one = try slice(project(["cube"]) { $0.process.raftLayers = 1 })
        XCTAssertEqual(one.layers.count, base.layers.count + 1)
        XCTAssertGreaterThan(filament(one, .support), 20)
        // Settings that only matter with a raft change nothing while it is off.
        let off = try slice(project(["cube"]) {
            $0.process.raftMargin = 9
            $0.process.raftGap = 0.5
            $0.process.arcTolerance = 0.2
            $0.process.calibrationStart = 200
            $0.process.calibrationStep = 5
        })
        XCTAssertEqual(GCodeWriter.gcode(for: off), GCodeWriter.gcode(for: base))
    }

    // MARK: Arc fitting

    func testArcFitterFindsCircles() {
        // A 10 mm radius circle in 72 segments, counter-clockwise.
        var moves: [ToolMove] = []
        let c = Vec2(50, 50)
        let n = 72
        for k in 1...n {
            let a = Double(k) / Double(n) * 2 * .pi
            moves.append(ToolMove(x: Float(c.x + 10 * cos(a)), y: Float(c.y + 10 * sin(a)), z: 0.2, e: 0.03, feedrate: 40,
                                  width: 0.45, height: 0.2, feature: .outerWall, fan: 0))
        }
        let layer = SlicedLayer(index: 0, z: 0.2, height: 0.2, start: Vec3(60, 50, 0.2), moves: moves, duration: 1)
        let arcs = ArcFitter.fit(layer: layer, tolerance: 0.05)
        XCTAssertGreaterThanOrEqual(arcs.count, 2, "a full circle must be split")
        XCTAssertLessThanOrEqual(arcs.count, 3)
        var covered = 0
        var e = 0.0
        for (first, arc) in arcs {
            covered += arc.last - first + 1
            e += arc.e
            XCTAssertFalse(arc.clockwise)
            XCTAssertEqual(arc.radius, 10, accuracy: 0.01)
            XCTAssertEqual(arc.cx, 50, accuracy: 0.01)
            XCTAssertEqual(arc.cy, 50, accuracy: 0.01)
        }
        XCTAssertEqual(covered, n)
        XCTAssertEqual(e, 0.03 * Double(n), accuracy: 1e-4)

        // Clockwise.
        var cw: [ToolMove] = []
        for k in 1...20 {
            let a = -Double(k) / 72 * 2 * .pi
            cw.append(ToolMove(x: Float(c.x + 10 * cos(a)), y: Float(c.y + 10 * sin(a)), z: 0.2, e: 0.03, feedrate: 40,
                               width: 0.45, height: 0.2, feature: .outerWall, fan: 0))
        }
        let cwArcs = ArcFitter.fit(layer: SlicedLayer(index: 0, z: 0.2, height: 0.2, start: Vec3(60, 50, 0.2), moves: cw, duration: 1),
                                   tolerance: 0.05)
        XCTAssertEqual(cwArcs.count, 1)
        XCTAssertEqual(cwArcs[0]?.clockwise, true)
        XCTAssertEqual(cwArcs[0]?.last, 19)

        // Straight lines and a square stay as they are.
        func line(_ pts: [Vec2]) -> SlicedLayer {
            SlicedLayer(index: 0, z: 0.2, height: 0.2, start: Vec3(Float(pts[0].x), Float(pts[0].y), 0.2),
                        moves: pts.dropFirst().map {
                            ToolMove(x: Float($0.x), y: Float($0.y), z: 0.2, e: 0.5, feedrate: 40, width: 0.45, height: 0.2,
                                     feature: .innerWall, fan: 0)
                        }, duration: 1)
        }
        XCTAssertTrue(ArcFitter.fit(layer: line((0...10).map { Vec2(Double($0) * 2, 5) }), tolerance: 0.05).isEmpty)
        XCTAssertTrue(ArcFitter.fit(layer: line([Vec2(0, 0), Vec2(20, 0), Vec2(20, 20), Vec2(0, 20), Vec2(0, 0)]), tolerance: 0.05).isEmpty)
        // A change of feature, speed or line width ends a run.
        var mixed = moves
        for k in 0..<mixed.count where k % 3 == 0 { mixed[k].feedrate = 20 }
        XCTAssertTrue(ArcFitter.fit(layer: SlicedLayer(index: 0, z: 0.2, height: 0.2, start: Vec3(60, 50, 0.2), moves: mixed, duration: 1),
                                    tolerance: 0.05).isEmpty)
    }

    func arcCheck(_ id: String, maxLineShare: Double) throws {
        let plain = project([id])
        let r = try slice(plain)
        let lineGCode = GCodeWriter.gcode(for: r)
        var fitted = r
        fitted.settings.process.arcFitting = true
        let arcGCode = GCodeWriter.gcode(for: fitted)
        // The toolpath does not depend on the switch, only its timing does: sliced with arc fitting on, the
        // time lines describe the arcs as the firmware runs them, and a layer slowed for cooling is slowed
        // to that time. Without the time lines and feedrates the two files are the same.
        let sliced = try slice(project([id]) { $0.process.arcFitting = true })
        XCTAssertEqual(sliced.moveCount, r.moveCount)
        func path(_ gcode: String) -> [String] {
            gcode.split(separator: "\n").compactMap { raw in
                guard !raw.hasPrefix(";"), !raw.hasPrefix("M73") else { return nil }
                let words = raw.split(separator: ";", omittingEmptySubsequences: false)[0].split(separator: " ")
                let kept = words.filter { !$0.hasPrefix("F") }
                return kept.count > 1 || words.count == 1 ? kept.joined(separator: " ") : nil
            }
        }
        XCTAssertEqual(path(GCodeWriter.gcode(for: sliced)), path(arcGCode))
        // (Arcs run a little faster or slower than their polyline: fewer, gentler corners, but a longer path.)
        XCTAssertEqual(sliced.stats.totalTime, r.stats.totalTime, accuracy: r.stats.totalTime * 0.03, id)

        let a = analyse(lineGCode), b = analyse(arcGCode)
        XCTAssertEqual(a.arcs, 0)
        XCTAssertGreaterThan(b.arcs, 100, id)
        XCTAssertTrue(b.problems.isEmpty, "\(id): \(b.problems.prefix(5))")
        XCTAssertLessThan(b.maxRadiusMismatch, 0.003)
        XCTAssertLessThan(b.maxSweep, 1.95 * .pi)
        XCTAssertEqual(b.e, a.e, accuracy: a.e * 0.001, "\(id): extrusion must match the line version")
        XCTAssertLessThan(Double(b.lines), Double(a.lines) * maxLineShare, "\(id): \(b.lines) vs \(a.lines) lines")
        save(arcGCode, "arcs-\(id).gcode")
        save(lineGCode, "arcs-\(id)-lines.gcode")
    }

    func testArcFittingCylinder() throws {
        try arcCheck("cylinder", maxLineShare: 0.6)
    }

    func testArcFittingGear() throws {
        try arcCheck("gear", maxLineShare: 0.97)
    }

    func testArcFittingAllFlavors() throws {
        for flavor in GCodeFlavor.allCases {
            let r = try slice(project(["cylinder"]) {
                $0.printer.flavor = flavor
                $0.process.arcFitting = true
            })
            let st = analyse(GCodeWriter.gcode(for: r))
            XCTAssertGreaterThan(st.arcs, 100, "\(flavor)")
            XCTAssertTrue(st.problems.isEmpty, "\(flavor): \(st.problems.prefix(3))")
        }
    }

    // MARK: Calibration

    /// Layers of a 20 mm cube with 5 mm bands fall into bands 0…3.
    func calibrationProject(_ mode: CalibrationMode, start: Double, step: Double, ids: [String] = ["cube"],
                            configure: (inout PrintSettings) -> Void = { _ in }) -> ProjectModel {
        project(ids) {
            $0.process.calibration = mode
            $0.process.calibrationStart = start
            $0.process.calibrationStep = step
            $0.process.calibrationBandHeight = 5
            configure(&$0)
        }
    }

    /// Checks that `expected(band)` appears exactly at the first layer of each band and nowhere else.
    func assertBandCommands(_ gcode: String, mode: CalibrationMode, values: [String], command: (String) -> String,
                            shift: Double = 0, file: StaticString = #filePath, line: UInt = #line) {
        var seen: [Int: Double] = [:]
        for layer in byLayer(gcode) {
            for l in layer.lines where l.hasPrefix("; calibration: ") {
                let band = Int((layer.z - shift - 1e-6) / 5)
                XCTAssertNil(seen[band], "band \(band) announced twice", file: file, line: line)
                seen[band] = layer.z
                XCTAssertEqual(l, "; calibration: \(mode.rawValue) band \(band) = \(values[band])", file: file, line: line)
                // The first layer of the band: the layer below belongs to the band before.
                XCTAssertLessThan(layer.z - shift, Double(band) * 5 + 0.45, file: file, line: line)
                XCTAssertTrue(layer.lines.contains(command(values[band])), "missing \(command(values[band])) at Z \(layer.z)", file: file, line: line)
            }
        }
        XCTAssertEqual(seen.keys.sorted(), Array(0..<values.count), file: file, line: line)
        for (b, v) in values.enumerated() {
            XCTAssertTrue(gcode.contains("; calibration band \(b): height \(b * 5)-\(b * 5 + 5) mm = \(v)"), "header band \(b)", file: file, line: line)
            XCTAssertEqual(gcode.components(separatedBy: "\n" + command(v) + "\n").count - 1, 1, "\(command(v)) once", file: file, line: line)
        }
        XCTAssertTrue(gcode.contains("; calibration = \(mode.rawValue)"), file: file, line: line)
    }

    func testTemperatureTower() throws {
        let model = calibrationProject(.temperatureTower, start: 230, step: -5)
        let gcode = GCodeWriter.gcode(for: try slice(model))
        assertBandCommands(gcode, mode: .temperatureTower, values: ["230", "225", "220", "215"]) { "M104 S\($0)" }
        // The usual drop to the print temperature after layer one would fight the sweep.
        XCTAssertFalse(gcode.contains("nozzle temperature after first layer"))
        save(gcode, "cal-temperature.gcode")
    }

    func testPressureAdvanceTowerPerFlavor() throws {
        let commands: [GCodeFlavor: (String) -> String] = [
            .marlin: { "M900 K\($0)" },
            .klipper: { "SET_PRESSURE_ADVANCE ADVANCE=\($0)" },
            .reprapFirmware: { "M572 D0 S\($0)" },
        ]
        for flavor in GCodeFlavor.allCases {
            let model = calibrationProject(.pressureAdvanceTower, start: 0, step: 0.02) { $0.printer.flavor = flavor }
            let gcode = GCodeWriter.gcode(for: try slice(model))
            assertBandCommands(gcode, mode: .pressureAdvanceTower, values: ["0", "0.02", "0.04", "0.06"], command: commands[flavor]!)
            save(gcode, "cal-pa-\(flavor.rawValue).gcode")
        }
    }

    func testRetractionTower() throws {
        // Two cubes, so every layer has a travel between islands.
        let model = calibrationProject(.retractionTower, start: 0.5, step: 0.5, ids: ["cube", "cube"])
        let r = try slice(model)
        var byBand: [Int: Set<Float>] = [:]
        for layer in r.layers {
            let band = Int((Double(layer.z) - 1e-6) / 5)
            var balance: Float = 0
            for m in layer.moves where m.feature == .retract || m.feature == .unretract {
                byBand[band, default: []].insert(abs(m.e))
                balance += m.e
            }
            XCTAssertEqual(balance, 0, accuracy: 1e-4, "retract and recover must match within a layer")
        }
        XCTAssertEqual(byBand[0], [0.5])
        XCTAssertEqual(byBand[1], [1.0])
        XCTAssertEqual(byBand[2], [1.5])
        XCTAssertEqual(byBand[3], [2.0])
        let gcode = GCodeWriter.gcode(for: r)
        assertBandCommands(gcode, mode: .retractionTower, values: ["0.5", "1", "1.5", "2"]) { "; calibration: retractionTower band \(["0.5": 0, "1": 1, "1.5": 2, "2": 3][$0]!) = \($0)" }
        XCTAssertTrue(gcode.contains("\nG1 E-1.5 F"))
        save(gcode, "cal-retraction.gcode")
    }

    func testFlowTower() throws {
        let model = calibrationProject(.flowTower, start: 4, step: 4)
        let r = try slice(model)
        let cfg = Cfg(model.settings)
        var wallSpeed: [Int: Set<Float>] = [:]
        for layer in r.layers.dropFirst() {
            let band = Int((Double(layer.z) - 1e-6) / 5)
            let value = 4 + 4 * Double(band)
            for m in layer.moves where m.feature.isExtrusion && m.feature != .skirtBrim {
                // Speed × cross-section is the band's volumetric flow, whatever the feature.
                let area = m.feature == .bridge ? Double.pi * cfg.nozzle * cfg.nozzle / 4 : cfg.crossSection(Double(m.width), Double(m.height))
                let flow = Double(m.feedrate) * area
                let capped = Double(m.feedrate) >= model.settings.printer.maxPrintSpeed - 0.01
                XCTAssertTrue(abs(flow - value) < value * 0.01 || capped, "Z \(layer.z) \(m.feature): \(flow) mm³/s, wanted \(value)")
                if m.feature == .outerWall { wallSpeed[band, default: []].insert(m.feedrate) }
            }
        }
        // Speeds rise band by band, past what the filament's own flow limit would allow.
        let speeds = (0..<4).map { wallSpeed[$0]!.max()! }
        XCTAssertEqual(wallSpeed[0]!.count, 1)
        XCTAssertLessThan(speeds[0], speeds[1])
        XCTAssertLessThan(speeds[1], speeds[2])
        XCTAssertLessThan(speeds[2], speeds[3])
        XCTAssertEqual(Double(speeds[1]), Double(speeds[0]) * 2, accuracy: 0.5)
        // The first layer keeps its own slow speed so the tower sticks.
        XCTAssertTrue(r.layers[0].moves.filter { $0.feature.isExtrusion }.allSatisfy { Double($0.feedrate) <= model.settings.process.firstLayerSpeed + 0.01 })
        let gcode = GCodeWriter.gcode(for: r)
        assertBandCommands(gcode, mode: .flowTower, values: ["4", "8", "12", "16"]) { v in
            "; calibration: flowTower band \(Int(Double(v)! / 4) - 1) = \(v)"
        }
        save(gcode, "cal-flow.gcode")
    }

    func testCalibrationBandsStartAboveTheRaft() throws {
        let model = calibrationProject(.temperatureTower, start: 220, step: -10) { $0.process.raftLayers = 2 }
        let r = try slice(model)
        let cfg = Cfg(model.settings)
        let shift = Raft.shift(cfg)
        XCTAssertGreaterThan(shift, 0.4)
        XCTAssertNil(Calibration.band(atZ: Double(r.layers[1].z), cfg: cfg))
        XCTAssertEqual(Calibration.band(atZ: Double(r.layers[2].z), cfg: cfg), 0)
        let gcode = GCodeWriter.gcode(for: r)
        assertBandCommands(gcode, mode: .temperatureTower, values: ["220", "210", "200", "190"], command: { "M104 S\($0)" }, shift: shift)
        // Without a raft the bands agree with the shared helper on ProcessProfile.
        let plain = calibrationProject(.temperatureTower, start: 220, step: -10)
        let pcfg = Cfg(plain.settings)
        for z in stride(from: 0.2, through: 20.0, by: 0.2) {
            XCTAssertEqual(Calibration.value(atZ: z, cfg: pcfg), plain.settings.process.calibrationValue(atZ: z))
        }
    }
}
