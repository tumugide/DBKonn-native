import DBKonnCore
import Foundation
import MySQLNIO
import NIOCore

/// Turns MySQL wire values — text protocol or binary protocol — into
/// ``RowValue``s, and names column types for the grid header.
///
/// Fixes carried over from the Rust driver: temporal values are never
/// dropped (sqlx had no string decoder for them, so they rendered as NULL),
/// `DECIMAL` keeps full precision as text, and `TIME` may be negative or
/// exceed 24 hours.
enum MySQLValueDecoder {
    /// Collation id 63 marks binary strings (`BINARY`, `VARBINARY`, `BLOB`).
    private static let binaryCharset: MySQLProtocol.CharacterSet = 63
    private static let enumFlag: UInt16 = 0x0100
    private static let setFlag: UInt16 = 0x0800

    static func decode(
        _ buffer: ByteBuffer?, column: MySQLProtocol.ColumnDefinition41, format: MySQLData.Format
    ) -> RowValue {
        guard var buffer else { return .null }
        let unsigned = column.flags.contains(.COLUMN_UNSIGNED)

        switch column.columnType {
        case .tiny, .short, .long, .int24, .longlong, .year:
            let value: RowValue
            if format == .text {
                let text = buffer.readString(length: buffer.readableBytes) ?? ""
                value = Int64(text).map(RowValue.integer) ?? .text(text)
            } else {
                value = binaryInteger(&buffer, type: column.columnType, unsigned: unsigned)
            }
            // TINYINT(1) is MySQL's BOOLEAN; show it as one while it holds 0/1.
            if column.columnType == .tiny, column.columnLength == 1, case .integer(let n) = value, n == 0 || n == 1 {
                return .bool(n == 1)
            }
            return value

        case .float, .double:
            if format == .text {
                let text = buffer.readString(length: buffer.readableBytes) ?? ""
                return Double(text).map(RowValue.float) ?? .text(text)
            }
            if column.columnType == .float {
                return buffer.readInteger(endianness: .little, as: UInt32.self)
                    .map { .float(Double(Float(bitPattern: $0))) } ?? .null
            }
            return buffer.readInteger(endianness: .little, as: UInt64.self)
                .map { .float(Double(bitPattern: $0)) } ?? .null

        case .date, .newdate, .datetime, .datetime2, .timestamp, .timestamp2:
            if format == .text { return .text(buffer.readString(length: buffer.readableBytes) ?? "") }
            return .text(binaryDateTime(&buffer, type: column.columnType, decimals: Int(column.decimals)))

        case .time, .time2:
            if format == .text { return .text(buffer.readString(length: buffer.readableBytes) ?? "") }
            return .text(binaryTime(&buffer, decimals: Int(column.decimals)))

        case .bit:
            // Raw big-endian bytes in both protocols.
            let bytes = buffer.readBytes(length: buffer.readableBytes) ?? []
            guard bytes.count <= 8 else { return .binary(Data(bytes)) }
            let value = bytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return value <= UInt64(Int64.max) ? .integer(Int64(value)) : .text(String(value))

        case .json:
            let bytes = buffer.readBytes(length: buffer.readableBytes) ?? []
            if let json = try? JSONDecoder().decode(JSONValue.self, from: Data(bytes)) { return .json(json) }
            return .text(String(decoding: bytes, as: UTF8.self))

        case .geometry:
            return .binary(Data(buffer.readBytes(length: buffer.readableBytes) ?? []))

        case .varchar, .varString, .string, .blob, .tinyBlob, .mediumBlob, .longBlob:
            let bytes = buffer.readBytes(length: buffer.readableBytes) ?? []
            if column.characterSet == binaryCharset { return .binary(Data(bytes)) }
            return .text(String(decoding: bytes, as: UTF8.self))

        default:
            // DECIMAL/NEWDECIMAL (exact, kept as text), ENUM, SET, NULL type.
            return .text(buffer.readString(length: buffer.readableBytes) ?? "")
        }
    }

