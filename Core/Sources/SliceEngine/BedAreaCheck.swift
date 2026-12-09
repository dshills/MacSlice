import Foundation
import SliceKit

/// Keeps the print off the parts of the bed a printer cannot print on (`PrinterProfile.unprintableAreas`).
///
/// What the slicer places itself — the skirt, the wipe tower, the purge line of the built-in start
/// sequences — is put clear of the areas. What the user placed, and what grows from it (brim, raft,
/// supports), is not moved: it gets a warning naming the object and the area, like an object that
/// reaches past the edge of the bed. Travel moves may cross an area: the vendor profiles describe
/// the areas as unprintable, not as out of reach.
enum BedAreaCheck {
    /// "a part of the bed this printer cannot print on (X0–18 Y0–28 mm)".
    static func describe(_ area: BedRect) -> String {
        "a part of the bed this printer cannot print on (\(area.label))"
    }

    // MARK: Models

    /// One warning per model that stands over an area.
    static func modelWarnings(_ models: [SceneObject], areas: [BedRect]) -> (warnings: [String], hits: [(model: Int, area: BedRect)]) {
        guard !areas.isEmpty else { return ([], []) }
        var out: [String] = []
        var hits: [(Int, BedRect)] = []
        for (i, m) in models.enumerated() {
            guard let area = m.firstAreaUnderFootprint(areas) else { continue }
            out.append("“\(m.name)” stands on \(describe(area)).")
            hits.append((i, area))
        }
        return (out, hits)
    }

    // MARK: Skirt

    /// The parts of a skirt loop that keep its line clear of every area. A loop that is clear
    /// everywhere comes back unchanged (closed); otherwise it comes back as open pieces.
    static func clipSkirt(_ loop: [Vec2], width: Double, areas: [BedRect]) -> [(pts: [Vec2], closed: Bool)] {
        guard !areas.isEmpty, loop.count >= 3 else { return [(loop, true)] }
        let keepOut = areas.map { $0.grown(by: width / 2 + 0.1) }
        var lo = Vec2(.infinity, .infinity), hi = Vec2(-.infinity, -.infinity)
        for p in loop {
            lo = Vec2(Swift.min(lo.x, p.x), Swift.min(lo.y, p.y))
            hi = Vec2(Swift.max(hi.x, p.x), Swift.max(hi.y, p.y))
        }
        let near = keepOut.filter { $0.overlaps(minX: lo.x, minY: lo.y, maxX: hi.x, maxY: hi.y, tolerance: 0) }
        guard !near.isEmpty else { return [(loop, true)] }

        // Walk the loop once, cutting each edge where it enters or leaves an area.
        var pieces: [[Vec2]] = []
        var current: [Vec2] = []
        var cut = false
        func covered(_ a: Vec2, _ b: Vec2) -> [ClosedRange<Double>] {
            var spans = near.compactMap { $0.span(of: a, b, tolerance: 0) }
            spans.sort { $0.lowerBound < $1.lowerBound }
            var merged: [ClosedRange<Double>] = []
            for s in spans {
                if let last = merged.last, s.lowerBound <= last.upperBound + 1e-9 {
                    merged[merged.count - 1] = last.lowerBound...Swift.max(last.upperBound, s.upperBound)
                } else {
                    merged.append(s)
                }
            }
            return merged
        }
        func add(_ p: Vec2) {
            if let last = current.last, dist(last, p) < 1e-9 { return }
            current.append(p)
        }
        func breakHere() {
            if current.count >= 2 { pieces.append(current) }
            current = []
        }
        let n = loop.count
        for i in 0..<n {
            let a = loop[i], b = loop[(i + 1) % n]
            var t = 0.0
            for s in covered(a, b) {
                if s.lowerBound > t + 1e-9 {
                    add(a + (b - a) * t)
                    add(a + (b - a) * s.lowerBound)
                }
                breakHere()
                cut = true
                t = s.upperBound
            }
            if t < 1 - 1e-9 {
                add(a + (b - a) * t)
                add(b)
            } else {
                breakHere()
            }
        }
        guard cut else { return [(loop, true)] }
        // The walk started mid-loop: the last piece runs on into the first one.
        if current.count >= 2 {
            if let first = pieces.first, let start = first.first, let end = current.last, dist(start, end) < 1e-6 {
                pieces[0] = current + first.dropFirst()
            } else {
                pieces.append(current)
            }
        }
        return pieces.filter { polylineLength($0) > 2 }.map { ($0, false) }
    }

