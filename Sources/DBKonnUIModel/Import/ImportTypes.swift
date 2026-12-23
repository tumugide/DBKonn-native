import DBKonnCore
import Foundation

// MARK: - Text recognisers

/// Recognises dates, timestamps, and numbers in text, without regular
/// expressions so a million-row column stays cheap.
enum ImportText {
    /// An integer literal: optional sign, digits, no leading zero (so `02134`
    /// stays text and keeps its zero).
    static func integer(_ s: String) -> Int64? {
        let bytes = Array(s.utf8)
        var start = 0
        if bytes.first == UInt8(ascii: "-") || bytes.first == UInt8(ascii: "+") { start = 1 }
        guard bytes.count > start, bytes[start...].allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        if bytes.count - start > 1 && bytes[start] == 0x30 { return nil }
        return Int64(s)
    }

    /// A decimal or exponent literal, finite. No leading zeros before another digit.
    static func double(_ s: String) -> Double? {
        let bytes = Array(s.utf8)
        guard !bytes.isEmpty,
            bytes.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || "+-.eE".utf8.contains($0) })
        else { return nil }
        var start = 0
        if bytes[0] == UInt8(ascii: "-") || bytes[0] == UInt8(ascii: "+") { start = 1 }
        if bytes.count > start + 1, bytes[start] == 0x30, bytes[start + 1] >= 0x30, bytes[start + 1] <= 0x39 { return nil }
        guard let d = Double(s), d.isFinite else { return nil }
        return d
    }

    /// Like ``double(_:)`` but accepts leading zeros, as a numeric column does.
    static func looseDouble(_ s: String) -> Double? {
        guard !s.isEmpty, s.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || "+-.eE".utf8.contains($0) }),
            let d = Double(s), d.isFinite
        else { return nil }
        return d
    }

    static func bool(_ s: String) -> Bool? {
        switch s.lowercased() {
        case "true", "t", "yes", "y", "1": true
        case "false", "f", "no", "n", "0": false
        default: nil
        }
    }

    /// `yyyy-MM-dd`.
    static func isDate(_ s: String) -> Bool {
        let b = Array(s.utf8)
        guard b.count == 10, b[4] == UInt8(ascii: "-"), b[7] == UInt8(ascii: "-") else { return false }
        guard let y = number(b, 0, 4), let m = number(b, 5, 2), let d = number(b, 8, 2) else { return false }
        return y >= 1 && (1...12).contains(m) && (1...31).contains(d)
    }

    /// `yyyy-MM-dd[ T]HH:mm[:ss[.fraction]]` with an optional `Z` or offset.
    static func isTimestamp(_ s: String) -> Bool {
        let b = Array(s.utf8)
        guard b.count >= 16, isDate(String(decoding: b[0..<10], as: UTF8.self)),
            b[10] == UInt8(ascii: " ") || b[10] == UInt8(ascii: "T"),
            let h = number(b, 11, 2), b[13] == UInt8(ascii: ":"), let mi = number(b, 14, 2),
            h < 24, mi < 60
        else { return false }
        var i = 16
        if i < b.count, b[i] == UInt8(ascii: ":") {
            guard let sec = number(b, 17, 2), sec < 61 else { return false }
            i = 19
            if i < b.count, b[i] == UInt8(ascii: ".") {
                i += 1
                let digits = i
                while i < b.count, b[i] >= 0x30, b[i] <= 0x39 { i += 1 }
                guard i > digits else { return false }
            }
        }
        if i == b.count { return true }
        if b[i] == UInt8(ascii: "Z"), i + 1 == b.count { return true }
        if b[i] == UInt8(ascii: " ") { i += 1 }
        guard i < b.count, b[i] == UInt8(ascii: "+") || b[i] == UInt8(ascii: "-") else { return false }
        let rest = b[(i + 1)...].filter { $0 != UInt8(ascii: ":") }
        return (rest.count == 2 || rest.count == 4) && rest.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    /// `HH:mm[:ss[.fraction]]`.
    static func isTime(_ s: String) -> Bool {
        let b = Array(s.utf8)
        guard b.count >= 5, let h = number(b, 0, 2), b[2] == UInt8(ascii: ":"), let m = number(b, 3, 2),
            h < 24, m < 60
        else { return false }
        if b.count == 5 { return true }
        guard b[5] == UInt8(ascii: ":"), let sec = number(b, 6, 2), sec < 61 else { return false }
        if b.count == 8 { return true }
        return b[8] == UInt8(ascii: ".") && b.count > 9 && b[9...].allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    static func isUUID(_ s: String) -> Bool {
        let b = Array(s.utf8)
        guard b.count == 36 else { return false }
        for (i, c) in b.enumerated() {
            if [8, 13, 18, 23].contains(i) {
                if c != UInt8(ascii: "-") { return false }
            } else if !(c >= 0x30 && c <= 0x39) && !(c >= 0x61 && c <= 0x66) && !(c >= 0x41 && c <= 0x46) {
                return false
            }
        }
        return true
    }

    /// Hex text, optionally prefixed `0x` or `\x`, as bytes.
    static func hexData(_ s: String) -> Data? {
        var text = Substring(s)
        if text.hasPrefix("0x") || text.hasPrefix("0X") || text.hasPrefix("\\x") { text = text.dropFirst(2) }
        let b = Array(text.utf8)
        guard b.count % 2 == 0 else { return nil }
        var data = Data(capacity: b.count / 2)
        var i = 0
        while i < b.count {
            guard let hi = nibble(b[i]), let lo = nibble(b[i + 1]) else { return nil }
            data.append(UInt8(hi << 4 | lo))
            i += 2
        }
        return data
    }

    private static func nibble(_ c: UInt8) -> Int? {
        switch c {
        case 0x30...0x39: Int(c) - 0x30
        case 0x61...0x66: Int(c) - 0x61 + 10
        case 0x41...0x46: Int(c) - 0x41 + 10
        default: nil
        }
    }

    private static func number(_ b: [UInt8], _ at: Int, _ count: Int) -> Int? {
        guard at + count <= b.count else { return nil }
        var n = 0
        for c in b[at..<at + count] {
            guard c >= 0x30, c <= 0x39 else { return nil }
            n = n * 10 + Int(c) - 0x30
        }
        return n
    }
}

// MARK: - Type inference (for a new table)

/// The type a column's values suggest, before it is mapped to an engine's name.
public enum InferredType: Sendable, Equatable {
    case boolean
    case integer
    case bigint
    case double
    case date
    case timestamp
    case json
    /// Text, with the longest value seen.
    case text(maxLength: Int)
}

/// What the values seen in one column so far are consistent with.
public struct ColumnProfile: Sendable, Equatable {
    public private(set) var nonNull = 0
    public private(set) var hasNull = false
    private var couldBool = true, couldInt = true, couldDouble = true
    private var couldDate = true, couldTimestamp = true, couldJSON = true
    private var fitsInt32 = true
    private var maxLength = 0

    public init() {}

    public mutating func observe(_ value: RowValue) {
        switch value {
        case .null:
            hasNull = true
            return
        case .bool:
            only(bool: true)
            maxLength = max(maxLength, 5)
        case .integer(let n):
            only(int: true)
            if n > Int64(Int32.max) || n < Int64(Int32.min) { fitsInt32 = false }
            maxLength = max(maxLength, String(n).count)
        case .float(let d):
            only(double: true)
            maxLength = max(maxLength, "\(d)".count)
        case .json:
            only(json: true)
        case .binary:
            only()
        case .text(let s):
            observeText(s)
        }
        nonNull += 1
    }

    private mutating func only(bool: Bool = false, int: Bool = false, double: Bool = false, json: Bool = false) {
        couldBool = couldBool && bool
        couldInt = couldInt && int
        couldDouble = couldDouble && (double || int)
        couldDate = false
        couldTimestamp = false
        couldJSON = couldJSON && json
    }

    private mutating func observeText(_ raw: String) {
        let s = raw.trimmingCharacters(in: .whitespaces)
        maxLength = max(maxLength, raw.count)
        if couldBool, !["true", "false"].contains(s.lowercased()) { couldBool = false }
        if couldInt {
            if let n = ImportText.integer(s) {
                if n > Int64(Int32.max) || n < Int64(Int32.min) { fitsInt32 = false }
            } else {
                couldInt = false
            }
        }
        if couldDouble, ImportText.double(s) == nil { couldDouble = false }
        if couldDate, !ImportText.isDate(s) { couldDate = false }
        if couldTimestamp, !(ImportText.isTimestamp(s) || ImportText.isDate(s)) { couldTimestamp = false }
        couldJSON = false
    }

    public var inferred: InferredType {
        guard nonNull > 0 else { return .text(maxLength: 0) }
        if couldBool { return .boolean }
        if couldInt { return fitsInt32 ? .integer : .bigint }
        if couldDouble { return .double }
        if couldDate { return .date }
        if couldTimestamp { return .timestamp }
        if couldJSON { return .json }
        return .text(maxLength: maxLength)
    }
}

/// An engine's names for the types a file's values suggest.
public enum ImportTypeMapper {
    public static func sqlType(_ type: InferredType, engine: DbEngine) -> String {
        switch (type, engine) {
        case (.boolean, .postgres): "boolean"
        case (.boolean, .mysql): "tinyint(1)"
        case (.boolean, .sqlite): "INTEGER"
        case (.boolean, .mssql): "bit"
        case (.integer, .sqlite), (.bigint, .sqlite): "INTEGER"
        case (.integer, .postgres), (.integer, .mysql), (.integer, .mssql): "integer".uppercasedIf(engine != .postgres)
        case (.bigint, _): "bigint".uppercasedIf(engine != .postgres)
        case (.double, .postgres): "double precision"
        case (.double, .mysql): "DOUBLE"
        case (.double, .sqlite): "REAL"
        case (.double, .mssql): "float"
        case (.date, .sqlite): "TEXT"
        case (.date, _): "date".uppercasedIf(engine != .postgres)
        case (.timestamp, .postgres): "timestamp"
        case (.timestamp, .mysql): "DATETIME"
        case (.timestamp, .sqlite): "TEXT"
        case (.timestamp, .mssql): "datetime2"
        case (.json, .postgres): "jsonb"
        case (.json, .mysql): "JSON"
        case (.json, .sqlite): "TEXT"
        case (.json, .mssql): "nvarchar(max)"
        case (.text(let length), .postgres): length > 0 && length <= 255 ? "varchar(255)" : "text"
        case (.text(let length), .mysql):
            length <= 255 ? "VARCHAR(255)" : length <= 16_000 ? "TEXT" : "LONGTEXT"
        case (.text, .sqlite): "TEXT"
        case (.text(let length), .mssql): length > 0 && length <= 255 ? "nvarchar(255)" : "nvarchar(max)"
        }
    }

    /// Types offered when the user edits a new column's type.
    public static func choices(engine: DbEngine) -> [String] {
        switch engine {
        case .postgres:
            ["text", "varchar(255)", "integer", "bigint", "numeric", "double precision", "boolean", "date",
                "timestamp", "timestamptz", "jsonb", "uuid"]
        case .mysql:
            ["VARCHAR(255)", "TEXT", "LONGTEXT", "INT", "BIGINT", "DECIMAL(20,6)", "DOUBLE", "tinyint(1)", "DATE",
                "DATETIME", "JSON"]
        case .sqlite:
            ["TEXT", "INTEGER", "REAL", "NUMERIC", "BLOB"]
        case .mssql:
            ["nvarchar(255)", "nvarchar(max)", "int", "bigint", "decimal(20,6)", "float", "bit", "date",
                "datetime2", "uniqueidentifier"]
        }
    }

    /// A column name safe to create without quoting trouble: lowercase, words
    /// joined by underscores, not starting with a digit, never empty.
    public static func columnName(from source: String, position: Int) -> String {
        var out = ""
        var lastUnderscore = true
        for scalar in source.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(contentsOf: String(scalar).lowercased().unicodeScalars)
                lastUnderscore = false
            } else if !lastUnderscore {
                out.append("_")
                lastUnderscore = true
            }
        }
        while out.hasSuffix("_") { out.removeLast() }
        if out.isEmpty { return "column\(position + 1)" }
        if out.first?.isNumber == true { out = "c_" + out }
        return out
    }
}

