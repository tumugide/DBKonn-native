import DBKonnCore
import Foundation
import NIOCore

/// Decodes Postgres binary-format cells into ``RowValue``s.
///
/// PostgresNIO always requests binary results for extended-protocol queries,
/// so every type the grid shows needs a binary decoder. Values render the way
/// `psql` shows them, with two exceptions kept from the Rust app because the
/// record editor round-trips them: `timestamp` always carries six fractional
/// digits, and `timestamptz` is RFC 3339 in UTC.
///
/// Anything unrecognised becomes UTF-8 text when it plausibly is text (enum
/// labels are sent as their label), and raw bytes otherwise — never a silent
/// `NULL`, which is what the Rust driver fell back to for several types.
enum PostgresValueDecoder {
    static func decode(_ bytes: ByteBuffer?, oid: UInt32) -> RowValue {
        guard var buffer = bytes else { return .null }
        return decode(&buffer, oid: oid) ?? fallback(bytes!)
    }

    // MARK: - Scalars

    private static func decode(_ buffer: inout ByteBuffer, oid: UInt32) -> RowValue? {
        switch oid {
        case 16:  // bool
            return buffer.readInteger(as: UInt8.self).map { .bool($0 != 0) }
        case 21:  // int2
            return buffer.readInteger(as: Int16.self).map { .integer(Int64($0)) }
        case 23:  // int4
            return buffer.readInteger(as: Int32.self).map { .integer(Int64($0)) }
        case 20:  // int8
            return buffer.readInteger(as: Int64.self).map { .integer($0) }
        case 26, 28, 29:  // oid, xid, cid — unsigned 32-bit
            return buffer.readInteger(as: UInt32.self).map { .integer(Int64($0)) }
        case 700:  // float4
            return buffer.readInteger(as: UInt32.self).map { .float(Double(Float(bitPattern: $0))) }
        case 701:  // float8
            return buffer.readInteger(as: UInt64.self).map { .float(Double(bitPattern: $0)) }
        case 1700:  // numeric — kept as text: it is arbitrary precision
            return numeric(&buffer).map { .text($0) }
        case 790:  // money: an Int64 count of the smallest currency unit
            return buffer.readInteger(as: Int64.self).map { .text(money($0)) }
        case 25, 1043, 1042, 19, 142, 705:  // text, varchar, bpchar, name, xml, unknown
            return .text(String(decoding: buffer.readableBytesView, as: UTF8.self))
        case 17:  // bytea
            return .binary(Data(buffer.readableBytesView))
        case 114:  // json
            return json(buffer.readString(length: buffer.readableBytes) ?? "")
        case 3802:  // jsonb: a version byte, then the text
            guard buffer.readInteger(as: UInt8.self) == 1 else { return nil }
            return json(buffer.readString(length: buffer.readableBytes) ?? "")
        case 2950:  // uuid
            guard let bytes = buffer.readBytes(length: 16) else { return nil }
            return .text(uuid(bytes))
        case 1082:  // date
            return buffer.readInteger(as: Int32.self).map { .text(date($0)) }
        case 1083:  // time
            return buffer.readInteger(as: Int64.self).map { .text(timeOfDay($0)) }
        case 1266:  // timetz: time, then the zone offset in seconds *west* of UTC
            guard let micros = buffer.readInteger(as: Int64.self),
                  let west = buffer.readInteger(as: Int32.self)
            else { return nil }
            return .text(timeOfDay(micros) + offset(-Int(west), style: .short))
        case 1114:  // timestamp
            return buffer.readInteger(as: Int64.self).map { .text(timestamp($0)) }
        case 1184:  // timestamptz
            return buffer.readInteger(as: Int64.self).map { .text(timestamptz($0)) }
        case 1186:  // interval
            guard let micros = buffer.readInteger(as: Int64.self),
                  let days = buffer.readInteger(as: Int32.self),
                  let months = buffer.readInteger(as: Int32.self)
            else { return nil }
            return .text(interval(micros: micros, days: days, months: months))
        case 869, 650:  // inet, cidr
            return inet(&buffer, isCIDR: oid == 650).map { .text($0) }
        case 829, 774:  // macaddr, macaddr8
            return .text(buffer.readableBytesView.map { hex2($0) }.joined(separator: ":"))
        case 1560, 1562:  // bit, varbit
            return bitString(&buffer).map { .text($0) }
        case 18:  // "char": a single byte
            return buffer.readInteger(as: UInt8.self).map { .text(String(UnicodeScalar($0))) }
        case 3904, 3906, 3908, 3910, 3912, 3926:  // built-in ranges
            return range(&buffer, oid: oid).map { .text($0) }
        default:
            if let elementOID = arrayElementOID[oid] {
                return array(&buffer, elementOID: elementOID)
            }
            // Arrays of types this table does not list — including arrays of
            // enums and other user-defined types — still carry a standard
            // header naming their element type.
            return array(&buffer, elementOID: nil)
                ?? textLike(buffer)
        }
    }

