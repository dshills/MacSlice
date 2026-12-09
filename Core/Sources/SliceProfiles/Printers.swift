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
        length = min(80, (p.bedWidth * 0.4).rounded(.down))
        let left = p.originAtCenter ? -p.bedWidth / 2 : 0
        let front = p.originAtCenter ? -p.bedDepth / 2 : 0
        x0 = left + 10
        y0 = front + 5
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

    /// Typical direct-drive extruder.
    static let direct = Retraction(length: 0.8, speed: 40)
    /// Typical long bowden tube.
    static let bowden = Retraction(length: 5, speed: 45, zHop: 0.2, minTravel: 2)
}

private func makePrinter(id: String, name: String, vendor: String,
                         size: (Double, Double, Double),
                         flavor: GCodeFlavor, motion: Motion,
                         limits: Limits, retraction: Retraction = .direct,
                         levelling: [String] = [],
                         originAtCenter: Bool = false,
                         startGCode: String? = nil, endGCode: String? = nil,
                         jerk: Double? = nil,
                         zLimits: (speed: Double, accel: Double)? = nil, retractAccel: Double? = nil,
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
    // Classic-jerk corner allowance for the time estimate (Marlin and RepRapFirmware machines; a Klipper
    // machine is planned with its square corner velocity instead). Without a vendor value this is a guess.
    p.jerk = jerk ?? (limits.accel >= 8000 ? 12 : 9)
    p.maxZSpeed = motion == .bedSlinger ? 12 : 20
    p.maxZAcceleration = 500
    p.maxRetractAcceleration = retractAccel ?? 5000
    if let zLimits { p.maxZSpeed = zLimits.speed; p.maxZAcceleration = zLimits.accel }
    p.retractLength = retraction.length
    p.retractSpeed = retraction.speed
    p.deretractSpeed = retraction.speed
    p.zHop = retraction.zHop
    p.minTravelForRetraction = retraction.minTravel
    p.notes = notes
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

extension ProfileLibrary {
    static func buildPrinters() -> [PrinterProfile] {
        [
            // Bambu Lab
            makePrinter(id: "bambu-a1", name: "Bambu Lab A1", vendor: "Bambu Lab",
                        size: (256, 256, 256), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 500, travel: 500, accel: 10000),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.4),
                        levelling: marlinProbe, notes: bambuNote),
            makePrinter(id: "bambu-a1-mini", name: "Bambu Lab A1 mini", vendor: "Bambu Lab",
                        size: (180, 180, 180), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 500, travel: 500, accel: 10000),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.4),
                        levelling: marlinProbe, notes: bambuNote),
            makePrinter(id: "bambu-p1s", name: "Bambu Lab P1S", vendor: "Bambu Lab",
                        size: (256, 256, 256), flavor: .marlin, motion: .coreXY,
                        limits: Limits(print: 500, travel: 500, accel: 20000),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.4),
                        levelling: marlinProbe, notes: bambuNote),
            makePrinter(id: "bambu-x1c", name: "Bambu Lab X1 Carbon", vendor: "Bambu Lab",
                        size: (256, 256, 256), flavor: .marlin, motion: .coreXY,
                        limits: Limits(print: 500, travel: 500, accel: 20000),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.4),
                        levelling: marlinProbe, notes: bambuNote),

            // Prusa
            makePrinter(id: "prusa-mk3s", name: "Original Prusa i3 MK3S / MK3S+", vendor: "Prusa",
                        size: (250, 210, 210), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 200, travel: 200, accel: 1000),
                        retraction: Retraction(length: 0.8, speed: 35, zHop: 0.4, minTravel: 1),
                        startGCode: mk3sStartGCode, endGCode: mk3sEndGCode,
                        jerk: 8, zLimits: (12, 200), retractAccel: 1250,
                        notes: "Limits, retraction and start/end G-code come from Prusa's own PrusaSlicer profile "
                            + "(normal mode). Pair it with a Prusament filament and an @MK3S process preset."),
            makePrinter(id: "prusa-mk4s", name: "Original Prusa MK4S", vendor: "Prusa",
                        size: (250, 210, 220), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 300, travel: 300, accel: 4000),
                        retraction: Retraction(length: 0.7, speed: 35, zHop: 0.2),
                        levelling: marlinProbe,
                        jerk: 8, zLimits: (40, 200), retractAccel: 2500,   // Prusa's MK4S machine limits
                        notes: "Input-shaper firmware. Generic start sequence; Prusa's own profile probes only the print area."),
            makePrinter(id: "prusa-mini", name: "Original Prusa MINI+", vendor: "Prusa",
                        size: (180, 180, 180), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 180, travel: 180, accel: 2500),   // Prusa's MINI machine limits
                        retraction: Retraction(length: 3.2, speed: 70, zHop: 0.2),
                        levelling: marlinProbe,
                        jerk: 8, zLimits: (12, 400), retractAccel: 1250,
                        notes: "Short bowden extruder: retraction is longer than on direct-drive machines."),
            makePrinter(id: "prusa-core-one", name: "Prusa CORE One", vendor: "Prusa",
                        size: (250, 220, 270), flavor: .marlin, motion: .coreXY,
                        limits: Limits(print: 300, travel: 350, accel: 8000),   // travel: Prusa's CORE One axis limit
                        retraction: Retraction(length: 0.7, speed: 35, zHop: 0.2),
                        levelling: marlinProbe,
                        jerk: 10, zLimits: (12, 400), retractAccel: 2500,
                        notes: "Enclosed CoreXY."),
            makePrinter(id: "prusa-xl", name: "Original Prusa XL (single tool)", vendor: "Prusa",
                        size: (360, 360, 360), flavor: .marlin, motion: .coreXY,
                        limits: Limits(print: 300, travel: 400, accel: 5000),
                        retraction: Retraction(length: 0.8, speed: 35, zHop: 0.2),
                        levelling: marlinProbe,
                        jerk: 8, zLimits: (12, 200), retractAccel: 1200,
                        notes: "Single-tool configuration only; tool changing is not supported."),

            // Creality
            makePrinter(id: "creality-ender3-v3-se", name: "Creality Ender-3 V3 SE", vendor: "Creality",
                        size: (220, 220, 250), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 250, travel: 250, accel: 2500),
                        retraction: Retraction(length: 0.8, speed: 40, zHop: 0.2),
                        levelling: marlinProbe, notes: "Direct-drive Sprite extruder with CR Touch levelling."),
            makePrinter(id: "creality-ender3-v3-ke", name: "Creality Ender-3 V3 KE", vendor: "Creality",
                        size: (220, 220, 240), flavor: .klipper, motion: .bedSlinger,
                        limits: Limits(print: 500, travel: 500, accel: 8000),
                        retraction: Retraction(length: 0.8, speed: 40, zHop: 0.2),
                        levelling: klipperMesh, notes: "Klipper-based Creality OS."),
            makePrinter(id: "creality-k1", name: "Creality K1", vendor: "Creality",
                        size: (220, 220, 250), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 600, travel: 600, accel: 20000),
                        retraction: Retraction(length: 0.8, speed: 40, zHop: 0.2),
                        levelling: klipperMesh, notes: "Enclosed CoreXY running Klipper-based Creality OS."),
            makePrinter(id: "creality-k1-max", name: "Creality K1 Max", vendor: "Creality",
                        size: (300, 300, 300), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 600, travel: 600, accel: 20000),
                        retraction: Retraction(length: 0.8, speed: 40, zHop: 0.2),
                        levelling: klipperMesh, notes: "Enclosed CoreXY running Klipper-based Creality OS."),
            makePrinter(id: "creality-ender3", name: "Creality Ender-3 (classic)", vendor: "Creality",
                        size: (220, 220, 250), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 120, travel: 150, accel: 500),
                        retraction: .bowden, levelling: marlinSavedMesh,
                        notes: "Stock bowden Ender-3 / Ender-3 Pro / V2. Manual bed levelling; speeds are limited to what the stock machine handles well."),

            // Voron
            makePrinter(id: "voron-24-350", name: "Voron 2.4 350", vendor: "Voron",
                        size: (350, 350, 325), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 400, travel: 500, accel: 10000),
                        retraction: Retraction(length: 0.5, speed: 35, zHop: 0.2),
                        levelling: klipperQGL,
                        notes: "Usable Z height depends on the toolhead; 325 mm is a safe value for a 350 build. Adjust limits to your tuning."),
            makePrinter(id: "voron-trident-300", name: "Voron Trident 300", vendor: "Voron",
                        size: (300, 300, 250), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 400, travel: 500, accel: 10000),
                        retraction: Retraction(length: 0.5, speed: 35, zHop: 0.2),
                        levelling: klipperZTilt, notes: "Adjust limits to your tuning."),
            makePrinter(id: "voron-v02", name: "Voron V0.2", vendor: "Voron",
                        size: (120, 120, 120), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 400, travel: 500, accel: 15000),
                        retraction: Retraction(length: 0.5, speed: 35, zHop: 0.2),
                        notes: "No bed probe: level the bed manually."),

            // Elegoo
            makePrinter(id: "elegoo-neptune4-pro", name: "Elegoo Neptune 4 Pro", vendor: "Elegoo",
                        size: (225, 225, 265), flavor: .klipper, motion: .bedSlinger,
                        limits: Limits(print: 500, travel: 500, accel: 8000),
                        retraction: Retraction(length: 0.8, speed: 40, zHop: 0.2),
                        levelling: klipperMesh),
            makePrinter(id: "elegoo-centauri-carbon", name: "Elegoo Centauri Carbon", vendor: "Elegoo",
                        size: (256, 256, 256), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 500, travel: 500, accel: 20000),
                        retraction: Retraction(length: 0.8, speed: 40, zHop: 0.4),
                        levelling: klipperMesh,
                        notes: "Runs Elegoo's own Klipper-derived firmware; the start sequence is generic."),

            // Anycubic
            makePrinter(id: "anycubic-kobra2", name: "Anycubic Kobra 2", vendor: "Anycubic",
                        size: (220, 220, 250), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 300, travel: 300, accel: 2500),
                        retraction: Retraction(length: 1.0, speed: 40, zHop: 0.2),
                        levelling: marlinProbe),
            makePrinter(id: "anycubic-kobra3", name: "Anycubic Kobra 3", vendor: "Anycubic",
                        size: (250, 250, 260), flavor: .klipper, motion: .bedSlinger,
                        limits: Limits(print: 600, travel: 600, accel: 10000),
                        retraction: Retraction(length: 0.8, speed: 40, zHop: 0.2),
                        levelling: klipperMesh,
                        notes: "Runs Anycubic's Klipper-derived Kobra OS; the start sequence is generic and single-colour."),

            // Sovol
            makePrinter(id: "sovol-sv06", name: "Sovol SV06", vendor: "Sovol",
                        size: (220, 220, 250), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 200, travel: 200, accel: 1000),   // Sovol's SV06 machine limits
                        retraction: Retraction(length: 0.8, speed: 40, zHop: 0.2),
                        levelling: marlinProbe,
                        jerk: 8, zLimits: (12, 200), retractAccel: 1250),
            makePrinter(id: "sovol-sv08", name: "Sovol SV08", vendor: "Sovol",
                        size: (350, 350, 345), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 700, travel: 700, accel: 20000),
                        retraction: Retraction(length: 0.5, speed: 40, zHop: 0.2),
                        levelling: klipperQGL, notes: "Voron 2.4-derived CoreXY running mainline Klipper."),

            // Qidi
            makePrinter(id: "qidi-x-plus-4", name: "Qidi X-Plus 4", vendor: "Qidi",
                        size: (305, 305, 280), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 600, travel: 600, accel: 20000),
                        retraction: Retraction(length: 0.8, speed: 30, zHop: 0.2),
                        levelling: klipperMesh, notes: "Enclosed, actively heated chamber (not controlled by this profile)."),

            // FlashForge
            makePrinter(id: "flashforge-adventurer-5m", name: "FlashForge Adventurer 5M", vendor: "FlashForge",
                        size: (220, 220, 220), flavor: .klipper, motion: .coreXY,
                        limits: Limits(print: 600, travel: 600, accel: 20000),
                        retraction: Retraction(length: 0.8, speed: 35, zHop: 0.4),
                        originAtCenter: true,
                        notes: "G-code origin is the bed centre. Runs FlashForge's Klipper-derived firmware; the start sequence is generic and does not probe the bed."),

            // Generic
            makePrinter(id: "generic-marlin-220", name: "Generic Marlin 220×220×250", vendor: "Generic",
                        size: (220, 220, 250), flavor: .marlin, motion: .bedSlinger,
                        limits: Limits(print: 150, travel: 200, accel: 1500),
                        retraction: Retraction(length: 1.0, speed: 40, zHop: 0.2),
                        levelling: marlinSavedMesh,
                        notes: "Conservative defaults for any Marlin bed-slinger. Set retraction to 4–6 mm for a bowden extruder."),
            makePrinter(id: "generic-klipper-235", name: "Generic Klipper 235×235×250", vendor: "Generic",
                        size: (235, 235, 250), flavor: .klipper, motion: .bedSlinger,
                        limits: Limits(print: 300, travel: 350, accel: 5000),
                        retraction: Retraction(length: 0.8, speed: 40, zHop: 0.2),
                        notes: "Plain G-code start sequence that needs no macros. Add BED_MESH_CALIBRATE after homing if you have a probe."),
            makePrinter(id: "generic-delta-220", name: "Generic Delta Ø220×250", vendor: "Generic",
                        size: (220, 220, 250), flavor: .marlin, motion: .delta,
                        limits: Limits(print: 200, travel: 300, accel: 3000),
                        retraction: Retraction(length: 4, speed: 50, zHop: 0.2, minTravel: 2),
                        notes: "Circular bed with the G-code origin at its centre. Bowden retraction by default."),
        ]
    }
}
