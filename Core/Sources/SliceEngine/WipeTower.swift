import Foundation
import SliceKit

/// Purge tower for multi-material prints.
///
/// The tower is a rectangle on the bed, `width` wide (X) and as deep (Y) as the busiest layer needs:
/// one band per filament change. Right after a change the new filament prints its band solid, pushing
/// the purge volume through the nozzle; bands that are not needed on a layer get a sparse fill, and
/// every layer gets a perimeter, so the tower stays level and stable up to the last change.
///
/// The purge volume is `purgeVolume` for an automatic change, where the new filament has to flush the
/// old one out of the nozzle, and the much smaller `manualPurgeVolume` for a manual swap, where the
/// printer's own change routine has already done that.
struct WipeTower {
    /// What the planner will do on one layer, worked out ahead of time.
    struct LayerUse {
        var index: Int
        var height: Double
        var changes: Int
    }

    /// Front-left corner on the bed (mm).
    let x0: Double
    let y0: Double
    let width: Double
    let depth: Double
    /// Depth of the band one filament change purges into.
    let bandDepth: Double
    let bands: Int
    /// Index (`LayerPlan.index`) of the last layer that changes filament; the tower stops there.
    let lastLayer: Int
    /// mm³ of filament pushed through after each change.
    let purgeVolume: Double
    /// Where the settings asked for the tower, when it had to be moved to fit the bed.
    var movedFrom: Vec2? = nil
    /// The unprintable part of the bed the tower was moved off, when that is why it moved.
    var movedOff: BedRect? = nil

    /// Sizes a tower for the given layers, or returns nil when no layer changes filament.
    static func make(layers: [LayerUse], cfg: Cfg) -> WipeTower? {
        let changing = layers.filter { $0.changes > 0 }
        guard let maxChanges = changing.map(\.changes).max(), let last = changing.map(\.index).max() else { return nil }
        let p = cfg.p
        let w = cfg.lineW
        let width = Swift.max(10, p.wipeTowerWidth)
        let volume = purgeVolume(cfg)
        // The thinnest changing layer needs the longest line for the same volume, so it sets the band.
        let hMin = Swift.max(0.04, changing.map(\.height).min() ?? p.layerHeight)
        let sp = cfg.spacing(w, hMin)
        let lineLen = Swift.max(1, width - 2 * w - 2 * sp)
        // Deposited cross-section is spacing × height, so the band depth is volume / (height × line length).
        let lines = Swift.max(2, Int((volume / (hMin * lineLen * sp)).rounded(.up)))
        let bandDepth = Double(lines) * sp
        // A tall tower with a small purge would be a thin wall: give it spare (sparse) bands until its
        // depth is a twelfth of its height, never deeper than it is wide.
        let towerHeight = layers.filter { $0.index <= last }.reduce(0) { $0 + $1.height }
        let minDepth = Swift.min(width, towerHeight / 12)
        let bands = Swift.max(maxChanges, Int(((minDepth - 2 * w) / bandDepth).rounded(.up)))
        let depth = Double(bands) * bandDepth + 2 * w
        // A tower that hangs off the bed (the default spot on a small printer) is pulled back onto it.
        let pr = cfg.s.printer
        let edge = brimMargin(cfg) + 1
        var x0 = p.wipeTowerX, y0 = p.wipeTowerY
        var moved: Vec2? = nil
        if pr.bedShape == .rectangular, pr.bedWidth >= width + 2 * edge, pr.bedDepth >= depth + 2 * edge {
            let cx = Swift.min(Swift.max(x0, edge), pr.bedWidth - width - edge)
            let cy = Swift.min(Swift.max(y0, edge), pr.bedDepth - depth - edge)
            if abs(cx - x0) > 1e-6 || abs(cy - y0) > 1e-6 { moved = Vec2(x0, y0); x0 = cx; y0 = cy }
        }
        // A tower on a part of the bed the printer cannot print on goes to the nearest spot clear of it.
        var movedOff: BedRect? = nil
        let areas = pr.unprintableRects
        if pr.bedShape == .rectangular, !areas.isEmpty,
           let hit = areas.first(where: { $0.overlaps(minX: x0 - edge, minY: y0 - edge, maxX: x0 + width + edge, maxY: y0 + depth + edge, tolerance: 1e-6) }),
           let spot = BedRect.nearestClearCorner(width: width, depth: depth, wanted: Vec2(x0, y0), bedWidth: pr.bedWidth,
                                                 bedDepth: pr.bedDepth, margin: edge, avoiding: areas) {
            if moved == nil { moved = Vec2(x0, y0) }
            movedOff = hit
            x0 = spot.x
            y0 = spot.y
        }
        return WipeTower(x0: x0, y0: y0, width: width, depth: depth,
                         bandDepth: bandDepth, bands: bands, lastLayer: last, purgeVolume: volume, movedFrom: moved,
                         movedOff: movedOff)
    }

