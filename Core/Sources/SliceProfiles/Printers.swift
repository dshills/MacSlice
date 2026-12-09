import Foundation
import SliceKit

// MARK: - Start / end G-code generation

private enum Motion {
    /// Bed moves in Y (i3 style).
    case bedSlinger
    /// Bed moves in Z, head moves in XY.
    case coreXY
    case delta
}

private func num(_ v: Double) -> String {
    if v == v.rounded() { return String(Int(v)) }
    var s = String(format: "%.2f", v)
    while s.hasSuffix("0") { s.removeLast() }
    if s.hasSuffix(".") { s.removeLast() }
    return s
}

/// Where the purge line of a rectangular bed goes, in millimetres from the bed's front-left corner:
/// along the front edge, 10 mm in from the left and 5 mm in from the front. Where that would come
/// within 3 mm of an unprintable area it starts 10 mm to the right of the area instead, or failing
/// that 5 mm behind it. The line runs from `x` to `x + length` at `y` and comes back half a
/// millimetre further in.
func purgeLinePlacement(bedWidth: Double, bedDepth: Double, avoiding areas: [BedRect]) -> (x: Double, y: Double, length: Double) {
    let inset = 10.0, front = 5.0
    let wanted = Swift.min(80, (bedWidth * 0.4).rounded(.down))
    guard !areas.isEmpty else { return (inset, front, wanted) }
    // The line, with a millimetre of room around it, stays 2 mm away from each area.
    let keepOut = areas.map { $0.grown(by: 2) }
    func clear(_ x: Double, _ y: Double, _ length: Double) -> Bool {
        x >= inset - 1e-9 && x + length <= bedWidth - inset + 1e-9 && y + 0.5 <= bedDepth - front + 1e-9
            && !keepOut.contains { $0.overlaps(minX: x - 1, minY: y - 1, maxX: x + length + 1, maxY: y + 1.5, tolerance: 1e-6) }
    }
    let ys = [front] + areas.map { $0.maxY + front }.sorted()
    let xs = [inset] + areas.map { $0.maxX + inset }.sorted()
    var length = wanted
    while length >= 20 {
        for y in ys {
            for x in xs where clear(x, y, length) { return (x, y, length) }
        }
        length -= 10
    }
    return (inset, front, wanted)
}

/// Self-contained start sequence: heat, home, optional levelling, purge line along the front edge.
/// Positions are baked in for the given bed; temperatures use placeholders.
private func makeStartGCode(_ p: PrinterProfile, levelling: [String]) -> String {
    var g: [String] = []
    g.append("; MacSlice start G-code: \(p.name)")
    if p.heatedBed { g.append("M140 S{bed_temp_first_layer} ; start heating the bed") }
    g.append("M104 S150 ; pre-warm the nozzle without oozing")
    g.append("G90 ; absolute positioning")
    g.append("M83 ; relative extrusion")
    g.append("G28 ; home all axes")
    if p.heatedBed { g.append("M190 S{bed_temp_first_layer} ; wait for the bed") }
    g.append(contentsOf: levelling)
    g.append("M109 S{nozzle_temp_first_layer} ; wait for the nozzle")

    // Purge line: out and back, 5 mm (rectangular) or 8 mm (circular) in from the front edge.
    let length: Double
    let x0: Double
    let y0: Double
    if p.bedShape == .circular {
        let r = min(p.bedWidth, p.bedDepth) / 2
        let inset = 8.0
        let halfChord = (r * r - (r - inset) * (r - inset)).squareRoot() * 0.7
        length = min(60, (halfChord * 2).rounded(.down))
        let cx = p.originAtCenter ? 0 : p.bedWidth / 2
        let cy = p.originAtCenter ? 0 : p.bedDepth / 2
        x0 = cx - length / 2
        y0 = cy - (r - inset)
    } else {
        let spot = purgeLinePlacement(bedWidth: p.bedWidth, bedDepth: p.bedDepth, avoiding: p.unprintableRects)
        length = spot.length
        let left = p.originAtCenter ? -p.bedWidth / 2 : 0
        let front = p.originAtCenter ? -p.bedDepth / 2 : 0
        x0 = left + spot.x
        y0 = front + spot.y
    }
    let x1 = x0 + length
    let e = length * 0.1
    g.append("G92 E0")
    g.append("G1 Z2 F1200")
    g.append("G1 X\(num(x0)) Y\(num(y0)) F9000 ; move to the purge line")
    g.append("G1 Z0.3 F1200")
    g.append("G1 X\(num(x1)) Y\(num(y0)) E\(num(e)) F1500 ; purge")
    g.append("G1 X\(num(x1)) Y\(num(y0 + 0.5)) F3000")
    g.append("G1 X\(num(x0)) Y\(num(y0 + 0.5)) E\(num(e)) F1500 ; purge back")
    g.append("G92 E0")
    g.append("G1 Z2 F1200 ; lift off the purge line")
    return g.joined(separator: "\n")
}

