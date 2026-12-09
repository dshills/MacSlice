import Foundation
import SliceKit

/// Calibration sweeps: one parameter changes every `calibrationBandHeight` mm of the print's height.
///
/// Bands are counted from the bottom of the print (above any raft). A layer belongs to the band its
/// top surface falls in, so band N covers heights (N · band, (N + 1) · band].
enum Calibration {
    struct Band {
        var index: Int
        /// Height range above the bottom of the print, mm.
        var zFrom: Double
        var zTo: Double
        var value: Double
    }

    static func isOn(_ p: ProcessProfile) -> Bool { p.calibration != .none }

    static func bandHeight(_ p: ProcessProfile) -> Double { Swift.max(0.5, p.calibrationBandHeight) }

    /// Band of a layer whose top is at nozzle height `z` (absolute, including any raft), or nil when
    /// calibration is off or the layer is part of the raft.
    static func band(atZ z: Double, cfg: Cfg) -> Int? {
        guard isOn(cfg.p) else { return nil }
        let objectZ = z - Raft.shift(cfg)
        guard objectZ > 1e-6 else { return nil }
        return Swift.max(0, Int((objectZ - 1e-6) / bandHeight(cfg.p)))
    }

    /// The swept value for a band, limited to what the parameter can physically be.
    static func value(band: Int, cfg: Cfg) -> Double {
        let p = cfg.p
        let v = p.calibrationStart + Double(band) * p.calibrationStep
        switch p.calibration {
        case .none: return v
        case .temperatureTower: return Swift.max(0, Swift.min(500, v))
        case .pressureAdvanceTower: return Swift.max(0, v)
        case .retractionTower: return Swift.max(0, v)
        case .flowTower: return Swift.max(0.1, v)
        }
    }

    static func value(atZ z: Double, cfg: Cfg) -> Double? {
        band(atZ: z, cfg: cfg).map { value(band: $0, cfg: cfg) }
    }

    /// Bands a print of the given total height (absolute Z of its top layer) passes through.
    static func bands(maxZ: Double, cfg: Cfg) -> [Band] {
        guard isOn(cfg.p), let top = band(atZ: maxZ, cfg: cfg) else { return [] }
        let h = bandHeight(cfg.p)
        return (0...Swift.min(top, 999)).map {
            Band(index: $0, zFrom: Double($0) * h, zTo: Double($0 + 1) * h, value: value(band: $0, cfg: cfg))
        }
    }

    static func unit(_ mode: CalibrationMode) -> String {
        switch mode {
        case .none, .pressureAdvanceTower: return ""
        case .temperatureTower: return " C"
        case .retractionTower: return " mm"
        case .flowTower: return " mm3/s"
        }
    }

    /// Up to four decimals, trailing zeros trimmed.
    static func format(_ v: Double) -> String {
        var s = String(format: "%.4f", v)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s == "-0" ? "0" : s
    }

    /// Comment lines for the G-code header listing every band and its value.
    static func headerLines(maxZ: Double, cfg: Cfg) -> [String] {
        let p = cfg.p
        let all = bands(maxZ: maxZ, cfg: cfg)
        guard !all.isEmpty else { return [] }
        var out = ["; calibration = \(p.calibration.rawValue) (start \(format(p.calibrationStart)), step \(format(p.calibrationStep)), band \(format(bandHeight(p))) mm)"]
        let shift = Raft.shift(cfg)
        if shift > 0 { out.append("; calibration heights are measured from the top of the raft gap (Z \(format(shift)))") }
        for b in all {
            var line = "; calibration band \(b.index): height \(format(b.zFrom))-\(format(b.zTo)) mm = \(format(b.value))\(unit(p.calibration))"
            if p.calibration == .flowTower {
                // What the walls will actually do, so a capped band is visible.
                let w = cfg.outerW, h = p.layerHeight
                let wanted = b.value / cfg.crossSection(w, h)
                let actual = Swift.min(wanted, cfg.s.printer.maxPrintSpeed)
                line += " (outer wall \(format((actual * 10).rounded() / 10)) mm/s"
                line += wanted > actual + 0.05 ? ", limited by the printer's max print speed)" : ")"
            }
            out.append(line)
        }
        return out
    }

    /// G-code to run when a layer enters band `band`: a readable comment plus, for the modes that are
    /// plain firmware settings, the command itself. Retraction and flow sweeps are planned into the moves.
    static func bandStartLines(band: Int, cfg: Cfg) -> [String] {
        let p = cfg.p
        guard isOn(p) else { return [] }
        let v = value(band: band, cfg: cfg)
        var out = ["; calibration: \(p.calibration.rawValue) band \(band) = \(format(v))"]
        if let cmd = command(value: v, cfg: cfg) { out.append(cmd) }
        return out
    }

    /// The firmware command that applies a band's value, for the temperature and pressure-advance sweeps.
    static func command(value v: Double, cfg: Cfg) -> String? {
        switch cfg.p.calibration {
        case .temperatureTower:
            return "M104 S\(format(v.rounded()))"
        case .pressureAdvanceTower:
            switch cfg.s.printer.flavor {
            case .marlin: return "M900 K\(format(v))"
            case .klipper: return "SET_PRESSURE_ADVANCE ADVANCE=\(format(v))"
            case .reprapFirmware: return "M572 D0 S\(format(v))"
            }
        case .none, .retractionTower, .flowTower:
            return nil
        }
    }

    // MARK: Planner hooks

    /// Retraction length for travel at nozzle height `z`: the band's value during a retraction sweep,
    /// otherwise the configured length.
    static func retractLength(_ cfg: Cfg, z: Double) -> Double {
        guard cfg.p.calibration == .retractionTower, let v = value(atZ: z, cfg: cfg) else {
            return cfg.s.resolvedRetractLength
        }
        return v
    }

    /// Print speed for a path at nozzle height `z`. During a flow sweep every model extrusion above
    /// the first layer runs at the speed that gives the band's volumetric flow, whatever the
    /// filament's own flow limit says; otherwise the path's planned speed.
    static func speed(_ path: ExtPath, cfg: Cfg, z: Double, layer: Int) -> Double {
        guard cfg.p.calibration == .flowTower, sweepsFlow(path.feature),
              let b = band(atZ: z, cfg: cfg), z - Raft.shift(cfg) > cfg.p.firstLayerHeight + 1e-6 else { return path.speed }
        let area = path.feature == .bridge ? .pi * cfg.nozzle * cfg.nozzle / 4 : cfg.crossSection(path.width, path.height)
        guard area > 1e-9 else { return path.speed }
        return Swift.max(1, Swift.min(value(band: b, cfg: cfg) / area, cfg.s.printer.maxPrintSpeed))
    }

    private static func sweepsFlow(_ f: FeatureType) -> Bool {
        switch f {
        case .outerWall, .innerWall, .sparseInfill, .solidInfill, .topSurface, .bottomSurface, .bridge, .gapFill:
            return true
        case .support, .supportInterface, .skirtBrim, .ironing, .wipeTower, .travel, .retract, .unretract:
            return false
        }
    }
}
