import SwiftUI

/// Scrubbable value pill, the Lathe way of showing a number.
///
/// Drag sideways to scrub in steps (⌥ for a tenth of a step, ⇧ for five), click to type a value or a short
/// sum such as `(8 + 4) / 2`, and use ↑/↓ while typing to nudge. `onCommit` returns false to reject a value.
struct NumberField: View {
    let value: Double
    var decimals: Int = 2
    var step: Double = 1
    /// nil stretches the pill across the space it is given; any other value keeps it as wide as its text.
    var width: CGFloat? = 64
    var prompt: String = ""
    /// Shown after the number inside the pill ("mm", "%", "°C"); also picks the tint when `tint` is nil.
    var unit: String = ""
    var tint: Color?
    /// Values a scrub may reach. Typed values are checked by `onCommit` alone.
    var bounds: ClosedRange<Double>?
    var label: String = ""
    let onCommit: (Double) -> Bool

    @State private var text = ""
    @State private var isEditing = false
    @State private var scrub: Scrub?
    @State private var isHovering = false
    @State private var editorFrame = CGRect.zero
    @FocusState private var focused: Bool

    /// Points of pointer travel per step.
    private static let detent: CGFloat = 6

    private struct Scrub {
        let start: Double
        var value: Double
        var consumed: CGFloat = 0
        /// Tenths of a step moved so far, so fine, normal and coarse movements reverse exactly.
        var tenths: Double = 0
    }

    private var color: Color { tint ?? Lathe.tint(forUnit: unit) }
    private var isIntegral: Bool { decimals == 0 && step >= 1 }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Lathe.pillRadius, style: .continuous) }

    var body: some View {
        Group {
            if isEditing {
                editor
            } else {
                pill
            }
        }
        .frame(maxWidth: width == nil ? .infinity : nil)
    }

    // MARK: Pill

    private var pill: some View {
        Text(displayText)
            .font(Lathe.pillFont)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .frame(minWidth: 30, maxWidth: width == nil ? .infinity : nil)
            .frame(height: 21)
            .background(color.opacity(scrub != nil ? 0.26 : isHovering ? 0.18 : 0.10), in: shape)
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            // Measured in the window, not the pill: the pill moves as its text and its row change.
            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .onChanged { update(distance: $0.translation.width) }
                .onEnded {
                    update(distance: $0.translation.width)
                    scrub = nil
                    AppState.shared.endInteractiveEdit()
                }
                .exclusively(before: TapGesture().onEnded { beginEditing() }))
            .help(isIntegral ? "Drag to adjust, click to type. Shift makes coarse steps."
                  : "Drag to adjust, click to type. Option makes fine steps and Shift makes coarse steps.")
            .accessibilityElement()
            .accessibilityLabel(label.isEmpty ? "Value" : label)
            .accessibilityValue(displayText)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { beginEditing() }
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: _ = onCommit(clamped(value + step))
                case .decrement: _ = onCommit(clamped(value - step))
                @unknown default: break
                }
            }
    }

    private var displayText: String {
        let number = Fmt.number(value, decimals: shownDecimals(for: value))
        switch unit {
        case "": return number
        case "%", "°": return number + unit
        default: return "\(number) \(unit)"
        }
    }

    /// A fine scrub lands on tenths of a step; show that one extra digit rather than hide it.
    private func shownDecimals(for v: Double) -> Int {
        let d = max(0, decimals)
        func isExact(_ digits: Int) -> Bool {
            let scaled = v * pow(10, Double(digits))
            return abs(scaled - scaled.rounded()) < 1e-6
        }
        return !isExact(d) && isExact(d + 1) ? d + 1 : d
    }

    private func clamped(_ v: Double) -> Double {
        let rounded = (v * 1e6).rounded() / 1e6
        guard let bounds else { return rounded }
        return min(bounds.upperBound, max(bounds.lowerBound, rounded))
    }

    private func update(distance: CGFloat) {
        var current = scrub
        if current == nil {
            current = Scrub(start: value, value: value)
            AppState.shared.beginInteractiveEdit()
        }
        guard var s = current else { return }
        let moves = ((distance - s.consumed) / Self.detent).rounded(.towardZero)
        if moves != 0 {
            s.consumed += moves * Self.detent
            let flags = NSEvent.modifierFlags
            let tenthsPerDetent = !isIntegral && flags.contains(.option) ? 1.0 : flags.contains(.shift) ? 50.0 : 10.0
            s.tenths += Double(moves) * tenthsPerDetent
            let next = clamped(s.start + (s.tenths / 10) * step)
            if next != s.value, onCommit(next) {
                s.value = next
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            }
        }
        scrub = s
    }

    // MARK: Typing

    private var editor: some View {
        TextField(prompt, text: $text)
            .textFieldStyle(.plain)
            .font(Lathe.pillFont)
            .monospacedDigit()
            .multilineTextAlignment(.center)
            .foregroundStyle(Lathe.ink)
            .padding(.horizontal, 6)
            .frame(minWidth: 58, maxWidth: width == nil ? .infinity : 96)
            .frame(height: 21)
            .background(Lathe.window, in: shape)
            .overlay(shape.strokeBorder(color, lineWidth: 1.5))
            .focused($focused)
            .onSubmit { finishEditing(commit: true) }
            .onExitCommand { finishEditing(commit: false) }
            .onChange(of: focused) { _, isFocused in
                if !isFocused, isEditing { finishEditing(commit: true) }
            }
            .onKeyPress(.upArrow) {
                nudge(step)
                return .handled
            }
            .onKeyPress(.downArrow) {
                nudge(-step)
                return .handled
            }
            .onAppear {
                text = Fmt.number(value, decimals: shownDecimals(for: value))
                focused = true
            }
            .background(GeometryReader { geo in
                Color.clear
                    .onAppear { editorFrame = geo.frame(in: .global) }
                    .onChange(of: geo.frame(in: .global)) { _, frame in editorFrame = frame }
            })
            // Clicking anywhere else commits, whether or not the click lands on something focusable.
            .onReceive(NotificationCenter.default.publisher(for: .clickAway)) { note in
                guard let point = note.userInfo?["point"] as? CGPoint, !editorFrame.contains(point) else { return }
                finishEditing(commit: true)
            }
            .help("Enter a value or a sum such as (8 + 4) / 2.")
            .accessibilityLabel(label.isEmpty ? "Value" : label)
    }

    private func beginEditing() {
        text = Fmt.number(value, decimals: shownDecimals(for: value))
        isEditing = true
    }

    private func finishEditing(commit: Bool) {
        guard isEditing else { return }
        if commit, let v = MathExpression.evaluate(text), abs(v - value) >= 1e-9 {
            _ = onCommit(v)
        }
        isEditing = false
    }

    private func nudge(_ delta: Double) {
        let base = MathExpression.evaluate(text) ?? value
        let scale = pow(10.0, Double(max(decimals, 3)))
        let next = ((base + delta) * scale).rounded() / scale
        if onCommit(next) {
            text = Fmt.number(next, decimals: shownDecimals(for: next))
        }
    }
}