    /// Text types, and any user-defined type (enum labels arrive as text).
    private static func textLike(_ buffer: ByteBuffer) -> RowValue? {
        guard let text = String(bytes: buffer.readableBytesView, encoding: .utf8),
              !text.unicodeScalars.contains(where: { $0.value < 0x20 && $0 != "\n" && $0 != "\t" && $0 != "\r" })
        else { return nil }
        return .text(text)
    }

    private static func fallback(_ buffer: ByteBuffer) -> RowValue {
        textLike(buffer) ?? .binary(Data(buffer.readableBytesView))
    }

    private static func json(_ text: String) -> RowValue {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else {
            return .text(text)
        }
        return .json(value)
    }

    // MARK: - Arrays

    /// Array element OIDs for the common array types.
    private static let arrayElementOID: [UInt32: UInt32] = [
        1000: 16, 1005: 21, 1007: 23, 1016: 20, 1028: 26, 1021: 700, 1022: 701,
        1231: 1700, 791: 790, 1009: 25, 1015: 1043, 1014: 1042, 1003: 19, 1002: 18,
        199: 114, 3807: 3802, 2951: 2950, 1182: 1082, 1183: 1083, 1270: 1266,
        1115: 1114, 1185: 1184, 1187: 1186, 1041: 869, 651: 650, 1040: 829,
        1561: 1560, 1563: 1562, 1001: 17, 143: 142,
    ]

    /// The binary array format: dimensions, a has-nulls flag, the element OID,
    /// each dimension's length and lower bound, then length-prefixed elements.
    /// Multi-dimensional arrays nest.
    private static func array(_ buffer: inout ByteBuffer, elementOID expected: UInt32?) -> RowValue? {
        let start = buffer.readerIndex
        guard let dimensions = buffer.readInteger(as: Int32.self), (0...6).contains(dimensions),
              let flags = buffer.readInteger(as: Int32.self), flags == 0 || flags == 1,
              let elementOID = buffer.readInteger(as: UInt32.self),
              expected == nil || expected == elementOID
        else {
            buffer.moveReaderIndex(to: start)
            return nil
        }
        var lengths: [Int] = []
        for _ in 0..<dimensions {
            guard let length = buffer.readInteger(as: Int32.self), length >= 0,
                  buffer.readInteger(as: Int32.self) != nil  // lower bound
            else {
                buffer.moveReaderIndex(to: start)
                return nil
            }
            lengths.append(Int(length))
        }
        guard !lengths.isEmpty else { return .json(.array([])) }

        var elements: [JSONValue] = []
        for _ in 0..<lengths.reduce(1, *) {
            guard let length = buffer.readInteger(as: Int32.self) else {
                buffer.moveReaderIndex(to: start)
                return nil
            }
            if length < 0 {
                elements.append(.null)
                continue
            }
            guard var slice = buffer.readSlice(length: Int(length)) else {
                buffer.moveReaderIndex(to: start)
                return nil
            }
            let value = decode(&slice, oid: elementOID) ?? fallback(slice)
            elements.append(jsonValue(value))
        }
        guard buffer.readableBytes == 0 else {
            buffer.moveReaderIndex(to: start)
            return nil
        }
        return .json(nest(elements, lengths[...]))
    }

    private static func nest(_ flat: [JSONValue], _ lengths: ArraySlice<Int>) -> JSONValue {
        guard lengths.count > 1 else { return .array(flat) }
        let inner = lengths.dropFirst().reduce(1, *)
        return .array(stride(from: 0, to: flat.count, by: max(inner, 1)).map {
            nest(Array(flat[$0..<min($0 + inner, flat.count)]), lengths.dropFirst())
        })
    }

    private static func jsonValue(_ value: RowValue) -> JSONValue {
        switch value {
        case .null: .null
        case .bool(let b): .bool(b)
        case .integer(let i): .integer(i)
        case .float(let f): .double(f)
        case .text(let s): .string(s)
        case .json(let j): j
        case .binary(let d): .string("\\x" + d.hexString)
        }
    }

    // MARK: - Numbers

