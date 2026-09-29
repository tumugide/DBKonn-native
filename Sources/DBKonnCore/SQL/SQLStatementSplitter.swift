import Foundation

/// One statement located inside a script.
public struct SQLStatementSpan: Sendable, Equatable {
    /// The statement's own text: from its first to its last meaningful token,
    /// without surrounding whitespace, leading or trailing comments, or the
    /// terminating `;`. Comments *inside* the statement are kept.
    public let text: String
    /// UTF-16 range of ``text`` in the script — directly usable as an
    /// `NSRange` in the editor.
    public let range: Range<Int>
    /// UTF-16 offset just past the terminating `;`, or `range.upperBound` when
    /// the statement is unterminated. A caret sitting right after the `;` still
    /// belongs to this statement.
    public let terminatorEnd: Int
    /// Whether a `;` terminated this statement.
    public let isTerminated: Bool

    public init(text: String, range: Range<Int>, terminatorEnd: Int? = nil, isTerminated: Bool) {
        self.text = text
        self.range = range
        self.terminatorEnd = terminatorEnd ?? range.upperBound
        self.isTerminated = isTerminated
    }

    /// The statement's range as an `NSRange`.
    public var nsRange: NSRange { NSRange(location: range.lowerBound, length: range.count) }
}

/// Splits a SQL script into individual statements at top-level semicolons.
///
/// The tokenizer is what makes this correct: a `;` inside a string literal, a
/// quoted identifier, a dollar quote, or a comment is never a terminator. This
/// is the Swift replacement for the frontend's `sqlSplit.ts`.
public enum SQLStatementSplitter {
    public static func split(_ sql: String, dialect: DbEngine) -> [SQLStatementSpan] {
        split(sql, tokens: SQLTokenizer(dialect: dialect).tokenize(sql)).map(\.span)
    }

    /// A statement together with its meaningful (non-comment) tokens, for the
    /// parser, which would otherwise have to re-tokenize each statement.
    struct Statement {
        let span: SQLStatementSpan
        let tokens: ArraySlice<SQLToken>
    }

    /// Split an already-tokenized script. Token positions stay absolute to the
    /// whole script, so errors reported against them point at the editor line.
    static func split(_ sql: String, tokens allTokens: [SQLToken]) -> [Statement] {
        let meaningful = allTokens.filter { $0.kind != .comment && $0.kind != .endOfInput }
        let utf16 = sql.utf16
        var statements: [Statement] = []
        var first = meaningful.startIndex

        func flush(upTo end: Int, terminator: SQLToken?) {
            defer { first = end + (terminator == nil ? 0 : 1) }
            guard first < end else { return }  // `;;` — an empty statement
            let lower = meaningful[first].offset
            let upper = meaningful[end - 1].endOffset
            let start = utf16.index(utf16.startIndex, offsetBy: lower)
            let stop = utf16.index(start, offsetBy: upper - lower)
            statements.append(
                Statement(
                    span: SQLStatementSpan(
                        text: String(sql[start..<stop]),
                        range: lower..<upper,
                        terminatorEnd: terminator?.endOffset,
                        isTerminated: terminator != nil
                    ),
                    tokens: meaningful[first..<end]
                )
            )
        }

        for (index, token) in zip(meaningful.indices, meaningful) where token.isSemicolon {
            flush(upTo: index, terminator: token)
        }
        flush(upTo: meaningful.endIndex, terminator: nil)
        return statements
    }

    /// The statement under the caret, for ⌘⏎ "run the statement under the
    /// caret". `offset` is a UTF-16 offset (an `NSTextView` selection location).
    ///
    /// A caret anywhere from a statement's first character to just after its
    /// terminating `;` resolves to it. Returns `nil` when the caret is in
    /// whitespace or comments between statements, matching the original
    /// `statementIndexAt` returning `-1`.
    public static func statement(
        containing offset: Int, in sql: String, dialect: DbEngine
    ) -> SQLStatementSpan? {
        split(sql, dialect: dialect).first {
            $0.range.lowerBound <= offset && offset <= $0.terminatorEnd
        }
    }
}
