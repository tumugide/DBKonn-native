import Foundation

/// An incremental delimited-text parser: feed it chunks, get rows. State
/// carries across chunks, so quoted fields and CRLF pairs may straddle them.
///
/// Quoted fields, `""` escapes, newlines inside quotes, and LF, CRLF, or bare
/// CR line endings. Blank lines are not rows. It walks Unicode scalars,
/// because Swift treats `"\r\n"` as a single `Character`.
public struct DelimitedRowParser {
    private enum State { case fieldStart, unquoted, quoted, quoteInQuoted }

    public let delimiter: Unicode.Scalar
    public let quote: Unicode.Scalar?

    private var state = State.fieldStart
    private var row: [String] = []
    private var field = String.UnicodeScalarView()
    private var skipLineFeed = false

    public init(delimiter: Unicode.Scalar, quote: Unicode.Scalar?) {
        self.delimiter = delimiter
        self.quote = quote
    }

    public mutating func feed(_ text: String, emit: ([String]) -> Void) {
        for c in text.unicodeScalars { step(c, emit: emit) }
    }

    /// The final row, when the text does not end with a newline.
    public mutating func finish(emit: ([String]) -> Void) {
        if !field.isEmpty || !row.isEmpty || state == .quoted || state == .quoteInQuoted { endRow(emit: emit) }
        state = .fieldStart
    }

    private mutating func endField() {
        row.append(String(field))
        field = String.UnicodeScalarView()
    }

    private mutating func endRow(emit: ([String]) -> Void) {
        endField()
        let finished = row
        row = []
        if finished.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) { emit(finished) }
    }

    private mutating func step(_ c: Unicode.Scalar, emit: ([String]) -> Void) {
        if skipLineFeed {
            skipLineFeed = false
            if c == "\n" { return }
        }
        switch state {
        case .quoted:
            if c == quote { state = .quoteInQuoted } else { field.append(c) }
        case .quoteInQuoted:
            if c == quote {
                field.append(c)
                state = .quoted
            } else {
                // The closing quote; what follows is read as outside quotes.
                state = .unquoted
                step(c, emit: emit)
            }
        case .fieldStart, .unquoted:
            if c == quote {
                // A quote opens a quoted field only at its start.
                if state == .fieldStart { state = .quoted } else { field.append(c) }
            } else if c == delimiter {
                endField()
                state = .fieldStart
            } else if c == "\n" {
                endRow(emit: emit)
                state = .fieldStart
            } else if c == "\r" {
                endRow(emit: emit)
                state = .fieldStart
                skipLineFeed = true
            } else {
                field.append(c)
                state = .unquoted
            }
        }
    }
}
