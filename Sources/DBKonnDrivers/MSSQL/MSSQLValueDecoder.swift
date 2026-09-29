import DBKonnCore
import Foundation
import TDSNIO

/// Turns TDS values into ``RowValue``s and names column types.
///
/// The Rust driver dispatched on tiberius column types and had to avoid its
/// panicking `Row::get`; `TDSData` is already a typed enum, so this is a
/// straight mapping. Temporal values render in SQL Server's own literal
/// format, at the column's declared precision.
enum MSSQLValueDecoder {
    static func decode(_ value: TDSData) -> RowValue {
        switch value {
        case .null, .typedNull: .null
        case .bool(let b): .bool(b)
        case .tinyInt(let n): .integer(Int64(n))
        case .smallInt(let n): .integer(Int64(n))
        case .int32(let n): .integer(Int64(n))
        case .int(let n): .integer(n)
        // Through the shortest decimal form, so a REAL 0.1 shows as 0.1.
        case .float(let f): .float(Double("\(f)") ?? Double(f))
        case .double(let d): .float(d)
        case .decimal(let s), .money(let s): .text(s)
        case .date(let d): .text(date(d))
        case .time(let t): .text(time(t))
        case .datetime(let dt), .datetime2(let dt): .text("\(date(dt.date)) \(time(dt.time))")
        case .datetimeOffset(let dto): .text(dateTimeOffset(dto))
        case .guid(let g): .text(g.stringValue.uppercased())
        case .string(let s): .text(s)
        case .bytes(let b): .binary(Data(b))
        case .xml(let b): .text(text(b))
        case .json(let b):
            (try? JSONDecoder().decode(JSONValue.self, from: Data(b))).map(RowValue.json) ?? .text(text(b))
        case .table: .text("(table)")
        }
    }

    private static func date(_ d: TDSDate) -> String {
        String(format: "%04d-%02d-%02d", d.year, d.month, d.day)
    }

    private static func time(_ t: TDSTime) -> String {
        var text = String(format: "%02d:%02d:%02d", t.hour, t.minute, t.second)
        let scale = Int(min(t.scale, 9))
        if scale > 0 {
            let fraction = String(format: "%09d", t.nanosecond).prefix(scale)
            text += "." + fraction
        }
        return text
    }

    private static func dateTimeOffset(_ value: TDSDateTimeOffset) -> String {
        let minutes = abs(value.offsetMinutes)
        let sign = value.offsetMinutes < 0 ? "-" : "+"
        return "\(date(value.dateTime.date)) \(time(value.dateTime.time)) "
            + String(format: "%@%02d:%02d", sign, minutes / 60, minutes % 60)
    }

    /// XML arrives as UTF-16LE; tolerate UTF-8 too.
    private static func text(_ bytes: [UInt8]) -> String {
        if bytes.count >= 2, bytes.count % 2 == 0, bytes[1] == 0 || (bytes[0] == 0xFF && bytes[1] == 0xFE) {
            return String(data: Data(bytes), encoding: .utf16LittleEndian) ?? ""
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func typeName(_ column: TDSColumn) -> String {
        let length = column.metadata.length ?? 0
        switch column.dataType {
        case .null: return "null"
        case .bit, .bitN: return "bit"
        case .int1: return "tinyint"
        case .int2: return "smallint"
        case .int4: return "int"
        case .int8: return "bigint"
        case .intN:
            switch length {
            case 1: return "tinyint"
            case 2: return "smallint"
            case 8: return "bigint"
            default: return "int"
            }
        case .float4: return "real"
        case .float8: return "float"
        case .floatN: return length == 4 ? "real" : "float"
        case .money: return "money"
        case .money4: return "smallmoney"
        case .moneyN: return length == 4 ? "smallmoney" : "money"
        case .datetime: return "datetime"
        case .datetime4: return "smalldatetime"
        case .datetimeN: return length == 4 ? "smalldatetime" : "datetime"
        case .decimalN, .legacyDecimal: return "decimal"
        case .numericN, .legacyNumeric: return "numeric"
        case .dateN: return "date"
        case .timeN: return "time"
        case .datetime2N: return "datetime2"
        case .datetimeOffsetN: return "datetimeoffset"
        case .guid: return "uniqueidentifier"
        case .bigVarChar, .legacyVarChar: return "varchar"
        case .bigChar, .legacyChar: return "char"
        case .nVarChar: return "nvarchar"
        case .nChar: return "nchar"
        case .text: return "text"
        case .nText: return "ntext"
        case .bigVarBin, .legacyVarBin: return "varbinary"
        case .bigBinary, .legacyBinary: return "binary"
        case .image: return "image"
        case .xml: return "xml"
        case .json: return "json"
        case .udt: return column.metadata.udtInfo?.typeName ?? "udt"
        case .sqlVariant: return "sql_variant"
        }
    }
}
