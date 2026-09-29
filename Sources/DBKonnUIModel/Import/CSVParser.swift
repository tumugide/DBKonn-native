import Foundation

/// A parsed CSV file: its trimmed header row and data rows. Every data row
/// has at least as many fields as the header.
public struct CSVTable: Sendable, Equatable {
    public var headers: [String]
    public var rows: [[String]]

    public init(headers: [String], rows: [[String]]) {
        self.headers = headers
        self.rows = rows
    }
}

/// A CSV parser, ported from `import.ts`: quoted fields, `""` escapes,
/// newlines inside quotes, and LF, CRLF, or bare CR line endings.
///
/// It walks Unicode scalars rather than `Character`s, because Swift treats
/// `"\r\n"` as a single `Character` that equals neither `"\r"` nor `"\n"`.
public enum CSVParser {
    public static func parse(_ text: String, separator: Unicode.Scalar = ",") -> CSVTable {
        enum State { case fieldStart, unquoted, quoted, quoteInQuoted }

        var rows: [[String]] = []
        var row: [String] = []
        var field = String.UnicodeScalarView()
        var state = State.fieldStart
        var scalars = text.unicodeScalars[...]
        // Excel writes a UTF-8 byte-order mark; it is not part of the first header.
        if scalars.first == "\u{FEFF}" { scalars.removeFirst() }

        func endField() {
            row.append(String(field))
            field = String.UnicodeScalarView()
        }
        func endRow() {
            endField()
            rows.append(row)
            row = []
        }

        var iterator = scalars.makeIterator()
        var pending: Unicode.Scalar?
        while let c = pending ?? iterator.next() {
            pending = nil
            switch state {
            case .quoted:
                if c == "\"" { state = .quoteInQuoted } else { field.append(c) }
            case .quoteInQuoted:
                if c == "\"" {
                    // `""` inside quotes is one literal quote.
                    field.append(c)
                    state = .quoted
                } else {
                    // The closing quote. Whatever follows is handled as if
                    // outside quotes, as `import.ts` did.
                    state = .unquoted
                    pending = c
                }
            case .fieldStart, .unquoted:
                switch c {
                case "\"":
                    state = .quoted
                case separator:
                    endField()
                    state = .fieldStart
                case "\n":
                    endRow()
                    state = .fieldStart
                case "\r":
                    endRow()
                    state = .fieldStart
                    if let next = iterator.next(), next != "\n" { pending = next }
                default:
                    field.append(c)
                    state = .unquoted
                }
            }
        }
        // A final row with no trailing newline.
        if !field.isEmpty || !row.isEmpty || state == .quoted || state == .quoteInQuoted { endRow() }

        // Blank lines, including the one a trailing newline leaves, are not rows.
        let nonEmpty = rows.filter { $0.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty } }
        guard let first = nonEmpty.first else { return CSVTable(headers: [], rows: []) }
        let headers = first.map { $0.trimmingCharacters(in: .whitespaces) }
        let data = nonEmpty.dropFirst().map { row in
            row.count < headers.count ? row + Array(repeating: "", count: headers.count - row.count) : row
        }
        return CSVTable(headers: headers, rows: Array(data))
    }
}