private extension String {
    func uppercasedIf(_ condition: Bool) -> String { condition ? uppercased() : self }
}

// MARK: - Target column types (for an existing table)

/// The family a column's declared type belongs to, which decides how a file's
/// text is checked and converted.
public enum ColumnCategory: Sendable, Equatable {
    case integer, decimal, float, boolean, date, time, timestamp, json, uuid, binary, text

    public static func classify(_ column: ColumnInfo) -> ColumnCategory {
        classify(column.fullType ?? column.dataType, short: column.dataType)
    }

    public static func classify(_ type: String, short: String? = nil) -> ColumnCategory {
        let full = type.lowercased()
        let name = (short ?? type).lowercased()
        let word = name.split(whereSeparator: { $0 == " " || $0 == "(" }).first.map(String.init) ?? name
        if full.hasPrefix("tinyint(1)") || word == "bool" || word == "boolean" || word == "bit" { return .boolean }
        switch word {
        case "int", "integer", "bigint", "smallint", "tinyint", "mediumint", "serial", "bigserial", "smallserial",
            "int2", "int4", "int8", "number", "year":
            return .integer
        case "numeric", "decimal", "dec", "money", "smallmoney": return .decimal
        case "real", "float", "float4", "float8", "double", "binary_float", "binary_double": return .float
        case "date": return .date
        case "time", "timetz": return .time
        case "timestamp", "timestamptz", "datetime", "datetime2", "smalldatetime", "datetimeoffset": return .timestamp
        case "json", "jsonb": return .json
        case "uuid", "uniqueidentifier": return .uuid
        case "bytea", "blob", "tinyblob", "mediumblob", "longblob", "binary", "varbinary", "image": return .binary
        default: return .text
        }
    }
}