private func makeEndGCode(_ p: PrinterProfile, motion: Motion) -> String {
    var g: [String] = []
    g.append("; MacSlice end G-code: \(p.name)")
    g.append("M83 ; relative extrusion")
    g.append("G1 E-2 F1800 ; retract to stop oozing")
    switch motion {
    case .delta:
        g.append("G28 ; home (moves the effector to the top)")
    case .bedSlinger, .coreXY:
        // Klipper rejects out-of-range moves instead of clamping, so keep its lift small.
        let lift = p.flavor == .klipper ? 2.0 : 10.0
        g.append("G91 ; relative positioning")
        g.append("G1 Z\(num(lift)) F600 ; lift the nozzle")
        g.append("G90 ; absolute positioning")
        let left = p.originAtCenter ? -p.bedWidth / 2 : 0
        let front = p.originAtCenter ? -p.bedDepth / 2 : 0
        let parkY = front + p.bedDepth - 5
        if motion == .bedSlinger {
            g.append("G1 X\(num(left + 5)) Y\(num(parkY)) F6000 ; present the print")
        } else {
            g.append("G1 X\(num(left + p.bedWidth - 5)) Y\(num(parkY)) F6000 ; park the head at the back")
        }
    }
    g.append("M104 S0 ; nozzle heater off")
    if p.heatedBed { g.append("M140 S0 ; bed heater off") }
    g.append("M107 ; part cooling fan off")
    g.append("M84 ; motors off")
    return g.joined(separator: "\n")
}

// MARK: - Printer builder

private struct Limits {
    var print: Double
    var travel: Double
    var accel: Double
}

private struct Retraction {
    var length: Double
    var speed: Double
    var zHop: Double = 0.2
    var minTravel: Double = 1.5
    /// Speed of the move that pushes the filament back; nil when it is the retraction speed.
    var deretract: Double? = nil

    /// Typical direct-drive extruder.
    static let direct = Retraction(length: 0.8, speed: 40)
}

/// Firmware limits the time estimate plans against, as the vendor's slicer profile gives them
/// (normal mode; sources are listed above `buildPrinters`). `jerk` is the smaller of the X and Y
/// figures; `z` and `e` are (max speed mm/s, max acceleration mm/s²) of the Z axis and the extruder.
private struct Machine {
    var jerk: Double
    var zJerk: Double
    var eJerk: Double
    var z: (speed: Double, accel: Double)
    var e: (speed: Double, accel: Double)
    var retractAccel: Double
    /// Klipper's square_corner_velocity (mm/s); 5 is Klipper's default.
    var cornerVelocity: Double = 5
}

private func makePrinter(id: String, name: String, vendor: String,
                         size: (Double, Double, Double),
                         flavor: GCodeFlavor, motion: Motion,
                         limits: Limits, machine: Machine, retraction: Retraction = .direct,
                         levelling: [String] = [], unprintable: [BedRect] = [],
                         originAtCenter: Bool = false,
                         startGCode: String? = nil, endGCode: String? = nil,
                         notes: String = "") -> PrinterProfile {
    var p = PrinterProfile(id: id, name: name, vendor: vendor)
    p.bedWidth = size.0
    p.bedDepth = size.1
    p.maxHeight = size.2
    p.bedShape = motion == .delta ? .circular : .rectangular
    p.originAtCenter = originAtCenter || motion == .delta
    p.nozzleDiameter = 0.4
    p.flavor = flavor
    p.heatedBed = true
    p.maxPrintSpeed = limits.print
    p.maxTravelSpeed = limits.travel
    p.maxAcceleration = limits.accel
    // Used by the time estimate only. A Klipper machine corners by its square corner velocity, not by
    // jerk, and reads its Z and extruder limits from printer.cfg; the vendor's figures stand in for those
    // (on the Vorons they are the stock printer.cfg's own).
    p.jerk = machine.jerk
    p.zJerk = machine.zJerk
    p.eJerk = machine.eJerk
    p.maxZSpeed = machine.z.speed
    p.maxZAcceleration = machine.z.accel
    p.maxExtruderSpeed = machine.e.speed
    p.maxExtruderAcceleration = machine.e.accel
    p.maxRetractAcceleration = machine.retractAccel
    p.squareCornerVelocity = machine.cornerVelocity
    p.retractLength = retraction.length
    p.retractSpeed = retraction.speed
    p.deretractSpeed = retraction.deretract ?? retraction.speed
    p.zHop = retraction.zHop
    p.minTravelForRetraction = retraction.minTravel
    p.notes = notes
    p.unprintableAreas = BedRect.format(unprintable)
    p.startGCode = startGCode ?? makeStartGCode(p, levelling: levelling)
    p.endGCode = endGCode ?? makeEndGCode(p, motion: motion)
    return p
}

// Levelling snippets.
private let marlinProbe = ["G29 ; probe the bed mesh"]
private let marlinSavedMesh = ["M420 S1 ; use the saved bed mesh if there is one"]
private let klipperMesh = ["BED_MESH_CALIBRATE ; probe the bed mesh"]
private let klipperQGL = ["QUAD_GANTRY_LEVEL ; level the gantry", "G28 Z ; re-home Z after levelling",
                          "BED_MESH_CALIBRATE ; probe the bed mesh"]
private let klipperZTilt = ["Z_TILT_ADJUST ; level the bed", "G28 Z ; re-home Z after levelling",
                            "BED_MESH_CALIBRATE ; probe the bed mesh"]

private let bambuNote = "Start and end G-code are a generic Marlin-compatible sequence, not Bambu Lab's proprietary "
    + "routine (no AMS handling, vibration compensation or lidar calibration). Review before printing."
