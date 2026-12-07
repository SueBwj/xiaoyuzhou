import Foundation

/// Preserves exact JSON value types (especially distinguishing Bool vs Int,
/// and missing object keys vs explicit JSON `null`).
public enum JSONValue: Sendable, Equatable {
    case object([String: JSONValue])
    case array([JSONValue])
    case string(String)
    case integer(Int)
    case number(Double)
    case bool(Bool)
    case null

    public static func parse(data: Data) throws -> JSONValue {
        let raw = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return try from(raw)
    }

    public static func from(_ raw: Any) throws -> JSONValue {
        if raw is NSNull {
            return .null
        }
        if let str = raw as? String {
            return .string(str)
        }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            let doubleVal = num.doubleValue
            // Preserve exact integers without conflating fractional values.
            if floor(doubleVal) == doubleVal,
               doubleVal >= Double(Int.min),
               doubleVal <= Double(Int.max),
               String(cString: num.objCType) != "d",
               String(cString: num.objCType) != "f"
            {
                return .integer(num.intValue)
            }
            if floor(doubleVal) == doubleVal,
               doubleVal >= Double(Int.min),
               doubleVal <= Double(Int.max)
            {
                return .integer(Int(doubleVal))
            }
            return .number(doubleVal)
        }
        if let dict = raw as? [String: Any] {
            var out: [String: JSONValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = try from(v)
            }
            return .object(out)
        }
        if let arr = raw as? [Any] {
            return .array(try arr.map { try from($0) })
        }
        throw ExporterError.invalidResponseShape(operation: "json_decode")
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let dict) = self { return dict }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let arr) = self { return arr }
        return nil
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .integer(let i):
            return i
        case .number(let d) where floor(d) == d && d >= Double(Int.min) && d <= Double(Int.max):
            return Int(d)
        default:
            return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }
}

/// Extracts a field from a JSON object while distinguishing:
/// - key absent (`missing`)
/// - key present with JSON `null` (`explicitNull`)
/// - key present with expected type (`present`)
public enum FieldReader {
    public static func string(_ key: String, in obj: [String: JSONValue]) -> (value: String?, state: FieldState, valid: Bool) {
        guard let raw = obj[key] else {
            return (nil, .missing, true)
        }
        if case .null = raw {
            return (nil, .explicitNull, true)
        }
        if case .string(let s) = raw {
            return (s, .present, true)
        }
        return (nil, .missing, false)
    }

    public static func nonNegativeInt(_ key: String, in obj: [String: JSONValue]) -> (value: Int?, state: FieldState, valid: Bool) {
        guard let raw = obj[key] else {
            return (nil, .missing, true)
        }
        if case .null = raw {
            return (nil, .explicitNull, true)
        }
        if let i = raw.intValue, i >= 0 {
            return (i, .present, true)
        }
        return (nil, .missing, false)
    }

    public static func boolean(_ key: String, in obj: [String: JSONValue]) -> (value: Bool?, state: FieldState, valid: Bool) {
        guard let raw = obj[key] else {
            return (nil, .missing, true)
        }
        if case .null = raw {
            return (nil, .explicitNull, true)
        }
        if case .bool(let b) = raw {
            return (b, .present, true)
        }
        return (nil, .missing, false)
    }
}
