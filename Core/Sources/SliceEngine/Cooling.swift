import Foundation
import SliceKit

/// Cooling of a layer: how far its moves are slowed so the layer lasts its filament's minimum time,
/// and how hard the fan blows while it prints.
///
/// The behaviour is PrusaSlicer's, so that a filament's cooling values mean here what they mean
/// there. It was established from PrusaSlicer 2.9 G-code (the experiments are named in the tests):
///
/// - **What is measured.** A layer's time is the length of every move over its commanded speed —
///   extrusions, travels, Z moves, retractions (their filament length over the retraction speed) —
///   for everything printed on that layer, whatever object it belongs to. Acceleration is left out.
///   The printer therefore takes a little longer than the figure, never less.
/// - **What is slowed.** Any extrusion except bridges (and the purge tower, which has feedrates of
///   its own): walls inside and out, infill, solid and top surfaces, supports, skirt, gap fill. Travel
///   and retraction never are. The first layer is treated like any other.
/// - **How.** The fastest moves are capped first: one speed limit comes down from the top, like a
///   lid, taking every faster move with it until the layer is long enough. Slow moves — outer walls,
///   usually — are left alone until the lid reaches them. No move is taken below its filament's
///   minimum print speed, and a move already slower than that stays as it is.
/// - **When that is not enough.** With everything on the minimum speed the layer stays short. Nothing
///   is added to wait it out.
/// - **Target.** A slowed layer ends 0.1 % over the minimum, so that rounding feedrates to whole
///   millimetres per minute cannot leave it under.
/// - **Fan.** From the layer's time after slowing: a layer still shorter than the minimum gets the
///   maximum fan; between the minimum and the "more fan below" time the fan goes linearly from the
///   maximum to the normal speed, rounded down; a longer layer gets the normal speed. The fan is off
///   for the first layers, and when a full-fan layer is given, fan and bridge fan grow evenly from the
///   first layer the fan runs on up to that layer. Bridges get the bridge fan when it is the stronger.
enum LayerCooling {
    /// A slowed layer overshoots its minimum time by this factor.
    static let overshoot = 1.001

    /// Whether the cooling slowdown may change the speed of a move of this kind.
    static func mayBeSlowed(_ feature: FeatureType) -> Bool {
        feature.isExtrusion && feature != .bridge && feature != .wipeTower
    }

    /// Path length of each move, mm: the distance the head travels, or for a move of the extruder
    /// alone the filament it feeds or pulls back.
    static func lengths(_ moves: [ToolMove], start: Vec3) -> [Double] {
        var out = [Double](repeating: 0, count: moves.count)
        var prev = start
        for (i, m) in moves.enumerated() {
            let p = Vec3(m.x, m.y, m.z)
            let d = p - prev
            let travelled = Double((d.x * d.x + d.y * d.y + d.z * d.z).squareRoot())
            out[i] = travelled > 1e-6 ? travelled : Double(abs(m.e))
            prev = p
        }
        return out
    }

    /// Seconds the layer takes with every move at its commanded speed and no acceleration.
    static func nominalTime(_ moves: [ToolMove], lengths: [Double]) -> Double {
        var t = 0.0
        for (i, m) in moves.enumerated() where m.feedrate > 0 { t += lengths[i] / Double(m.feedrate) }
        return t
    }