    private static func binaryInteger(
        _ buffer: inout ByteBuffer, type: MySQLProtocol.DataType, unsigned: Bool
    ) -> RowValue {
        switch type {
        case .tiny:
            return unsigned
                ? buffer.readInteger(as: UInt8.self).map { .integer(Int64($0)) } ?? .null
                : buffer.readInteger(as: Int8.self).map { .integer(Int64($0)) } ?? .null
        case .short, .year:
            return unsigned
                ? buffer.readInteger(endianness: .little, as: UInt16.self).map { .integer(Int64($0)) } ?? .null
                : buffer.readInteger(endianness: .little, as: Int16.self).map { .integer(Int64($0)) } ?? .null
        case .long, .int24:
            return unsigned
                ? buffer.readInteger(endianness: .little, as: UInt32.self).map { .integer(Int64($0)) } ?? .null
                : buffer.readInteger(endianness: .little, as: Int32.self).map { .integer(Int64($0)) } ?? .null
        default:
            guard unsigned else {
                return buffer.readInteger(endianness: .little, as: Int64.self).map(RowValue.integer) ?? .null
            }
            guard let value = buffer.readInteger(endianness: .little, as: UInt64.self) else { return .null }
            // BIGINT UNSIGNED above Int64.max stays exact as text.
            return value <= UInt64(Int64.max) ? .integer(Int64(value)) : .text(String(value))
        }
    }

    private static func binaryDateTime(_ buffer: inout ByteBuffer, type: MySQLProtocol.DataType, decimals: Int) -> String {
        let isDate = type == .date || type == .newdate
        guard buffer.readableBytes >= 4,
              let year = buffer.readInteger(endianness: .little, as: UInt16.self),
              let month = buffer.readInteger(as: UInt8.self),
              let day = buffer.readInteger(as: UInt8.self)
        else { return isDate ? "0000-00-00" : "0000-00-00 00:00:00" }
        let date = String(format: "%04d-%02d-%02d", year, month, day)
        if isDate { return date }
        let hour = buffer.readInteger(as: UInt8.self) ?? 0
        let minute = buffer.readInteger(as: UInt8.self) ?? 0
        let second = buffer.readInteger(as: UInt8.self) ?? 0
        let micro = buffer.readInteger(endianness: .little, as: UInt32.self) ?? 0
        return date + String(format: " %02d:%02d:%02d", hour, minute, second) + fraction(micro, decimals)
    }

    private static func binaryTime(_ buffer: inout ByteBuffer, decimals: Int) -> String {
        guard buffer.readableBytes >= 8,
              let negative = buffer.readInteger(as: UInt8.self),
              let days = buffer.readInteger(endianness: .little, as: UInt32.self),
              let hour = buffer.readInteger(as: UInt8.self),
              let minute = buffer.readInteger(as: UInt8.self),
              let second = buffer.readInteger(as: UInt8.self)
        else { return "00:00:00" }
        let micro = buffer.readInteger(endianness: .little, as: UInt32.self) ?? 0
        let hours = Int(days) * 24 + Int(hour)
        return (negative == 1 ? "-" : "") + String(format: "%02d:%02d:%02d", hours, minute, second)
            + fraction(micro, decimals)
    }

    /// Fractional seconds to the column's declared precision, as the text
    /// protocol would print them.
    private static func fraction(_ micro: UInt32, _ decimals: Int) -> String {
        guard (1...6).contains(decimals) else { return "" }
        return "." + String(String(format: "%06d", micro).prefix(decimals))
    }

    /// The SQL type name shown in the grid header.
    static func typeName(_ column: MySQLProtocol.ColumnDefinition41) -> String {
        let binary = column.characterSet == binaryCharset
        switch column.columnType {
        case .tiny: return column.columnLength == 1 ? "tinyint(1)" : "tinyint"
        case .short: return "smallint"
        case .int24: return "mediumint"
        case .long: return "int"
        case .longlong: return "bigint"
        case .float: return "float"
        case .double: return "double"
        case .decimal, .newdecimal: return "decimal"
        case .date, .newdate: return "date"
        case .datetime, .datetime2: return "datetime"
        case .timestamp, .timestamp2: return "timestamp"
        case .time, .time2: return "time"
        case .year: return "year"
        case .bit: return "bit"
        case .json: return "json"
        case .geometry: return "geometry"
        case .varchar, .varString: return binary ? "varbinary" : "varchar"
        case .string:
            if column.flags.rawValue & enumFlag != 0 { return "enum" }
            if column.flags.rawValue & setFlag != 0 { return "set" }
            return binary ? "binary" : "char"
        case .blob, .tinyBlob, .mediumBlob, .longBlob: return binary ? "blob" : "text"
        case .null: return "null"
        default: return "unknown"
        }
    }
}
