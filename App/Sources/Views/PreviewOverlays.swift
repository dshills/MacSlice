import SwiftUI
import SliceKit
import SliceRender

/// Everything that floats over the viewport in Preview mode.
struct PreviewOverlays: View {
    @EnvironmentObject private var state: AppState
    @ObservedObject var viewport: ViewportController

    var body: some View {
        ZStack {
            if let result = state.sliceResult {
                HStack(alignment: .top, spacing: 0) {
                    LegendCard(result: result, viewport: viewport)
                        .frame(width: 262)
                    Spacer(minLength: 12)
                    ResultsCard(result: result, isCurrent: state.isSliceCurrent)
                        .frame(width: 222)
                    LayerSliderPanel(result: result)
                        .padding(.leading, 10)
                }
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                MoveScrubber(result: result)
                    .frame(maxWidth: 460)
                    .padding(.bottom, 14)
                    .padding(.horizontal, 220)
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
        .opacity(state.isSliceCurrent || state.sliceResult == nil ? 1 : 0.82)
        .transition(.opacity)
    }
}

// MARK: - Legend

private struct LegendCard: View {
    @EnvironmentObject private var state: AppState
    let result: SliceResult
    @ObservedObject var viewport: ViewportController

    var body: some View {
        GlassPanel {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Colour by")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Colour by", selection: $state.colorMode) {
                        ForEach(ToolpathColorMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }
                Divider()
                if state.colorMode == .feature {
                    featureList
                } else if state.colorMode == .filament {
                    FilamentLegend(result: result)
                    Divider()
                    travelToggles
                } else {
                    ScalarLegend(mode: state.colorMode, range: viewport.scalarRange)
                    Divider()
                    travelToggles
                }
            }
        }
    }

    private var presentFeatures: [FeatureType] {
        // Walls first, helpers (support, skirt, wipe tower) last; travel and retractions have their own rows.
        ToolpathPalette.legendOrder.filter { f in
            (result.stats.perFeature[f]?.pathLength ?? 0) > 0
        }
    }

    private var featureList: some View {
        let total = max(result.stats.layerTime, 0.001)
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(presentFeatures, id: \.self) { feature in
                let stats = result.stats.perFeature[feature] ?? FeatureStats()
                FeatureRow(title: feature.displayName,
                           color: Color(srgb: ToolpathPalette.color(for: feature)),
                           isOn: state.visibleFeatures.contains(feature),
                           detail: Fmt.duration(stats.time),
                           share: stats.time / total,
                           secondary: stats.filamentLength > 0 ? Fmt.filamentLength(mm: stats.filamentLength) : nil) {
                    state.toggleFeature(feature)
                }
            }
            Divider().padding(.vertical, 2)
            travelToggles
        }
    }

    private var travelToggles: some View {
        let total = max(result.stats.layerTime, 0.001)
        let travel = result.stats.perFeature[.travel] ?? FeatureStats()
        return VStack(alignment: .leading, spacing: 3) {
            FeatureRow(title: FeatureType.travel.displayName,
                       color: Color(srgb: ToolpathPalette.color(for: .travel)),
                       isOn: state.visibleFeatures.contains(.travel),
                       detail: Fmt.duration(travel.time),
                       share: travel.time / total,
                       secondary: nil) {
                state.toggleFeature(.travel)
            }
            FeatureRow(title: "Retractions",
                       color: Color(srgb: ToolpathPalette.color(for: .retract)),
                       isOn: state.visibleFeatures.contains(.retract),
                       detail: "\(result.stats.retractionCount)",
                       share: nil,
                       secondary: nil) {
                if state.visibleFeatures.contains(.retract) {
                    state.visibleFeatures.subtract([.retract, .unretract])
                } else {
                    state.visibleFeatures.formUnion([.retract, .unretract])
                }
            }
        }
    }
}

