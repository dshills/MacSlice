import Foundation
import simd
import SliceKit

/// Axis-aligned footprint on the bed.
struct Footprint {
    var minX: Float, minY: Float, maxX: Float, maxY: Float

    init(minX: Float, minY: Float, maxX: Float, maxY: Float) {
        self.minX = minX
        self.minY = minY
        self.maxX = maxX
        self.maxY = maxY
    }

    init(centerX: Float, centerY: Float, width: Float, depth: Float) {
        self.init(minX: centerX - width / 2, minY: centerY - depth / 2, maxX: centerX + width / 2, maxY: centerY + depth / 2)
    }

    init(_ b: BoundingBox) {
        self.init(minX: b.min.x, minY: b.min.y, maxX: b.max.x, maxY: b.max.y)
    }

    init(_ r: BedRect) {
        self.init(minX: Float(r.minX), minY: Float(r.minY), maxX: Float(r.maxX), maxY: Float(r.maxY))
    }

    var width: Float { maxX - minX }
    var depth: Float { maxY - minY }
    var centerX: Float { (minX + maxX) / 2 }
    var centerY: Float { (minY + maxY) / 2 }

    /// True when the two footprints are closer than `gap` to each other.
    func conflicts(with o: Footprint, gap: Float) -> Bool {
        minX < o.maxX + gap && maxX > o.minX - gap && minY < o.maxY + gap && maxY > o.minY - gap
    }
}

public enum Arranger {
    /// How far objects are kept from an unprintable area of the bed, as a share of the spacing
    /// between objects: room for a skirt or a small brim.
    static let blockedGapShare: Float = 0.5

    /// Packs objects on the bed (changes only X/Y position). Returns false when not everything fits.
    /// `blocked` are the parts of the bed nothing may be placed on (`PrinterProfile.unprintableRects`);
    /// objects keep half the spacing away from them.
    @discardableResult
    public static func arrange(_ objects: inout [SceneObject], bedWidth: Float, bedDepth: Float, spacing: Float = 6,
                               blocked: [BedRect] = []) -> Bool {
        guard !objects.isEmpty else { return true }
        let blocks = blocked.map { Footprint($0) }
        let blockGap = blocks.isEmpty ? 0 : spacing * blockedGapShare
        let bounds = objects.map { $0.worldBounds() }
        let order = objects.indices
            .filter { !bounds[$0].isEmpty }
            .sorted { a, b in
                let sa = bounds[a].size, sb = bounds[b].size
                let areaA = sa.x * sa.y, areaB = sb.x * sb.y
                return areaA != areaB ? areaA > areaB : a < b
            }
        let centre = SIMD2<Float>(bedWidth / 2, bedDepth / 2)

        func move(_ i: Int, toCentre c: SIMD2<Float>) {
            let b = bounds[i]
            objects[i].position.x += c.x - b.center.x
            objects[i].position.y += c.y - b.center.y
        }

        // Layout A: grow outward from the bed centre (compact, keeps prints in the bed's sweet spot).
        var spotsA: [Int: SIMD2<Float>] = [:]
        var placedA: [Footprint] = []
        for i in order {
            let size = bounds[i].size
            if let spot = findSpot(width: size.x, depth: size.y, near: centre, placed: placedA,
                                   bedWidth: bedWidth, bedDepth: bedDepth, spacing: spacing, constrainToBed: true,
                                   blocked: blocks, blockGap: blockGap) {
                spotsA[i] = spot
                placedA.append(Footprint(centerX: spot.x, centerY: spot.y, width: size.x, depth: size.y))
            }
        }

        // Layout B (only when A leaves something out): row packing, which uses a full bed more efficiently.
        var spots = spotsA
        if spotsA.count < order.count {
            let spotsB = shelfPack(order: order, sizes: bounds.map(\.size), bedWidth: bedWidth, bedDepth: bedDepth, spacing: spacing,
                                   blocked: blocks, blockGap: blockGap)
            if spotsB.count > spotsA.count { spots = spotsB }
        }

        var placed: [Footprint] = []
        var overflow: [Int] = []
        for i in order {
            if let spot = spots[i] {
                move(i, toCentre: spot)
                placed.append(Footprint(centerX: spot.x, centerY: spot.y, width: bounds[i].size.x, depth: bounds[i].size.y))
            } else {
                overflow.append(i)
            }
        }

        // Anything that did not fit is lined up beside the bed so nothing overlaps.
        if !overflow.isEmpty {
            var cursorX = max(bedWidth, placed.map(\.maxX).max() ?? bedWidth) + spacing
            var cursorY: Float = 0
            var columnWidth: Float = 0
            for i in overflow {
                let size = bounds[i].size
                if cursorY > 0 && cursorY + size.y > max(bedDepth, size.y) {
                    cursorX += columnWidth + spacing
                    cursorY = 0
                    columnWidth = 0
                }
                move(i, toCentre: SIMD2(cursorX + size.x / 2, cursorY + size.y / 2))
                cursorY += size.y + spacing
                columnWidth = max(columnWidth, size.x)
            }
        }
        return overflow.isEmpty
    }

