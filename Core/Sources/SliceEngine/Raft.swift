import Foundation
import SliceKit

/// Raft: sacrificial layers under the print.
///
/// Layout, bottom to top:
///  - a thick base of wide, slow, widely spaced lines inside one outline loop, for grip on the bed;
///  - sparse middle layers, each at right angles to the one below;
///  - a dense top layer the print rests on.
/// The print itself is lifted by the raft height plus an air gap (`raftGap`) so it peels off.
enum Raft {
    /// One raft layer's dimensions.
    struct Spec {
        var height: Double
        var width: Double
        /// Centre distance between neighbouring lines.
        var spacing: Double
        var dense: Bool
        /// Scan direction, radians.
        var angle: Double
    }

    /// Dimensions of each raft layer, bottom first. Empty when the raft is off.
    static func specs(_ cfg: Cfg) -> [Spec] {
        let p = cfg.p
        let count = Swift.max(0, Swift.min(20, p.raftLayers))
        guard count > 0, !p.spiralVase else { return [] }
        let h = Swift.max(0.05, p.layerHeight)
        let w = cfg.lineW
        var out: [Spec] = []
        for k in 0..<count {
            let angle = k % 2 == 1 ? Double.pi / 2 : 0
            if k == 0 {
                // Thick and wide so it bonds whatever the bed looks like.
                let bw = Swift.max(w, cfg.nozzle * 2)
                let bh = Swift.max(p.firstLayerHeight, Swift.min(cfg.nozzle * 0.75, 0.3))
                // A one-layer raft has nothing above it to close the gaps, so pack it tighter.
                out.append(Spec(height: bh, width: bw, spacing: count == 1 ? bw * 1.25 : bw * 2, dense: false, angle: angle))
            } else if k == count - 1 {
                out.append(Spec(height: h, width: w, spacing: cfg.spacing(w, h), dense: true, angle: angle))
            } else {
                out.append(Spec(height: h, width: w, spacing: w / 0.4, dense: false, angle: angle))
            }
        }
        return out
    }

    /// Height of the raft itself (mm), without the air gap.
    static func height(_ cfg: Cfg) -> Double {
        specs(cfg).reduce(0) { $0 + $1.height }
    }

    /// How far the print is lifted: raft height plus the air gap. 0 when the raft is off.
    static func shift(_ cfg: Cfg) -> Double {
        let h = height(cfg)
        return h > 0 ? h + Swift.max(0, cfg.p.raftGap) : 0
    }

    /// Prepends `cfg.p.raftLayers` layer plans covering the first layer's footprint (plus `raftMargin`),
    /// raises every existing plan's `z` and `zBottom` by the raft height plus `raftGap`, and renumbers
    /// `index` so the first raft layer is 0. Skirt / brim move down to the first raft layer and go
    /// around the raft.
    static func apply(to plans: [LayerPlan], first: LayerGeom, support: Region, cfg: Cfg) -> [LayerPlan] {
        let specs = specs(cfg)
        guard !specs.isEmpty, !plans.isEmpty else { return plans }
        var base = first.outline
        if !support.isEmpty { base = base.isEmpty ? support : base.union(support) }
        guard !base.isEmpty else { return plans }
        let grown = base.offset(Swift.max(0, cfg.p.raftMargin), round: true)
        let footPolys = grown.polygons(tolerance: 0.05, minArea: 1)
        guard !footPolys.isEmpty else { return plans }
        let footprint = Region(polygons: footPolys)

        var out: [LayerPlan] = []
        out.reserveCapacity(plans.count + specs.count)
        var z = 0.0
        for (k, spec) in specs.enumerated() {
            let bottom = z
            z += spec.height
            var plan = LayerPlan(index: k, z: z, height: spec.height)
            plan.zBottom = bottom
            plan.outlinePolys = footPolys
            let feature: FeatureType = spec.dense ? .supportInterface : .support
            let e = cfg.ePerMM(spec.width, spec.height)
            let v = cfg.speed(feature, layer: k, width: spec.width, height: spec.height)
            func paths(_ lines: [[Vec2]], closed: Bool) -> [ExtPath] {
                lines.filter { $0.count >= 2 }.map {
                    ExtPath(pts: $0, closed: closed, feature: feature, width: spec.width, height: spec.height, ePerMM: e, speed: v)
                }
            }
            var groups: [PathGroup] = []
            var fillArea = footprint.offset(-spec.width * 0.5)
            if k == 0 {
                // One loop around the base keeps the line ends from lifting.
                let loops = paths(fillArea.polygons(tolerance: 0.03, minArea: 0.5).filter { closedLength($0) > 2 }, closed: true)
                if !loops.isEmpty { groups.append(PathGroup(paths: loops, ordered: false)) }
                fillArea = footprint.offset(-spec.width)
            }
            let polys = fillArea.polygons(tolerance: 0.03, minArea: 0.3)
            if !polys.isEmpty {
                if spec.dense {
                    let lines = paths(Fill.solid(polygons: polys, angle: spec.angle, spacing: spec.spacing), closed: false)
                    if !lines.isEmpty { groups.append(PathGroup(paths: lines, ordered: true)) }
                } else {
                    let edges = EdgeSet(polygons: polys)
                    let rows = Fill.scan(polygons: polys, angle: spec.angle, spacing: spec.spacing, minLength: 1)
                    let lines = paths(Fill.link(rows, maxConnect: spec.spacing * 2.2, monotonic: false,
                                                canConnect: Fill.boundaryConnector(edges)), closed: false)
                    if !lines.isEmpty { groups.append(PathGroup(paths: lines, ordered: false)) }
                }
            }
            plan.support = groups
            if k == 0 {
                var raftGeom = LayerGeom()
                raftGeom.outline = footprint
                raftGeom.outlinePolys = footPolys
                plan.prelude = SlicePipeline.adhesionPaths(first: raftGeom, support: .empty, height: spec.height, cfg: cfg)
            }
            out.append(plan)
        }

        let lift = z + Swift.max(0, cfg.p.raftGap)
        for (i, original) in plans.enumerated() {
            var plan = original
            plan.index = specs.count + i
            plan.z += lift
            plan.zBottom += lift
            if i == 0 { plan.prelude = [] }
            out.append(plan)
        }
        return out
    }
}
