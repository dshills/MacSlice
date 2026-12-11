import AppKit
import SwiftUI

/// The Lathe design language shared with MacCad: one window, a declarative ledger on the left,
/// a full-bleed viewport on the right, and floating glass pills only where they are needed.
///
/// Every colour adapts to the window's appearance ("Architectural Slate" in dark, "Swiss Drafting Paper" in light).
enum Lathe {
    // MARK: Surfaces

    /// Title bar and chrome.
    static let window = Color.lathe(dark: 0x16191F, light: 0xF6F7F9)
    /// The ledger pane.
    static let ledger = Color.lathe(dark: 0x1B1F27, light: 0xF2F4F7)
    /// Centre of the viewport backdrop.
    static let viewportCentre = Color.lathe(dark: 0x1B2029, light: 0xFAFBFD)
    /// Edge of the viewport backdrop.
    static let viewportEdge = Color.lathe(dark: 0x12151B, light: 0xEEF1F5)
    /// Fill of a floating viewport pill, laid over a blur.
    static let glass = Color.lathe(dark: 0x1C212A, light: 0xFFFFFF, darkAlpha: 0.78, lightAlpha: 0.82)
    /// 1 pt pane and row dividers.
    static let hairline = Color.lathe(dark: 0xFFFFFF, light: 0x0F172A, darkAlpha: 0.08, lightAlpha: 0.09)
    /// A slightly stronger line, for the edge of a floating pill.
    static let pillEdge = Color.lathe(dark: 0xFFFFFF, light: 0x0F172A, darkAlpha: 0.12, lightAlpha: 0.12)

    // MARK: Text

    static let ink = Color.lathe(dark: 0xF1F5F9, light: 0x0F172A)
    /// Section headers, line numbers, units.
    static let secondary = Color.lathe(dark: 0x8B97AA, light: 0x5B677A)
    static let faint = Color.lathe(dark: 0x8B97AA, light: 0x5B677A, darkAlpha: 0.62, lightAlpha: 0.66)

    // MARK: Accents

    /// Linear dimensions, axes, the active tab, selection.
    static let linear = Color.lathe(dark: 0x38BDF8, light: 0x2563EB)
    /// Angles, counts, percentages, speeds and temperatures.
    static let angular = Color.lathe(dark: 0xF59E0B, light: 0xA65305)
    /// Ready, sliced, safe.
    static let safe = Color.lathe(dark: 0x22C55E, light: 0x15803D)
    /// Errors, collisions, removals.
    static let removed = Color.lathe(dark: 0xF43F5E, light: 0xBE123C)
    /// Text drawn on a solid `linear` fill.
    static let onAccent = Color.lathe(dark: 0x08131F, light: 0xFFFFFF)

    // MARK: Typography

    /// Ledger section header: 11 pt semibold, set in capitals with +0.06 em tracking.
    static let sectionFont = Font.system(size: 11, weight: .semibold)
    static let sectionTracking: CGFloat = 0.66
    /// Ledger rows.
    static let rowFont = Font.system(size: 12)
    /// Ledger code lines and row numbers.
    static let monoFont = Font.system(size: 12, design: .monospaced)
    /// Scrubbable pill value.
    static let pillFont = Font.system(size: 11.5, weight: .semibold, design: .monospaced)
    /// Small mono read-outs: status card, viewport captions, transport time.
    static let captionMono = Font.system(size: 11, design: .monospaced)

    /// Corner radius of a value pill.
    static let pillRadius: CGFloat = 6
    /// Corner radius of a floating viewport dock.
    static let dockRadius: CGFloat = 10

    /// Tint for a value with this unit: lengths read cyan, everything else amber.
    static func tint(forUnit unit: String) -> Color {
        switch unit {
        case "mm", "mm²", "mm³", "m": return linear
        default: return angular
        }
    }
}

extension Color {
    static func lathe(dark: UInt32, light: UInt32, darkAlpha: Double = 1, lightAlpha: Double = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                           green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255,
                           alpha: isDark ? darkAlpha : lightAlpha)
        })
    }
}

extension NSColor {
    /// Chrome colour for the window background and title bar.
    static let latheWindow = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0x16 / 255.0, green: 0x19 / 255.0, blue: 0x1F / 255.0, alpha: 1)
            : NSColor(srgbRed: 0xF6 / 255.0, green: 0xF7 / 255.0, blue: 0xF9 / 255.0, alpha: 1)
    }
}