    /// Slows the layer's moves so that it lasts the minimum layer time of the filaments printing it,
    /// and returns the layer's time afterwards (same measure, `idle` included).
    ///
    /// - Parameters:
    ///   - slots: the loaded filaments; a move's `tool` indexes them.
    ///   - idle: seconds the layer spends not moving (filament changes), during which the part cools too.
    ///
    /// With several filaments on a layer each keeps its own minimum time and speed floor. They are
    /// taken in order of rising minimum time: to reach the shortest one, moves of every filament are
    /// slowed; that filament's moves are then settled, and only the others give way for the longer
    /// minimum times.
    @discardableResult
    static func slowDown(_ moves: inout [ToolMove], start: Vec3, slots: [FilamentProfile], idle: Double = 0) -> Double {
        guard !moves.isEmpty, !slots.isEmpty else { return idle }
        let length = lengths(moves, start: start)
        var total = nominalTime(moves, lengths: length) + idle
        func slot(_ m: ToolMove) -> Int { Swift.min(Int(m.tool), slots.count - 1) }
        var onLayer = Set<Int>()
        for m in moves { onLayer.insert(slot(m)) }
        let stages = onLayer.filter { slots[$0].minLayerTime > 0 }
            .sorted { (slots[$0].minLayerTime, $0) < (slots[$1].minLayerTime, $1) }
        var open = Set(stages)
        let floors = slots.map { Swift.max(1, $0.minPrintSpeed) }
        for stage in stages {
            let target = slots[stage].minLayerTime * overshoot
            if total < target {
                // Everything that may still give way, gathered by speed and floor.
                var lengthBySpeed: [SpeedKey: Double] = [:]
                for (i, m) in moves.enumerated() where mayBeSlowed(m.feature) && length[i] > 0 {
                    let s = slot(m)
                    guard open.contains(s), Double(m.feedrate) > floors[s] + 1e-3 else { continue }
                    lengthBySpeed[SpeedKey(speed: m.feedrate, slot: s), default: 0] += length[i]
                }
                let groups = lengthBySpeed.map { SpeedGroup(speed: Double($0.key.speed), floor: floors[$0.key.slot], length: $0.value) }
                if let lid = speedLid(groups, gaining: target - total) {
                    for i in moves.indices where mayBeSlowed(moves[i].feature) && length[i] > 0 {
                        let s = slot(moves[i])
                        guard open.contains(s), Double(moves[i].feedrate) > floors[s] + 1e-3 else { continue }
                        // G-code carries feedrates in whole mm/min: settle on one here, so that the time
                        // reported is the time of the file that is written.
                        let capped = Swift.max((lid * 60).rounded() / 60, floors[s])
                        if capped < Double(moves[i].feedrate) {
                            total += length[i] / capped - length[i] / Double(moves[i].feedrate)
                            moves[i].feedrate = Float(capped)
                        }
                    }
                }
            }
            open.remove(stage)
        }
        return total
    }

    private struct SpeedKey: Hashable {
        var speed: Float
        var slot: Int
    }

    /// Moves that share a speed and a speed floor, and their length together.
    struct SpeedGroup {
        var speed: Double
        var floor: Double
        var length: Double

        /// Seconds gained when no move may go faster than `lid`.
        func gain(under lid: Double) -> Double {
            let to = Swift.max(lid, floor)
            return to < speed ? length / to - length / speed : 0
        }
    }

    /// The speed limit that makes the groups take `seconds` longer together: every group faster than
    /// it comes down to it, or to its own floor when that is higher. When even the floors do not gain
    /// that much the lid is the lowest floor, which puts everything on its floor. Nil when there is
    /// nothing to slow.
    static func speedLid(_ groups: [SpeedGroup], gaining seconds: Double) -> Double? {
        guard seconds > 0, !groups.isEmpty else { return nil }
        var low = Double.infinity, high = 0.0
        for g in groups {
            low = Swift.min(low, g.floor)
            high = Swift.max(high, g.speed)
        }
        guard high > low else { return nil }
        func gain(_ lid: Double) -> Double { groups.reduce(0) { $0 + $1.gain(under: lid) } }
        if gain(low) <= seconds { return low }
        // The gain falls steadily as the lid rises, from more than is needed at `low` to nothing at `high`.
        var a = low, b = high
        for _ in 0..<60 {
            let mid = (a + b) / 2
            if gain(mid) > seconds { a = mid } else { b = mid }
            if b - a < 1e-7 { break }
        }
        return b
    }

    /// Fan percentages for a filament on a layer (0-based) that takes `layerTime` seconds after slowing:
    /// the fan for ordinary moves and the fan for bridges.
    static func fan(_ f: FilamentProfile, layer: Int, layerTime: Double) -> (normal: UInt8, bridge: UInt8) {
        var off = f.disableFanFirstLayers
        // A ramp needs a layer to start from.
        if off <= 0, f.fullFanSpeedLayer > 0 { off = 1 }
        guard layer >= off else { return (0, 0) }
        let normal = clampPercent(f.fanSpeed)
        let most = Swift.max(normal, clampPercent(f.maxFanSpeed))
        var fan = normal
        if f.minLayerTime > 0, most > normal {
            let moreBelow = Swift.max(f.fanBelowLayerTime, f.minLayerTime)
            if layerTime < f.minLayerTime {
                fan = most
            } else if layerTime < moreBelow {
                let t = (layerTime - f.minLayerTime) / (moreBelow - f.minLayerTime)
                fan = (t * normal + (1 - t) * most).rounded(.down)
            }
        }
        var bridge = clampPercent(f.bridgeFanSpeed)
        if layer + 1 < f.fullFanSpeedLayer {
            let share = Double(layer + 1 - off) / Double(f.fullFanSpeedLayer - off)
            fan = (fan * share + 0.5).rounded(.down)
            bridge = (bridge * share + 0.5).rounded(.down)
        }
        return (UInt8(clampPercent(fan)), UInt8(clampPercent(Swift.max(bridge, fan))))
    }

    private static func clampPercent(_ v: Double) -> Double { Swift.max(0, Swift.min(100, v)) }
}
