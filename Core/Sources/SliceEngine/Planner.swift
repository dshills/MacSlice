import Foundation
import simd
import SliceKit

/// Turns per-layer extrusion paths into an ordered list of tool moves: path ordering, seams,
/// travel and retraction, cooling slow-down and time estimation.
struct ToolPlanner {
    let cfg: Cfg
    private var pos = Vec2(0, 0)
    /// Nozzle height before the first move — the start G-code leaves it slightly raised.
    private var z = 2.0
    private var hasExtruded = false
    private var seamHints: [Vec2] = []
    /// Where the first island of the layer being planned started printing.
    private var layerFirst: Vec2?
    /// Painted seam points on the current layer (see `LayerPlan.seamEnforce` / `seamBlock`).
    private var seamEnforce: [Vec2] = []
    private var seamBlock: [Vec2] = []
    /// Set once the first spiral (vase mode) loop has been started.
    private var spiralStarted = false
    private var rng = SplitMix(seed: 0xC0FFEE)
    private let zSpeed = 10.0
    /// Filament slot currently loaded.
    private var tool: UInt8 = 0
    private var toolChosen = false
    /// Purge tower, when the print changes filament and the profile asks for one (set by `prepare`).
    private var tower: WipeTower?
    /// Retraction each parked slot was left with (mm), indexed by slot.
    private var parked: [Double] = []
    // Per-layer tower bookkeeping.
    private var layerHeight = 0.2
    private var layerChanges = 0
    private var changesDone = 0
    private var towerShellDone = false
    /// Slot order for each layer (by `LayerPlan.index`), worked out over the whole print by `prepare`
    /// so that it changes filament as few times as possible.
    private var plannedOrder: [Int: [Int]] = [:]
    /// Seconds allowed for one filament change in the time estimate: the printer's figure for an
    /// automatic change, or for a manual swap when the change sequence pauses for the user.
    var toolChangeSeconds: Double { Self.toolChangeSeconds(cfg.s.printer) }

    static func toolChangeSeconds(_ pr: PrinterProfile) -> Double {
        Swift.max(0, pr.manualFilamentChange ? pr.manualFilamentChangeTime : pr.filamentChangeTime)
    }

    init(cfg: Cfg) {
        self.cfg = cfg
    }

    // MARK: Layer

    mutating func plan(_ lp: LayerPlan) -> SlicedLayer? {
        let hasPaths = !lp.prelude.isEmpty || !lp.support.isEmpty
            || lp.islands.contains { !$0.outerWalls.isEmpty || !$0.innerWalls.isEmpty || !$0.groups.isEmpty }
        guard hasPaths else { return nil }
        seamEnforce = lp.seamEnforce
        seamBlock = lp.seamBlock

        let start = Vec3(Float(pos.x), Float(pos.y), Float(z))
        var moves: [ToolMove] = []
        let edges = EdgeSet(polygons: lp.outlinePolys)
        // The first layer starts with whichever slot it needs first, so no change is wasted.
        if !toolChosen, let firstTool = toolOrder(lp).first {
            tool = UInt8(firstTool)
            toolChosen = true
        }
        // Fan, cooling and retraction follow the filament of the slot that is printing.
        var ctx = LayerCtx(z: lp.z, index: lp.index, fan: 0, bridgeFan: 0)
        applyFilament(to: &ctx)
        beginLayerTools(lp)
        if lp.spiral {
            planSpiral(lp, &moves, &ctx, edges)
        } else {
            var newHints: [Vec2] = []
            // Skirt / brim keep their generated order.
            // Skirt, brim, raft and supports print with whichever slot is loaded: no change just for them.
            for path in lp.prelude {
                printLoopOrLine(loadedSlot(path), seam: .nearest, &moves, ctx, edges, sameIsland: false, hints: nil)
            }
            for group in lp.support {
                printGroup(loadedSlot(group), &moves, ctx, edges, sameIsland: false)
            }
            // A layer without a filament change still gets its tower layer, printed by the loaded slot.
            if layerChanges == 0 { printTowerShell(&moves, ctx, edges) }
            // Islands, one filament slot at a time (the loaded one first), each printed whole, in a
            // short tour within a slot.
            layerFirst = nil
            for t in toolOrder(lp) {
                let mine = lp.islands.indices.filter { lp.islands[$0].tool == t }
                if mine.isEmpty { continue }
                switchTool(to: t, &moves, &ctx, edges)
                for idx in Self.islandOrder(mine.map { lp.islands[$0].anchor }, from: pos).map({ mine[$0] }) {
                    let island = lp.islands[idx]
                    var first = true
                    let wallSets: [[ExtPath]] = cfg.p.wallOrder == .innerOuter
                        ? [island.innerWalls, island.outerWalls] : [island.outerWalls, island.innerWalls]
                    for set in wallSets where !set.isEmpty {
                        var index = NearestIndex(points: Self.indexPoints(set), pathCount: set.count)
                        while let (k, _) = index.popNearest(to: pos) {
                            let w = set[k]
                            let seam = printLoopOrLine(w, seam: island.seam, &moves, ctx, edges, sameIsland: !first, hints: seamHints)
                            if w.feature == .outerWall, let seam { newHints.append(seam) }
                            first = false
                        }
                    }
                    for (g, group) in island.groups.enumerated() {
                        // A layer of one island ends with this group, and the next layer will most
                        // likely start where this one did: at the seam.
                        let last = lp.islands.count == 1 && g == island.groups.count - 1
                        printGroup(group, &moves, ctx, edges, sameIsland: !first, exit: last ? layerFirst : nil)
                        first = false
                    }
                }
            }
            if !newHints.isEmpty { seamHints = newHints }
        }
        guard !moves.isEmpty else { return nil }

        // Cooling, then timing.
        // Each slot's filament has its own cooling needs (see `LayerCooling`). Filament changes take
        // time too, during which the part cools.
        let slots = cfg.s.filamentSlots
        let changes = toolChanges(moves)
        let changeTime = Double(changes) * toolChangeSeconds
        let cooled: Double
        if cfg.p.calibration == .flowTower {
            // A flow test is about the speeds it sets.
            cooled = LayerCooling.nominalTime(moves, lengths: LayerCooling.lengths(moves, start: start)) + changeTime
        } else {
            cooled = LayerCooling.slowDown(&moves, start: start, slots: slots, idle: changeTime)
        }
        // The fan follows the time the layer ends up taking.
        let fans = slots.map { LayerCooling.fan($0, layer: lp.index, layerTime: cooled) }
        for k in moves.indices {
            let fan = fans[Swift.min(Int(moves[k].tool), fans.count - 1)]
            moves[k].fan = moves[k].feature == .bridge ? fan.bridge : fan.normal
        }
        var arcFit = ArcFitCache()
        var t = Self.estimate(&moves, start: start, cfg: cfg, layer: lp.index, arcs: &arcFit)
        if changes > 0 {
            // The allowance for a filament change sits on the first move the new slot makes.
            // (the purge on the wipe tower when there is one, so the time shows up under that feature).
            for k in 1..<moves.count where moves[k].tool != moves[k - 1].tool {
                var j = k
                let limit = Swift.min(moves.count, k + 8)
                while j < limit, moves[j].tool == moves[k].tool, moves[j].feature != .wipeTower { j += 1 }
                let at = j < limit && moves[j].tool == moves[k].tool ? j : k
                moves[at].duration += Float(toolChangeSeconds)
            }
            t += changeTime
        }
        return SlicedLayer(index: lp.index, z: Float(lp.z), height: Float(lp.height), start: start, moves: moves, duration: Float(t))
    }

    /// Most islands whose order is improved beyond nearest-first.
    static let islandTourLimit = 150

