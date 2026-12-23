import DBKonnCore
import Foundation

/// Splits a stream of JSON text into its top-level objects without parsing
/// them: a JSON array of objects, NDJSON, and concatenated objects all read
/// the same way. Brackets inside strings do not count.
struct JSONObjectSplitter {
    private var depth = 0
    private var inString = false
    private var escaped = false
    private var buffer = String.UnicodeScalarView()
    private var firstToken = true

    /// Feed a chunk; `emit` receives each complete object's text.
    mutating func feed(_ text: String, emit: (String) -> Void) throws {
        for c in text.unicodeScalars {
            if depth == 0 {
                switch c {
                case " ", "\t", "\n", "\r", ",", "\u{FEFF}": continue
                case "[":
                    // Only the outer array of an array-of-objects file.
                    guard firstToken else { throw Self.unexpected(c) }
                    firstToken = false
                    continue
                case "]": continue
                case "{":
                    firstToken = false
                    depth = 1
                    buffer.append(c)
                    continue
                default:
                    throw Self.unexpected(c)
                }
            }
            buffer.append(c)
            if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
            } else {
                switch c {
                case "\"": inString = true
                case "{", "[": depth += 1
                case "}", "]":
                    depth -= 1
                    if depth == 0 {
                        emit(String(buffer))
                        buffer = String.UnicodeScalarView()
                    }
                default: break
                }
            }
        }
    }

    /// Throws if the input ended inside an object.
    func finish() throws {
        if depth != 0 { throw DBKonnError.query("The JSON ends in the middle of an object.") }
    }

    private static func unexpected(_ c: Unicode.Scalar) -> DBKonnError {
        DBKonnError.query(
            "Expected a JSON array of objects (or one object per line), but found \"\(c)\". "
                + "Only objects can be imported as rows.")
    }
}

/// A JSON object read with its keys in file order.
struct JSONRecord {
    var pairs: [(key: String, value: RowValue)]
}

/// A small JSON parser that keeps key order and keeps big integers exact,
/// which `JSONSerialization` does not.
struct JSONRecordParser {
    private let bytes: [UInt8]
    private var i = 0

    init(_ text: String) { bytes = Array(text.utf8) }

    static func parse(_ text: String) throws -> JSONRecord {
        var parser = JSONRecordParser(text)
        return try parser.parseRecord()
    }

    /// Whether `text` is valid JSON of any kind.
    static func isValid(_ text: String) -> Bool {
        var parser = JSONRecordParser(text)
        guard (try? parser.parseValue()) != nil else { return false }
        parser.skipSpace()
        return parser.i == parser.bytes.count
    }

    private mutating func parseRecord() throws -> JSONRecord {
        skipSpace()
        try expect("{")
        var pairs: [(String, RowValue)] = []
        skipSpace()
        if peek == UInt8(ascii: "}") {
            i += 1
            return JSONRecord(pairs: [])
        }
        while true {
            skipSpace()
            let key = try parseString()
            skipSpace()
            try expect(":")
            let value = try parseValue()
            pairs.append((key, Self.cell(value)))
            skipSpace()
            if peek == UInt8(ascii: ",") { i += 1; continue }
            try expect("}")
            return JSONRecord(pairs: pairs)
        }
    }

    /// How a top-level value lands in a cell. Containers become JSON; a
    /// number too big for `Int64` stays text so no digit is lost.
    private static func cell(_ value: ParsedValue) -> RowValue {
        switch value {
        case .json(.null): .null
        case .json(.bool(let b)): .bool(b)
        case .json(.integer(let n)): .integer(n)
        case .json(.double(let d)): .float(d)
        case .json(.string(let s)): .text(s)
        case .json(let other): .json(other)
        case .bigNumber(let literal): .text(literal)
        }
    }

    private enum ParsedValue {
        case json(JSONValue)
        case bigNumber(String)

        var jsonValue: JSONValue {
            switch self {
            case .json(let v): v
            case .bigNumber(let s): Double(s).map(JSONValue.double) ?? .string(s)
            }
        }
    }

    private var peek: UInt8? { i < bytes.count ? bytes[i] : nil }

