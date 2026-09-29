import DBKonnCore
import Foundation

/// The file formats a result or table can be exported to.
public enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case csv, tsv, xlsx, json, markdown, html, sql

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .csv: "CSV"
        case .tsv: "TSV"
        case .xlsx: "Excel (.xlsx)"
        case .json: "JSON"
        case .markdown: "Markdown"
        case .html: "HTML"
        case .sql: "SQL INSERT"
        }
    }

    public var fileExtension: String {
        switch self {
        case .markdown: "md"
        default: rawValue
        }
    }
}

/// Rows to export, with what the SQL and HTML formats need to name them.
public struct ExportData: Sendable {
    public var columns: [String]
    public var rows: [[RowValue]]
    /// The table name for `INSERT INTO` and the HTML title.
    public var tableName: String
    public var engine: DbEngine

    public init(columns: [String], rows: [[RowValue]], tableName: String, engine: DbEngine) {
        self.columns = columns
        self.rows = rows
        self.tableName = tableName
        self.engine = engine
    }
}

/// Renders rows in each ``ExportFormat``. Ported from the frontend's
/// `export.ts`; the differences are noted where they occur.
public enum Exporter {
    /// The most rows an export writes. A table export fetches at most this
    /// many; a larger query result is cut to it, and the UI says so.
    public static let maxRows = 10_000

    public static func render(_ format: ExportFormat, _ data: ExportData) throws -> Data {
        switch format {
        case .csv: Data(delimited(data, separator: ",").utf8)
        case .tsv: Data(delimited(data, separator: "\t").utf8)
        case .json: Data(json(data).utf8)
        case .markdown: Data(markdown(data).utf8)
        case .html: Data(html(data).utf8)
        case .sql: Data(sqlInserts(data).utf8)
        case .xlsx: try xlsx(data)
        }
    }

    // MARK: - Cells

    /// A cell as plain text: NULL is empty, binary is hex, JSON is compact.
    static func cellText(_ value: RowValue) -> String {
        value.isNull ? "" : value.displayText
    }

    /// Neutralise spreadsheet formula injection: text a spreadsheet would
    /// evaluate as a formula (leading `=`, `+`, `-`, `@`, tab, or CR) gets a
    /// leading apostrophe so it is read as literal text.
    ///
    /// Unlike `export.ts`, this applies to text only. A number such as `-5`
    /// is not a formula, and quoting it would turn it into text in the
    /// spreadsheet.
    static func guardFormula(_ text: String) -> String {
        guard let first = text.unicodeScalars.first, "=+-@\t\r".unicodeScalars.contains(first) else { return text }
        return "'" + text
    }

    // MARK: - CSV / TSV