    /// The order in which to print the islands of a layer, each whole before the next: a short way
    /// from `start` through all of them, by the points that stand for them.
    ///
    /// Nearest-first alone strands islands: it takes what is close, and ends up crossing the plate
    /// for the ones it passed by. So that tour is then improved, by turning stretches of it round
    /// and by moving single islands, for as long as it gets shorter. The tour is open: where it ends
    /// does not matter, the next layer starts from there.
    static func islandOrder(_ points: [Vec2], from start: Vec2) -> [Int] {
        let n = points.count
        if n <= 1 { return Array(0..<n) }
        var left = Array(0..<n)
        var tour: [Int] = []
        tour.reserveCapacity(n)
        var at = start
        while !left.isEmpty {
            var bestK = 0
            var bestD = Double.infinity
            for (k, idx) in left.enumerated() {
                let d = dist2(at, points[idx])
                if d < bestD {
                    bestD = d
                    bestK = k
                }
            }
            let idx = left.remove(at: bestK)
            tour.append(idx)
            at = points[idx]
        }
        if n <= 2 || n > islandTourLimit { return tour }
        // Position −1 is the start, position n is past the end (no cost).
        func pt(_ k: Int) -> Vec2 { k < 0 ? start : points[tour[k]] }
        func leg(_ a: Int, _ b: Int) -> Double { b >= n ? 0 : dist(pt(a), pt(b)) }
        let eps = 1e-9
        var improved = true
        var rounds = 0
        while improved && rounds < 50 {
            improved = false
            rounds += 1
            // Turn the stretch i...j round.
            for i in 0..<(n - 1) {
                for j in (i + 1)..<n {
                    let before = leg(i - 1, i) + leg(j, j + 1)
                    let after = dist(pt(i - 1), pt(j)) + (j + 1 >= n ? 0 : dist(pt(i), pt(j + 1)))
                    if after < before - eps {
                        tour[i...j].reverse()
                        improved = true
                    }
                }
            }
            // Move one island to another place.
            var i = 0
            while i < n {
                let removed = leg(i - 1, i) + leg(i, i + 1) - (i + 1 >= n ? 0 : dist(pt(i - 1), pt(i + 1)))
                var bestGain = eps
                var bestAt = -1
                // Insert between positions k − 1 and k of the tour without island i.
                for k in 0...n where k != i && k != i + 1 {
                    let added = dist(pt(k - 1), pt(i)) + (k >= n ? 0 : dist(pt(i), pt(k)) - dist(pt(k - 1), pt(k)))
                    if removed - added > bestGain {
                        bestGain = removed - added
                        bestAt = k
                    }
                }
                if bestAt >= 0 {
                    let idx = tour.remove(at: i)
                    tour.insert(idx, at: bestAt > i ? bestAt - 1 : bestAt)
                    improved = true
                } else {
                    i += 1
                }
            }
        }
        return tour
    }

    /// Slots used on this layer, in printing order: the order `prepare` planned for the whole print,
    /// or, without a plan, the loaded one first (no change needed) and then ascending.
    private func toolOrder(_ lp: LayerPlan) -> [Int] {
        if let planned = plannedOrder[lp.index] { return planned }
        var order = Self.slotsUsed(lp)
        if toolChosen, let k = order.firstIndex(of: Int(tool)) {
            order.remove(at: k)
            order.insert(Int(tool), at: 0)
        }
        return order
    }

    /// Slots that print something on this layer, ascending.
    private static func slotsUsed(_ lp: LayerPlan) -> [Int] {
        var used = Set<Int>()
        for isl in lp.islands where !isl.outerWalls.isEmpty || !isl.innerWalls.isEmpty || !isl.groups.isEmpty {
            used.insert(Swift.max(0, Swift.min(255, isl.tool)))
        }
        return used.sorted()
    }

    /// Orders the slots of every layer so that the whole print changes filament as few times as possible.
    ///
    /// A layer that uses n slots needs n − 1 changes whatever the order; the only freedom is which slot
    /// it starts and ends with, and a change between two layers is saved whenever one ends with the slot
    /// the next one starts with. This picks those ends by dynamic programming over the layers, so the
    /// result is the true minimum, not a layer-by-layer guess.
    /// - Parameters:
    ///   - sets: slots used by each layer, in print order; empty for a layer that prints no model.
    ///   - loaded: slot in the nozzle before the first layer, when that is already decided.
    /// - Returns: for each layer, its slots in printing order (empty where `sets` is empty).
    static func toolOrders(for sets: [[Int]], loaded: Int?) -> [[Int]] {
        let layers = sets.map { Array(Set($0)).sorted() }
        let active = layers.indices.filter { !layers[$0].isEmpty }
        guard !active.isEmpty else { return layers }
        let inf = Int.max / 4
        // cost[k][j]: fewest changes up to active layer k when it ends with its j-th slot.
        var cost: [[Int]] = []
        // first[k][j]: index of the slot that layer starts with; from[k][j]: index of the previous
        // layer's last slot (−1 for none).
        var first: [[Int]] = [], from: [[Int]] = []
        for (k, li) in active.enumerated() {
            let slots = layers[li]
            let n = slots.count
            // Cheapest way to arrive with slot `slots[f]` in the nozzle, and where from.
            var entry = [Int](repeating: 0, count: n), entryFrom = [Int](repeating: -1, count: n)
            if k == 0 {
                if let loaded { for f in 0..<n where slots[f] != loaded { entry[f] = 1 } }
            } else {
                let prevSlots = layers[active[k - 1]]
                let prevCost = cost[k - 1]
                var bestPrev = 0
                for j in prevCost.indices where prevCost[j] < prevCost[bestPrev] { bestPrev = j }
                for f in 0..<n {
                    // Staying on the same slot costs nothing; coming from any other costs one change.
                    entry[f] = prevCost[bestPrev] + (prevSlots[bestPrev] == slots[f] ? 0 : 1)
                    entryFrom[f] = bestPrev
                    if let j = prevSlots.firstIndex(of: slots[f]), prevCost[j] <= entry[f] {
                        entry[f] = prevCost[j]
                        entryFrom[f] = j
                    }
                }
            }
            var c = [Int](repeating: inf, count: n), fi = [Int](repeating: 0, count: n), fr = [Int](repeating: -1, count: n)
            for l in 0..<n {
                for f in 0..<n where (n == 1 || f != l) && entry[f] + n - 1 < c[l] {
                    c[l] = entry[f] + n - 1
                    fi[l] = f
                    fr[l] = entryFrom[f]
                }
            }
            cost.append(c)
            first.append(fi)
            from.append(fr)
        }
        var out = layers
        var l = 0
        for j in cost[cost.count - 1].indices where cost[cost.count - 1][j] < cost[cost.count - 1][l] { l = j }
        for k in stride(from: active.count - 1, through: 0, by: -1) {
            let slots = layers[active[k]]
            let f = first[k][l]
            var order = [slots[f]]
            for (j, s) in slots.enumerated() where j != f && j != l { order.append(s) }
            if l != f { order.append(slots[l]) }
            out[active[k]] = order
            l = Swift.max(0, from[k][l])
        }
        return out
    }

    // MARK: Filament slots

