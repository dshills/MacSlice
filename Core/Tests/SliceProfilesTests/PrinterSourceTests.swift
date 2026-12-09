import XCTest
import SliceKit
@testable import SliceProfiles

/// The printer presets against the figures of the sources named above `buildPrinters`.
final class PrinterSourceTests: XCTestCase {
    private func printer(_ id: String) throws -> PrinterProfile {
        try XCTUnwrap(ProfileLibrary.printer(id: id), id)
    }

    func testVoronsCarryTheStockPrinterCfgLimits() throws {
        // [printer] max_velocity, max_accel, max_z_velocity, max_z_accel and Z position_max of VoronDesign's configs.
        let stock: [(id: String, velocity: Double, accel: Double, zVelocity: Double, zAccel: Double, height: Double)] = [
            ("voron-24-350", 300, 3000, 15, 350, 310),
            ("voron-trident-300", 300, 3000, 15, 350, 250),
            ("voron-v02", 200, 2000, 15, 300, 120),
        ]
        // Klipper's default for an extruder-only move: the toolhead's limit times 4 · nozzle² / filament area.
        let ratio = 4 * 0.4 * 0.4 / (Double.pi * 0.875 * 0.875)
        XCTAssertEqual(ratio, 0.2661, accuracy: 1e-4)
        for s in stock {
            let p = try printer(s.id)
            XCTAssertEqual(p.flavor, .klipper, s.id)
            XCTAssertEqual(p.maxPrintSpeed, s.velocity, s.id)
            XCTAssertEqual(p.maxTravelSpeed, s.velocity, s.id)
            XCTAssertEqual(p.maxAcceleration, s.accel, s.id)
            XCTAssertEqual(p.maxZSpeed, s.zVelocity, s.id)
            XCTAssertEqual(p.maxZAcceleration, s.zAccel, s.id)
            XCTAssertEqual(p.maxHeight, s.height, s.id)
            XCTAssertEqual(p.maxExtruderSpeed, s.velocity * ratio, accuracy: 0.05, s.id)
            XCTAssertEqual(p.maxExtruderAcceleration, s.accel * ratio, accuracy: 0.5, s.id)
            XCTAssertEqual(p.maxRetractAcceleration, p.maxExtruderAcceleration, s.id)
            XCTAssertEqual(p.nozzleDiameter, 0.4, s.id)
        }
        // The 2.4 levels its gantry, the Trident tilts its bed, the 0.2 has no probe.
        XCTAssertTrue(try printer("voron-24-350").startGCode.contains("QUAD_GANTRY_LEVEL"))
        XCTAssertTrue(try printer("voron-trident-300").startGCode.contains("Z_TILT_ADJUST"))
        XCTAssertFalse(try printer("voron-v02").startGCode.contains("BED_MESH_CALIBRATE"))
    }

    func testGenericProfilesCarryTheFirmwareDefaults() throws {
        // Marlin's Configuration.h: DEFAULT_MAX_FEEDRATE { 300, 300, 5, 25 }, DEFAULT_MAX_ACCELERATION
        // { 3000, 3000, 100, 10000 }, DEFAULT_RETRACT_ACCELERATION 3000, classic jerk 10 / 0.3 / 5.
        let marlin = try printer("generic-marlin-220")
        XCTAssertEqual(marlin.maxZSpeed, 5)
        XCTAssertEqual(marlin.maxZAcceleration, 100)
        XCTAssertEqual(marlin.maxExtruderSpeed, 25)
        XCTAssertEqual(marlin.maxExtruderAcceleration, 10000)
        XCTAssertEqual(marlin.maxRetractAcceleration, 3000)
        XCTAssertEqual([marlin.jerk, marlin.zJerk, marlin.eJerk], [10, 0.3, 5])
        XCTAssertLessThanOrEqual(marlin.maxTravelSpeed, 300)
        XCTAssertLessThanOrEqual(marlin.maxAcceleration, 3000)

        // Marlin's generic delta example: { 500, 500, 500, 25 }, { 9000, 9000, 9000, 10000 }, 3000, jerk 10 on
        // every tower and 5 on E.
        let delta = try printer("generic-delta-220")
        XCTAssertEqual(delta.bedShape, .circular)
        XCTAssertTrue(delta.originAtCenter)
        XCTAssertEqual(delta.maxZSpeed, 500)
        // Square corner velocity is the stock printer.cfg's: 5 (Klipper's default) on the Voron 2.4,
        // 6 on the Voron 0.2.
        XCTAssertEqual(try printer("voron-24-350").squareCornerVelocity, 5)
        XCTAssertEqual(try printer("voron-v02").squareCornerVelocity, 6)
        XCTAssertEqual(delta.maxZAcceleration, 9000)
        XCTAssertEqual(delta.maxExtruderSpeed, 25)
        XCTAssertEqual(delta.maxExtruderAcceleration, 10000)
        XCTAssertEqual(delta.maxRetractAcceleration, 3000)
        XCTAssertEqual([delta.jerk, delta.zJerk, delta.eJerk], [10, 10, 5])
        XCTAssertEqual(delta.maxAcceleration, 3000)
        XCTAssertLessThanOrEqual(delta.maxTravelSpeed, 500)
    }