    /// Binary numeric: digit count, weight, sign, display scale, then base-10000
    /// digits.
    private static func numeric(_ buffer: inout ByteBuffer) -> String? {
        guard let count = buffer.readInteger(as: Int16.self),
              let weight = buffer.readInteger(as: Int16.self),
              let sign = buffer.readInteger(as: UInt16.self),
              let scale = buffer.readInteger(as: Int16.self)
        else { return nil }
        switch sign {
        case 0xC000: return "NaN"
        case 0xD000: return "Infinity"
        case 0xF000: return "-Infinity"
        default: break
        }
        var digits: [Int16] = []
        for _ in 0..<count {
            guard let d = buffer.readInteger(as: Int16.self) else { return nil }
            digits.append(d)
        }

        // Integer part: groups at weights `weight` down to 0.
        var integer = ""
        if weight < 0 {
            integer = "0"
        } else {
            for w in 0...Int(weight) {
                let group = w < digits.count ? Int(digits[w]) : 0
                integer += w == 0 ? String(group) : String(format: "%04d", group)
            }
        }
        // Fractional part: groups after the integer ones, trimmed to scale.
        var fraction = ""
        if scale > 0 {
            var position = Int(weight) + 1
            // Leading zero groups when weight < -1.
            while position < 0 {
                fraction += "0000"
                position += 1
            }
            while fraction.count < Int(scale) {
                let group = position < digits.count && position >= 0 ? Int(digits[position]) : 0
                fraction += String(format: "%04d", group)
                position += 1
            }
            fraction = String(fraction.prefix(Int(scale)))
        }
        let sign0 = sign == 0x4000 ? "-" : ""
        return fraction.isEmpty ? sign0 + integer : "\(sign0)\(integer).\(fraction)"
    }

    private static func money(_ cents: Int64) -> String {
        let magnitude = cents.magnitude
        return "\(cents < 0 ? "-" : "")\(magnitude / 100).\(String(format: "%02d", Int(magnitude % 100)))"
    }

    private static func uuid(_ b: [UInt8]) -> String {
        let hex = b.map(hex2)
        return [hex[0..<4], hex[4..<6], hex[6..<8], hex[8..<10], hex[10..<16]]
            .map { $0.joined() }.joined(separator: "-")
    }

    private static func hex2(_ byte: UInt8) -> String {
        let digits = Array("0123456789abcdef")
        return String([digits[Int(byte >> 4)], digits[Int(byte & 0x0F)]])
    }

    // MARK: - Date and time
    //
    // Postgres counts from 2000-01-01. Conversions are integer arithmetic on
    // the proleptic Gregorian calendar, so no time zone database is involved
    // and results do not depend on the Mac's settings.

    private static let microsPerDay: Int64 = 86_400_000_000

    private static func date(_ days: Int32) -> String {
        if days == .max { return "infinity" }
        if days == .min { return "-infinity" }
        return civil(Int64(days))
    }

    private static func timestamp(_ micros: Int64) -> String {
        if micros == .max { return "infinity" }
        if micros == .min { return "-infinity" }
        let (days, time) = split(micros)
        let whole = timeOfDay(time, fraction: false)
        return "\(civil(days)) \(whole).\(String(format: "%06d", Int(time % 1_000_000)))"
    }

    /// RFC 3339 in UTC, with milliseconds or microseconds only when present —
    /// chrono's `to_rfc3339()`, which the Rust app emitted.
    private static func timestamptz(_ micros: Int64) -> String {
        if micros == .max { return "infinity" }
        if micros == .min { return "-infinity" }
        let (days, time) = split(micros)
        let sub = Int(time % 1_000_000)
        let fraction =
            sub == 0 ? "" : sub % 1_000 == 0 ? String(format: ".%03d", sub / 1_000) : String(format: ".%06d", sub)
        return "\(civil(days))T\(timeOfDay(time, fraction: false))\(fraction)+00:00"
    }

    /// (days since 2000-01-01, microseconds into that day), flooring so times
    /// before 2000 land on the right day.
    private static func split(_ micros: Int64) -> (Int64, Int64) {
        var days = micros / microsPerDay
        var time = micros % microsPerDay
        if time < 0 {
            time += microsPerDay
            days -= 1
        }
        return (days, time)
    }

    /// `HH:MM:SS`, plus `.ffffff` trimmed of trailing zeros when requested.
    private static func timeOfDay(_ micros: Int64, fraction: Bool = true) -> String {
        let seconds = micros / 1_000_000
        var text = String(format: "%02d:%02d:%02d", Int(seconds / 3600), Int(seconds / 60 % 60), Int(seconds % 60))
        let sub = Int(micros % 1_000_000)
        if fraction, sub != 0 {
            var digits = String(format: "%06d", sub)
            while digits.hasSuffix("0") { digits.removeLast() }
            text += "." + digits
        }
        return text
    }

    private enum OffsetStyle { case short }

    /// `+HH`, or `+HH:MM` when minutes are non-zero — Postgres' own style.
    private static func offset(_ secondsEast: Int, style: OffsetStyle) -> String {
        let sign = secondsEast < 0 ? "-" : "+"
        let magnitude = abs(secondsEast)
        var text = sign + String(format: "%02d", magnitude / 3600)
        let minutes = magnitude / 60 % 60
        if minutes != 0 { text += String(format: ":%02d", minutes) }
        return text
    }