    private mutating func skipSpace() {
        while let b = peek, b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 }
    }

    private mutating func expect(_ s: String) throws {
        guard peek == s.utf8.first else { throw fail("expected \(s)") }
        i += 1
    }

    private func fail(_ what: String) -> DBKonnError {
        DBKonnError.query("Invalid JSON: \(what) at offset \(i).")
    }

    private mutating func parseValue() throws -> ParsedValue {
        skipSpace()
        guard let b = peek else { throw fail("unexpected end") }
        switch b {
        case UInt8(ascii: "{"):
            i += 1
            var object: [String: JSONValue] = [:]
            skipSpace()
            if peek == UInt8(ascii: "}") { i += 1; return .json(.object(object)) }
            while true {
                skipSpace()
                let key = try parseString()
                skipSpace()
                try expect(":")
                object[key] = try parseValue().jsonValue
                skipSpace()
                if peek == UInt8(ascii: ",") { i += 1; continue }
                try expect("}")
                return .json(.object(object))
            }
        case UInt8(ascii: "["):
            i += 1
            var array: [JSONValue] = []
            skipSpace()
            if peek == UInt8(ascii: "]") { i += 1; return .json(.array(array)) }
            while true {
                array.append(try parseValue().jsonValue)
                skipSpace()
                if peek == UInt8(ascii: ",") { i += 1; continue }
                try expect("]")
                return .json(.array(array))
            }
        case UInt8(ascii: "\""):
            return .json(.string(try parseString()))
        case UInt8(ascii: "t"): try literal("true"); return .json(.bool(true))
        case UInt8(ascii: "f"): try literal("false"); return .json(.bool(false))
        case UInt8(ascii: "n"): try literal("null"); return .json(.null)
        default:
            return try parseNumber()
        }
    }

    private mutating func literal(_ word: String) throws {
        let end = i + word.utf8.count
        guard end <= bytes.count, Array(bytes[i..<end]) == Array(word.utf8) else { throw fail("unexpected token") }
        i = end
    }

    private mutating func parseNumber() throws -> ParsedValue {
        let start = i
        var isInteger = true
        while let b = peek, (b >= 0x30 && b <= 0x39) || b == UInt8(ascii: "-") || b == UInt8(ascii: "+")
            || b == UInt8(ascii: ".") || b == UInt8(ascii: "e") || b == UInt8(ascii: "E")
        {
            if b == UInt8(ascii: ".") || b == UInt8(ascii: "e") || b == UInt8(ascii: "E") { isInteger = false }
            i += 1
        }
        let text = String(decoding: bytes[start..<i], as: UTF8.self)
        guard !text.isEmpty else { throw fail("unexpected character") }
        if isInteger {
            if let n = Int64(text) { return .json(.integer(n)) }
            guard Double(text) != nil else { throw fail("bad number") }
            return .bigNumber(text)
        }
        guard let d = Double(text), d.isFinite else { throw fail("bad number") }
        return .json(.double(d))
    }

    private mutating func parseString() throws -> String {
        try expect("\"")
        var out: [UInt8] = []
        while true {
            guard let b = peek else { throw fail("unterminated string") }
            i += 1
            switch b {
            case UInt8(ascii: "\""):
                return String(decoding: out, as: UTF8.self)
            case UInt8(ascii: "\\"):
                guard let e = peek else { throw fail("unterminated string") }
                i += 1
                switch e {
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "u"):
                    var code = try hex4()
                    if (0xD800..<0xDC00).contains(code), peek == UInt8(ascii: "\\"), i + 1 < bytes.count,
                        bytes[i + 1] == UInt8(ascii: "u")
                    {
                        i += 2
                        let low = try hex4()
                        if (0xDC00..<0xE000).contains(low) {
                            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                        }
                    }
                    out.append(contentsOf: Array(String(Unicode.Scalar(code) ?? "\u{FFFD}").utf8))
                default: out.append(e)  // \" \\ \/
                }
            default:
                out.append(b)
            }
        }
    }

    private mutating func hex4() throws -> UInt32 {
        guard i + 4 <= bytes.count,
            let value = UInt32(String(decoding: bytes[i..<i + 4], as: UTF8.self), radix: 16)
        else { throw fail("bad \\u escape") }
        i += 4
        return value
    }
}