    func testBedSizesFollowTheVendorProfiles() throws {
        let sizes: [String: (Double, Double, Double)] = [
            "bambu-a1": (256, 256, 256), "bambu-a1-mini": (180, 180, 180),
            "bambu-p1s": (256, 256, 250), "bambu-x1c": (256, 256, 250),
            "creality-ender3-v3-se": (220, 220, 250), "creality-ender3-v3-ke": (220, 220, 245),
            "creality-k1": (220, 220, 250), "creality-k1-max": (300, 300, 300), "creality-ender3": (220, 220, 250),
            "elegoo-neptune4-pro": (230, 230, 265), "elegoo-centauri-carbon": (256, 256, 256),
            "anycubic-kobra2": (220, 220, 250), "anycubic-kobra3": (255, 255, 260),
            "sovol-sv06": (220, 220, 250), "sovol-sv08": (350, 350, 345),
            "qidi-x-plus-4": (305, 305, 280), "flashforge-adventurer-5m": (220, 220, 220),
        ]
        for (id, size) in sizes {
            let p = try printer(id)
            XCTAssertEqual(p.bedWidth, size.0, id)
            XCTAssertEqual(p.bedDepth, size.1, id)
            XCTAssertEqual(p.maxHeight, size.2, id)
        }
    }

    func testRetractionFollowsTheVendorProfiles() throws {
        // length, speed, deretraction speed, z-hop, minimum travel
        let vendor: [String: [Double]] = [
            "bambu-a1": [0.8, 30, 30, 0.4, 1], "bambu-a1-mini": [0.8, 30, 30, 0.4, 1],
            "bambu-p1s": [0.8, 30, 30, 0.4, 1], "bambu-x1c": [0.8, 30, 30, 0.4, 1],
            "creality-ender3-v3-se": [1.2, 40, 30, 0.4, 2], "creality-ender3-v3-ke": [0.5, 30, 30, 0.2, 2],
            "creality-k1": [0.8, 40, 40, 0.4, 1], "creality-k1-max": [0.8, 40, 40, 0.4, 1],
            "creality-ender3": [4, 60, 40, 0.4, 2],
            "voron-24-350": [0.8, 30, 30, 0.4, 1], "voron-trident-300": [0.8, 30, 30, 0.4, 1], "voron-v02": [0.8, 30, 30, 0.4, 1],
            "elegoo-neptune4-pro": [0.8, 60, 30, 0.4, 0.8], "elegoo-centauri-carbon": [0.8, 30, 30, 0.4, 0.8],
            "anycubic-kobra2": [2, 80, 80, 0.4, 1], "anycubic-kobra3": [1, 60, 60, 0.4, 1],
            "sovol-sv08": [0.5, 30, 30, 0.4, 1], "qidi-x-plus-4": [0.8, 30, 30, 0.4, 1],
            "flashforge-adventurer-5m": [0.8, 35, 35, 0.4, 1], "generic-klipper-235": [0.8, 30, 30, 0.4, 1],
        ]
        for (id, v) in vendor {
            let p = try printer(id)
            XCTAssertEqual([p.retractLength, p.retractSpeed, p.deretractSpeed, p.zHop, p.minTravelForRetraction], v, id)
        }
        // No Marlin preset asks its extruder for more than the machine's own limit, which the firmware would
        // clamp. (A Klipper machine's limit is in its printer.cfg; the vendor profiles' extruder figure for
        // the Adventurer 5M and the generic Klipper printer is below their own retraction speed.)
        for p in ProfileLibrary.printers where p.flavor == .marlin {
            XCTAssertLessThanOrEqual(p.retractSpeed, p.maxExtruderSpeed, p.id)
            XCTAssertLessThanOrEqual(p.deretractSpeed, p.maxExtruderSpeed, p.id)
        }
    }