    /// Works out, before any layer is planned, which slot the print starts with and whether it needs a
    /// purge tower. Call once with all layers, after the raft is in place. Returns warnings for the
    /// user (tower off the bed or on top of the models).
    mutating func prepare(_ plans: [LayerPlan]) -> [String] {
        var uses: [WipeTower.LayerUse] = []
        var loaded: Int? = toolChosen ? Int(tool) : nil
        var first: Int? = nil
        var usedSlots = Set<Int>()
        let orders = Self.toolOrders(for: plans.map { $0.spiral ? [] : Self.slotsUsed($0) }, loaded: loaded)
        plannedOrder = [:]
        for (lp, order) in zip(plans, orders) {
            guard let lead = order.first else {
                uses.append(WipeTower.LayerUse(index: lp.index, height: lp.height, changes: 0))
                continue
            }
            plannedOrder[lp.index] = order
            if first == nil { first = lead }
            usedSlots.formUnion(order)
            let changes = loaded == nil || lead == loaded ? order.count - 1 : order.count
            uses.append(WipeTower.LayerUse(index: lp.index, height: lp.height, changes: changes))
            loaded = order.last
        }
        if !toolChosen, let first {
            tool = UInt8(first)
            toolChosen = true
        }
        parked = [Double](repeating: 0, count: Swift.max(1, cfg.s.filamentSlots.count))
        guard cfg.p.wipeTower, usedSlots.count > 1, let t = WipeTower.make(layers: uses, cfg: cfg) else { return [] }
        tower = t
        return t.warnings(plans: plans, cfg: cfg)
    }

    private func filament(_ slot: UInt8) -> FilamentProfile { cfg.s.filament(slot: Int(slot)) }

    /// Retraction length for a slot: its filament's override, else the printer's.
    private func retractLength(_ slot: UInt8) -> Double {
        filament(slot).retractLengthOverride ?? cfg.s.printer.retractLength
    }

    /// Fan speeds for the slot that is printing, as moves are laid down. Provisional: once the layer
    /// is complete its cooling pass sets the fan of every move from the time the layer takes
    /// (`LayerCooling.fan`).
    private func applyFilament(to ctx: inout LayerCtx) {
        let fil = filament(tool)
        let fanOn = ctx.index >= fil.disableFanFirstLayers
        ctx.fan = UInt8(Swift.max(0, Swift.min(100, fanOn ? fil.fanSpeed : 0)))
        ctx.bridgeFan = UInt8(Swift.max(0, Swift.min(100, fanOn ? Swift.max(fil.fanSpeed, fil.bridgeFanSpeed) : 0)))
    }

    private mutating func beginLayerTools(_ lp: LayerPlan) {
        layerHeight = lp.height
        changesDone = 0
        towerShellDone = false
        let order = lp.spiral ? [] : toolOrder(lp)
        layerChanges = order.isEmpty ? 0 : order.count - (order[0] == Int(tool) ? 1 : 0)
    }

    private func towerActive(_ layer: Int) -> Bool {
        guard let tower else { return false }
        return layer <= tower.lastLayer
    }

    /// Paths planned for slot 1 (skirt, brim, raft, supports) carry its filament-per-mm; when another
    /// slot prints them the amount follows that slot's filament diameter and flow ratio.
    private func loadedSlot(_ path: ExtPath) -> ExtPath {
        guard tool != 0 else { return path }
        var out = path
        out.ePerMM *= slotFlowScale
        return out
    }

    private func loadedSlot(_ group: PathGroup) -> PathGroup {
        guard tool != 0 else { return group }
        let k = slotFlowScale
        var out = group
        for i in out.paths.indices { out.paths[i].ePerMM *= k }
        return out
    }

    private var slotFlowScale: Double {
        let a = cfg.s.filament, b = filament(tool)
        guard a.diameter > 0, b.diameter > 0, a.flowRatio > 0 else { return 1 }
        return (b.flowRatio / (b.diameter * b.diameter)) / (a.flowRatio / (a.diameter * a.diameter))
    }

    /// Filament changes among the moves of a layer.
    private func toolChanges(_ moves: [ToolMove]) -> Int {
        var n = 0
        for k in moves.indices.dropFirst() where moves[k].tool != moves[k - 1].tool { n += 1 }
        return n
    }