    private static func polylineLength(_ pts: [Vec2]) -> Double {
        var l = 0.0
        for i in 1..<Swift.max(1, pts.count) { l += dist(pts[i - 1], pts[i]) }
        return l
    }

    // MARK: Brim, raft, supports

    /// Warnings for what grows from the models into an area: brim (or what is left of the skirt),
    /// raft and supports. Call with the finished layer plans, raft in place.
    /// - Parameters:
    ///   - raftLayers: how many plans at the start are raft layers.
    ///   - models: the printed objects with their bounds on the bed.
    ///   - modelHits: models already reported as standing on an area; what grows from them into the
    ///     same area is not reported again.
    static func growthWarnings(plans: [LayerPlan], raftLayers: Int, models: [(name: String, bounds: BoundingBox)],
                               modelHits: [(model: Int, area: BedRect)], cfg: Cfg) -> [String] {
        let areas = cfg.s.printer.unprintableRects
        guard !areas.isEmpty else { return [] }
        enum Kind: Int { case brim, raft, support, print }
        var hit: [Kind: Set<BedRect>] = [:]

        func crossing(_ path: ExtPath) -> [BedRect] {
            guard path.pts.count >= 2 else { return [] }
            // The line's edge, not its centre, has to stay out; a line that only touches is fine.
            let grow = Swift.max(0, path.width / 2 - 0.05)
            var found: [BedRect] = []
            for area in areas {
                let r = area.grown(by: grow)
                var crossed = false
                for i in 1..<path.pts.count where r.crosses(path.pts[i - 1], path.pts[i]) {
                    crossed = true
                    break
                }
                if !crossed, path.closed, let first = path.pts.first, let last = path.pts.last {
                    crossed = r.crosses(last, first)
                }
                if crossed { found.append(area) }
            }
            return found
        }
        func note(_ kind: Kind, _ paths: [ExtPath]) {
            for path in paths {
                for area in crossing(path) { hit[kind, default: []].insert(area) }
            }
        }

        // Model features only need a look when a model's bounds reach an area that its footprint was
        // found clear of (a part that wraps around a corner): its own paths settle it.
        let reported = Set(modelHits.map { $0.model })
        let checkIslands = models.enumerated().contains { i, m in
            !reported.contains(i) && areas.contains {
                $0.overlaps(minX: Double(m.bounds.min.x), minY: Double(m.bounds.min.y),
                            maxX: Double(m.bounds.max.x), maxY: Double(m.bounds.max.y))
            }
        }
        for (k, lp) in plans.enumerated() {
            note(.brim, lp.prelude)
            for group in lp.support { note(k < raftLayers ? .raft : .support, group.paths) }
            if checkIslands {
                for island in lp.islands {
                    note(.print, island.outerWalls)
                    note(.print, island.innerWalls)
                    for group in island.groups { note(.print, group.paths) }
                }
            }
        }
        guard !hit.isEmpty else { return [] }

        let p = cfg.p
        let brimReach = (p.adhesionType == .brim ? p.brimWidth : Swift.max(0.5, p.skirtDistance) + Double(Swift.max(0, p.skirtLoops)) * cfg.firstW) + 1
        let raftReach = Swift.max(0, p.raftMargin) + 1
        /// Objects close enough to the area for the feature to have grown from them, leaving out the
        /// ones already reported for that area.
        func owners(of area: BedRect, reach: Double) -> (names: [String], onlyReported: Bool) {
            let r = area.grown(by: reach)
            var names: [String] = []
            var sawReported = false
            for (i, m) in models.enumerated() where !m.bounds.isEmpty {
                guard r.overlaps(minX: Double(m.bounds.min.x), minY: Double(m.bounds.min.y),
                                 maxX: Double(m.bounds.max.x), maxY: Double(m.bounds.max.y), tolerance: 0) else { continue }
                if modelHits.contains(where: { $0.model == i && $0.area == area }) {
                    sawReported = true
                } else {
                    names.append("“\(m.name)”")
                }
            }
            return (names, names.isEmpty && sawReported)
        }
        func list(_ names: [String]) -> String {
            names.count <= 3 ? names.joined(separator: ", ") : names.prefix(3).joined(separator: ", ") + " and others"
        }
        var out: [String] = []
        func sorted(_ set: Set<BedRect>?) -> [BedRect] {
            (set ?? []).sorted { ($0.minX, $0.minY) < ($1.minX, $1.minY) }
        }
        let brimName = p.adhesionType == .brim ? "brim" : "skirt"
        for area in sorted(hit[.brim]) {
            let o = owners(of: area, reach: brimReach + (raftLayers > 0 ? raftReach : 0))
            if o.onlyReported { continue }
            out.append(o.names.isEmpty
                ? "The \(brimName) reaches into \(describe(area))."
                : "The \(brimName) of \(list(o.names)) reaches into \(describe(area)).")
        }
        for area in sorted(hit[.raft]) {
            let o = owners(of: area, reach: raftReach)
            if o.onlyReported { continue }
            out.append(o.names.isEmpty
                ? "The raft reaches into \(describe(area))."
                : "The raft under \(list(o.names)) reaches into \(describe(area)).")
        }
        for area in sorted(hit[.support]) {
            let o = owners(of: area, reach: Swift.max(2, p.supportXYGap + 2))
            if o.onlyReported { continue }
            out.append(o.names.isEmpty
                ? "Supports reach into \(describe(area))."
                : "Supports for \(list(o.names)) reach into \(describe(area)).")
        }
        for area in sorted(hit[.print]) where !modelHits.contains(where: { $0.area == area }) {
            let o = owners(of: area, reach: 0)
            out.append(o.names.isEmpty
                ? "Part of the print lies on \(describe(area))."
                : "\(list(o.names)) prints on \(describe(area)).")
        }
        return out
    }

