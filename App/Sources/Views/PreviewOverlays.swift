import SwiftUI
import SliceKit
import SliceRender

/// What floats over the viewport in Preview mode: the layer range on the right. The transport bar sits in
/// the viewport's bottom row of docks, and the legend and the print summary live in the ledger.
struct PreviewOverlays: View {
    @EnvironmentObject private var state: AppState
    @ObservedObject var viewport: ViewportController

    var body: some View {
        ZStack {
            if let result = state.sliceResult {
                LayerSliderPanel(result: result)
                    .padding(.trailing, 14)
                    .padding(.top, 14)
                    .padding(.bottom, 14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)

            }
        }
        .opacity(state.isSliceCurrent || state.sliceResult == nil ? 1 : 0.82)
        .transition(.opacity)
    }
}

// MARK: - Toolpath ledger

/// The top of the ledger in Preview mode: what the tool paths are made of, one numbered line per feature.
/// Each line toggles that feature in the 3D view.
struct ToolpathLedger: View {
    @EnvironmentObject private var state: AppState
    let result: SliceResult
    @ObservedObject var viewport: ViewportController
    let maxHeight: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            LedgerHeader(title: "Toolpath Ledger", symbol: "point.topleft.down.to.point.bottomright.curvepath") {
                Picker("Colour by", selection: $state.colorMode) {
                    ForEach(ToolpathColorMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .help("What the colours in the preview stand for")
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 6)

            FittedScrollView(maxHeight: maxHeight) {
                VStack(alignment: .leading, spacing: 0) {
                    if state.colorMode == .feature {
                        featureList
                    } else if state.colorMode == .filament {
                        FilamentLegend(result: result)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 6)
                        Hairline().padding(.leading, 12)
                        travelToggles(startingAt: 1)
                    } else {
                        ScalarLegend(mode: state.colorMode, range: viewport.scalarRange)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 8)
                        Hairline().padding(.leading, 12)
                        travelToggles(startingAt: 1)
                    }
                }
                .padding(.bottom, 8)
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
        let features = presentFeatures
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(features.enumerated()), id: \.element) { index, feature in
                let stats = result.stats.perFeature[feature] ?? FeatureStats()
                FeatureRow(number: index + 1,
                           title: feature.displayName,
                           color: Color(srgb: ToolpathPalette.color(for: feature)),
                           isOn: state.visibleFeatures.contains(feature),
                           detail: Fmt.duration(stats.time),
                           share: stats.time / total,
                           secondary: stats.filamentLength > 0 ? Fmt.filamentLength(mm: stats.filamentLength) : nil) {
                    state.toggleFeature(feature)
                }
            }
            Hairline()
                .padding(.leading, 12)
                .padding(.vertical, 3)
            travelToggles(startingAt: features.count + 1)
        }
    }

    private func travelToggles(startingAt number: Int) -> some View {
        let total = max(result.stats.layerTime, 0.001)
        let travel = result.stats.perFeature[.travel] ?? FeatureStats()
        return VStack(alignment: .leading, spacing: 0) {
            FeatureRow(number: number,
                       title: FeatureType.travel.displayName,
                       color: Color(srgb: ToolpathPalette.color(for: .travel)),
                       isOn: state.visibleFeatures.contains(.travel),
                       detail: Fmt.duration(travel.time),
                       share: travel.time / total,
                       secondary: nil) {
                state.toggleFeature(.travel)
            }
            FeatureRow(number: number + 1,
                       title: "Retractions",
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
    let number: Int
    let title: String
    let color: Color
    let isOn: Bool
    let detail: String
    let share: Double?
    let secondary: String?
    let toggle: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 8) {
                LedgerLineNumber(number: number)
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(isOn ? color : Color.clear)
                    .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(color, lineWidth: 1.5))
                    // A faint ink edge keeps the palest colours (gap fill) visible on the light ledger.
                    .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(Lathe.ink.opacity(0.2), lineWidth: 0.75))
                    .frame(width: 11, height: 11)
                Text(title)
                    .font(Lathe.rowFont)
                    .foregroundStyle(isOn ? Lathe.ink : Lathe.faint)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let share {
                    Text("\(Int((share * 100).rounded()))%")
                        .font(Lathe.captionMono)
                        .monospacedDigit()
                        .foregroundStyle(Lathe.faint)
                }
                Text(detail)
                    .font(Lathe.captionMono)
                    .monospacedDigit()
                    .foregroundStyle(isOn ? Lathe.secondary : Lathe.faint)
                    .frame(minWidth: 54, alignment: .trailing)
            }
            .padding(.horizontal, 10)
            .frame(height: 23)
            .background(Lathe.ink.opacity(isHovering ? 0.04 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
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
            .font(Lathe.captionMono)
            .monospacedDigit()
            .foregroundStyle(Lathe.secondary)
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
                        .font(Lathe.rowFont)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(Fmt.weight(grams: row.grams))
                        .font(Lathe.captionMono)
                        .monospacedDigit()
                        .foregroundStyle(Lathe.faint)
                    Text(Fmt.filamentLength(mm: row.length))
                        .font(Lathe.captionMono)
                        .monospacedDigit()
                        .foregroundStyle(Lathe.secondary)
                        .frame(minWidth: 54, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
            }
            if result.stats.toolChangeCount > 0 {
                HStack {
                    Text("Filament changes")
                        .font(Lathe.rowFont)
                        .foregroundStyle(Lathe.secondary)
                    Spacer()
                    Text("\(result.stats.toolChangeCount)")
                        .font(Lathe.captionMono)
                        .monospacedDigit()
                        .foregroundStyle(Lathe.secondary)
                }
            }
        }
    }
}