    static func delimited(_ data: ExportData, separator: String) -> String {
        func field(_ text: String) -> String {
            if text.contains(separator) || text.contains("\"") || text.contains("\n") || text.contains("\r") {
                return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return text
        }
        func cell(_ value: RowValue) -> String {
            if case .text(let s) = value { return field(guardFormula(s)) }
            return field(cellText(value))
        }
        var lines = [data.columns.map { field(guardFormula($0)) }.joined(separator: separator)]
        lines.reserveCapacity(data.rows.count + 1)
        for row in data.rows {
            lines.append(row.map(cell).joined(separator: separator))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - JSON

    /// An array of objects, keys in column order. `JSON.stringify` could not
    /// keep a result's column order stable, and two columns with the same
    /// name (`SELECT a.id, b.id`) collapsed into one key; here a repeated
    /// name gets a `_2`, `_3`… suffix.
    static func json(_ data: ExportData) -> String {
        let keys = uniqueKeys(data.columns).map(jsonString)
        guard !data.rows.isEmpty else { return "[]" }
        var out = "[\n"
        for (r, row) in data.rows.enumerated() {
            out += "  {\n"
            for (i, key) in keys.enumerated() {
                let value = i < row.count ? row[i] : .null
                out += "    \(key): \(jsonValue(value))"
                out += i == keys.count - 1 ? "\n" : ",\n"
            }
            out += r == data.rows.count - 1 ? "  }\n" : "  },\n"
        }
        return out + "]"
    }

    static func uniqueKeys(_ names: [String]) -> [String] {
        var seen: [String: Int] = [:]
        var used = Set(names)
        return names.map { name in
            let count = seen[name, default: 0] + 1
            seen[name] = count
            guard count > 1 else { return name }
            var n = count
            var candidate = "\(name)_\(n)"
            while used.contains(candidate) {
                n += 1
                candidate = "\(name)_\(n)"
            }
            used.insert(candidate)
            return candidate
        }
    }

    static func jsonValue(_ value: RowValue) -> String {
        switch value {
        case .null: "null"
        case .bool(let b): b ? "true" : "false"
        case .integer(let i): String(i)
        case .float(let f): f.isFinite ? value.displayText : jsonString(value.displayText)
        case .text(let s): jsonString(s)
        case .json(let j): jsonNode(j)
        case .binary: jsonString(value.displayText)
        }
    }

    private static func jsonNode(_ node: JSONValue) -> String {
        switch node {
        case .null: "null"
        case .bool(let b): b ? "true" : "false"
        case .integer(let i): String(i)
        case .double(let d): jsonValue(.float(d))
        case .string(let s): jsonString(s)
        case .array(let items): "[" + items.map(jsonNode).joined(separator: ",") + "]"
        case .object(let fields):
            "{" + fields.keys.sorted().map { "\(jsonString($0)):\(jsonNode(fields[$0]!))" }.joined(separator: ",") + "}"
        }
    }

    static func jsonString(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    // MARK: - Markdown / HTML

    static func markdown(_ data: ExportData) -> String {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "|", with: "\\|")
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
        }
        var lines = [
            "| " + data.columns.map(escape).joined(separator: " | ") + " |",
            "| " + data.columns.map { _ in "---" }.joined(separator: " | ") + " |",
        ]
        for row in data.rows {
            lines.append("| " + row.map { escape(cellText($0)) }.joined(separator: " | ") + " |")
        }
        return lines.joined(separator: "\n")
    }

    static func escapeHTML(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for c in text {
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(c)
            }
        }
        return out
    }

    static func html(_ data: ExportData) -> String {
        let head = data.columns.map { "<th>\(escapeHTML($0))</th>" }.joined()
        let body = data.rows.map { row in
            "<tr>" + row.map { "<td>\(escapeHTML(cellText($0)))</td>" }.joined() + "</tr>"
        }.joined(separator: "\n")
        return """
            <!doctype html>
            <html>
            <head>
            <meta charset="utf-8">
            <title>\(escapeHTML(data.tableName))</title>
            <style>
            table { border-collapse: collapse; font-family: sans-serif; font-size: 13px; }
            th, td { border: 1px solid #ccc; padding: 4px 8px; text-align: left; }
            th { background: #f0f0f0; }
            </style>
            </head>
            <body>
            <table>
            <thead><tr>\(head)</tr></thead>
            <tbody>
            \(body)
            </tbody>
            </table>
            </body>
            </html>

            """
    }

    // MARK: - SQL

    /// One `INSERT` per row. Literals here are the file's content, not a
    /// query DBKonn runs, so they are quoted rather than bound.
    static func sqlInserts(_ data: ExportData) -> String {
        let engine = data.engine
        let table = SQLQuoting.quoteIdentifier(engine, data.tableName)
        let columnList = data.columns.map { SQLQuoting.quoteIdentifier(engine, $0) }.joined(separator: ", ")
        return data.rows.map { row in
            let values = row.map { sqlLiteral($0, engine) }.joined(separator: ", ")
            return "INSERT INTO \(table) (\(columnList)) VALUES (\(values));"
        }.joined(separator: "\n")
    }

    static func sqlLiteral(_ value: RowValue, _ engine: DbEngine) -> String {
        switch value {
        case .null: return "NULL"
        case .bool(let b): return engine == .postgres ? (b ? "TRUE" : "FALSE") : (b ? "1" : "0")
        case .integer(let i): return String(i)
        case .float(let f):
            return f.isFinite ? value.displayText : SQLQuoting.quoteLiteral(engine, value.displayText)
        case .text(let s): return SQLQuoting.quoteLiteral(engine, s)
        case .json: return SQLQuoting.quoteLiteral(engine, value.displayText)
        // `export.ts` wrote binary as a quoted hex *string*, which inserts
        // the hex digits rather than the bytes.
        case .binary(let d):
            switch engine {
            case .postgres: return "decode('\(d.hexString)', 'hex')"
            case .mssql: return "0x\(d.hexString)"
            case .mysql, .sqlite: return "X'\(d.hexString)'"
            }
        }
    }

    // MARK: - XLSX

    static func xlsx(_ data: ExportData) throws -> Data {
        let rows = data.rows.map { row in
            row.map { value -> XLSXWriter.Cell in
                switch value {
                case .null: .empty
                case .bool(let b): .bool(b)
                // Excel holds numbers as doubles: beyond 2^53 an integer
                // would silently change, so it is written as text.
                case .integer(let i): i.magnitude <= 1 << 53 ? .number(String(i)) : .text(String(i))
                case .float(let f): f.isFinite ? .number("\(f)") : .text(value.displayText)
                default: .text(value.displayText)
                }
            }
        }
        return try XLSXWriter.workbook(sheetName: data.tableName, header: data.columns, rows: rows)
    }
}
