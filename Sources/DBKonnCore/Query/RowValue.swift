import Foundation

/// A JSON value, used for `JSON` / `JSONB` columns.
///
/// Integers are kept as `Int64` rather than folded into `Double` so a large
/// JSONB numeric literal survives the round trip.
public enum JSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case integer(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

extension JSONValue: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int64.self) {
            self = .integer(i)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else if let o = try? c.decode([String: JSONValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .integer(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

/// A single cell value in a query result.
///
/// The Rust version needed a custom `Serialize` to work around JavaScript's
/// 53-bit integer limit, serialising large `i64`s as strings. Swift has no
/// such limit, so ``integer(_:)`` is a plain `Int64` and ``binary(_:)`` is real
/// `Data`. Truncation for display is a view-layer concern.
public enum RowValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case integer(Int64)
    case float(Double)
    case text(String)
    case json(JSONValue)
    case binary(Data)

    public var isNull: Bool { self == .null }

    /// The string, when this is a text value.
    public var textValue: String? {
        if case .text(let s) = self { return s }
        return nil
    }

    /// The value as an integer, when it is one: integers, booleans as 0/1, and
    /// text that parses as an integer (engines differ in how they return
    /// counts and flags from catalog queries).
    public var integerValue: Int64? {
        switch self {
        case .integer(let i): i
        case .bool(let b): b ? 1 : 0
        case .text(let s): Int64(s)
        default: nil
        }
    }

    /// The value rendered the way the grid and record editor display it.
    public var displayText: String {
        switch self {
        case .null: "NULL"
        case .bool(let b): b ? "true" : "false"
        case .integer(let i): String(i)
        case .float(let f): Self.formatFloat(f)
        case .text(let s): s
        case .json(let j): Self.jsonText(j)
        case .binary(let d): d.hexString
        }
    }

    /// The value as a bound parameter.
    public var bindValue: BindValue {
        switch self {
        case .null: .null
        case .bool(let b): .bool(b)
        case .integer(let i): .integer(i)
        case .float(let f): .double(f)
        case .text(let s): .text(s)
        case .json(let j): .text(Self.jsonText(j))
        case .binary(let d): .blob(d)
        }
    }

    /// The value as it would be typed into a SQL literal by the record editor
    /// when the user picks "insert" for a new row.
    public var sqlLiteralHint: String { displayText }

    static func formatFloat(_ f: Double) -> String {
        // Rust printed 3.5 as "3.5"; Swift's default description already does,
        // but must be normalised so integral floats don't render "1.0e+00".
        if f == f.rounded(), abs(f) < 1e15 {
            return String(format: "%.0f", f)
        }
        return "\(f)"
    }

    /// Compact JSON with sorted keys — byte-identical to what serde_json
    /// produced, and deterministic, which a keyset bound must be.
    static func jsonText(_ j: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(j),
              let s = String(data: data, encoding: .utf8)
        else { return "" }
        return s
    }
}

extension RowValue: CustomStringConvertible {
    public var description: String { displayText }
}

/// A value bound into a parameterised statement.
///
/// Deliberately narrower than ``RowValue``: a bind is always a scalar or a
/// blob, never a structured JSON document, since every engine's wire format
/// carries JSON as text.
public enum BindValue: Sendable, Equatable {
    case null
    /// Kept distinct from `integer`: Postgres rejects `boolean = bigint`, so
    /// each driver maps it to its own form (SQLite and SQL Server bind `1`/`0`).
    case bool(Bool)
    case integer(Int64)
    case double(Double)
    case text(String)
    case blob(Data)
}

extension Data {
    /// Lowercase hex, the canonical rendering for binary cells.
    public var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    /// Hex truncated to `maxBytes`, with an ellipsis marker when elided.
    ///
    /// The Rust app truncated binary cells to a fixed 256-character string *in
    /// the model*. That is now a presentation concern, so the limit lives here
    /// and is applied by the grid and record editor.
    public func hexPreview(maxBytes: Int = 64) -> String {
        guard count > maxBytes else { return hexString }
        return hexString.prefix(maxBytes * 2) + "… (\(count) bytes)"
    }
}