// MARK: - Print summary

/// The "Print" tab of the ledger in Preview mode: time, material, cost and anything to check before printing.
struct PrintSummary: View {
    @EnvironmentObject private var state: AppState
    let result: SliceResult
    let isCurrent: Bool

    var body: some View {
        let stats = result.stats
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                LedgerHeader(title: "Print", symbol: "clock") {
                    if !isCurrent {
                        ValuePill(text: "Out of date", tint: Lathe.angular)
                    }
                }
                Text(Fmt.duration(stats.totalTime))
                    .font(.system(size: 24, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Lathe.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .accessibilityLabel("Print time \(Fmt.duration(stats.totalTime))")
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 10)

            // Warnings come first: they are the part of the summary that needs reading.
            if !result.warnings.isEmpty {
                Hairline().padding(.leading, 12)
                VStack(alignment: .leading, spacing: 8) {
                    LedgerHeader(title: result.warnings.count == 1 ? "1 Warning" : "\(result.warnings.count) Warnings",
                                 symbol: "exclamationmark.triangle")
                    ForEach(Array(result.warnings.enumerated()), id: \.offset) { _, warning in
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            Circle()
                                .fill(Lathe.angular)
                                .frame(width: 5, height: 5)
                                .offset(y: -2)
                            Text(warning)
                                .font(.system(size: 11.5))
                                .foregroundStyle(Lathe.ink)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }

            Hairline().padding(.leading, 12)

            VStack(alignment: .leading, spacing: 7) {
                LedgerValueRow(title: "Filament",
                               value: "\(Fmt.filamentLength(mm: stats.filamentLength)) · \(Fmt.weight(grams: stats.filamentWeight))",
                               tint: Lathe.linear)
                FilamentUsageView(stats: stats)
                LedgerValueRow(title: "Cost", value: Fmt.cost(stats.cost), tint: Lathe.angular)
                LedgerValueRow(title: "Layers", value: "\(stats.layerCount)", tint: Lathe.angular)
                LedgerValueRow(title: "Height", value: "\(Fmt.number(stats.maxZ, decimals: 2)) mm", tint: Lathe.linear)
                if stats.startGCodeTime + stats.endGCodeTime > 0.5 {
                    LedgerValueRow(title: "Start and end sequence",
                                   value: Fmt.duration(stats.startGCodeTime + stats.endGCodeTime))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Hairline().padding(.leading, 12)

            HStack(spacing: 8) {
                Button {
                    state.exportGCode()
                } label: {
                    Label("Export G-code", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(LatheProminentButtonStyle())
                .disabled(!state.canExportGCode)
                .help(state.canExportGCode ? "Export G-code (⌘E)" : "Slice first to export G-code")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Layer slider

private struct LayerSliderPanel: View {
    @EnvironmentObject private var state: AppState
    let result: SliceResult

    var body: some View {
        let top = max(0, result.layers.count - 1)
        GlassPanel(cornerRadius: Lathe.dockRadius, padding: 8) {
            VStack(spacing: 6) {
                readout(index: min(state.layerHigh, top))
                stepButton(symbol: "chevron.up", label: "Next layer", help: "Next layer (↑)") {
                    state.stepTopLayer(by: 1)
                }

                VerticalRangeSlider(low: $state.layerLow, high: $state.layerHigh, maxIndex: top)
                    .frame(maxHeight: .infinity)

                stepButton(symbol: "chevron.down", label: "Previous layer", help: "Previous layer (↓)") {
                    state.stepTopLayer(by: -1)
                }
                readout(index: min(state.layerLow, top))
            }
            .frame(width: 54)
        }
        .frame(maxHeight: .infinity)
        .padding(.bottom, 52)
    }

    private func stepButton(symbol: String, label: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Lathe.secondary)
                .frame(width: 30, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(label)
    }

    private func readout(index: Int) -> some View {
        let z = result.layers.indices.contains(index) ? result.layers[index].z : 0
        return VStack(spacing: 1) {
            Text("\(index + 1)")
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Lathe.angular)
            Text(Fmt.number(Double(z), decimals: 2))
                .font(.system(size: 10, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Lathe.linear)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Layer \(index + 1) at \(Fmt.number(Double(z), decimals: 2)) millimetres")
    }
}

// MARK: - Transport bar

/// Translucent bar under the print: play, step, scrub through the top layer, see where in the print
/// that is, and export straight from the viewport.
struct TransportBar: View {
    @EnvironmentObject private var state: AppState
    let result: SliceResult

    var body: some View {
        let top = max(0, result.layers.count - 1)
        let index = min(max(0, state.layerHigh), top)
        GlassPanel(cornerRadius: Lathe.dockRadius, padding: 7) {
            HStack(spacing: 6) {
                OverlayIconButton(symbol: state.isPlaying ? "pause.fill" : "play.fill",
                                  label: state.isPlaying ? "Pause (Space)" : "Play the print layer by layer (Space)") {
                    state.togglePlayback()
                }
                OverlayIconButton(symbol: "backward.end.fill", label: "Previous layer (↓)") {
                    state.stepTopLayer(by: -1)
                }
                OverlayIconButton(symbol: "forward.end.fill", label: "Next layer (↑)") {
                    state.stepTopLayer(by: 1)
                }

                Slider(value: $state.topLayerProgress, in: 0...1)
                    .controlSize(.small)
                    .tint(Lathe.linear)
                    .frame(minWidth: 90)
                    .padding(.horizontal, 4)
                    .accessibilityLabel("Progress within the top layer")

                Text("\(clock(elapsed(upTo: index))) / \(clock(elapsed(upTo: top, progress: 1)))")
                    .font(Lathe.captionMono)
                    .monospacedDigit()
                    .foregroundStyle(Lathe.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .help("Time into the print at this point, of the time spent printing layers")

                Rectangle()
                    .fill(Lathe.hairline)
                    .frame(width: 1, height: 18)
                    .padding(.horizontal, 4)

                Button {
                    state.exportGCode()
                } label: {
                    Label("Export G-code", systemImage: "square.and.arrow.up")
                        .lineLimit(1)
                        .fixedSize()
                }
                .buttonStyle(LatheQuietButtonStyle(tint: state.canExportGCode ? Lathe.linear : Lathe.secondary))
                .disabled(!state.canExportGCode)
                .help(state.canExportGCode ? "Export G-code (⌘E)" : "Slice first to export G-code")
            }
        }
    }

    /// Seconds of printing up to a point in layer `index` (by default, where the scrubber is).
    private func elapsed(upTo index: Int, progress: Double? = nil) -> Double {
        guard result.layers.indices.contains(index) else { return 0 }
        var total = 0.0
        for layer in result.layers[..<index] { total += Double(layer.duration) }
        return total + Double(result.layers[index].duration) * min(1, max(0, progress ?? state.topLayerProgress))
    }

    private func clock(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}