    /// `YYYY-MM-DD` for a day count from 2000-01-01 (Howard Hinnant's
    /// `civil_from_days`, shifted to the Postgres epoch). Years before 1 AD
    /// render with Postgres' ` BC` suffix.
    private static func civil(_ daysSince2000: Int64) -> String {
        let z = daysSince2000 + 10_957 + 719_468  // → days since 0000-03-01
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        if year <= 0 {
            return String(format: "%04d-%02d-%02d BC", Int(1 - year), Int(month), Int(day))
        }
        return String(format: "%04d-%02d-%02d", Int(year), Int(month), Int(day))
    }

    /// Postgres' default `IntervalStyle` (`postgres`): `1 year 2 mons 3 days 04:05:06`.
    private static func interval(micros: Int64, days: Int32, months: Int32) -> String {
        var parts: [String] = []
        let years = months / 12, mons = months % 12
        func unit(_ n: Int32, _ singular: String, _ plural: String) {
            if n != 0 { parts.append("\(n) \(abs(n) == 1 ? singular : plural)") }
        }
        unit(years, "year", "years")
        unit(mons, "mon", "mons")
        unit(days, "day", "days")
        if micros != 0 || parts.isEmpty {
            let sign = micros < 0 ? "-" : (parts.isEmpty ? "" : "+")
            let magnitude = micros.magnitude
            let seconds = magnitude / 1_000_000
            var clock = String(format: "%02d:%02d:%02d", Int(seconds / 3600), Int(seconds / 60 % 60), Int(seconds % 60))
            let sub = Int(magnitude % 1_000_000)
            if sub != 0 {
                var digits = String(format: "%06d", sub)
                while digits.hasSuffix("0") { digits.removeLast() }
                clock += "." + digits
            }
            parts.append((sign == "+" ? "" : sign) + clock)
        }
        return parts.joined(separator: " ")
    }

    // MARK: - Network, bit strings, ranges

    private static func inet(_ buffer: inout ByteBuffer, isCIDR: Bool) -> String? {
        guard let family = buffer.readInteger(as: UInt8.self),
              let bits = buffer.readInteger(as: UInt8.self),
              buffer.readInteger(as: UInt8.self) != nil,  // is_cidr flag
              let length = buffer.readInteger(as: UInt8.self),
              let address = buffer.readBytes(length: Int(length))
        else { return nil }
        let text: String
        let fullLength: Int
        if family == 2 {  // PGSQL_AF_INET
            text = address.map(String.init).joined(separator: ".")
            fullLength = 32
        } else {
            var addr = in6_addr()
            withUnsafeMutableBytes(of: &addr) { $0.copyBytes(from: address.prefix(16)) }
            var out = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            inet_ntop(AF_INET6, &addr, &out, socklen_t(out.count))
            text = out.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            fullLength = 128
        }
        return isCIDR || Int(bits) != fullLength ? "\(text)/\(bits)" : text
    }

    private static func bitString(_ buffer: inout ByteBuffer) -> String? {
        guard let count = buffer.readInteger(as: Int32.self) else { return nil }
        let bytes = Array(buffer.readableBytesView)
        return String((0..<Int(count)).map { i in
            (bytes[i / 8] >> (7 - UInt8(i % 8))) & 1 == 1 ? "1" : "0"
        })
    }

    private static let rangeSubtype: [UInt32: UInt32] = [
        3904: 23, 3926: 20, 3906: 1700, 3908: 1114, 3910: 1184, 3912: 1082,
    ]

    /// `[lower,upper)`, `empty`, with omitted infinite bounds.
    private static func range(_ buffer: inout ByteBuffer, oid: UInt32) -> String? {
        guard let flags = buffer.readInteger(as: UInt8.self), let subtype = rangeSubtype[oid] else {
            return nil
        }
        if flags & 0x01 != 0 { return "empty" }
        func bound(_ infinite: Bool) -> String? {
            if infinite { return "" }
            guard let length = buffer.readInteger(as: Int32.self),
                  var slice = buffer.readSlice(length: Int(length))
            else { return nil }
            let value = decode(&slice, oid: subtype) ?? .null
            let text = value.displayText
            return text.contains(where: { " ,()[]\"".contains($0) }) ? "\"\(text)\"" : text
        }
        guard let lower = bound(flags & 0x08 != 0), let upper = bound(flags & 0x10 != 0) else {
            return nil
        }
        return "\(flags & 0x02 != 0 ? "[" : "(")\(lower),\(upper)\(flags & 0x04 != 0 ? "]" : ")")"
    }
}