/// Why one cell cannot be loaded into its column.
public struct ImportCellError: Sendable, Equatable, Error {
    public var column: String
    public var message: String

    public init(column: String, message: String) {
        self.column = column
        self.message = message
    }
}

/// A column a file's cells are loaded into: an existing one, or one about
/// to be created.
public struct ImportTarget: Sendable, Equatable {
    public var name: String
    public var typeName: String
    public var category: ColumnCategory
    public var nullable: Bool
    /// Primary keys and columns with a default may be written as NULL (the
    /// database fills them in).
    public var isOptionalOnInsert: Bool
    public var maxLength: Int64?
    public var enumValues: [String]?

    public init(
        name: String, typeName: String, category: ColumnCategory, nullable: Bool = true,
        isOptionalOnInsert: Bool = false, maxLength: Int64? = nil, enumValues: [String]? = nil
    ) {
        self.name = name
        self.typeName = typeName
        self.category = category
        self.nullable = nullable
        self.isOptionalOnInsert = isOptionalOnInsert
        self.maxLength = maxLength
        self.enumValues = enumValues
    }

    public init(column: ColumnInfo) {
        self.init(
            name: column.name, typeName: column.dataType, category: ColumnCategory.classify(column),
            nullable: column.nullable, isOptionalOnInsert: column.isPrimaryKey || column.defaultValue != nil,
            maxLength: column.maxLength, enumValues: column.enumValues)
    }
}