private let bambuCornerNote = " The front-left 18 × 28 mm of the plate cannot be printed on: keep parts out of that corner."
private let bambuCorner = [BedRect(x: 0, y: 0, width: 18, depth: 28)]

// Original Prusa i3 MK3S / MK3S+. Values and sequences are taken from the PrusaResearch vendor bundle that ships
// with PrusaSlicer 2.9 ("Original Prusa i3 MK3S & MK3S+", normal mode), with these deliberate differences:
//  - plain `G80` instead of the print-area form, which only firmware 3.14+ understands;
//  - `M221 S100` instead of Prusa's `M221 S95`: the flow reduction lives in the filament's flow ratio instead;
//  - no `M115` firmware-version nag and no `M907` extruder-current tweak (the firmware default is kept).
private let mk3sStartGCode = """
; MacSlice start G-code: Original Prusa i3 MK3S / MK3S+ (from Prusa's own profile)
M862.3 P "MK3S" ; printer model check
M862.1 P{nozzle_diameter} ; nozzle diameter check
G90 ; use absolute coordinates
M83 ; extruder relative mode
M104 S{nozzle_temp_first_layer} ; set extruder temp
M140 S{bed_temp_first_layer} ; set bed temp
M190 S{bed_temp_first_layer} ; wait for bed temp
M109 S{nozzle_temp_first_layer} ; wait for extruder temp
G28 W ; home all without mesh bed level
G80 ; mesh bed levelling
G1 Z0.2 F720
G1 Y-3 F1000 ; go outside print area
G92 E0
G1 X60 E9 F1000 ; intro line
G1 X100 E12.5 F1000 ; intro line
G92 E0
M221 S100 ; firmware flow at 100 %: flow is set by the filament's flow ratio
"""

private let mk3sEndGCode = """
; MacSlice end G-code: Original Prusa i3 MK3S / MK3S+ (from Prusa's own profile)
G1 E-0.8 F2100 ; retract
G1 Z{lift_z} F720 ; move print head up
G1 X0 Y200 F3600 ; park
G1 Z{park_z} F720 ; move print head further up
G4 ; wait
M221 S100 ; reset flow
M900 K0 ; reset linear advance
M104 S0 ; turn off temperature
M140 S0 ; turn off heatbed
M107 ; turn off fan
M84 ; disable motors
"""

// MARK: - Library