    /// Packs footprints in rows from the front-left corner, then centres the group on the bed.
    /// Returns centre positions for the objects that fit. Footprints step over `blocked` areas, and
    /// the group is only centred when that keeps every footprint clear of them.
    static func shelfPack(order: [Int], sizes: [Vec3], bedWidth: Float, bedDepth: Float, spacing: Float,
                          blocked: [Footprint] = [], blockGap: Float = 0) -> [Int: SIMD2<Float>] {
        let tol: Float = 1e-3
        let byDepth = order.sorted { sizes[$0].y != sizes[$1].y ? sizes[$0].y > sizes[$1].y : $0 < $1 }
        var spots: [Int: SIMD2<Float>] = [:]
        var x: Float = 0, y: Float = 0, rowDepth: Float = 0
        var maxX: Float = 0, maxY: Float = 0
        var minX = Float.infinity, minY = Float.infinity
        func block(at x: Float, _ y: Float, _ w: Float, _ d: Float) -> Footprint? {
            let f = Footprint(minX: x, minY: y, maxX: x + w, maxY: y + d)
            return blocked.first { f.conflicts(with: $0, gap: blockGap - tol) }
        }
        for i in byDepth {
            let w = sizes[i].x, d = sizes[i].y
            if w > bedWidth + tol || d > bedDepth + tol { continue }
            var placed = false
            // Try this row, stepping right past blocked areas, then start new rows until it fits.
            // Every pass moves right or back, so the loop ends; the count is a backstop.
            var passes = 0
            while !placed && passes < 1000 {
                passes += 1
                if x > 0 && x + w > bedWidth + tol {
                    x = 0
                    y += rowDepth + spacing
                    rowDepth = 0
                }
                if y + d > bedDepth + tol { break }
                if let b = block(at: x, y, w, d) {
                    if b.maxX + blockGap + w <= bedWidth + tol {
                        x = b.maxX + blockGap
                    } else if rowDepth > 0 {
                        x = 0
                        y += rowDepth + spacing
                        rowDepth = 0
                    } else {
                        // An empty row with no room beside the area: start again behind it.
                        x = 0
                        y = b.maxY + blockGap
                    }
                    continue
                }
                placed = true
            }
            guard placed else { continue }
            spots[i] = SIMD2(x + w / 2, y + d / 2)
            minX = min(minX, x)
            minY = min(minY, y)
            maxX = max(maxX, x + w)
            maxY = max(maxY, y + d)
            x += w + spacing
            rowDepth = max(rowDepth, d)
        }
        // Without blocked areas the group starts at the front-left corner (minX = minY = 0).
        let shift = spots.isEmpty ? SIMD2<Float>(0, 0)
            : SIMD2<Float>((bedWidth - maxX - minX) / 2, (bedDepth - maxY - minY) / 2)
        let centred = spots.mapValues { $0 + shift }
        if !blocked.isEmpty {
            let hits = centred.contains { i, c in
                let f = Footprint(centerX: c.x, centerY: c.y, width: sizes[i].x, depth: sizes[i].y)
                return blocked.contains { f.conflicts(with: $0, gap: blockGap - tol) }
            }
            if hits { return spots }
        }
        return centred
    }