    func testPurgeLinesKeepOutOfTheUnprintableCorners() throws {
        // (x range, y range) of the parts of the plate the vendor profile excludes.
        let excluded: [String: [(ClosedRange<Double>, ClosedRange<Double>)]] = [
            "bambu-p1s": [(0...18, 0...28)], "bambu-x1c": [(0...18, 0...28)],
            "elegoo-centauri-carbon": [(246...256, 0...20)],
            "qidi-x-plus-4": [(0...35, 302...305), (293...305, 0...20)],
            "anycubic-kobra3": [(0...2, 0...255), (253...255, 0...255), (0...255, 0...2), (0...255, 253...255)],
        ]
        let regex = try NSRegularExpression(pattern: "\\b([XYE])(-?[0-9.]+)")
        for (id, areas) in excluded {
            let p = try printer(id)
            var x = 0.0, y = 0.0, extruding = 0
            for raw in p.startGCode.split(separator: "\n") {
                let line = String(raw.split(separator: ";", omittingEmptySubsequences: false).first ?? "")
                guard line.hasPrefix("G1") else { continue }
                let ns = line as NSString
                var nx = x, ny = y, e = 0.0
                for m in regex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                    let v = try XCTUnwrap(Double(ns.substring(with: m.range(at: 2))))
                    switch ns.substring(with: m.range(at: 1)) {
                    case "X": nx = v
                    case "Y": ny = v
                    default: e = v
                    }
                }
                if e > 0 {
                    extruding += 1
                    // The purge runs along X: neither end, nor anything between, may lie in an excluded area.
                    for (xs, ys) in areas where ys.contains(y) || ys.contains(ny) {
                        XCTAssertFalse(Swift.min(x, nx) <= xs.upperBound && Swift.max(x, nx) >= xs.lowerBound,
                                       "\(id): purge from X\(x) to X\(nx) at Y\(ny) crosses an unprintable area")
                    }
                }
                x = nx; y = ny
            }
            XCTAssertEqual(extruding, 2, id)
        }
        // The line still fits on the plate where it had to move: 10 mm to the right of the 18 mm corner
        // (the general rule, see purgeLinePlacement; it was a per-printer 30 mm before).
        XCTAssertTrue(try printer("bambu-p1s").startGCode.contains("G1 X28 Y5 F9000"))
        XCTAssertTrue(try printer("bambu-a1").startGCode.contains("G1 X10 Y5 F9000"))
    }

    func testMK3SIsUntouched() throws {
        let p = try printer("prusa-mk3s")
        XCTAssertEqual([p.bedWidth, p.bedDepth, p.maxHeight], [250, 210, 210])
        XCTAssertEqual([p.maxPrintSpeed, p.maxTravelSpeed, p.maxAcceleration], [200, 200, 1000])
        XCTAssertEqual([p.retractLength, p.retractSpeed, p.deretractSpeed, p.zHop, p.minTravelForRetraction], [0.8, 35, 35, 0.4, 1])
        XCTAssertEqual([p.jerk, p.zJerk, p.eJerk, p.maxZSpeed, p.maxZAcceleration, p.maxExtruderSpeed, p.maxExtruderAcceleration,
                        p.maxRetractAcceleration], [8, 0.4, 4.5, 12, 200, 120, 5000, 1250])
        XCTAssertTrue(p.startGCode.contains("G1 Y-3 F1000"))
    }
}