// Where the numbers come from. Read 2026-12-09. Only numeric machine facts are taken from the slicer
// profiles below; no start or end G-code text is (OrcaSlicer's profiles are AGPL-3.0).
//
// Prusa: PrusaSlicer's bundled vendor profile, PrusaSlicer.app/Contents/Resources/profiles/PrusaResearch.ini
// (config_version 2.4.14), keys machine_max_feedrate_*, machine_max_acceleration_*, machine_max_jerk_*:
//   MK3S    [printer:Original Prusa i3 MK3]                      MK4S   [printer:Original Prusa MK4 Input Shaper 0.4 nozzle]
//   MINI+   [printer:Original Prusa MINI & MINI+]                XL     [printer:*commonXL*] and [printer:*commonXLIS*]
//   CORE One [printer:Prusa CORE One HF0.4 nozzle]
// Sovol SV06: [printer:SV06] in the Sovol.ini bundled with PrusaSlicer (config_version 2.1.0). OrcaSlicer's
//   SV06 profile is far slower (X/Y 80 mm/s and 500 mm/s², Z 10 mm/s and 100 mm/s², E 30 mm/s) and is not used
//   for the limits; the same file is at
//   https://raw.githubusercontent.com/prusa3d/PrusaSlicer-settings-non-prusa-fff/main/Sovol/2.1.0.ini
//   The SV06 retraction (0.5 mm at 30 mm/s) is OrcaSlicer's, Sovol/machine/Sovol%20SV06%200.4%20nozzle.json.
//
// Everyone else: OrcaSlicer's machine profiles, main branch, following "inherits": printable_area,
// printable_height, bed_exclude_area, the first (normal mode) value of machine_max_speed_*,
// machine_max_acceleration_* and machine_max_jerk_*, and retraction_length, retraction_speed,
// deretraction_speed (0 or absent: the retraction speed), z_hop and retraction_minimum_travel. Base URL
// https://raw.githubusercontent.com/SoftFever/OrcaSlicer/main/resources/profiles/
//   Bambu Lab   BBL/machine/Bambu%20Lab%20A1%200.4%20nozzle.json, Bambu%20Lab%20A1%20mini%200.4%20nozzle.json,
//               Bambu%20Lab%20P1S%200.4%20nozzle.json, Bambu%20Lab%20X1%20Carbon%200.4%20nozzle.json,
//               parents BBL/machine/fdm_bbl_3dp_001_common.json and BBL/machine/fdm_machine_common.json (the P1S
//               and X1 Carbon take their 250 mm height from the latter; the A1 sets 256 itself)
//   Creality   Creality/machine/Creality%20Ender-3%20V3%20SE%200.4%20nozzle.json, Creality%20Ender-3%20V3%20KE%200.4%20nozzle.json,
//               Creality%20K1%20(0.4%20nozzle).json, Creality%20K1%20Max%20(0.4%20nozzle).json,
//               Creality%20Ender-3%200.4%20nozzle.json, parent Creality/machine/fdm_creality_common.json
//   Voron       Retraction and jerk only: Voron/machine/fdm_klipper_common.json, the parent of
//               Voron%202.4%20350%200.4%20nozzle.json, Voron%20Trident%20300%200.4%20nozzle.json and
//               Voron%200.1%200.4%20nozzle.json (there is no 0.2 profile). The limits are VoronDesign's: see below.
//   Elegoo      Elegoo/machine/EN4SERIES/Elegoo%20Neptune%204%20Pro%200.4%20nozzle.json (parent
//               EN4SERIES/Elegoo%20Neptune%204%200.4%20nozzle.json), Elegoo/machine/ECC/Elegoo%20Centauri%20Carbon%200.4%20nozzle.json,
//               parent Elegoo/machine/fdm_elegoo_3dp_001_common.json
//   Anycubic    Anycubic/machine/Anycubic%20Kobra%202%200.4%20nozzle.json (jerk X 15, Y 10; speed X 300, Y 250),
//               Anycubic/machine/Anycubic%20Kobra%203%200.4%20nozzle.json
//   Sovol SV08  Sovol/machine/Sovol%20SV08%200.4%20nozzle.json
//   Qidi        Qidi/machine/Qidi%20X-Plus%204%200.4%20nozzle.json, parent Qidi/machine/fdm_machine_common.json
//   FlashForge  Flashforge/machine/fdm_adventurer5m_common.json (parent of Flashforge%20Adventurer%205M%200.4%20Nozzle.json)
//   Generic Klipper  Custom/machine/fdm_klipper_common.json (MyKlipper), limits and retraction.
//
// Voron: the [printer] section and Z position_max of VoronDesign's stock configurations,
//   2.4      https://raw.githubusercontent.com/VoronDesign/Voron-2/Voron2.4/firmware/klipper_configurations/Octopus/Voron2_Octopus_Config.cfg
//            max_velocity 300, max_accel 3000, max_z_velocity 15, max_z_accel 350; Z position_max 310 on a 350 build
//   Trident  https://raw.githubusercontent.com/VoronDesign/Voron-Trident/main/Firmware/Octopus/Trident_Octopus_Config.cfg
//            the same four values; Z position_max 250
//   0.2      https://raw.githubusercontent.com/VoronDesign/Voron-0/Voron0.2r1/Firmware/bigtreetech-skr-mini-e3-v2.0.cfg
//            max_velocity 200, max_accel 2000, max_z_velocity 15, max_z_accel 300; position_max 120 on every axis
//   None of the three sets max_extrude_only_velocity or max_extrude_only_accel. Klipper's default for each is
//   max_velocity or max_accel times 4 · nozzle² / filament area (klippy/kinematics/extruder.py, and
//   https://www.klipper3d.org/Config_Reference.html#extruder): 0.266 with a 0.4 mm nozzle and 1.75 mm filament,
//   so 79.8 mm/s and 798 mm/s² (2.4, Trident), 53.2 mm/s and 532 mm/s² (0.2). A retraction is such a move.
//   The 0.2's square_corner_velocity of 6 is carried as printer.squareCornerVelocity. Not carried over:
//   OrcaSlicer's 325 mm height for the 2.4 350, which the stock position_max does not reach.
//
// Generic Klipper against Klipper itself: Klipper has no default for max_velocity or max_accel (printer.cfg must
//   give them; config/example-cartesian.cfg has 500 and 3000), max_z_velocity and max_z_accel default to those
//   two, and square_corner_velocity to 5. The profile's figures are OrcaSlicer's MyKlipper ones, not Klipper's.
//
// Generic Marlin: stock Marlin, https://raw.githubusercontent.com/MarlinFirmware/Marlin/bugfix-2.1.x/Marlin/Configuration.h
//   DEFAULT_MAX_FEEDRATE { 300, 300, 5, 25 }, DEFAULT_MAX_ACCELERATION { 3000, 3000, 100, 10000 },
//   DEFAULT_ACCELERATION 3000, DEFAULT_RETRACT_ACCELERATION 3000, classic jerk 10 / 10 / 0.3 / 5. Stock Marlin
//   has CLASSIC_JERK off and corners by junction deviation (0.013 mm), which the estimate does not model: it
//   uses the classic figures. (Before: OrcaSlicer's Custom/machine/fdm_machine_common.json, Z 10 mm/s and
//   500 mm/s², E 60 mm/s and 5000 mm/s², retraction 1000 mm/s², jerk 8 / 0.4 / 5.)
// Generic delta: Marlin's generic delta example,
//   https://raw.githubusercontent.com/MarlinFirmware/Configurations/bugfix-2.1.x/config/examples/delta/generic/Configuration.h
//   DEFAULT_MAX_FEEDRATE { 500, 500, 500, 25 }, DEFAULT_MAX_ACCELERATION { 9000, 9000, 9000, 10000 },
//   DEFAULT_ACCELERATION 3000, DEFAULT_RETRACT_ACCELERATION 3000, CLASSIC_JERK on with 10 on X, Y and Z and 5
//   on E. Its bed is larger (PRINTABLE_RADIUS 140, DELTA_HEIGHT 250): Ø220 is this profile's own size.
//   The retraction length of both generic Marlin profiles is MacSlice's own.
//
// Unprintable areas (`unprintable:`, stored as printer.unprintableAreas): the vendor profile's
// bed_exclude_area, a polygon list in bed coordinates, read 2026-12-09 from the same OrcaSlicer machine files
// and their parents and written here as rectangles (x, y, width, depth from the front-left corner):
//   Bambu Lab P1S, X1 Carbon   "0x0","18x0","18x28","0x28": the front-left 18 × 28 mm. (Their parent
//                              fdm_bbl_3dp_001_common has a larger area, 28 × 28 plus a strip 8 mm wide up the left
//                              edge, which both files replace.)
//   Bambu Lab A1, A1 mini      [] in the printer's own file: none.
//   Elegoo Centauri Carbon     "246x0","256x0","256x20","246x20": the front-right 10 × 20 mm.
//   Anycubic Kobra 3           the 255 mm plate with a 2…253 mm hole: a 2 mm border all round.
//   Qidi X-Plus 4              "0x305","0x302","35x302","35x305" and "305x20","293x20","293x0","305x0": the rear
//                              3 mm of the left-most 35 mm, and the right-most 12 mm of the front 20 mm.
//   Everyone else              absent, or "0x0" (no area) in the file or its parents: Creality Ender-3 V3 SE / KE,
//                              K1, K1 Max and Ender-3; Voron 2.4, Trident and 0.1; Elegoo Neptune 4 Pro; Anycubic
//                              Kobra 2; Sovol SV06 and SV08; FlashForge Adventurer 5M; MyKlipper and MyMarlin.
//   Prusa: PrusaResearch.ini gives every printer a plain rectangular bed_shape and has no exclusion key.
//   OrcaSlicer documents the key as an unprintable area of the plate; it says nothing about the head
//   travelling over it, so travel moves are not kept out.
//
// The speed and acceleration caps (`limits:`) are MacSlice's own except on the Vorons. They are kept at or
// below the vendor's X/Y machine limits and are lower than them on: Bambu Lab A1 (10000 against 12000 mm/s²),
// Creality K1 and K1 Max (600 against 800 mm/s), Creality Ender-3 (120 / 150 against 500 mm/s), Elegoo
// Neptune 4 Pro (8000 against 10000 mm/s²), Anycubic Kobra 3 (10000 against 15000 mm/s²), and the generic
// Marlin and delta profiles.

