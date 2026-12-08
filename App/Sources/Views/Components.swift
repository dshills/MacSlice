import SwiftUI

/// Numeric text field that commits on Return or when focus leaves, and steps with ↑/↓.
/// `onCommit` returns false to reject the value (the field then reverts).
struct NumberField: View {
    let value: Double
    var decimals: Int = 2
    var step: Double = 1
    var width: CGFloat? = 64
    var prompt: String = ""
    let onCommit: (Double) -> Bool

    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(prompt, text: $text)
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            .frame(width: width)
            .frame(maxWidth: width == nil ? .infinity : nil)
            .focused($focused)
            .onSubmit { commit() }
            .onChange(of: focused) { _, isFocused in
                if !isFocused { commit() }
            }
            .onChange(of: value) { _, newValue in
                text = Fmt.number(newValue, decimals: decimals)
            }
            .onAppear { text = Fmt.number(value, decimals: decimals) }
            .onKeyPress(.upArrow) {
                nudge(step)
                return .handled
            }
            .onKeyPress(.downArrow) {
                nudge(-step)
                return .handled
            }
    }

    private func parsed() -> Double? {
        let cleaned = text.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)
        guard let v = Double(cleaned), v.isFinite else { return nil }
        return v
    }

    private func commit() {
        guard let v = parsed() else {
            text = Fmt.number(value, decimals: decimals)
            return
        }
        if abs(v - value) < 1e-9 {
            text = Fmt.number(value, decimals: decimals)
            return
        }
        if onCommit(v) {
            text = Fmt.number(v, decimals: decimals)
        } else {
            text = Fmt.number(value, decimals: decimals)
        }
    }

    private func nudge(_ delta: Double) {
        let base = parsed() ?? value
        let scale = pow(10.0, Double(max(decimals, 3)))
        let next = ((base + delta) * scale).rounded() / scale
        if onCommit(next) {
            text = Fmt.number(next, decimals: decimals)
        }
    }
}

/// Floating panel chrome used for every viewport overlay.
struct GlassPanel<Content: View>: View {
    var cornerRadius: CGFloat = 12
    var padding: CGFloat = 10
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.16), radius: 10, y: 3)
    }
}

/// Icon-only button for overlay toolbars.
struct OverlayIconButton: View {
    let symbol: String
    let label: String
    var isOn: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 26, height: 24)
                .foregroundStyle(isOn ? Color.accentColor : Color.primary)
                .background(isOn ? Color.accentColor.opacity(0.16) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Vertical two-thumb slider selecting an inclusive integer range (bottom = 0).
struct VerticalRangeSlider: View {
    @Binding var low: Int
    @Binding var high: Int
    let maxIndex: Int

    private let thumb: CGFloat = 16

    var body: some View {
        GeometryReader { geo in
            let travel = max(1, geo.size.height - thumb)
            let yHigh = y(for: high, travel: travel)
            let yLow = y(for: low, travel: travel)
            ZStack(alignment: .top) {
                Capsule()
                    .fill(.primary.opacity(0.14))
                    .frame(width: 4)
                    .padding(.vertical, thumb / 2)
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: 4, height: max(0, yLow - yHigh))
                    .offset(y: yHigh + thumb / 2)
                thumbView
                    .offset(y: yLow)
                    .zIndex(high >= maxIndex && low == high ? 2 : 0)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("layerSlider")).onChanged { g in
                        low = min(high, value(at: g.location.y, travel: travel))
                    })
                    .accessibilityLabel("First visible layer")
                    .accessibilityValue("\(low + 1)")
                thumbView
                    .offset(y: yHigh)
                    .zIndex(1)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("layerSlider")).onChanged { g in
                        high = max(low, value(at: g.location.y, travel: travel))
                    })
                    .accessibilityLabel("Last visible layer")
                    .accessibilityValue("\(high + 1)")
            }
            .frame(maxWidth: .infinity)
            .coordinateSpace(.named("layerSlider"))
        }
        .frame(width: 24)
    }

    private var thumbView: some View {
        Circle()
            .fill(.white)
            .frame(width: thumb, height: thumb)
            .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
            .overlay(Circle().strokeBorder(.black.opacity(0.12), lineWidth: 0.5))
            .contentShape(Rectangle().inset(by: -6))
    }

    private func y(for value: Int, travel: CGFloat) -> CGFloat {
        guard maxIndex > 0 else { return 0 }
        let t = CGFloat(min(max(value, 0), maxIndex)) / CGFloat(maxIndex)
        return (1 - t) * travel
    }

    private func value(at y: CGFloat, travel: CGFloat) -> Int {
        guard maxIndex > 0 else { return 0 }
        let t = 1 - (y - thumb / 2) / travel
        return min(maxIndex, max(0, Int((t * CGFloat(maxIndex)).rounded())))
    }
}

struct AxisLabel: View {
    let axis: Int

    var body: some View {
        Text(["X", "Y", "Z"][min(max(axis, 0), 2)])
            .font(.caption.weight(.bold))
            .foregroundStyle([Color.red, Color.green, Color.blue][min(max(axis, 0), 2)])
            .frame(width: 10)
    }
}

struct CopyButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
        } label: {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .controlSize(.small)
    }
}