    /// mm³ pushed through after each change with these settings.
    static func purgeVolume(_ cfg: Cfg) -> Double {
        Swift.max(1, cfg.s.printer.manualFilamentChange ? Swift.min(cfg.p.purgeVolume, cfg.p.manualPurgeVolume) : cfg.p.purgeVolume)
    }

    /// The first layer carries three extra loops outside the footprint.
    private static func brimMargin(_ cfg: Cfg) -> Double {
        Swift.max(0, 3 * cfg.spacing(cfg.firstW, cfg.p.firstLayerHeight) - cfg.firstW / 2) + cfg.firstW / 2
    }

    var rect: Polygon {
        [Vec2(x0, y0), Vec2(x0 + width, y0), Vec2(x0 + width, y0 + depth), Vec2(x0, y0 + depth)]
    }

    private func lineWidth(layer: Int, cfg: Cfg) -> Double { layer == 0 ? cfg.firstW : cfg.lineW }

    /// X extent of the fill lines, inside the perimeter.
    private func fillX(_ w: Double, _ sp: Double) -> (Double, Double) {
        (x0 + w / 2 + sp, x0 + width - w / 2 - sp)
    }

    /// Y extent of band `k`.
    private func bandY(_ k: Int, _ w: Double) -> (Double, Double) {
        let base = y0 + w
        return (base + Double(k) * bandDepth, base + Double(k + 1) * bandDepth)
    }

    /// Where the nozzle should be when the new filament starts flowing into band `band`.
    func entry(band: Int, layer: Int, height: Double, cfg: Cfg) -> Vec2 {
        purgePoints(band: band, layer: layer, height: height, cfg: cfg).pts.first ?? Vec2(x0 + width / 2, y0 + depth / 2)
    }

    private func purgePoints(band: Int, layer: Int, height: Double, cfg: Cfg) -> (pts: [Vec2], length: Double, width: Double) {
        let w = lineWidth(layer: layer, cfg: cfg)
        let sp = cfg.spacing(w, height)
        let (xa, xb) = fillX(w, sp)
        let (ya, yb) = bandY(Swift.max(0, Swift.min(bands - 1, band)), w)
        let lineLen = Swift.max(1, xb - xa)
        // As many lines as the volume needs at this height, never packed tighter than they fuse.
        let wanted = Int((purgeVolume / (Swift.max(0.04, height) * lineLen * sp)).rounded(.up))
        let fit = Int(((yb - ya) / sp + 1e-6).rounded(.down))
        let n = Swift.max(1, Swift.min(wanted, fit))
        let pitch = (yb - ya) / Double(n)
        var pts: [Vec2] = []
        pts.reserveCapacity(n * 2)
        // Alternate the start corner layer to layer so seams do not stack.
        let flipX = layer % 2 == 1
        for j in 0..<n {
            let y = ya + pitch * (Double(j) + 0.5)
            let leftToRight = (j % 2 == 0) != flipX
            pts.append(Vec2(leftToRight ? xa : xb, y))
            pts.append(Vec2(leftToRight ? xb : xa, y))
        }
        let length = Double(n) * lineLen + Double(n - 1) * pitch
        return (pts, length, w)
    }

    /// The solid zigzag that purges after a change. Extrudes exactly `purgeVolume` whatever the layer height.
    ///
    /// Purging is limited by how fast the hot end melts filament, not by print quality, so above the
    /// first layer it runs at the purging filament's maximum volumetric speed (within the printer's
    /// speed limit) instead of the infill speed.
    /// - Parameter filament: the filament doing the purging.
    func purge(band: Int, layer: Int, height: Double, cfg: Cfg, filament: FilamentProfile) -> [ExtPath] {
        let (pts, length, w) = purgePoints(band: band, layer: layer, height: height, cfg: cfg)
        let r = filament.diameter / 2
        let filamentArea = Double.pi * r * r
        guard pts.count >= 2, length > 0.1, filamentArea > 0 else { return [] }
        let e = purgeVolume / filamentArea / length
        var v = cfg.speed(.wipeTower, layer: layer, width: w, height: height)
        let flowPerMM = e * filamentArea
        if filament.maxVolumetricSpeed > 0, flowPerMM > 1e-9 {
            let atMaxFlow = filament.maxVolumetricSpeed / flowPerMM
            v = layer == 0 ? Swift.min(v, atMaxFlow) : Swift.min(atMaxFlow, Swift.max(1, cfg.s.printer.maxPrintSpeed))
        }
        return [ExtPath(pts: pts, closed: false, feature: .wipeTower, width: w, height: height, ePerMM: e, speed: v)]
    }