/// Floating dock chrome for everything laid over the viewport: a blur under the Lathe glass tint,
/// a hairline edge and a soft shadow.
struct GlassPanel<Content: View>: View {
    var cornerRadius: CGFloat = Lathe.dockRadius
    var padding: CGFloat = 10
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .padding(padding)
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(Lathe.glass)
                }
            }
            .overlay {
                shape.strokeBorder(Lathe.pillEdge, lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.22), radius: 12, y: 4)
    }
}

/// Icon-only button for the viewport docks.
struct OverlayIconButton: View {
    let symbol: String
    let label: String
    var isOn: Bool = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .frame(width: 26, height: 24)
                .foregroundStyle(isOn ? Lathe.linear : Lathe.ink.opacity(isHovering ? 1 : 0.82))
                .background(isOn ? Lathe.linear.opacity(0.16) : Lathe.ink.opacity(isHovering ? 0.08 : 0),
                            in: RoundedRectangle(cornerRadius: Lathe.pillRadius, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Vertical two-thumb slider selecting an inclusive integer range (bottom = 0).
struct VerticalRangeSlider: View {
    @Binding var low: Int
    @Binding var high: Int
    let maxIndex: Int

    private let thumb: CGFloat = 14

    var body: some View {
        GeometryReader { geo in
            let travel = max(1, geo.size.height - thumb)
            let yHigh = y(for: high, travel: travel)
            let yLow = y(for: low, travel: travel)
            ZStack(alignment: .top) {
                Capsule()
                    .fill(Lathe.ink.opacity(0.14))
                    .frame(width: 3)
                    .padding(.vertical, thumb / 2)
                Capsule()
                    .fill(Lathe.linear)
                    .frame(width: 3, height: max(0, yLow - yHigh))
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
        // A ringed node, like the stops of the Lathe constraint rail.
        Circle()
            .fill(Lathe.window)
            .frame(width: thumb, height: thumb)
            .overlay(Circle().strokeBorder(Lathe.linear, lineWidth: 2.5))
            .overlay(Circle().fill(Lathe.linear).frame(width: 4, height: 4))
            .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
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
            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
            .foregroundStyle([Lathe.removed, Lathe.safe, Lathe.linear][min(max(axis, 0), 2)])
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