/// Checks and converts a file's cells to what a column holds.
public enum ImportValueConverter {
    /// `value` as the column wants it, or the reason it cannot be.
    public static func convert(_ value: RowValue, to target: ImportTarget) -> Result<RowValue, ImportCellError> {
        func fail(_ why: String) -> Result<RowValue, ImportCellError> {
            .failure(ImportCellError(column: target.name, message: why))
        }
        if value == .null {
            if !target.nullable && !target.isOptionalOnInsert {
                return fail("NULL, but the column is NOT NULL and has no default")
            }
            return .success(.null)
        }
        let category = target.category
        // Typed values from JSON.
        switch (value, category) {
        case (.integer, .integer), (.integer, .decimal), (.integer, .float), (.float, .decimal), (.float, .float),
            (.bool, .boolean), (.json, .json), (.binary, .binary):
            return .success(value)
        case (.bool(let b), .integer): return .success(.integer(b ? 1 : 0))
        case (.integer(let n), .boolean) where n == 0 || n == 1: return .success(.bool(n == 1))
        case (.float(let d), .integer) where d == d.rounded() && abs(d) < 9e18: return .success(.integer(Int64(d)))
        case (.json(let j), .text): return .success(.text(RowValue.json(j).displayText))
        default: break
        }
        let raw: String
        switch value {
        case .text(let s): raw = s
        case .null, .binary: return fail("a binary value cannot go in a \(target.typeName) column")
        default: raw = value.displayText
        }
        let s = raw.trimmingCharacters(in: .whitespaces)
        switch category {
        case .integer:
            if let n = Int64(s) { return .success(.integer(n)) }
            if !s.contains("e"), !s.contains("E"), let d = ImportText.looseDouble(s), d == d.rounded(), abs(d) < 9e18 {
                return .success(.integer(Int64(d)))
            }
            return fail("“\(clip(raw))” is not a whole number")
        case .decimal:
            guard ImportText.looseDouble(s) != nil else { return fail("“\(clip(raw))” is not a number") }
            // Text keeps every digit of a long decimal.
            return .success(.text(s))
        case .float:
            guard let d = ImportText.looseDouble(s) else { return fail("“\(clip(raw))” is not a number") }
            return .success(.float(d))
        case .boolean:
            guard let b = ImportText.bool(s) else { return fail("“\(clip(raw))” is not true/false, yes/no, or 1/0") }
            return .success(.bool(b))
        case .date:
            guard ImportText.isDate(s) else { return fail("“\(clip(raw))” is not a date (yyyy-mm-dd)") }
            return .success(.text(s))
        case .time:
            guard ImportText.isTime(s) else { return fail("“\(clip(raw))” is not a time (hh:mm:ss)") }
            return .success(.text(s))
        case .timestamp:
            guard ImportText.isTimestamp(s) || ImportText.isDate(s) else {
                return fail("“\(clip(raw))” is not a date and time (yyyy-mm-dd hh:mm:ss)")
            }
            return .success(.text(s))
        case .json:
            guard JSONRecordParser.isValid(s) else { return fail("“\(clip(raw))” is not valid JSON") }
            return .success(.text(s))
        case .uuid:
            guard ImportText.isUUID(s) else { return fail("“\(clip(raw))” is not a UUID") }
            return .success(.text(s))
        case .binary:
            guard let data = ImportText.hexData(s) else { return fail("“\(clip(raw))” is not hex-encoded bytes") }
            return .success(.binary(data))
        case .text:
            if let limit = target.maxLength, limit > 0, Int64(raw.count) > limit {
                return fail("\(raw.count) characters, but the column holds at most \(limit)")
            }
            if let allowed = target.enumValues, !allowed.isEmpty, !allowed.contains(raw) {
                return fail("“\(clip(raw))” is not one of \(allowed.joined(separator: ", "))")
            }
            return .success(value.textValue != nil ? value : .text(raw))
        }
    }

    private static func clip(_ s: String) -> String {
        s.count > 40 ? String(s.prefix(40)) + "…" : s
    }
}
