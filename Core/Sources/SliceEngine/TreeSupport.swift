import Foundation
import simd
import SliceKit

/// Tree supports: a dense roof under every overhang, carried by round branches that lean away from
/// the model, merge with their neighbours and thicken on the way down to the bed.
enum TreeSupport {
    private struct Node {
        var pos: Vec2
        var r: Double
    }

    static func generate(geoms: [LayerGeom], zs: [LayerPlanner.LayerZ], cfg: Cfg,
                         contrib: [Region], modelGap: [Region], gap: Int,
                         isCancelled: @escaping @Sendable () -> Bool,
                         progress: (Double) -> Void) throws -> ([Region], [Region]) {
        let n = geoms.count
        let p = cfg.p
        let roofLayers = Swift.max(1, p.supportInterfaceLayers)
        let hasInterface = p.supportInterfaceLayers > 0
        let tipSpacing = 4.5
        let tipRadius = 1.1
        let maxRadius = 4.0
        let mergeRange = 14.0
        let branchTan = tan(40 * Double.pi / 180)

        var support = [Region](repeating: .empty, count: n)
        var interface = [Region](repeating: .empty, count: n)
        var nodes: [Node] = []
        // Tips waiting to start at a given layer.
        var pendingTips = [[Vec2]](repeating: [], count: n)
        var roofs = [Region](repeating: .empty, count: n)

        // Roofs and tip positions.
        for src in 1..<Swift.max(1, n) where !contrib[src].isEmpty {
            let top = src - 1 - gap
            guard top >= 0 else { continue }
            for k in 0..<roofLayers where top - k >= 0 {
                roofs[top - k] = roofs[top - k].union(contrib[src])
            }
            let tipLayer = top - roofLayers
            guard tipLayer >= 0 else { continue }
            let polys = contrib[src].polygons(tolerance: 0.05, minArea: 0.2)
            guard !polys.isEmpty else { continue }
            let edges = EdgeSet(polygons: polys)
            for poly in polys {
                let b = polygonBounds(poly)
                var found = false
                let i0 = Int((b.min.x / tipSpacing).rounded(.down)), i1 = Int((b.max.x / tipSpacing).rounded(.up))
                let j0 = Int((b.min.y / tipSpacing).rounded(.down)), j1 = Int((b.max.y / tipSpacing).rounded(.up))
                if i1 - i0 < 400 && j1 - j0 < 400 {
                    for i in i0...i1 {
                        for j in j0...j1 {
                            let pt = Vec2(Double(i) * tipSpacing, Double(j) * tipSpacing)
                            if pointInPolygon(pt, poly) && edges.contains(pt) {
                                pendingTips[tipLayer].append(pt)
                                found = true
                            }
                        }
                    }
                }
                if !found {
                    // Small or thin patch: one tip at its centroid (or nearest inside point).
                    var c = Vec2(0, 0)
                    for q in poly { c += q }
                    c /= Double(poly.count)
                    pendingTips[tipLayer].append(pointInPolygon(c, poly) ? c : poly[0])
                }
            }
        }

        var layer = n - 1
        while layer >= 0 {
            if layer % 16 == 0 {
                if isCancelled() { throw SliceError.cancelled }
                progress(0.5 + 0.45 * Double(n - layer) / Double(n))
            }
            let h = zs[layer].height
            let maxMove = h * branchTan
            let obstacles = modelGap[layer].isEmpty ? [] : modelGap[layer].polygons(tolerance: 0.05, minArea: 0.05)
            let obstacleEdges = EdgeSet(polygons: obstacles)

            // Advance existing branches one layer down.
            if !nodes.isEmpty {
                var moved: [Node] = []
                moved.reserveCapacity(nodes.count)
                for (i, node) in nodes.enumerated() {
                    var target = node.pos
                    // Lean toward the nearest neighbour so branches merge into trunks.
                    var best = mergeRange * mergeRange
                    var bestPos: Vec2?
                    for (k, other) in nodes.enumerated() where k != i {
                        let d = dist2(node.pos, other.pos)
                        if d < best {
                            best = d
                            bestPos = other.pos
                        }
                    }
                    if let bp = bestPos {
                        let d = best.squareRoot()
                        if d > 1e-6 { target = node.pos + (bp - node.pos) / d * Swift.min(maxMove, d * 0.5) }
                    }
                    var r = Swift.min(maxRadius, node.r + h * 0.06)
                    if layer < 3 { r = Swift.min(maxRadius * 1.5, r * 1.25) }
                    // Keep clear of the model.
                    if !obstacles.isEmpty {
                        let inside = obstacleEdges.contains(target)
                        let (nearest, d) = nearestBoundaryPoint(target, obstacles)
                        if inside || d < r {
                            var dir = inside ? (nearest - target) : (target - nearest)
                            let len = (dir.x * dir.x + dir.y * dir.y).squareRoot()
                            dir = len > 1e-9 ? dir / len : Vec2(1, 0)
                            let pushed = nearest + dir * (r + 0.05)
                            if dist(pushed, node.pos) > maxMove * 2.5 || obstacleEdges.contains(pushed) {
                                // Cannot get around the model: the branch ends here, resting on it.
                                continue
                            }
                            target = pushed
                        }
                    }
                    moved.append(Node(pos: target, r: r))
                }
                nodes = moved
            }
            // New tips for roofs that end just above this layer.
            for tip in pendingTips[layer] {
                if !obstacles.isEmpty && obstacleEdges.contains(tip) { continue }
                var tooClose = false
                for node in nodes where dist2(node.pos, tip) < (tipSpacing * 0.55) * (tipSpacing * 0.55) {
                    tooClose = true
                    break
                }
                if !tooClose { nodes.append(Node(pos: tip, r: tipRadius)) }
            }
            // Merge overlapping branches.
            if nodes.count > 1 {
                var merged: [Node] = []
                for node in nodes {
                    var absorbed = false
                    for k in 0..<merged.count {
                        let limit = Swift.max(node.r, merged[k].r) * 0.8
                        if dist2(node.pos, merged[k].pos) < limit * limit {
                            merged[k].pos = (merged[k].pos + node.pos) * 0.5
                            merged[k].r = Swift.min(maxRadius, Swift.max(node.r, merged[k].r) + 0.25)
                            absorbed = true
                            break
                        }
                    }
                    if !absorbed { merged.append(node) }
                }
                nodes = merged
            }

            // Cross-section of all branches at this layer.
            var region = Region.empty
            if !nodes.isEmpty {
                var circles: [Polygon] = []
                circles.reserveCapacity(nodes.count)
                for node in nodes {
                    var c: Polygon = []
                    c.reserveCapacity(18)
                    for k in 0..<18 {
                        let a = Double(k) / 18 * 2 * Double.pi
                        c.append(node.pos + Vec2(cos(a), sin(a)) * node.r)
                    }
                    circles.append(c)
                }
                region = Region(polygons: circles).normalized()
                if !modelGap[layer].isEmpty { region = region.subtracting(modelGap[layer]) }
            }
            var roof = Region.empty
            if !roofs[layer].isEmpty {
                roof = roofs[layer]
                if !modelGap[layer].isEmpty { roof = roof.subtracting(modelGap[layer]) }
                if gap > 0, layer > 0, !modelGap[layer - 1].isEmpty { roof = roof.subtracting(modelGap[layer - 1]) }
                let polys = roof.polygons(tolerance: 0.04, minArea: 0.3)
                roof = polys.isEmpty ? .empty : Region(polygons: polys)
            }
            if hasInterface {
                interface[layer] = roof
                support[layer] = region.union(roof)
            } else {
                support[layer] = region.union(roof)
            }
            layer -= 1
        }

        if p.supportOnBuildPlateOnly {
            // Remove anything standing on the model.
            var blocked = Region.empty
            for j in 0..<n {
                if !support[j].isEmpty && !blocked.isEmpty {
                    support[j] = support[j].subtracting(blocked)
                    if !interface[j].isEmpty { interface[j] = interface[j].subtracting(blocked) }
                }
                if !modelGap[j].isEmpty { blocked = blocked.union(modelGap[j]) }
            }
        }
        progress(1)
        return (support, interface)
    }

    private static func nearestBoundaryPoint(_ p: Vec2, _ polys: [Polygon]) -> (Vec2, Double) {
        var best = Double.infinity
        var bestPt = p
        for poly in polys {
            var a = poly[poly.count - 1]
            for b in poly {
                let ab = b - a
                let l2 = dot2(ab, ab)
                let t = l2 < 1e-18 ? 0 : Swift.max(0, Swift.min(1, dot2(p - a, ab) / l2))
                let q = a + ab * t
                let d = dist2(p, q)
                if d < best {
                    best = d
                    bestPt = q
                }
                a = b
            }
        }
        return (bestPt, best.squareRoot())
    }
}