    /// Changes filament slot. The old filament is parked retracted; with a purge tower the nozzle goes
    /// there first, so the change and its ooze happen over the tower, and the new filament purges
    /// before it touches the part. The G-code writer emits the printer's change sequence where the
    /// slot number changes, which is the new slot's first move.
    private mutating func switchTool(to t: Int, _ moves: inout [ToolMove], _ ctx: inout LayerCtx, _ edges: EdgeSet) {
        let next = UInt8(Swift.max(0, Swift.min(255, t)))
        guard next != tool else { return }
        let pr = cfg.s.printer
        if parked.isEmpty { parked = [Double](repeating: 0, count: Swift.max(1, cfg.s.filamentSlots.count)) }
        let oldSlot = Swift.min(Int(tool), parked.count - 1), newSlot = Swift.min(Int(next), parked.count - 1)
        if hasExtruded {
            let len = Swift.max(0.5, retractLength(tool))
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: Float(-len),
                                  feedrate: Float(Swift.max(1, pr.retractSpeed)), width: 0, height: 0, feature: .retract, fan: ctx.fan, tool: tool))
            parked[oldSlot] = len
        }
        let purging = towerActive(ctx.index)
        if purging, let tower {
            moveParked(to: tower.entry(band: changesDone, layer: ctx.index, height: layerHeight, cfg: cfg), &moves, ctx)
        }
        tool = next
        applyFilament(to: &ctx)
        // A slot that was parked retracted earlier recovers here; one used for the first time has
        // nothing to recover.
        let dv = pr.deretractSpeed > 0 ? pr.deretractSpeed : pr.retractSpeed
        if parked[newSlot] > 0 {
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: Float(parked[newSlot]),
                                  feedrate: Float(Swift.max(1, dv)), width: 0, height: 0, feature: .unretract, fan: ctx.fan, tool: tool))
            parked[newSlot] = 0
        }
        if purging, let tower {
            // Purging is solid extrusion at the rate the new filament can melt (see `WipeTower.purge`).
            for path in tower.purge(band: changesDone, layer: ctx.index, height: layerHeight, cfg: cfg, filament: filament(tool)) {
                printOpen(path.pts, path, &moves, ctx, edges, sameIsland: true)
            }
            changesDone += 1
            // The rest of the tower layer rides on the first change, with the freshly loaded filament.
            printTowerShell(&moves, ctx, edges)
        }
    }

    /// Travel with the filament already retracted: hop, move, come back down. No retraction of its own.
    private mutating func moveParked(to target: Vec2, _ moves: inout [ToolMove], _ ctx: LayerCtx) {
        let pr = cfg.s.printer
        let travelV = Float(cfg.speed(.travel, layer: ctx.index, width: 0, height: 0))
        let travelZ = Swift.max(z, ctx.z) + Swift.max(0, pr.zHop)
        if abs(travelZ - z) > 1e-6 {
            z = travelZ
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: 0, feedrate: Float(zSpeed),
                                  width: 0, height: 0, feature: .travel, fan: ctx.fan, tool: tool))
        }
        if dist(pos, target) >= 0.02 {
            pos = target
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: 0, feedrate: travelV,
                                  width: 0, height: 0, feature: .travel, fan: ctx.fan, tool: tool))
        }
        if abs(z - ctx.z) > 1e-6 {
            z = ctx.z
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: 0, feedrate: Float(zSpeed),
                                  width: 0, height: 0, feature: .travel, fan: ctx.fan, tool: tool))
        }
    }

    /// Perimeter and sparse bands of this layer's tower, once per layer, with the loaded slot.
    private mutating func printTowerShell(_ moves: inout [ToolMove], _ ctx: LayerCtx, _ edges: EdgeSet) {
        guard !towerShellDone, towerActive(ctx.index), let tower else { return }
        towerShellDone = true
        let fil = filament(tool)
        let r = fil.diameter / 2
        let area = Double.pi * r * r
        let c = cfg
        let paths = tower.shell(firstSparseBand: layerChanges, layer: ctx.index, height: layerHeight, cfg: cfg) { w, h in
            c.crossSection(w, h) / area * fil.flowRatio
        }
        for path in paths {
            printLoopOrLine(path, seam: .nearest, &moves, ctx, edges, sameIsland: false, hints: nil)
        }
    }

    private struct LayerCtx {
        var z: Double
        var index: Int
        var fan: UInt8
        var bridgeFan: UInt8
    }

    // MARK: Groups

    /// - Parameter exit: where the nozzle is expected to go once the group is printed, if known.
    private mutating func printGroup(_ group: PathGroup, _ moves: inout [ToolMove], _ ctx: LayerCtx, _ edges: EdgeSet,
                                     sameIsland: Bool, exit: Vec2? = nil) {
        if group.ordered {
            for path in group.paths {
                if path.closed {
                    printLoopOrLine(path, seam: .nearest, &moves, ctx, edges, sameIsland: sameIsland, hints: nil)
                } else {
                    printOpen(path.pts, path, &moves, ctx, edges, sameIsland: sameIsland)
                }
            }
            return
        }
        if let order = infillOrder(group.paths, ctx, edges, exit: exit) {
            for step in order {
                let path = group.paths[step.path]
                printOpen(step.reversed ? path.pts.reversed() : path.pts, path, &moves, ctx, edges, sameIsland: sameIsland)
            }
            return
        }
        var index = NearestIndex(points: Self.indexPoints(group.paths), pathCount: group.paths.count)
        while let (k, tag) = index.popNearest(to: pos) {
            let path = group.paths[k]
            if path.closed, path.feature == .sparseInfill, path.pts.count >= 3 {
                // An infill loop has no seam to hide: it starts at its point nearest the nozzle.
                var loop = path.pts
                let at = Self.splitAtNearestPoint(&loop, to: pos)
                printOpen(Array(loop[at...]) + Array(loop[..<at]) + [loop[at]], path, &moves, ctx, edges, sameIsland: sameIsland)
            } else if path.closed {
                printLoopOrLine(path, seam: .nearest, &moves, ctx, edges, sameIsland: sameIsland, hints: nil)
            } else {
                printOpen(tag == 1 ? path.pts.reversed() : path.pts, path, &moves, ctx, edges, sameIsland: sameIsland)
            }
        }
    }

    /// Largest group of infill paths whose order is searched exhaustively.
    static let exactOrderLimit = 9
    /// Largest group of infill paths for which a travel move's retraction is weighed when ordering.
    static let retractionAwareLimit = 16
    /// How much of the time a retraction takes is charged to a travel move that needs one, when
    /// infill paths are ordered. At full weight the tours of the test models came out 2 % longer for
    /// 5 % fewer retractions than at 0.4; at zero they were 0.5 % shorter with 14 % more retractions.
    static let retractionWeight = 0.4

    /// The order and direction in which to print the open sparse infill paths of one group so that
    /// the travel between them is shortest, or nil when the group is something else.
    ///
    /// Nearest-first makes a poor tour of a handful of long paths: it takes the nearest end and then
    /// has to cross the part for the rest. Up to `exactOrderLimit` paths every order and direction is
    /// considered; above that the nearest-first tour is improved by reversing stretches of it and by
    /// moving single paths for as long as that shortens it. A move that needs a retraction counts as
    /// longer by `retractionWeight` of the distance the nozzle would travel in the time the retraction
    /// takes. `exit` is where the nozzle is expected to go afterwards; the way there counts too.
    private func infillOrder(_ paths: [ExtPath], _ ctx: LayerCtx, _ edges: EdgeSet, exit: Vec2?) -> [(path: Int, reversed: Bool)]? {
        let n = paths.count
        guard n >= 1 else { return nil }
        for p in paths where p.closed || p.feature != .sparseInfill || p.pts.count < 2 { return nil }

        // What a retraction costs, as travel distance.
        var penalty = 0.0
        let pr = cfg.s.printer
        let retractLen = cfg.p.calibration == .retractionTower ? Calibration.retractLength(cfg, z: ctx.z) : retractLength(tool)
        let weighed = n <= Self.retractionAwareLimit
        if retractLen > 0, weighed {
            let down = Swift.max(1, pr.retractSpeed), up = pr.deretractSpeed > 0 ? pr.deretractSpeed : down
            let seconds = retractLen / down + retractLen / up + 2 * Swift.max(0, pr.zHop) / Swift.max(1, zSpeed)
            penalty = Self.retractionWeight * seconds * cfg.speed(.travel, layer: ctx.index, width: 0, height: 0)
        }
        let minTravel = pr.minTravelForRetraction, onlyCrossing = cfg.p.retractOnlyWhenCrossingWalls

        // State 2·i + o: path i printed forwards (o = 0) or backwards (o = 1). A state is entered at
        // point `s` and left at point `s ^ 1`; point `m` is where the nozzle is now.
        let m = 2 * n
        var pts: [Vec2] = []
        pts.reserveCapacity(m + 1)
        for path in paths {
            pts.append(path.pts[0])
            pts.append(path.pts[path.pts.count - 1])
        }
        pts.append(pos)
        // Whether a move crosses a wall is worth remembering: the search asks about the same pairs again and again.
        var known = weighed ? [Double](repeating: -1, count: (m + 1) * (m + 1)) : []
        func hop(_ u: Int, _ v: Int) -> Double {
            if weighed, known[u * (m + 1) + v] >= 0 { return known[u * (m + 1) + v] }
            var d = dist(pts[u], pts[v])
            if penalty > 0, d >= minTravel, !(onlyCrossing && !edges.segmentCrosses(pts[u], pts[v])) { d += penalty }
            if weighed {
                known[u * (m + 1) + v] = d
                known[v * (m + 1) + u] = d
            }
            return d
        }
        func leaving(_ s: Int) -> Double { exit.map { dist(pts[s ^ 1], $0) } ?? 0 }

        if n <= Self.exactOrderLimit {
            let full = (1 << n) - 1
            var best = [Double](repeating: .infinity, count: (full + 1) * m)
            var from = [Int8](repeating: -1, count: (full + 1) * m)
            for s in 0..<m { best[(1 << (s >> 1)) * m + s] = hop(m, s) }
            for mask in 1...full {
                for s in 0..<m where mask & (1 << (s >> 1)) != 0 {
                    let base = best[mask * m + s]
                    if base == .infinity { continue }
                    for t in 0..<m where mask & (1 << (t >> 1)) == 0 {
                        let k = (mask | (1 << (t >> 1))) * m + t
                        let v = base + hop(s ^ 1, t)
                        if v < best[k] - 1e-9 {
                            best[k] = v
                            from[k] = Int8(s)
                        }
                    }
                }
            }
            var end = 0
            var endCost = Double.infinity
            for s in 0..<m {
                let v = best[full * m + s] + leaving(s)
                if v < endCost - 1e-9 {
                    endCost = v
                    end = s
                }
            }
            var order: [(path: Int, reversed: Bool)] = []
            var mask = full, s = end
            while true {
                order.append((s >> 1, s & 1 == 1))
                let prev = Int(from[mask * m + s])
                mask &= ~(1 << (s >> 1))
                if prev < 0 || mask == 0 { break }
                s = prev
            }
            return order.reversed()
        }

        // Nearest first, then improved.
        var seq: [Int] = []
        seq.reserveCapacity(n)
        var index = NearestIndex(points: Self.indexPoints(paths), pathCount: n)
        var at = pos
        while let (k, tag) = index.popNearest(to: at) {
            let s = 2 * k + (tag == 1 ? 1 : 0)
            seq.append(s)
            at = pts[s ^ 1]
        }
        guard seq.count == n else { return nil }
        let window = n > 80 ? 40 : n
        /// Cost of going from point `u` on to the state at tour position `k`, or to the exit after the last one.
        func onward(_ u: Int, _ k: Int) -> Double {
            k < n ? hop(u, seq[k]) : (exit.map { dist(pts[u], $0) } ?? 0)
        }
        for _ in 0..<6 {
            var improved = false
            // Reverse a stretch of the tour (every path in it then runs the other way).
            for i in 0..<n {
                let before = i == 0 ? m : seq[i - 1] ^ 1
                for j in i..<Swift.min(n, i + window) {
                    let old = hop(before, seq[i]) + onward(seq[j] ^ 1, j + 1)
                    let new = hop(before, seq[j] ^ 1) + onward(seq[i], j + 1)
                    if new < old - 1e-6 {
                        var a = i, b = j
                        while a < b {
                            let t = seq[a]
                            seq[a] = seq[b] ^ 1
                            seq[b] = t ^ 1
                            a += 1
                            b -= 1
                        }
                        if a == b { seq[a] ^= 1 }
                        improved = true
                    }
                }
            }
            // Move one path to a better place in the tour, either way round.
            for i in 0..<n {
                let s = seq[i]
                let before = i == 0 ? m : seq[i - 1] ^ 1
                // What taking the path out saves.
                let saved = hop(before, s) + onward(s ^ 1, i + 1) - onward(before, i + 1)
                var bestGain = 1e-6, bestAt = -1, bestState = s
                // Slot g: between positions g - 1 and g of the tour without the path.
                let lo = Swift.max(0, i - window), hi = Swift.min(n - 1, i + window)
                for g in lo...hi where g != i {
                    let leftIdx = g < i ? g - 1 : g, rightIdx = g < i ? g : g + 1
                    let left = leftIdx < 0 ? m : seq[leftIdx] ^ 1
                    for state in [s, s ^ 1] {
                        let cost = hop(left, state) + onward(state ^ 1, rightIdx) - onward(left, rightIdx)
                        if saved - cost > bestGain {
                            bestGain = saved - cost
                            bestAt = g
                            bestState = state
                        }
                    }
                }
                if bestAt >= 0 {
                    seq.remove(at: i)
                    seq.insert(bestState, at: bestAt)
                    improved = true
                }
            }
            if !improved { break }
        }
        return seq.map { ($0 >> 1, $0 & 1 == 1) }
    }

    /// End points of open paths and a sample of loop vertices, for nearest-neighbour ordering.
    private static func indexPoints(_ paths: [ExtPath]) -> [(Vec2, Int, UInt8)] {
        var out: [(Vec2, Int, UInt8)] = []
        out.reserveCapacity(paths.count * 2)
        for (k, path) in paths.enumerated() where !path.pts.isEmpty {
            if path.closed {
                let step = Swift.max(1, path.pts.count / 12)
                var i = 0
                while i < path.pts.count {
                    out.append((path.pts[i], k, 2))
                    i += step
                }
            } else {
                out.append((path.pts[0], k, 0))
                out.append((path.pts[path.pts.count - 1], k, 1))
            }
        }
        return out
    }

    /// Prints a path; for closed loops chooses the seam first. Returns the seam point for loops.
    @discardableResult
    private mutating func printLoopOrLine(_ path: ExtPath, seam: SeamPosition, _ moves: inout [ToolMove], _ ctx: LayerCtx,
                                          _ edges: EdgeSet, sameIsland: Bool, hints: [Vec2]?) -> Vec2? {
        guard path.pts.count >= 2 else { return nil }
        if !path.closed {
            printOpen(path.pts, path, &moves, ctx, edges, sameIsland: sameIsland)
            return nil
        }
        // Painted seams apply to outer walls: paint wins over the policy, blocked spots are avoided.
        var loop = path.pts
        let k: Int
        if path.feature == .outerWall, let painted = paintedSeam(&loop, hints: hints) {
            k = painted
        } else {
            let chosen = seamIndex(loop, policy: seam, hints: hints, layer: ctx.index)
            k = path.feature == .outerWall ? avoidingBlockedSeam(loop, chosen: chosen, policy: seam) : chosen
        }
        var pts: [Vec2] = []
        pts.reserveCapacity(loop.count + 1)
        pts.append(contentsOf: loop[k...])
        pts.append(contentsOf: loop[..<k])
        pts.append(loop[k])
        printOpen(pts, path, &moves, ctx, edges, sameIsland: sameIsland)
        return loop[k]
    }

    private mutating func printOpen(_ pts: [Vec2], _ path: ExtPath, _ moves: inout [ToolMove], _ ctx: LayerCtx,
                                    _ edges: EdgeSet, sameIsland: Bool) {
        guard pts.count >= 2 else { return }
        if layerFirst == nil { layerFirst = pts[0] }
        travel(to: pts[0], &moves, ctx, edges, sameIsland: sameIsland)
        let fan = path.feature == .bridge ? ctx.bridgeFan : ctx.fan
        let zf = Float(ctx.z)
        let w = Float(path.width), h = Float(path.height)
        let v = Float(Calibration.speed(path, cfg: cfg, z: ctx.z, layer: ctx.index))
        var prev = pts[0]
        for i in 1..<pts.count {
            let q = pts[i]
            let len = dist(prev, q)
            if len < 0.004 && i < pts.count - 1 { continue }
            if len < 1e-4 { continue }
            moves.append(ToolMove(x: Float(q.x), y: Float(q.y), z: zf, e: Float(len * path.ePerMM), feedrate: v,
                                  width: w, height: h, feature: path.feature, fan: fan, tool: tool))
            prev = q
        }
        pos = prev
        hasExtruded = true
    }

    // MARK: Travel

    private mutating func travel(to target: Vec2, _ moves: inout [ToolMove], _ ctx: LayerCtx, _ edges: EdgeSet, sameIsland: Bool) {
        let d = dist(pos, target)
        let zChange = abs(z - ctx.z) > 1e-6
        if d < 0.02 && !zChange { return }
        let pr = cfg.s.printer
        // The loaded slot's filament decides the retraction (a retraction tower overrides it).
        let retractLen = cfg.p.calibration == .retractionTower ? Calibration.retractLength(cfg, z: ctx.z) : retractLength(tool)
        var retract = hasExtruded && retractLen > 0 && d >= pr.minTravelForRetraction
        if retract && cfg.p.retractOnlyWhenCrossingWalls && sameIsland && !zChange {
            if !edges.segmentCrosses(pos, target) { retract = false }
        }
        let travelV = Float(cfg.speed(.travel, layer: ctx.index, width: 0, height: 0))
        if retract {
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: Float(-retractLen),
                                  feedrate: Float(Swift.max(1, pr.retractSpeed)), width: 0, height: 0, feature: .retract, fan: ctx.fan, tool: tool))
        }
        let hop = retract ? Swift.max(0, pr.zHop) : 0
        let travelZ = Swift.max(z, ctx.z) + hop
        if abs(travelZ - z) > 1e-6 {
            z = travelZ
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: 0, feedrate: Float(zSpeed),
                                  width: 0, height: 0, feature: .travel, fan: ctx.fan, tool: tool))
        }
        if d >= 0.02 {
            pos = target
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: 0, feedrate: travelV,
                                  width: 0, height: 0, feature: .travel, fan: ctx.fan, tool: tool))
        }
        if abs(z - ctx.z) > 1e-6 {
            z = ctx.z
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: 0, feedrate: Float(zSpeed),
                                  width: 0, height: 0, feature: .travel, fan: ctx.fan, tool: tool))
        }
        if retract {
            let dv = pr.deretractSpeed > 0 ? pr.deretractSpeed : pr.retractSpeed
            moves.append(ToolMove(x: Float(pos.x), y: Float(pos.y), z: Float(z), e: Float(retractLen),
                                  feedrate: Float(Swift.max(1, dv)), width: 0, height: 0, feature: .unretract, fan: ctx.fan, tool: tool))
        }
    }

    // MARK: Spiral vase

    private mutating func planSpiral(_ lp: LayerPlan, _ moves: inout [ToolMove], _ ctx: inout LayerCtx, _ edges: EdgeSet) {
        var best: ExtPath?
        var bestLen = 0.0
        for isl in lp.islands {
            for w in isl.outerWalls {
                let l = closedLength(w.pts)
                if l > bestLen {
                    bestLen = l
                    best = w
                }
            }
        }
        guard let wall = best, bestLen > 1 else { return }
        var loop = wall.pts
        // Each turn begins exactly where the last one ended, even when that is the middle of an edge.
        var k = spiralStarted ? Self.splitAtNearestPoint(&loop, to: pos) : nearestVertex(loop, to: pos).0
        // A spiral has no seam, but the point where it leaves the solid bottom shows as a single mark.
        // Painted seams place that mark: on "enforce" paint when there is some, otherwise off "block" paint.
        if !spiralStarted {
            spiralStarted = true
            if let painted = paintedSeam(&loop, hints: nil) {
                k = painted
            } else {
                k = avoidingBlockedSeam(loop, chosen: k, policy: .nearest)
            }
        }
        var pts: [Vec2] = Array(loop[k...])
        pts.append(contentsOf: loop[..<k])
        pts.append(loop[k])
        // Start at the bottom of this layer, then climb one layer height over the loop.
        var startCtx = ctx
        startCtx.z = lp.zBottom
        if abs(z - lp.zBottom) > 0.5 * lp.height + 1e-6 || dist(pos, pts[0]) > 2 {
            travel(to: pts[0], &moves, startCtx, edges, sameIsland: false)
        } else {
            z = lp.zBottom
            if dist(pos, pts[0]) > 0.02 {
                // Tiny hop between consecutive loops is extruded to keep the wall continuous.
                moves.append(ToolMove(x: Float(pts[0].x), y: Float(pts[0].y), z: Float(z),
                                      e: Float(dist(pos, pts[0]) * wall.ePerMM), feedrate: Float(wall.speed),
                                      width: Float(wall.width), height: Float(wall.height), feature: .outerWall, fan: ctx.fan, tool: tool))
                pos = pts[0]
            }
        }
        var run = 0.0
        var prev = pts[0]
        for i in 1..<pts.count {
            let q = pts[i]
            let len = dist(prev, q)
            if len < 1e-4 { continue }
            run += len
            let zz = lp.zBottom + (lp.z - lp.zBottom) * Swift.min(1, run / bestLen)
            moves.append(ToolMove(x: Float(q.x), y: Float(q.y), z: Float(zz), e: Float(len * wall.ePerMM),
                                  feedrate: Float(wall.speed), width: Float(wall.width), height: Float(wall.height),
                                  feature: .outerWall, fan: ctx.fan, tool: tool))
            prev = q
        }
        pos = prev
        z = lp.z
        hasExtruded = true
    }

    /// Index of the point of the closed loop nearest `p`, inserting a vertex when that point is inside an edge.
    static func splitAtNearestPoint(_ loop: inout [Vec2], to p: Vec2) -> Int {
        let n = loop.count
        guard n >= 2 else { return 0 }
        var bestSeg = 0
        var bestPoint = loop[0]
        var bestD = Double.infinity
        for i in 0..<n {
            let a = loop[i], b = loop[(i + 1) % n]
            let ab = b - a
            let len2 = dot2(ab, ab)
            let t = len2 > 1e-18 ? Swift.max(0, Swift.min(1, dot2(p - a, ab) / len2)) : 0
            let q = a + ab * t
            let d = dist2(p, q)
            if d < bestD {
                bestD = d
                bestSeg = i
                bestPoint = q
            }
        }
        let next = (bestSeg + 1) % n
        if dist(loop[bestSeg], bestPoint) <= 0.05 { return bestSeg }
        if dist(loop[next], bestPoint) <= 0.05 { return next }
        loop.insert(bestPoint, at: bestSeg + 1)
        return bestSeg + 1
    }

    // MARK: Seams

    private func nearestVertex(_ pts: [Vec2], to p: Vec2) -> (Int, Double) {
        var bi = 0
        var bd = Double.infinity
        for (i, q) in pts.enumerated() {
            let d = dist2(p, q)
            if d < bd {
                bd = d
                bi = i
            }
        }
        return (bi, bd)
    }

    private func rearVertex(_ pts: [Vec2]) -> Int {
        var bi = 0
        for i in 1..<pts.count {
            if pts[i].y > pts[bi].y + 1e-9 || (abs(pts[i].y - pts[bi].y) <= 1e-9 && pts[i].x > pts[bi].x) { bi = i }
        }
        return bi
    }

    /// Index of the sharpest corner (concave corners preferred), or nil for smooth outlines.
    /// With `allowed`, only vertices flagged true are candidates.
    private func sharpestCorner(_ pts: [Vec2], allowed: [Bool]? = nil) -> Int? {
        let n = pts.count
        guard n >= 3 else { return nil }
        let orient = signedArea(pts) >= 0 ? 1.0 : -1.0
        var best: Int?
        var bestScore = 0.45
        for i in 0..<n {
            if let allowed, !allowed[i] { continue }
            let a = pts[(i + n - 1) % n], b = pts[i], c = pts[(i + 1) % n]
            let u = b - a, v = c - b
            let lu = (u.x * u.x + u.y * u.y).squareRoot(), lv = (v.x * v.x + v.y * v.y).squareRoot()
            if lu < 0.3 || lv < 0.3 { continue }
            let cr = cross2(u, v) / (lu * lv), dt = dot2(u, v) / (lu * lv)
            let ang = abs(atan2(cr, dt))
            let concave = cr * orient < 0
            let score = ang * (concave ? 1.6 : 1.0)
            if score > bestScore + 1e-6 {
                bestScore = score
                best = i
            }
        }
        return best
    }

    private mutating func seamIndex(_ pts: [Vec2], policy: SeamPosition, hints: [Vec2]?, layer: Int) -> Int {
        switch policy {
        case .nearest:
            return nearestVertex(pts, to: pos).0
        case .rear:
            return rearVertex(pts)
        case .random:
            return Int(rng.next() % UInt64(pts.count))
        case .sharpestCorner:
            return sharpestCorner(pts) ?? rearVertex(pts)
        case .aligned:
            if let hints, !hints.isEmpty {
                var bi = -1
                var bd = 36.0
                for h in hints {
                    let (i, d) = nearestVertex(pts, to: h)
                    if d < bd {
                        bd = d
                        bi = i
                    }
                }
                if bi >= 0 { return bi }
            }
            return sharpestCorner(pts) ?? rearVertex(pts)
        }
    }

    // MARK: Painted seams

    /// Paint further than this from a loop does not belong to it (mm). Seam points lie on the model
    /// surface, so about half a line width outside the outer wall's centre line.
    private static let seamPaintReach = 1.5
    /// Seams keep at least this far from "block" paint when the loop offers an alternative (mm).
    private static let seamBlockReach = 2.0

    /// Painted points inside the loop's bounding box grown by `reach`, thinned so the search stays cheap
    /// on very long loops.
    private func paintNear(_ points: [Vec2], loop: [Vec2], reach: Double) -> [Vec2] {
        guard !points.isEmpty, loop.count >= 3 else { return [] }
        let b = polygonBounds(loop)
        let lo = b.min - Vec2(reach, reach), hi = b.max + Vec2(reach, reach)
        var out: [Vec2] = []
        for p in points where p.x >= lo.x && p.x <= hi.x && p.y >= lo.y && p.y <= hi.y { out.append(p) }
        let budget = 2_000_000 / Swift.max(1, loop.count)
        if out.count > budget, budget > 0 {
            let step = (out.count + budget - 1) / budget
            out = stride(from: 0, to: out.count, by: step).map { out[$0] }
        }
        return out
    }

    /// If "enforce" seam paint touches this loop, returns the index of the vertex to start at, inserting
    /// one where the paint falls in the middle of an edge. Returns nil when no paint is near.
    private func paintedSeam(_ loop: inout [Vec2], hints: [Vec2]?) -> Int? {
        let paint = paintNear(seamEnforce, loop: loop, reach: Self.seamPaintReach)
        guard !paint.isEmpty else { return nil }
        // Closest point on the loop for every painted point within reach.
        struct Hit {
            var point: Vec2
            var segment: Int
        }
        let n = loop.count
        let reach2 = Self.seamPaintReach * Self.seamPaintReach
        var hits: [Hit] = []
        for e in paint {
            var best = Hit(point: loop[0], segment: 0)
            var bestD = Double.infinity
            for i in 0..<n {
                let a = loop[i], b = loop[(i + 1) % n]
                let ab = b - a
                let len2 = dot2(ab, ab)
                let t = len2 > 1e-18 ? Swift.max(0, Swift.min(1, dot2(e - a, ab) / len2)) : 0
                let q = a + ab * t
                let d = dist2(e, q)
                if d < bestD {
                    bestD = d
                    best = Hit(point: q, segment: i)
                }
            }
            if bestD <= reach2 { hits.append(best) }
        }
        guard !hits.isEmpty else { return nil }

        // Stay on the previous layer's seam while it is still on the paint; otherwise take the middle
        // of the painted stretch so the seam does not hug one edge of the brush stroke.
        var pick = -1
        if let hints, !hints.isEmpty {
            var bestD = 1.0
            for (k, h) in hits.enumerated() {
                for hint in hints {
                    let d = dist2(h.point, hint)
                    if d < bestD {
                        bestD = d
                        pick = k
                    }
                }
            }
        }
        if pick < 0 {
            var c = Vec2(0, 0)
            for h in hits { c += h.point }
            c = c / Double(hits.count)
            var bestD = Double.infinity
            for (k, h) in hits.enumerated() {
                let d = dist2(h.point, c)
                if d < bestD {
                    bestD = d
                    pick = k
                }
            }
        }
        let hit = hits[pick]
        let i0 = hit.segment, i1 = (hit.segment + 1) % n
        if dist(loop[i0], hit.point) <= 0.2 { return i0 }
        if dist(loop[i1], hit.point) <= 0.2 { return i1 }
        loop.insert(hit.point, at: i0 + 1)
        return i0 + 1
    }

    /// Moves the seam off "block" paint: to the sharpest unblocked corner for the corner-seeking policies,
    /// otherwise to the unblocked vertex closest to the original choice. Keeps `chosen` when the whole
    /// loop is blocked.
    private func avoidingBlockedSeam(_ loop: [Vec2], chosen: Int, policy: SeamPosition) -> Int {
        let paint = paintNear(seamBlock, loop: loop, reach: Self.seamBlockReach)
        guard !paint.isEmpty else { return chosen }
        let reach2 = Self.seamBlockReach * Self.seamBlockReach
        func blocked(_ v: Vec2) -> Bool {
            for p in paint where dist2(p, v) <= reach2 { return true }
            return false
        }
        guard blocked(loop[chosen]) else { return chosen }
        let allowed = loop.map { !blocked($0) }
        guard allowed.contains(true) else { return chosen }
        if policy == .aligned || policy == .sharpestCorner, let corner = sharpestCorner(loop, allowed: allowed) {
            return corner
        }
        var best = chosen
        var bestD = Double.infinity
        for i in 0..<loop.count where allowed[i] {
            let d = dist2(loop[i], loop[chosen])
            if d < bestD {
                bestD = d
                best = i
            }
        }
        return best
    }

    // MARK: Time estimation

    /// Fills in `duration` for every move by running the layer through the firmware motion model
    /// (`MotionPlanner`): trapezoids under per-axis limits, with jerk-limited junction speeds.
    /// Returns the layer total in seconds.
    ///
    /// With arc fitting on, the runs of moves that go out as one `G2` / `G3` are timed as the firmware
    /// runs that arc (`ArcSegmentation`), not as the polyline they replace; the arc's time is shared
    /// among the replaced moves by length.
    static func estimate(_ moves: inout [ToolMove], start: Vec3, cfg: Cfg, layer: Int) -> Double {
        var cache = ArcFitCache()
        return estimate(&moves, start: start, cfg: cfg, layer: layer, arcs: &cache)
    }

    /// The arcs of a layer, kept between estimates of the same moves at other speeds (the cooling
    /// slowdown runs several). Which moves join into one arc depends on their positions, which do not
    /// change, and on where the feedrate changes along the path, which `key` records.
    struct ArcFitCache {
        var key: Int? = nil
        var spans: [Int: ArcFitter.Span] = [:]
    }

    static func estimate(_ moves: inout [ToolMove], start: Vec3, cfg: Cfg, layer: Int, arcs cache: inout ArcFitCache) -> Double {
        let n = moves.count
        guard n > 0 else { return 0 }
        let pr = cfg.s.printer
        let limits = MotionLimits(printer: pr)
        var arcs: [Int: ArcFitter.Span] = [:]
        if cfg.p.arcFitting {
            var hasher = Hasher()
            hasher.combine(n)
            for k in 1..<n where moves[k].feedrate != moves[k - 1].feedrate { hasher.combine(k) }
            let key = hasher.finalize()
            if cache.key != key {
                cache.key = key
                cache.spans = ArcFitter.fit(moves: moves, start: start, tolerance: cfg.p.arcTolerance)
            }
            arcs = cache.spans
        }
        let rule = ArcSegmentation.of(pr)
        // G-code coordinates: the writer rounds an arc's end points in these.
        let origin = Vec2(pr.originAtCenter ? pr.bedWidth / 2 : 0, pr.originAtCenter ? pr.bedDepth / 2 : 0)
        var blocks = [MotionBlock]()
        blocks.reserveCapacity(n)
        // Arcs: the moves each one replaces and the blocks that stand for it.
        var spans: [(first: Int, last: Int, block: Int, count: Int)] = []
        var blockOf = [Int](repeating: -1, count: n)
        var prev = start
        // A retraction sets no acceleration of its own: the firmware still has the one of the move before
        // it (Klipper's planner reads it for extruder-only moves too).
        var accel = Float(cfg.acceleration(.travel, layer: layer))
        var i = 0
        while i < n {
            let m = moves[i]
            if let arc = arcs[i] {
                let last = moves[arc.last]
                if let p = ArcFitter.printed(arc, start: Vec2(Double(prev.x), Double(prev.y)) - origin,
                                             end: Vec2(Double(last.x), Double(last.y)) - origin,
                                             centre: Vec2(arc.cx, arc.cy) - origin),
                   let path = ArcPath(from: p.start, to: p.end, offset: p.offset, clockwise: arc.clockwise) {
                    accel = Float(cfg.acceleration(m.feature, layer: layer))
                    let points = path.points(rule)
                    let e = Float(arc.e) / Float(points.count)
                    var from = Vec2(Double(prev.x), Double(prev.y)) - origin
                    spans.append((i, arc.last, blocks.count, points.count))
                    for q in points {
                        blocks.append(MotionBlock(delta: SIMD4(Float(q.x - from.x), Float(q.y - from.y), 0, e),
                                                  feed: m.feedrate, accel: accel))
                        from = q
                    }
                    prev = Vec3(last.x, last.y, last.z)
                    i = arc.last + 1
                    continue
                }
            }
            let p = Vec3(m.x, m.y, m.z)
            let d = p - prev
            prev = p
            // Travel carries no filament; a retraction is the extruder moving on its own.
            let e: Float = m.feature == .travel ? 0 : m.e
            if m.feature != .retract && m.feature != .unretract { accel = Float(cfg.acceleration(m.feature, layer: layer)) }
            blockOf[i] = blocks.count
            blocks.append(MotionBlock(delta: SIMD4(d.x, d.y, d.z, e), feed: m.feedrate, accel: accel))
            i += 1
        }
        var durations = [Float]()
        let total = MotionPlanner.plan(blocks, limits: limits, durations: &durations)
        for k in 0..<n where blockOf[k] >= 0 { moves[k].duration = durations[blockOf[k]] }
        for span in spans {
            var time: Float = 0
            for b in span.block..<(span.block + span.count) { time += durations[b] }
            var length: Float = 0
            var lengths = [Float]()
            lengths.reserveCapacity(span.last - span.first + 1)
            for k in span.first...span.last {
                let a = k == 0 ? start : Vec3(moves[k - 1].x, moves[k - 1].y, moves[k - 1].z)
                let l = simd_length(Vec3(moves[k].x, moves[k].y, moves[k].z) - a)
                lengths.append(l)
                length += l
            }
            for k in span.first...span.last {
                moves[k].duration = length > 0 ? time * lengths[k - span.first] / length : time / Float(lengths.count)
            }
        }
        return total
    }

    // MARK: Statistics

    static func statistics(layers: [SlicedLayer], cfg: Cfg) -> PrintStats {
        var st = PrintStats()
        var lo = Vec2(.infinity, .infinity), hi = Vec2(-.infinity, -.infinity)
        var per = [FeatureStats](repeating: FeatureStats(), count: FeatureType.allCases.count)
        let slots = cfg.s.filamentSlots
        var byTool = [Double](repeating: 0, count: slots.count)
        var lastTool: UInt8? = nil
        for layer in layers {
            var prev = layer.start
            for m in layer.moves {
                let p = Vec3(m.x, m.y, m.z)
                let len = Double(simd_length(p - prev))
                let k = Int(m.feature.rawValue)
                per[k].time += Double(m.duration)
                per[k].pathLength += len
                switch m.feature {
                case .travel:
                    st.travelDistance += len
                case .retract:
                    st.retractionCount += 1
                case .unretract:
                    break
                default:
                    per[k].filamentLength += Double(m.e)
                    st.filamentLength += Double(m.e)
                    byTool[Swift.min(Int(m.tool), slots.count - 1)] += Double(m.e)
                    lo = simd_min(lo, simd_min(Vec2(Double(prev.x), Double(prev.y)), Vec2(Double(p.x), Double(p.y))))
                    hi = simd_max(hi, simd_max(Vec2(Double(prev.x), Double(prev.y)), Vec2(Double(p.x), Double(p.y))))
                }
                st.totalTime += Double(m.duration)
                if let lt = lastTool, lt != m.tool { st.toolChangeCount += 1 }
                lastTool = m.tool
                prev = p
            }
            st.maxZ = Swift.max(st.maxZ, Double(layer.z))
        }
        for f in FeatureType.allCases {
            let s = per[Int(f.rawValue)]
            if s.time > 0 || s.pathLength > 0 { st.perFeature[f] = s }
        }
        st.layerCount = layers.count
        st.filamentLengthByTool = byTool
        st.filamentVolume = 0
        st.filamentWeight = 0
        st.cost = 0
        for (t, f) in slots.enumerated() {
            let r = f.diameter / 2
            let volume = byTool[t] * .pi * r * r
            let weight = volume / 1000 * f.density
            st.filamentVolume += volume
            st.filamentWeight += weight
            st.filamentWeightByTool.append(weight)
            st.cost += weight / 1000 * f.costPerKg
        }
        if lo.x.isFinite {
            st.printMin = lo
            st.printMax = hi
        }
        // The printer's start and end G-code move the head too (purge line, lift, park): time them as written.
        let custom = GCodeEmitter.customGCodeTime(layers: layers, stats: st, cfg: cfg)
        st.startGCodeTime = custom.start
        st.endGCodeTime = custom.end
        st.totalTime += custom.start + custom.end
        return st
    }
}