    /// Centre of the free position closest to `near` for a footprint of the given size, or nil when
    /// nothing is free (only possible with `constrainToBed`).
    static func findSpot(width: Float, depth: Float, near: SIMD2<Float>, placed: [Footprint],
                         bedWidth: Float, bedDepth: Float, spacing: Float, constrainToBed: Bool,
                         blocked: [Footprint] = [], blockGap: Float = 0) -> SIMD2<Float>? {
        let tol: Float = 1e-3
        let hw = width / 2, hd = depth / 2
        if constrainToBed && (width > bedWidth + tol || depth > bedDepth + tol) { return nil }

        // Candidate coordinates: the target itself, bed edges, and positions touching placed footprints.
        var xs: [Float] = [near.x], ys: [Float] = [near.y]
        if constrainToBed {
            xs += [hw, bedWidth - hw, bedWidth / 2]
            ys += [hd, bedDepth - hd, bedDepth / 2]
        }
        let align = placed.count <= 48
        for r in placed {
            xs.append(r.minX - spacing - hw)
            xs.append(r.maxX + spacing + hw)
            ys.append(r.minY - spacing - hd)
            ys.append(r.maxY + spacing + hd)
            if align {
                xs.append(r.minX + hw)
                xs.append(r.maxX - hw)
                xs.append(r.centerX)
                ys.append(r.minY + hd)
                ys.append(r.maxY - hd)
                ys.append(r.centerY)
            }
        }
        // Positions just clear of the areas nothing may stand on.
        for r in blocked {
            xs.append(r.minX - blockGap - hw)
            xs.append(r.maxX + blockGap + hw)
            ys.append(r.minY - blockGap - hd)
            ys.append(r.maxY + blockGap + hd)
        }
        if constrainToBed {
            xs = xs.filter { $0 - hw >= -tol && $0 + hw <= bedWidth + tol }
            ys = ys.filter { $0 - hd >= -tol && $0 + hd <= bedDepth + tol }
        }
        let gap = spacing - tol
        let keepOut = blockGap - tol
        var best: SIMD2<Float>? = nil
        var bestDist = Float.greatestFiniteMagnitude
        for x in xs {
            let dx = (x - near.x) * (x - near.x)
            if dx >= bestDist { continue }
            for y in ys {
                let dist = dx + (y - near.y) * (y - near.y)
                if dist >= bestDist { continue }
                let f = Footprint(centerX: x, centerY: y, width: width, depth: depth)
                if placed.contains(where: { f.conflicts(with: $0, gap: gap) }) { continue }
                if blocked.contains(where: { f.conflicts(with: $0, gap: keepOut) }) { continue }
                best = SIMD2(x, y)
                bestDist = dist
            }
        }
        return best
    }
}

public extension ProjectModel {
    /// Adds a mesh as a new object: centres it, rests it on the bed and places it at the bed centre,
    /// or at the nearest free spot when the centre is occupied. Returns the new object's id.
    @discardableResult
    mutating func addMesh(_ mesh: Mesh, name: String? = nil) -> UUID {
        let centred = mesh.centered()
        let label = name ?? (mesh.name.isEmpty ? "Object \(objects.count + 1)" : mesh.name)
        let bedW = Float(settings.printer.bedWidth), bedD = Float(settings.printer.bedDepth)
        var object = SceneObject(name: label, mesh: centred, position: Vec3(bedW / 2, bedD / 2, 0))
        object.dropToBed()
        let size = centred.bounds.size
        let spot = freeSpot(width: size.x, depth: size.y, near: SIMD2(bedW / 2, bedD / 2), excluding: nil)
        object.position.x = spot.x
        object.position.y = spot.y
        objects.append(object)
        return object.id
    }