    // MARK: Start G-code

    /// A warning when the printer's start sequence (its purge line, usually) extrudes inside an area.
    /// The built-in sequences place their purge line clear of the areas; this catches a custom
    /// sequence, or areas edited after the sequence was written.
    static func startGCodeWarnings(settings s: PrintSettings, layers: [SlicedLayer], stats: PrintStats) -> [String] {
        let pr = s.printer
        let areas = pr.unprintableRects
        guard !areas.isEmpty else { return [] }
        let text = GCodeEmitter.customGCode(settings: s, layers: layers, stats: stats).start
        let origin = Vec2(pr.originAtCenter ? pr.bedWidth / 2 : 0, pr.originAtCenter ? pr.bedDepth / 2 : 0)
        var pos = Vec2(0, 0)        // printer coordinates
        var known = (x: false, y: false)
        var e = 0.0
        var absolute = true, absoluteE = true
        var hits: [BedRect] = []
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = raw.prefix { $0 != ";" }
            let words = line.split(separator: " ", omittingEmptySubsequences: true)
            guard let cmd = words.first?.uppercased() else { continue }
            func value(_ letter: Character) -> Double? {
                for w in words.dropFirst() {
                    guard let f = w.first, Character(f.uppercased()) == letter else { continue }
                    return Double(w.dropFirst())
                }
                return nil
            }
            switch cmd {
            case "G90": absolute = true
            case "G91": absolute = false
            case "M82": absoluteE = true
            case "M83": absoluteE = false
            case "G28":
                // Homing ends somewhere the profile does not say; moves from there are not judged
                // until the sequence names both coordinates.
                known = (false, false)
            case "G92":
                if let v = value("E") { e = v }
                if let v = value("X") { pos.x = v; known.x = true }
                if let v = value("Y") { pos.y = v; known.y = true }
            case "G0", "G1", "G00", "G01":
                var next = pos
                var nextKnown = known
                if let v = value("X") { next.x = absolute ? v : pos.x + v; nextKnown.x = absolute || known.x }
                if let v = value("Y") { next.y = absolute ? v : pos.y + v; nextKnown.y = absolute || known.y }
                var extruding = false
                if let v = value("E") {
                    let de = absoluteE ? v - e : v
                    e = absoluteE ? v : e + v
                    extruding = de > 1e-6
                }
                if extruding, known.x, known.y, nextKnown.x, nextKnown.y {
                    let a = pos + origin, b = next + origin
                    for area in areas where !hits.contains(area) {
                        let moved = dist(a, b) > 1e-6
                        if moved ? area.crosses(a, b) : area.overlaps(minX: a.x, minY: a.y, maxX: a.x, maxY: a.y, tolerance: -0.01) {
                            hits.append(area)
                        }
                    }
                }
                pos = next
                known = nextKnown
            default:
                break
            }
        }
        return hits.map { "The start G-code prints (its purge line, usually) inside \(describe($0)). Move it in the printer's start G-code." }
    }
}