/// Spatial hash over path end points for fast greedy nearest-neighbour ordering.
struct NearestIndex {
    private var cell = 1.0
    private var origin = Vec2(0, 0)
    private var nx = 1, ny = 1
    private var cells: [[Int32]] = []
    private var pts: [Vec2] = []
    private var owner: [Int32] = []
    private var tag: [UInt8] = []
    private var alive: [Bool]
    private(set) var remaining: Int

    /// - Parameter points: (position, path index, tag) — tag 0 = path start, 1 = path end, 2 = some vertex of a loop.
    init(points: [(Vec2, Int, UInt8)], pathCount: Int) {
        alive = [Bool](repeating: true, count: pathCount)
        remaining = pathCount
        guard !points.isEmpty else { return }
        var lo = Vec2(.infinity, .infinity), hi = Vec2(-.infinity, -.infinity)
        for (p, _, _) in points {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        let size = hi - lo
        let side = Swift.max(1.0, Double(points.count).squareRoot())
        cell = Swift.max(0.25, Swift.max(size.x, size.y) / side)
        origin = lo
        nx = Swift.max(1, Int(size.x / cell) + 1)
        ny = Swift.max(1, Int(size.y / cell) + 1)
        cells = [[Int32]](repeating: [], count: nx * ny)
        pts.reserveCapacity(points.count)
        for (i, (p, o, t)) in points.enumerated() {
            pts.append(p)
            owner.append(Int32(o))
            tag.append(t)
            let cx = Swift.min(nx - 1, Swift.max(0, Int((p.x - origin.x) / cell)))
            let cy = Swift.min(ny - 1, Swift.max(0, Int((p.y - origin.y) / cell)))
            cells[cy * nx + cx].append(Int32(i))
        }
    }

    /// Removes and returns the path with the closest registered point.
    mutating func popNearest(to p: Vec2) -> (path: Int, tag: UInt8)? {
        guard remaining > 0, !pts.isEmpty else { return nil }
        let cx = Swift.min(nx - 1, Swift.max(0, Int((p.x - origin.x) / cell)))
        let cy = Swift.min(ny - 1, Swift.max(0, Int((p.y - origin.y) / cell)))
        var best = -1
        var bestD = Double.infinity
        let maxRing = Swift.max(nx, ny)
        var r = 0
        while r <= maxRing {
            let x0 = cx - r, x1 = cx + r, y0 = cy - r, y1 = cy + r
            var y = Swift.max(0, y0)
            while y <= Swift.min(ny - 1, y1) {
                let edgeRow = y == y0 || y == y1
                var x = Swift.max(0, x0)
                let xEnd = Swift.min(nx - 1, x1)
                while x <= xEnd {
                    if edgeRow || x == x0 || x == x1 {
                        for i32 in cells[y * nx + x] {
                            let i = Int(i32)
                            if !alive[Int(owner[i])] { continue }
                            let d = dist2(p, pts[i])
                            if d < bestD {
                                bestD = d
                                best = i
                            }
                        }
                        x += 1
                    } else {
                        // interior of the ring was visited already: jump to the right edge
                        x = x1 > x ? x1 : x + 1
                    }
                }
                y += 1
            }
            if best >= 0 {
                let reach = Double(r) * cell
                if bestD <= reach * reach { break }
            }
            r += 1
        }
        guard best >= 0 else { return nil }
        let o = Int(owner[best])
        alive[o] = false
        remaining -= 1
        return (o, tag[best])
    }
}
