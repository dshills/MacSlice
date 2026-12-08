import Foundation
import SliceKit

public enum SettingCategory: String, CaseIterable, Sendable {
    case printer, filament, process

    public var displayName: String {
        switch self {
        case .printer: return "Printer"
        case .filament: return "Filament"
        case .process: return "Process"
        }
    }
}

public struct SettingChoice: Sendable, Hashable {
    public let value: String
    public let label: String
    public init(value: String, label: String) {
        self.value = value
        self.label = label
    }
}

public enum SettingKind: Sendable {
    case number(min: Double, max: Double, step: Double)
    case integer(min: Int, max: Int)
    case toggle
    case choice([SettingChoice])
    case text(multiline: Bool)
}

public enum SettingValue: Equatable, Sendable {
    case number(Double)
    case integer(Int)
    case bool(Bool)
    case string(String)

    /// Builds a value from something `JSONSerialization` produced (NSNumber, Bool, String).
    /// JSON booleans become `.bool`, whole numbers `.integer`, other numbers `.number`.
    public init?(json: Any) {
        if let s = json as? String {
            self = .string(s)
        } else if let n = json as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                self = .bool(n.boolValue)
            } else if let i = Int(exactly: n.doubleValue) {
                self = .integer(i)
            } else {
                self = .number(n.doubleValue)
            }
        } else {
            return nil
        }
    }

    /// A value `JSONSerialization` can encode.
    public var jsonValue: Any {
        switch self {
        case .number(let d): return d
        case .integer(let i): return i
        case .bool(let b): return b
        case .string(let s): return s
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .number(let d): return d
        case .integer(let i): return Double(i)
        default: return nil
        }
    }

    public var intValue: Int? {
        switch self {
        case .integer(let i): return i
        case .number(let d): return Int(exactly: d)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }
}

extension SettingValue: CustomStringConvertible {
    /// Compact human-readable form ("0.2", "3", "true", "gyroid").
    public var description: String {
        switch self {
        case .number(let d):
            if d == d.rounded(), abs(d) < 1e12 { return String(Int(d)) }
            var s = String(format: "%.4f", d)
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
            return s
        case .integer(let i): return String(i)
        case .bool(let b): return b ? "true" : "false"
        case .string(let s): return s
        }
    }
}

/// Describes one editable setting for generic UIs and for the MCP `set_settings` tool.
public struct SettingDescriptor: Identifiable, Sendable {
    /// Dotted key, e.g. "process.layerHeight", "filament.nozzleTemp", "printer.bedWidth".
    public let key: String
    public let label: String
    /// One or two sentences explaining what the setting does and when to change it.
    public let help: String
    /// "mm", "mm/s", "°C", "%", … or "".
    public let unit: String
    public let category: SettingCategory
    /// Section inside the category, e.g. "Quality", "Strength", "Speed", "Support", "Adhesion".
    public let group: String
    public let kind: SettingKind
    /// Hidden unless the user enables advanced settings.
    public let isAdvanced: Bool

    public var id: String { key }

    public init(key: String, label: String, help: String, unit: String, category: SettingCategory,
                group: String, kind: SettingKind, isAdvanced: Bool) {
        self.key = key
        self.label = label
        self.help = help
        self.unit = unit
        self.category = category
        self.group = group
        self.kind = kind
        self.isAdvanced = isAdvanced
    }
}

public enum SettingsError: Error, LocalizedError {
    case unknownKey(String)
    case invalidValue(key: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .unknownKey(let k): return "Unknown setting: \(k)"
        case .invalidValue(let k, let why): return "Invalid value for \(k): \(why)"
        }
    }
}
