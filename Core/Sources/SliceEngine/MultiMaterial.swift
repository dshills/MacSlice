import Foundation
import SliceKit

/// Decisions and messages for prints that use more than one filament slot.
enum MultiMaterial {
    /// The filament slot whose bed temperature the print uses.
    ///
    /// A bed cannot follow the nozzle from one filament to the next: it takes minutes to change
    /// temperature, and cooling it under a part lets the part go. So the bed keeps one temperature for
    /// the whole print, and what matters for that is the first layer, where the plastic has to stick.
    /// The print therefore uses the bed temperature of the filament that lays down most of the first
    /// layer (the wipe tower does not count; a tie goes to the slot the print starts with).
    static func bedSlot(layers: [SlicedLayer], settings: PrintSettings) -> Int {
        bedChoice(layers: layers, settings: settings).slot
    }

    /// `bedSlot`, and whether that slot won on first-layer volume rather than by the tie rule.
    private static func bedChoice(layers: [SlicedLayer], settings: PrintSettings) -> (slot: Int, byVolume: Bool) {
        guard let firstLayer = layers.first else { return (0, false) }
        let slots = settings.filamentSlots
        var volume = [Double](repeating: 0, count: Swift.max(1, slots.count))
        let startSlot = Swift.min(Int(firstLayer.moves.first?.tool ?? 0), volume.count - 1)
        for m in firstLayer.moves where m.feature.isExtrusion && m.feature != .wipeTower && m.e > 0 {
            let t = Swift.min(Int(m.tool), volume.count - 1)
            let d = slots.isEmpty ? 1.75 : slots[t].diameter
            volume[t] += Double(m.e) * d * d
        }
        var best = startSlot
        for t in volume.indices where volume[t] > volume[best] * 1.0001 { best = t }
        let others = volume.indices.filter { $0 != best }.map { volume[$0] }.max() ?? 0
        return (best, volume[best] > others * 1.0001)
    }

    /// Things the user should know about a multi-filament print: bed temperatures that disagree, how
    /// much of the print is purge, and how often they will have to swap filament by hand.
    static func warnings(layers: [SlicedLayer], stats: PrintStats, settings: PrintSettings) -> [String] {
        let slots = settings.filamentSlots
        let used = slots.indices.filter { $0 < stats.filamentLengthByTool.count && stats.filamentLengthByTool[$0] > 0 }
        guard used.count > 1 else { return [] }
        var out: [String] = []
        let pr = settings.printer

        if pr.heatedBed {
            let (bed, byVolume) = bedChoice(layers: layers, settings: settings)
            // The higher of first-layer and later temperature is what the filament asks of the bed.
            func wants(_ t: Int) -> Double { Swift.max(slots[t].bedTemp, slots[t].bedTempFirstLayer) }
            let lo = used.map(wants).min() ?? 0, hi = used.map(wants).max() ?? 0
            if hi - lo > 10, bed < slots.count {
                let list = used.map { "\(slots[$0].name) \(Int(wants($0).rounded())) °C" }.joined(separator: ", ")
                let why = byVolume ? "which prints most of the first layer" : "which the print starts with"
                out.append("The filaments in this print want different bed temperatures (\(list)). The bed stays at \(Int(wants(bed).rounded())) °C for the whole print, the temperature for \(slots[bed].name), \(why).")
            }
        }

        let changes = stats.toolChangeCount
        if pr.manualFilamentChange, changes >= 10 {
            let minutes = Int((Double(changes) * ToolPlanner.toolChangeSeconds(pr) / 60).rounded())
            out.append("This print pauses \(changes) times for a manual filament swap, about \(minutes) min of swapping in total. Objects that share layers need a swap on every one of those layers.")
        }
        if let tower = stats.perFeature[.wipeTower], stats.filamentLength > 0, changes > 0,
           tower.filamentLength > 0.5 * stats.filamentLength {
            let share = Int((tower.filamentLength / stats.filamentLength * 100).rounded())
            let timeShare = stats.totalTime > 0 ? Int((tower.time / stats.totalTime * 100).rounded()) : 0
            let volume = pr.manualFilamentChange
                ? Swift.min(settings.process.purgeVolume, settings.process.manualPurgeVolume) : settings.process.purgeVolume
            out.append(String(format: "The wipe tower uses %.1f m of the %.1f m of filament (%d %%) and %d %% of the print time: %d filament changes at %.0f mm³ each. A lower purge volume, or fewer layers that mix filaments, makes it smaller.",
                              tower.filamentLength / 1000, stats.filamentLength / 1000, share, timeShare, changes, volume))
        }
        return out
    }
}