    /// Duplicates an object next to the original. Returns the copy's id.
    @discardableResult
    mutating func duplicateObject(_ id: UUID) -> UUID? {
        guard let original = object(id) else { return nil }
        var copy = SceneObject(name: ProjectModel.copyName(original.name), mesh: original.mesh,
                               position: original.position, rotation: original.rotation, scale: original.scale,
                               isVisible: original.isVisible, colorHex: original.colorHex)
        copy.role = original.role
        copy.extruder = original.extruder
        copy.overrides = original.overrides
        copy.paint = original.paint
        let b = original.worldBounds()
        let spot = freeSpot(width: b.size.x, depth: b.size.y, near: SIMD2(b.center.x, b.center.y), excluding: nil)
        copy.position.x += spot.x - b.center.x
        copy.position.y += spot.y - b.center.y
        objects.append(copy)
        return copy.id
    }

    mutating func removeObject(_ id: UUID) {
        objects.removeAll { $0.id == id }
    }

    /// Rotates the object onto its best face and drops it to the bed.
    mutating func layFlat(_ id: UUID) {
        guard let i = index(of: id) else { return }
        var object = objects[i]
        let before = object.worldBounds()
        // Analyse the scaled shape so non-uniform scaling picks the face that is really largest.
        let uniform = object.scale.x == object.scale.y && object.scale.y == object.scale.z && object.scale.x > 0
        let shape = uniform ? object.mesh : object.mesh.transformed(by: simd_float4x4(scale: object.scale))
        object.rotation = MeshAnalysis.layFlatRotation(for: shape, current: object.rotation)
        // Keep the footprint centred where it was, resting on the bed.
        let after = object.worldBounds()
        if !before.isEmpty && !after.isEmpty {
            object.position.x += before.center.x - after.center.x
            object.position.y += before.center.y - after.center.y
        }
        object.dropToBed()
        objects[i] = object
    }

    /// Arranges all objects on the current printer's bed.
    @discardableResult
    mutating func arrangeAll(spacing: Float = 6) -> Bool {
        Arranger.arrange(&objects, bedWidth: Float(settings.printer.bedWidth),
                         bedDepth: Float(settings.printer.bedDepth), spacing: spacing,
                         blocked: settings.printer.unprintableRects)
    }

    /// Nearest position to `near` where a footprint fits without touching existing objects:
    /// on the bed when possible, otherwise beside it.
    private func freeSpot(width: Float, depth: Float, near: SIMD2<Float>, excluding: UUID?, spacing: Float = 6) -> SIMD2<Float> {
        let bedW = Float(settings.printer.bedWidth), bedD = Float(settings.printer.bedDepth)
        let placed = objects.filter { $0.id != excluding }
            .map { $0.worldBounds() }
            .filter { !$0.isEmpty }
            .map { Footprint($0) }
        let blocked = settings.printer.unprintableRects.map { Footprint($0) }
        let blockGap = blocked.isEmpty ? 0 : spacing * Arranger.blockedGapShare
        return Arranger.findSpot(width: width, depth: depth, near: near, placed: placed, bedWidth: bedW,
                                 bedDepth: bedD, spacing: spacing, constrainToBed: true,
                                 blocked: blocked, blockGap: blockGap)
            ?? Arranger.findSpot(width: width, depth: depth, near: near, placed: placed, bedWidth: bedW,
                                 bedDepth: bedD, spacing: spacing, constrainToBed: false)
            ?? near
    }

    private static func copyName(_ name: String) -> String {
        name.hasSuffix(" copy") || name.contains(" copy ") ? name : name + " copy"
    }
}