extension ProfileLibrary {
    static func buildPrinters() -> [PrinterProfile] {
        [
            // Bambu Lab
            makePrinter(id: "bambu-a1", name: "Bambu Lab A1", vendor: "Bambu Lab",
                        size: (256, 256, 256), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 500, travel: 500, accel: 10000),
                        machine: Machine(jerk: 9, zJerk: 3, eJerk: 3, z: (30, 1500), e: (30, 5000), retractAccel: 5000),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.4, minTravel: 1),
                        levelling: marlinProbe, notes: bambuNote),
            makePrinter(id: "bambu-a1-mini", name: "Bambu Lab A1 mini", vendor: "Bambu Lab",
                        size: (180, 180, 180), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 500, travel: 500, accel: 10000),
                        machine: Machine(jerk: 9, zJerk: 5, eJerk: 3, z: (30, 1500), e: (30, 5000), retractAccel: 5000),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.4, minTravel: 1),
                        levelling: marlinProbe, notes: bambuNote),
            // The front-left 18 × 28 mm of the P1S and X1 Carbon plate is not printable (the vendor profile's
            // bed_exclude_area); the purge line starts 10 mm to the right of it.
            makePrinter(id: "bambu-p1s", name: "Bambu Lab P1S", vendor: "Bambu Lab",
                        size: (256, 256, 250), flavor: .marlin, motion: .coreXY,
                        limits: Limits(print: 500, travel: 500, accel: 20000),
                        machine: Machine(jerk: 9, zJerk: 3, eJerk: 2.5, z: (20, 500), e: (30, 5000), retractAccel: 5000),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.4, minTravel: 1),
                        levelling: marlinProbe, unprintable: bambuCorner, notes: bambuNote + bambuCornerNote),
            makePrinter(id: "bambu-x1c", name: "Bambu Lab X1 Carbon", vendor: "Bambu Lab",
                        size: (256, 256, 250), flavor: .marlin, motion: .coreXY,
                        limits: Limits(print: 500, travel: 500, accel: 20000),
                        machine: Machine(jerk: 9, zJerk: 3, eJerk: 2.5, z: (20, 500), e: (30, 5000), retractAccel: 5000),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.4, minTravel: 1),
                        levelling: marlinProbe, unprintable: bambuCorner, notes: bambuNote + bambuCornerNote),

            // Prusa
            makePrinter(id: "prusa-mk3s", name: "Original Prusa i3 MK3S / MK3S+", vendor: "Prusa",
                        size: (250, 210, 210), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 200, travel: 200, accel: 1000),
                        machine: Machine(jerk: 8, zJerk: 0.4, eJerk: 4.5, z: (12, 200), e: (120, 5000), retractAccel: 1250),
                        retraction: Retraction(length: 0.8, speed: 35, zHop: 0.4, minTravel: 1),
                        startGCode: mk3sStartGCode, endGCode: mk3sEndGCode,
                        notes: "Limits, retraction and start/end G-code come from Prusa's own PrusaSlicer profile "
                            + "(normal mode). Pair it with a Prusament filament and an @MK3S process preset."),
            makePrinter(id: "prusa-mk4s", name: "Original Prusa MK4S", vendor: "Prusa",
                        size: (250, 210, 220), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 300, travel: 300, accel: 4000),
                        machine: Machine(jerk: 8, zJerk: 2, eJerk: 10, z: (40, 200), e: (100, 2500), retractAccel: 2500),
                        retraction: Retraction(length: 0.7, speed: 35, zHop: 0.2),
                        levelling: marlinProbe,
                        notes: "Input-shaper firmware. Generic start sequence; Prusa's own profile probes only the print area."),
            makePrinter(id: "prusa-mini", name: "Original Prusa MINI+", vendor: "Prusa",
                        size: (180, 180, 180), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 180, travel: 180, accel: 2500),   // Prusa's MINI machine limits
                        machine: Machine(jerk: 8, zJerk: 2, eJerk: 10, z: (12, 400), e: (80, 5000), retractAccel: 1250),
                        retraction: Retraction(length: 3.2, speed: 70, zHop: 0.2),
                        levelling: marlinProbe,
                        notes: "Short bowden extruder: retraction is longer than on direct-drive machines."),
            makePrinter(id: "prusa-core-one", name: "Prusa CORE One", vendor: "Prusa",
                        size: (250, 220, 270), flavor: .marlin, motion: .coreXY,
                        limits: Limits(print: 300, travel: 350, accel: 7000),   // Prusa's CORE One travel speed and acceleration limits
                        machine: Machine(jerk: 10, zJerk: 2, eJerk: 10, z: (12, 400), e: (100, 5000), retractAccel: 2500),
                        retraction: Retraction(length: 0.7, speed: 35, zHop: 0.2),
                        levelling: marlinProbe,
                        notes: "Enclosed CoreXY."),
            makePrinter(id: "prusa-xl", name: "Original Prusa XL (single tool)", vendor: "Prusa",
                        size: (360, 360, 360), flavor: .marlin, motion: .coreXY,
                        limits: Limits(print: 300, travel: 400, accel: 5000),
                        machine: Machine(jerk: 8, zJerk: 2, eJerk: 10, z: (12, 200), e: (100, 2500), retractAccel: 1200),
                        retraction: Retraction(length: 0.8, speed: 35, zHop: 0.2),
                        levelling: marlinProbe,
                        notes: "Single-tool configuration only; tool changing is not supported."),

            // Creality
            makePrinter(id: "creality-ender3-v3-se", name: "Creality Ender-3 V3 SE", vendor: "Creality",
                        size: (220, 220, 250), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 250, travel: 250, accel: 2500),
                        machine: Machine(jerk: 10, zJerk: 0.4, eJerk: 5, z: (5, 500), e: (40, 5000), retractAccel: 500),
                        retraction: Retraction(length: 1.2, speed: 40, zHop: 0.4, minTravel: 2, deretract: 30),
                        levelling: marlinProbe, notes: "Direct-drive Sprite extruder with CR Touch levelling."),
            makePrinter(id: "creality-ender3-v3-ke", name: "Creality Ender-3 V3 KE", vendor: "Creality",
                        size: (220, 220, 245), flavor: .klipper, motion: .bedSlinger,
                        limits: Limits(print: 500, travel: 500, accel: 8000),
                        machine: Machine(jerk: 7, zJerk: 0.4, eJerk: 5, z: (30, 300), e: (40, 5000), retractAccel: 5000),
                        retraction: Retraction(length: 0.5, speed: 30, zHop: 0.2, minTravel: 2),
                        levelling: klipperMesh, notes: "Klipper-based Creality OS."),
            // Creality's K1 profiles allow 800 mm/s; 600 is MacSlice's own, lower cap.
            makePrinter(id: "creality-k1", name: "Creality K1", vendor: "Creality",
                        size: (220, 220, 250), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 600, travel: 600, accel: 20000),
                        machine: Machine(jerk: 20, zJerk: 5, eJerk: 10, z: (20, 300), e: (100, 5000), retractAccel: 5000),
                        retraction: Retraction(length: 0.8, speed: 40, zHop: 0.4, minTravel: 1),
                        levelling: klipperMesh, notes: "Enclosed CoreXY running Klipper-based Creality OS."),
            makePrinter(id: "creality-k1-max", name: "Creality K1 Max", vendor: "Creality",
                        size: (300, 300, 300), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 600, travel: 600, accel: 20000),
                        machine: Machine(jerk: 20, zJerk: 5, eJerk: 10, z: (20, 300), e: (100, 5000), retractAccel: 5000),
                        retraction: Retraction(length: 0.8, speed: 40, zHop: 0.4, minTravel: 1),
                        levelling: klipperMesh, notes: "Enclosed CoreXY running Klipper-based Creality OS."),
            // The vendor profile allows 500 mm/s at 500 mm/s²; 120 and 150 mm/s are MacSlice's own, lower caps.
            makePrinter(id: "creality-ender3", name: "Creality Ender-3 (classic)", vendor: "Creality",
                        size: (220, 220, 250), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 120, travel: 150, accel: 500),
                        machine: Machine(jerk: 8, zJerk: 0.4, eJerk: 5, z: (10, 100), e: (60, 5000), retractAccel: 1000),
                        retraction: Retraction(length: 4, speed: 60, zHop: 0.4, minTravel: 2, deretract: 40),
                        levelling: marlinSavedMesh,
                        notes: "Stock bowden Ender-3 / Ender-3 Pro / V2. Manual bed levelling; speeds are limited to what the stock machine handles well."),

            // Voron
            // Speed, acceleration and Z limits are those of VoronDesign's stock printer.cfg (see the source
            // list above); the extruder's are the Klipper defaults that follow from them. A tuned machine
            // runs well above these: the owner raises them here as in printer.cfg.
            makePrinter(id: "voron-24-350", name: "Voron 2.4 350", vendor: "Voron",
                        size: (350, 350, 310), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 300, travel: 300, accel: 3000),
                        machine: Machine(jerk: 12, zJerk: 0.2, eJerk: 2.5, z: (15, 350), e: (79.8, 798), retractAccel: 798),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.4, minTravel: 1),
                        levelling: klipperQGL,
                        notes: "Limits are those of the stock Voron 2.4 printer.cfg (300 mm/s, 3000 mm/s², Z travel 310 mm on a 350 build): "
                            + "raise them to match your own printer.cfg. The stock config has no [bed_mesh]; without one Klipper "
                            + "answers the BED_MESH_CALIBRATE line with \"Unknown command\" and carries on."),
            makePrinter(id: "voron-trident-300", name: "Voron Trident 300", vendor: "Voron",
                        size: (300, 300, 250), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 300, travel: 300, accel: 3000),
                        machine: Machine(jerk: 12, zJerk: 0.2, eJerk: 2.5, z: (15, 350), e: (79.8, 798), retractAccel: 798),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.4, minTravel: 1),
                        levelling: klipperZTilt,
                        notes: "Limits are those of the stock Voron Trident printer.cfg (300 mm/s, 3000 mm/s²): raise them to match "
                            + "your own printer.cfg. The stock config has no [bed_mesh]; without one Klipper answers the "
                            + "BED_MESH_CALIBRATE line with \"Unknown command\" and carries on."),
            makePrinter(id: "voron-v02", name: "Voron V0.2", vendor: "Voron",
                        size: (120, 120, 120), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 200, travel: 200, accel: 2000),
                        machine: Machine(jerk: 12, zJerk: 0.2, eJerk: 2.5, z: (15, 300), e: (53.2, 532), retractAccel: 532,
                                         cornerVelocity: 6),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.4, minTravel: 1),
                        notes: "No bed probe: level the bed manually. Limits are those of the stock Voron 0.2 printer.cfg "
                            + "(200 mm/s, 2000 mm/s²): raise them to match your own printer.cfg."),

            // Elegoo
            makePrinter(id: "elegoo-neptune4-pro", name: "Elegoo Neptune 4 Pro", vendor: "Elegoo",
                        size: (230, 230, 265), flavor: .klipper, motion: .bedSlinger,
                        limits: Limits(print: 500, travel: 500, accel: 8000),   // the vendor profile allows 10000 mm/s²
                        machine: Machine(jerk: 9, zJerk: 3, eJerk: 2.5, z: (20, 300), e: (60, 5000), retractAccel: 10000),
                        retraction: Retraction(length: 0.8, speed: 60, zHop: 0.4, minTravel: 0.8, deretract: 30),
                        levelling: klipperMesh),
            makePrinter(id: "elegoo-centauri-carbon", name: "Elegoo Centauri Carbon", vendor: "Elegoo",
                        size: (256, 256, 256), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 500, travel: 500, accel: 20000),
                        machine: Machine(jerk: 9, zJerk: 3, eJerk: 2.5, z: (20, 500), e: (30, 5000), retractAccel: 5000),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.4, minTravel: 0.8),
                        levelling: klipperMesh, unprintable: [BedRect(x: 246, y: 0, width: 10, depth: 20)],
                        notes: "Runs Elegoo's own Klipper-derived firmware; the start sequence is generic. "
                            + "The front-right 10 × 20 mm of the plate cannot be printed on."),

            // Anycubic
            makePrinter(id: "anycubic-kobra2", name: "Anycubic Kobra 2", vendor: "Anycubic",
                        size: (220, 220, 250), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 250, travel: 250, accel: 2500),   // the Y axis tops out at 250 mm/s
                        machine: Machine(jerk: 10, zJerk: 2, eJerk: 10, z: (8, 800), e: (80, 5000), retractAccel: 2500),
                        retraction: Retraction(length: 2, speed: 80, zHop: 0.4, minTravel: 1),
                        levelling: marlinProbe),
            makePrinter(id: "anycubic-kobra3", name: "Anycubic Kobra 3", vendor: "Anycubic",
                        size: (255, 255, 260), flavor: .klipper, motion: .bedSlinger,
                        limits: Limits(print: 600, travel: 600, accel: 10000),   // the vendor profile allows 15000 mm/s²
                        machine: Machine(jerk: 20, zJerk: 5, eJerk: 10, z: (10, 5000), e: (80, 20000), retractAccel: 20000),
                        retraction: Retraction(length: 1, speed: 60, zHop: 0.4, minTravel: 1),
                        levelling: klipperMesh,
                        // A 2 mm border all round, as four strips.
                        unprintable: [BedRect(x: 0, y: 0, width: 2, depth: 255), BedRect(x: 253, y: 0, width: 2, depth: 255),
                                      BedRect(x: 2, y: 0, width: 251, depth: 2), BedRect(x: 2, y: 253, width: 251, depth: 2)],
                        notes: "Runs Anycubic's Klipper-derived Kobra OS; the start sequence is generic and single-colour. "
                            + "The outer 2 mm of the 255 mm plate cannot be printed on."),

            // Sovol
            makePrinter(id: "sovol-sv06", name: "Sovol SV06", vendor: "Sovol",
                        size: (220, 220, 250), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 200, travel: 200, accel: 1000),   // Sovol's SV06 machine limits
                        machine: Machine(jerk: 8, zJerk: 0.4, eJerk: 4.5, z: (12, 200), e: (120, 5000), retractAccel: 1250),
                        retraction: Retraction(length: 0.5, speed: 30, zHop: 0.2),
                        levelling: marlinProbe),
            makePrinter(id: "sovol-sv08", name: "Sovol SV08", vendor: "Sovol",
                        size: (350, 350, 345), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 700, travel: 700, accel: 20000),
                        machine: Machine(jerk: 20, zJerk: 0.5, eJerk: 5, z: (20, 500), e: (50, 5000), retractAccel: 5000),
                        retraction: Retraction(length: 0.5, speed: 30, zHop: 0.4, minTravel: 1),
                        levelling: klipperQGL, notes: "Voron 2.4-derived CoreXY running mainline Klipper."),

            // Qidi
            makePrinter(id: "qidi-x-plus-4", name: "Qidi X-Plus 4", vendor: "Qidi",
                        size: (305, 305, 280), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 600, travel: 600, accel: 20000),
                        machine: Machine(jerk: 9, zJerk: 4, eJerk: 4, z: (20, 500), e: (30, 5000), retractAccel: 20000),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.4, minTravel: 1),
                        levelling: klipperMesh,
                        unprintable: [BedRect(x: 0, y: 302, width: 35, depth: 3), BedRect(x: 293, y: 0, width: 12, depth: 20)],
                        notes: "Enclosed, actively heated chamber (not controlled by this profile). Two strips of the plate cannot "
                            + "be printed on: the rear 3 mm of the left-most 35 mm, and the right-most 12 mm of the front 20 mm."),

            // FlashForge
            makePrinter(id: "flashforge-adventurer-5m", name: "FlashForge Adventurer 5M", vendor: "FlashForge",
                        size: (220, 220, 220), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 600, travel: 600, accel: 20000),
                        machine: Machine(jerk: 9, zJerk: 3, eJerk: 2.5, z: (20, 500), e: (30, 5000), retractAccel: 5000),
                        retraction: Retraction(length: 0.8, speed: 35, zHop: 0.4, minTravel: 1),
                        originAtCenter: true,
                        notes: "G-code origin is the bed centre. Runs FlashForge's Klipper-derived firmware; the start sequence is generic and does not probe the bed."),

            // Generic
            makePrinter(id: "generic-marlin-220", name: "Generic Marlin 220×220×250", vendor: "Generic",
                        size: (220, 220, 250), flavor: .marlin, motion: .bedSlinger,
                        // Stock Marlin allows 300 mm/s and 3000 mm/s²; these caps are MacSlice's own, lower ones.
                        limits: Limits(print: 150, travel: 200, accel: 1500),
                        // Marlin's own Configuration.h: Z 5 mm/s and 100 mm/s², E 25 mm/s and 10000 mm/s²,
                        // retraction 3000 mm/s², classic jerk 10 / 0.3 / 5.
                        machine: Machine(jerk: 10, zJerk: 0.3, eJerk: 5, z: (5, 100), e: (25, 10000), retractAccel: 3000),
                        // 25 mm/s is as fast as stock Marlin feeds filament; it would clamp anything faster.
                        retraction: Retraction(length: 1.0, speed: 25, zHop: 0.2),
                        levelling: marlinSavedMesh,
                        notes: "Conservative defaults for any Marlin bed-slinger; the time estimate uses stock Marlin's limits. "
                            + "Set retraction to 4–6 mm for a bowden extruder."),
            makePrinter(id: "generic-klipper-235", name: "Generic Klipper 235×235×250", vendor: "Generic",
                        size: (235, 235, 250), flavor: .klipper, motion: .bedSlinger,
                        limits: Limits(print: 300, travel: 350, accel: 5000),
                        machine: Machine(jerk: 9, zJerk: 0.2, eJerk: 2.5, z: (12, 500), e: (25, 5000), retractAccel: 5000),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.4, minTravel: 1),
                        notes: "Plain G-code start sequence that needs no macros. Add BED_MESH_CALIBRATE after homing if you have a probe. "
                            + "Klipper takes its limits from your printer.cfg: set the ones here to match it."),
            makePrinter(id: "generic-delta-220", name: "Generic Delta Ø220×250", vendor: "Generic",
                        size: (220, 220, 250), flavor: .marlin, motion: .delta,
                        // Marlin's generic delta example allows 500 mm/s on every tower; these caps are lower.
                        limits: Limits(print: 200, travel: 300, accel: 3000),
                        // Marlin's generic delta example: towers 500 mm/s and 9000 mm/s², E 25 mm/s and
                        // 10000 mm/s², retraction 3000 mm/s²,
                        // jerk 10 on X, Y and Z alike, 5 on E.
                        machine: Machine(jerk: 10, zJerk: 10, eJerk: 5, z: (500, 9000), e: (25, 10000), retractAccel: 3000),
                        retraction: Retraction(length: 4, speed: 25, zHop: 0.2, minTravel: 2),
                        notes: "Circular bed with the G-code origin at its centre. Bowden retraction by default."),
        ]
    }
}
