import Foundation
import SliceKit

/// Error surfaced to the model as an `isError` tool result.
struct ToolError: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Lets JSON dictionaries cross `Sendable` boundaries (they are only ever read after creation).
struct JSONBox: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}

enum JSON {
    static func isBool(_ v: Any) -> Bool {
        guard let n = v as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    /// Numeric value of a JSON number or numeric string (booleans are not numbers).
    static func number(_ v: Any?) -> Double? {
        guard let v else { return nil }
        if isBool(v) { return nil }
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    static func bool(_ v: Any?) -> Bool? {
        guard let v else { return nil }
        if isBool(v) { return (v as? NSNumber)?.boolValue }
        if let n = v as? NSNumber {
            if n.doubleValue == 1 { return true }
            if n.doubleValue == 0 { return false }
            return nil
        }
        if let s = v as? String {
            switch s.lowercased().trimmingCharacters(in: .whitespaces) {
            case "true", "yes", "on", "1": return true
            case "false", "no", "off", "0": return false
            default: return nil
            }
        }
        return nil
    }

    static func data(_ object: Any, pretty: Bool = false) -> Data {
        Data(string(object, pretty: pretty).utf8)
    }

    /// Serialises with sorted keys and shortest round-trip numbers (JSONSerialization would print
    /// 9.9 as 9.9000000000000004).
    static func string(_ object: Any, pretty: Bool = false) -> String {
        var out = ""
        write(object, into: &out, indent: pretty ? 0 : nil)
        return out
    }

    private static func write(_ value: Any, into out: inout String, indent: Int?) {
        func newline(_ level: Int) {
            guard indent != nil else { return }
            out += "\n" + String(repeating: "  ", count: level)
        }
        switch value {
        case is NSNull:
            out += "null"
        case let s as String:
            writeString(s, into: &out)
        case let dict as [String: Any]:
            if dict.isEmpty { out += "{}"; return }
            out += "{"
            let level = (indent ?? 0) + 1
            var first = true
            for key in dict.keys.sorted() {
                if !first { out += "," }
                first = false
                newline(level)
                writeString(key, into: &out)
                out += indent == nil ? ":" : ": "
                write(dict[key]!, into: &out, indent: indent.map { _ in level })
            }
            newline(level - 1)
            out += "}"
        case let array as [Any]:
            if array.isEmpty { out += "[]"; return }
            out += "["
            let level = (indent ?? 0) + 1
            // Short numeric arrays stay on one line even when pretty-printing.
            let compact = indent == nil || (array.count <= 4 && array.allSatisfy { $0 is NSNumber })
            for (i, item) in array.enumerated() {
                if i > 0 { out += compact && indent != nil ? ", " : "," }
                if !compact { newline(level) }
                write(item, into: &out, indent: compact ? nil : level)
            }
            if !compact { newline(level - 1) }
            out += "]"
        case let n as NSNumber:
            if isBool(n) {
                out += n.boolValue ? "true" : "false"
            } else if CFNumberIsFloatType(n) {
                let d = n.doubleValue
                if !d.isFinite {
                    out += "null"
                } else if d == d.rounded(), abs(d) < 1e15 {
                    out += String(Int64(d))
                } else {
                    out += "\(d)"
                }
            } else {
                out += n.stringValue
            }
        default:
            // Optionals smuggled into `Any` — unwrap or emit null; anything else is described as text.
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .optional {
                if let child = mirror.children.first {
                    write(child.value, into: &out, indent: indent)
                } else {
                    out += "null"
                }
            } else {
                writeString(String(describing: value), into: &out)
            }
        }
    }

    private static func writeString(_ s: String, into out: inout String) {
        out += "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 {
                    out += String(format: "\\u%04x", u.value)
                } else {
                    out.unicodeScalars.append(u)
                }
            }
        }
        out += "\""
    }

    /// Rounds for compact, stable output.
    static func round(_ v: Double, _ places: Int = 3) -> Double {
        guard v.isFinite else { return 0 }
        let p = pow(10.0, Double(places))
        let r = (v * p).rounded() / p
        return r == 0 ? 0 : r
    }

    static func round(_ v: Float, _ places: Int = 3) -> Double { round(Double(v), places) }

    static func array(_ v: Vec3, _ places: Int = 3) -> [Double] {
        [round(v.x, places), round(v.y, places), round(v.z, places)]
    }
}

