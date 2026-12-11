import AppKit
import SwiftUI
import simd
import SliceKit

// MARK: - Colours

enum HexColor {
    /// sRGB components 0…1 for "#RRGGBB" (the leading # is optional).
    static func components(_ hex: String) -> SIMD3<Float>? {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        return SIMD3(Float((v >> 16) & 0xFF), Float((v >> 8) & 0xFF), Float(v & 0xFF)) / 255
    }

    /// Linear-light RGB for the renderer.
    static func linear(_ hex: String, fallback: SIMD3<Float> = SIMD3(0.18, 0.61, 1.0)) -> SIMD3<Float> {
        let c = components(hex) ?? fallback
        func lin(_ x: Float) -> Float { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        return SIMD3(lin(c.x), lin(c.y), lin(c.z))
    }
}

extension Color {
    init(hex: String, fallback: Color = .accentColor) {
        if let c = HexColor.components(hex) {
            self.init(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z), opacity: 1)
        } else {
            self = fallback
        }
    }

    init(srgb v: SIMD3<Float>) {
        self.init(.sRGB, red: Double(v.x), green: Double(v.y), blue: Double(v.z), opacity: 1)
    }
}

/// Non-template colour dot usable inside menus and pickers (where SF Symbols lose their tint).
func swatchImage(hex: String, diameter: CGFloat = 12) -> NSImage {
    let c = HexColor.components(hex) ?? SIMD3(0.5, 0.5, 0.5)
    let color = NSColor(srgbRed: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1)
    let image = NSImage(size: NSSize(width: diameter, height: diameter), flipped: false) { rect in
        let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 0.75, dy: 0.75))
        color.setFill()
        circle.fill()
        NSColor.black.withAlphaComponent(0.25).setStroke()
        circle.lineWidth = 0.75
        circle.stroke()
        return true
    }
    image.isTemplate = false
    return image
}

// MARK: - Formatting

enum Fmt {
    /// Fixed decimals with trailing zeros trimmed ("0.2", "45", "1.25").
    static func number(_ value: Double, decimals: Int = 3) -> String {
        guard value.isFinite else { return "–" }
        var s = String(format: "%.\(max(0, decimals))f", value)
        if s.contains(".") {
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
        }
        return s == "-0" ? "0" : s
    }

    static func size(_ v: Vec3) -> String {
        "\(number(Double(v.x), decimals: 1)) × \(number(Double(v.y), decimals: 1)) × \(number(Double(v.z), decimals: 1)) mm"
    }

    /// "1h 23m", "12m 4s", "8s"
    static func duration(_ seconds: Double) -> String {
        let s = Int(max(0, seconds).rounded())
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m \(sec)s" }
        return "\(sec)s"
    }

    /// File-name friendly: "1h23m", "12m"
    static func compactDuration(_ seconds: Double) -> String {
        let s = Int(max(0, seconds).rounded())
        let h = s / 3600, m = (s % 3600) / 60
        if h > 0 { return "\(h)h\(m)m" }
        if m > 0 { return "\(m)m" }
        return "\(s)s"
    }

    /// Filament length given in millimetres.
    static func filamentLength(mm: Double) -> String {
        mm >= 1000 ? String(format: "%.2f m", mm / 1000) : String(format: "%.0f mm", mm)
    }

    static func weight(grams: Double) -> String {
        grams >= 1000 ? String(format: "%.2f kg", grams / 1000) : String(format: "%.1f g", grams)
    }

    static func cost(_ value: Double) -> String {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.maximumFractionDigits = 2
        return f.string(from: NSNumber(value: value)) ?? String(format: "%.2f", value)
    }

    /// Decimal places that make sense for a stepper increment.
    static func decimals(forStep step: Double) -> Int {
        if step >= 1 { return 1 }
        if step >= 0.1 { return 2 }
        return 3
    }

    static func sanitizedFileName(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = name.components(separatedBy: bad).joined(separator: "-")
            .replacingOccurrences(of: " ", with: "_")
        return cleaned.isEmpty ? "print" : cleaned
    }
}

// MARK: - Small thread-safe helpers

final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func cancel() {
        lock.lock()
        flag = true
        lock.unlock()
    }
}

/// Lets a hot background callback emit at most once per interval.
final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last: CFAbsoluteTime = 0
    private let interval: CFAbsoluteTime

    init(interval: CFAbsoluteTime = 0.05) {
        self.interval = interval
    }

    func shouldEmit() -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }
        if now - last >= interval {
            last = now
            return true
        }
        return false
    }
}

// MARK: - Window access

/// Reports the hosting NSWindow once the view is installed.
struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in onWindow(view?.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in onWindow(nsView?.window) }
    }
}

// MARK: - Typed sums

/// Evaluates what a person types into a value pill: a number, or a sum with + − × ÷ and brackets.
/// A decimal comma is accepted, and a trailing unit ("12.5 mm", "40%") is ignored.
enum MathExpression {
    static func evaluate(_ source: String) -> Double? {
        var text = source.replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "×", with: "*")
            .replacingOccurrences(of: "÷", with: "/")
            .replacingOccurrences(of: "−", with: "-")
        // Drop a trailing unit: everything after the last digit, bracket or point that is not an operator.
        while let last = text.last, !(last.isNumber || last == ")" || last == ".") { text.removeLast() }
        var parser = Parser(scalars: Array(text.unicodeScalars.filter { !$0.properties.isWhitespace }))
        guard let value = parser.sum(), parser.isAtEnd, value.isFinite else { return nil }
        return value
    }

    private struct Parser {
        let scalars: [Unicode.Scalar]
        var index = 0

        var isAtEnd: Bool { index >= scalars.count }

        private mutating func eat(_ c: Unicode.Scalar) -> Bool {
            guard index < scalars.count, scalars[index] == c else { return false }
            index += 1
            return true
        }

        mutating func sum() -> Double? {
            guard var value = product() else { return nil }
            while true {
                if eat("+") {
                    guard let rhs = product() else { return nil }
                    value += rhs
                } else if eat("-") {
                    guard let rhs = product() else { return nil }
                    value -= rhs
                } else {
                    return value
                }
            }
        }

        private mutating func product() -> Double? {
            guard var value = factor() else { return nil }
            while true {
                if eat("*") {
                    guard let rhs = factor() else { return nil }
                    value *= rhs
                } else if eat("/") {
                    guard let rhs = factor(), rhs != 0 else { return nil }
                    value /= rhs
                } else {
                    return value
                }
            }
        }

        private mutating func factor() -> Double? {
            if eat("-") { return factor().map { -$0 } }
            if eat("+") { return factor() }
            if eat("(") {
                guard let value = sum(), eat(")") else { return nil }
                return value
            }
            let start = index
            while index < scalars.count, ("0"..."9").contains(scalars[index]) || scalars[index] == "." { index += 1 }
            guard index > start else { return nil }
            return Double(String(String.UnicodeScalarView(scalars[start..<index])))
        }
    }
}