private struct FeatureRow: View {
    let title: String
    let color: Color
    let isOn: Bool
    let detail: String
    let share: Double?
    let secondary: String?
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(isOn ? color : Color.clear)
                    .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(color, lineWidth: 1.5))
                    .frame(width: 12, height: 12)
                Text(title)
                    .font(.callout)
                    .foregroundStyle(isOn ? .primary : .secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let share {
                    Text("\(Int((share * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 48, alignment: .trailing)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel("\(title), \(isOn ? "visible" : "hidden")")
    }

    private var helpText: String {
        var s = isOn ? "Hide \(title.lowercased())" : "Show \(title.lowercased())"
        if let secondary { s += " · \(secondary) of filament" }
        return s
    }
}

private struct ScalarLegend: View {
    let mode: ToolpathColorMode
    let range: ClosedRange<Float>

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LinearGradient(stops: (0...10).map { i in
                let t = Float(i) / 10
                return Gradient.Stop(color: Color(srgb: ToolpathPalette.gradient(t)), location: CGFloat(t))
            }, startPoint: .leading, endPoint: .trailing)
            .frame(height: 10)
            .clipShape(Capsule())
            HStack {
                Text(label(range.lowerBound))
                Spacer()
                Text(label((range.lowerBound + range.upperBound) / 2))
                Spacer()
                Text(label(range.upperBound))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(mode.displayName) from \(label(range.lowerBound)) to \(label(range.upperBound))")
    }

    private func label(_ v: Float) -> String {
        switch mode {
        case .speed: return "\(Fmt.number(Double(v), decimals: 0)) mm/s"
        case .layerHeight, .lineWidth: return "\(Fmt.number(Double(v), decimals: 2)) mm"
        case .fan: return "\(Fmt.number(Double(v), decimals: 0))%"
        case .flow: return "\(Fmt.number(Double(v), decimals: 1)) mm³/s"
        case .feature, .filament: return ""
        }
    }
}

/// Legend for the "Filament" colour mode: one row per filament slot the print uses.
private struct FilamentLegend: View {
    @EnvironmentObject private var state: AppState
    let result: SliceResult

    private struct Row: Identifiable {
        let id: Int
        let name: String
        let color: Color
        let length: Double
        let grams: Double
    }

    private var rows: [Row] {
        // Colours follow the current filament slots, like the 3D view; usage comes from the slice.
        let slots = state.project.settings.filamentSlots
        let lengths = result.stats.filamentLengthByTool
        let weights = result.stats.filamentWeightByTool
        let fallback = ToolpathPalette.defaultToolColors
        let count = max(lengths.count, 1)
        return (0..<count).compactMap { i in
            let length = i < lengths.count ? lengths[i] : result.stats.filamentLength
            guard length > 0 || count == 1 else { return nil }
            let color = i < slots.count ? Color(hex: slots[i].colorHex) : Color(srgb: fallback[i % fallback.count])
            return Row(id: i, name: i < slots.count ? slots[i].name : "Filament \(i + 1)", color: color,
                       length: length, grams: i < weights.count ? weights[i] : result.stats.filamentWeight)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(rows) { row in
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(row.color)
                        .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(.primary.opacity(0.25), lineWidth: 1))
                        .frame(width: 12, height: 12)
                    Text("\(row.id + 1) · \(row.name)")
                        .font(.callout)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(Fmt.weight(grams: row.grams))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Text(Fmt.filamentLength(mm: row.length))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 48, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
            }
            if result.stats.toolChangeCount > 0 {
                HStack {
                    Text("Filament changes")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(result.stats.toolChangeCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Results

private struct ResultsCard: View {
    let result: SliceResult
    let isCurrent: Bool

    var body: some View {
        GlassPanel {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "clock")
                        .foregroundStyle(.secondary)
                    Text(Fmt.duration(result.stats.totalTime))
                        .font(.title2.weight(.semibold).monospacedDigit())
                    Spacer()
                    if !isCurrent {
                        Text("Outdated")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.orange.opacity(0.2), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                Divider()
                statRow("Filament", symbol: "circle.dotted",
                        value: "\(Fmt.filamentLength(mm: result.stats.filamentLength)) · \(Fmt.weight(grams: result.stats.filamentWeight))")
                FilamentUsageView(stats: result.stats)
                statRow("Cost", symbol: "tag", value: Fmt.cost(result.stats.cost))
                statRow("Layers", symbol: "square.3.layers.3d", value: "\(result.stats.layerCount)")
                statRow("Height", symbol: "arrow.up.and.down", value: "\(Fmt.number(result.stats.maxZ, decimals: 2)) mm")
                if !result.warnings.isEmpty {
                    Divider()
                    ForEach(Array(result.warnings.enumerated()), id: \.offset) { _, warning in
                        Label {
                            Text(warning)
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.yellow)
                        }
                    }
                }
            }
        }
    }

    private func statRow(_ title: String, symbol: String, value: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .frame(width: 16)
                .foregroundStyle(.secondary)
            Text(title)
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Text(value)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .font(.callout)
    }
}

// MARK: - Layer slider

private struct LayerSliderPanel: View {
    @EnvironmentObject private var state: AppState
    let result: SliceResult

    var body: some View {
        let top = max(0, result.layers.count - 1)
        GlassPanel(cornerRadius: 14, padding: 8) {
            VStack(spacing: 6) {
                readout(index: min(state.layerHigh, top))
                Button {
                    state.stepTopLayer(by: 1)
                } label: {
                    Image(systemName: "chevron.up")
                }
                .buttonStyle(.borderless)
                .help("Next layer (↑)")
                .accessibilityLabel("Next layer")

                VerticalRangeSlider(low: $state.layerLow, high: $state.layerHigh, maxIndex: top)
                    .frame(maxHeight: .infinity)

                Button {
                    state.stepTopLayer(by: -1)
                } label: {
                    Image(systemName: "chevron.down")
                }
                .buttonStyle(.borderless)
                .help("Previous layer (↓)")
                .accessibilityLabel("Previous layer")
                readout(index: min(state.layerLow, top))
            }
            .frame(width: 58)
        }
        .frame(maxHeight: .infinity)
        .padding(.bottom, 44)
    }

    private func readout(index: Int) -> some View {
        let z = result.layers.indices.contains(index) ? result.layers[index].z : 0
        return VStack(spacing: 0) {
            Text("\(index + 1)")
                .font(.callout.weight(.semibold).monospacedDigit())
            Text("\(Fmt.number(Double(z), decimals: 2)) mm")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Move scrubber

private struct MoveScrubber: View {
    @EnvironmentObject private var state: AppState
    let result: SliceResult

    var body: some View {
        let index = min(max(0, state.layerHigh), max(0, result.layers.count - 1))
        let moves = result.layers.indices.contains(index) ? result.layers[index].moves.count : 0
        GlassPanel(cornerRadius: 12, padding: 8) {
            HStack(spacing: 10) {
                Button {
                    state.togglePlayback()
                } label: {
                    Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 16)
                }
                .buttonStyle(.borderless)
                .help(state.isPlaying ? "Pause (Space)" : "Play the print layer by layer (Space)")
                .accessibilityLabel(state.isPlaying ? "Pause" : "Play")

                Slider(value: $state.topLayerProgress, in: 0...1)
                    .controlSize(.small)
                    .accessibilityLabel("Progress within the top layer")

                Text("\(Int((state.topLayerProgress * Double(moves)).rounded())) / \(moves)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 86, alignment: .trailing)
            }
        }
    }
}