/// Typed access to a tool call's `arguments` object.
struct ToolArguments {
    let dict: [String: Any]

    func has(_ key: String) -> Bool {
        guard let v = dict[key] else { return false }
        return !(v is NSNull)
    }

    func string(_ key: String) -> String? {
        guard has(key), let v = dict[key] else { return nil }
        if let s = v as? String { return s }
        if JSON.isBool(v) { return nil }
        if let n = v as? NSNumber {
            return n.doubleValue == n.doubleValue.rounded() ? String(n.int64Value) : String(n.doubleValue)
        }
        return nil
    }

    func requireString(_ key: String) throws -> String {
        guard let s = string(key), !s.isEmpty else { throw ToolError("Missing required string argument '\(key)'.") }
        return s
    }

    func double(_ key: String) throws -> Double? {
        guard has(key) else { return nil }
        guard let n = JSON.number(dict[key]) else { throw ToolError("Argument '\(key)' must be a number.") }
        return n
    }

    func int(_ key: String) throws -> Int? {
        guard let d = try double(key) else { return nil }
        guard d == d.rounded(), abs(d) < 1e12 else { throw ToolError("Argument '\(key)' must be an integer.") }
        return Int(d)
    }

    func bool(_ key: String) throws -> Bool? {
        guard has(key) else { return nil }
        guard let b = JSON.bool(dict[key]) else { throw ToolError("Argument '\(key)' must be true or false.") }
        return b
    }

    /// Array of numbers with one of the allowed lengths.
    func numbers(_ key: String, counts: Set<Int>) throws -> [Double]? {
        guard has(key) else { return nil }
        guard let raw = dict[key] as? [Any] else {
            throw ToolError("Argument '\(key)' must be an array of numbers.")
        }
        let vals = raw.compactMap { JSON.number($0) }
        guard vals.count == raw.count, counts.contains(vals.count), vals.allSatisfy({ $0.isFinite }) else {
            let lens = counts.sorted().map(String.init).joined(separator: " or ")
            throw ToolError("Argument '\(key)' must be an array of \(lens) finite numbers.")
        }
        return vals
    }

    func object(_ key: String) throws -> [String: Any]? {
        guard has(key) else { return nil }
        guard let o = dict[key] as? [String: Any] else { throw ToolError("Argument '\(key)' must be an object.") }
        return o
    }

    func strings(_ key: String) throws -> [String]? {
        guard has(key) else { return nil }
        if let s = dict[key] as? String { return [s] }
        guard let raw = dict[key] as? [Any] else { throw ToolError("Argument '\(key)' must be an array of strings.") }
        let vals = raw.compactMap { $0 as? String }
        guard vals.count == raw.count else { throw ToolError("Argument '\(key)' must be an array of strings.") }
        return vals
    }
}

/// Small JSON Schema builders.
enum Schema {
    static func object(_ properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
    }

    static func string(_ description: String, enum values: [String]? = nil) -> [String: Any] {
        var s: [String: Any] = ["type": "string", "description": description]
        if let values { s["enum"] = values }
        return s
    }

    static func number(_ description: String, min: Double? = nil, max: Double? = nil, default def: Double? = nil) -> [String: Any] {
        var s: [String: Any] = ["type": "number", "description": description]
        if let min { s["minimum"] = min }
        if let max { s["maximum"] = max }
        if let def { s["default"] = def }
        return s
    }

    static func integer(_ description: String, min: Int? = nil, max: Int? = nil, default def: Int? = nil) -> [String: Any] {
        var s: [String: Any] = ["type": "integer", "description": description]
        if let min { s["minimum"] = min }
        if let max { s["maximum"] = max }
        if let def { s["default"] = def }
        return s
    }

    static func bool(_ description: String, default def: Bool? = nil) -> [String: Any] {
        var s: [String: Any] = ["type": "boolean", "description": description]
        if let def { s["default"] = def }
        return s
    }

    static func numberArray(_ description: String, min: Int, max: Int) -> [String: Any] {
        ["type": "array", "description": description, "items": ["type": "number"], "minItems": min, "maxItems": max]
    }

    static func stringArray(_ description: String) -> [String: Any] {
        ["type": "array", "description": description, "items": ["type": "string"]]
    }

    static let objectRef = string(
        "Which object: its UUID (from get_project), its exact name, or its 1-based index in the object list (e.g. \"1\").")
}