    /// Perimeter plus a sparse fill of the bands from `firstSparseBand` up (the ones nothing purges
    /// into on this layer). Printed once per layer.
    /// - Parameter ePerMM: filament per mm for a normal line of this width and height with the printing slot.
    func shell(firstSparseBand: Int, layer: Int, height: Double, cfg: Cfg, ePerMM: (Double, Double) -> Double) -> [ExtPath] {
        let w = lineWidth(layer: layer, cfg: cfg)
        let sp = cfg.spacing(w, height)
        let e = ePerMM(w, height)
        let v = cfg.speed(.wipeTower, layer: layer, width: w, height: height)
        var out: [ExtPath] = []
        func loop(inset d: Double) -> ExtPath {
            let pts = [Vec2(x0 + d, y0 + d), Vec2(x0 + width - d, y0 + d),
                       Vec2(x0 + width - d, y0 + depth - d), Vec2(x0 + d, y0 + depth - d)]
            return ExtPath(pts: pts, closed: true, feature: .wipeTower, width: w, height: height, ePerMM: e, speed: v)
        }
        // A few extra loops outside on the first layer keep a tall, narrow tower on the bed.
        if layer == 0 {
            for k in stride(from: 3, through: 1, by: -1) { out.append(loop(inset: w / 2 - Double(k) * sp)) }
        }
        out.append(loop(inset: w / 2))

        let first = Swift.max(0, firstSparseBand)
        if first < bands {
            let (xa, xb) = fillX(w, sp)
            let ya = bandY(first, w).0 + sp / 2, yb = bandY(bands - 1, w).1 - sp / 2
            if yb - ya > 1, xb - xa > 1 {
                // Lines across the purge direction, so the solid band of a later layer bridges short gaps only.
                let pitch = Swift.max(sp, 2.0)
                let n = Swift.max(2, Int(((xb - xa) / pitch).rounded(.down)) + 1)
                let step = (xb - xa) / Double(n - 1)
                var pts: [Vec2] = []
                pts.reserveCapacity(n * 2)
                for j in 0..<n {
                    let x = xa + step * Double(j)
                    let up = (j % 2 == 0) != (layer % 2 == 1)
                    pts.append(Vec2(x, up ? ya : yb))
                    pts.append(Vec2(x, up ? yb : ya))
                }
                out.append(ExtPath(pts: pts, closed: false, feature: .wipeTower, width: w, height: height, ePerMM: e, speed: v))
            }
        }
        return out
    }

    /// Problems worth telling the user about: tower off the bed or on top of the models.
    func warnings(plans: [LayerPlan], cfg: Cfg) -> [String] {
        var out: [String] = []
        let pr = cfg.s.printer
        let p = cfg.p
        let brim = Self.brimMargin(cfg)
        if let from = movedFrom, let area = movedOff {
            out.append(String(format: "The wipe tower at X%.0f Y%.0f would stand on %@, so it was moved to X%.0f Y%.0f.",
                              from.x, from.y, BedAreaCheck.describe(area), x0, y0))
        } else if let from = movedFrom {
            out.append(String(format: "The wipe tower does not fit on the bed at X%.0f Y%.0f, so it was moved to X%.0f Y%.0f.",
                              from.x, from.y, x0, y0))
        } else if x0 - brim < 0 || y0 - brim < 0 || x0 + width + brim > pr.bedWidth || y0 + depth + brim > pr.bedDepth {
            out.append(String(format: "The wipe tower (%.0f × %.0f mm at X%.0f Y%.0f) does not fit on the bed. Move it or make it narrower.",
                              width, depth, x0, y0))
        }
        // Only where no clear spot was found for it (a bed with next to no usable room).
        if movedOff == nil,
           let area = pr.unprintableRects.first(where: {
               $0.overlaps(minX: x0 - brim, minY: y0 - brim, maxX: x0 + width + brim, maxY: y0 + depth + brim)
           }) {
            out.append("The wipe tower stands on \(BedAreaCheck.describe(area)). Move it or make it narrower.")
        }
        // Room for the skirt or brim around the first layer, a small clearance above it.
        var firstMargin = 2.5
        switch p.adhesionType {
        case .none: break
        case .skirt: firstMargin += Swift.max(0.5, p.skirtDistance) + Double(Swift.max(0, p.skirtLoops)) * cfg.firstW
        case .brim: firstMargin += p.brimWidth
        }
        for lp in plans where lp.index <= lastLayer && !lp.outlinePolys.isEmpty {
            let m = lp.index == 0 ? firstMargin : 0.5
            let lo = Vec2(x0 - m, y0 - m), hi = Vec2(x0 + width + m, y0 + depth + m)
            var near = false
            for poly in lp.outlinePolys {
                var pl = Vec2(.infinity, .infinity), ph = Vec2(-.infinity, -.infinity)
                for q in poly {
                    pl = Vec2(Swift.min(pl.x, q.x), Swift.min(pl.y, q.y))
                    ph = Vec2(Swift.max(ph.x, q.x), Swift.max(ph.y, q.y))
                }
                if pl.x <= hi.x && ph.x >= lo.x && pl.y <= hi.y && ph.y >= lo.y {
                    near = true
                    break
                }
            }
            guard near else { continue }
            let box = Region(polygons: [[lo, Vec2(hi.x, lo.y), hi, Vec2(lo.x, hi.y)]])
            if !box.intersection(Region(polygons: lp.outlinePolys)).isEmpty {
                out.append("The wipe tower overlaps the models. Move the tower or the models apart.")
                break
            }
        }
        return out
    }
}