// MARK: - Ledger pieces

/// 1 pt divider between panes and rows.
struct Hairline: View {
    var body: some View {
        Rectangle()
            .fill(Lathe.hairline)
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}

/// Capitalised ledger section header, optionally collapsible, with room for a trailing control.
struct LedgerHeader<Trailing: View>: View {
    let title: String
    var symbol: String?
    /// nil = not collapsible.
    var isCollapsed: Bool?
    var toggle: (() -> Void)?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 6) {
            if let toggle {
                Button(action: toggle) { label }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(title), \(isCollapsed == true ? "collapsed" : "expanded")")
            } else {
                label
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 6)
            trailing()
        }
        .frame(minHeight: 20)
    }

    private var label: some View {
        HStack(spacing: 6) {
            if let isCollapsed {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .rotationEffect(.degrees(isCollapsed ? -90 : 0))
                    .frame(width: 9)
                    .accessibilityHidden(true)
            } else if let symbol {
                // Decoration: left alone, the symbol's own name ("Burst", "Clock") is read out as a heading.
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
                    .accessibilityHidden(true)
            }
            Text(title.uppercased())
                .font(Lathe.sectionFont)
                .tracking(Lathe.sectionTracking)
                .lineLimit(1)
        }
        .foregroundStyle(Lathe.secondary)
        .contentShape(Rectangle())
    }
}

extension LedgerHeader where Trailing == EmptyView {
    init(title: String, symbol: String? = nil, isCollapsed: Bool? = nil, toggle: (() -> Void)? = nil) {
        self.init(title: title, symbol: symbol, isCollapsed: isCollapsed, toggle: toggle, trailing: { EmptyView() })
    }
}

/// Two-digit row number in the ledger's gutter ("01", "02", …).
struct LedgerLineNumber: View {
    let number: Int

    var body: some View {
        Text(String(format: "%02d", number))
            .font(Lathe.monoFont)
            .foregroundStyle(Lathe.faint)
            .frame(width: 20, alignment: .trailing)
            .accessibilityHidden(true)
    }
}

/// Read-only value in the pill shape the scrubbable fields use.
struct ValuePill: View {
    let text: String
    var tint: Color = Lathe.linear

    var body: some View {
        Text(text)
            .font(Lathe.pillFont)
            .monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: Lathe.pillRadius, style: .continuous))
    }
}

/// Label–value line of the ledger: name on the left, mono value on the right.
struct LedgerValueRow: View {
    let title: String
    let value: String
    var tint: Color?

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(Lathe.rowFont)
                .foregroundStyle(Lathe.secondary)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(value)
                .font(Lathe.monoFont)
                .monospacedDigit()
                .foregroundStyle(tint ?? Lathe.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Buttons

/// Solid accent button: the one primary action of a surface (Slice, Import, Export G-code).
struct LatheProminentButtonStyle: ButtonStyle {
    var tint: Color = Lathe.linear
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let large = controlSize == .large
        configuration.label
            .font(.system(size: large ? 13 : 12, weight: .semibold))
            .foregroundStyle(Lathe.onAccent)
            .padding(.horizontal, large ? 14 : 10)
            .frame(height: large ? 30 : 24)
            .background(tint.opacity(configuration.isPressed ? 0.78 : 1),
                        in: RoundedRectangle(cornerRadius: large ? 8 : 6, style: .continuous))
            .opacity(isEnabled ? 1 : 0.38)
            .contentShape(Rectangle())
    }
}

/// Quiet tinted button for ledger actions.
struct LatheQuietButtonStyle: ButtonStyle {
    var tint: Color = Lathe.ink
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(tint.opacity(configuration.isPressed ? 0.18 : 0.08),
                        in: RoundedRectangle(cornerRadius: Lathe.pillRadius, style: .continuous))
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Rectangle())
    }
}

// MARK: - Viewport

/// Small capitalised mono caption pinned to a corner of the viewport ("PLATE · BAMBU LAB A1").
struct ViewportCaption: View {
    let text: String

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .tracking(0.6)
            .foregroundStyle(Lathe.secondary)
            .lineLimit(1)
            .accessibilityHidden(true)
    }
}
