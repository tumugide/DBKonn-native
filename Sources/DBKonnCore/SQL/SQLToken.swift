import Foundation

/// The lexical class of a SQL token.
public enum SQLTokenKind: Sendable, Equatable {
    /// A reserved word in the current dialect.
    case keyword
    /// An unquoted word: table name, column name, function name, …
    case identifier
    /// A delimited identifier: `"x"` (Postgres/SQLite/SQL Server), `` `x` ``
    /// (MySQL), `[x]` (SQL Server). In MySQL a double-quoted token is a
    /// *string*, not an identifier (absent `ANSI_QUOTES`), and is lexed as
    /// ``stringLiteral``.
    case quotedIdentifier
    case stringLiteral
    case numericLiteral
    /// `?`, `$1`, `@p1`, `:name`
    case bindParameter
    case operatorSymbol
    /// `,` `;` `(` `)` `.` `[` `]` `{` `}`
    case punctuation
    case comment
    case endOfInput
}

/// One lexical token, with its source position for editor error markers and
/// syntax highlighting.
///
/// Offsets and lengths are in **UTF-16 code units**, so `offset..<endOffset`
/// maps directly onto an `NSRange` in `NSTextView` / `NSString` without any
/// conversion. Line and column are 1-based and count Unicode scalars, which is
/// what a human reading "line 3, column 12" expects.
public struct SQLToken: Sendable, Equatable {
    public let kind: SQLTokenKind
    /// The exact source text of the token.
    public let text: String
    /// The decoded value: quotes removed and escapes resolved for strings and
    /// delimited identifiers, identical to ``text`` otherwise.
    public let value: String
    /// 1-based line of the token's first character.
    public let line: Int
    /// 1-based column of the token's first character.
    public let column: Int
    /// 0-based UTF-16 offset of the token's first code unit.
    public let offset: Int
    /// Length in UTF-16 code units.
    public let length: Int
    /// `false` for a string, quoted identifier, or block comment whose closing
    /// delimiter is missing — the token then runs to the end of the input.
    public let isTerminated: Bool

    public init(
        kind: SQLTokenKind,
        text: String,
        value: String? = nil,
        line: Int,
        column: Int,
        offset: Int,
        length: Int? = nil,
        isTerminated: Bool = true
    ) {
        self.kind = kind
        self.text = text
        self.value = value ?? text
        self.line = line
        self.column = column
        self.offset = offset
        self.length = length ?? text.utf16.count
        self.isTerminated = isTerminated
    }

    /// UTF-16 offset one past the token's last code unit.
    public var endOffset: Int { offset + length }

    /// The token's UTF-16 range, directly usable as an `NSRange`.
    public var range: Range<Int> { offset..<endOffset }

    /// Whether this token can act as a bare identifier reference.
    public var isIdentifierLike: Bool { kind == .identifier || kind == .quotedIdentifier }

    /// Case-insensitive keyword match. `word` must be lowercase.
    public func isKeyword(_ word: String) -> Bool {
        kind == .keyword && text.lowercased() == word
    }

    /// Case-insensitive match against a keyword *or* a bare identifier. Needed
    /// for context-sensitive words (`ESCAPE`, `ZONE`, `SIMILAR`, …) that no
    /// dialect reserves but the expression grammar still recognises.
    public func isWord(_ word: String) -> Bool {
        (kind == .keyword || kind == .identifier) && text.lowercased() == word
    }

    /// Whether this token is the given punctuation character.
    public func isPunctuation(_ char: Character) -> Bool {
        kind == .punctuation && text.count == 1 && text.first == char
    }

    /// Whether this token is exactly the given operator.
    public func isOperator(_ op: String) -> Bool {
        kind == .operatorSymbol && text == op
    }

    public var isLeftParen: Bool { isPunctuation("(") }
    public var isRightParen: Bool { isPunctuation(")") }
    public var isComma: Bool { isPunctuation(",") }
    public var isSemicolon: Bool { isPunctuation(";") }
    public var isDot: Bool { isPunctuation(".") }
}

extension SQLToken: CustomStringConvertible {
    public var description: String {
        "\(kind)(\(text))@\(line):\(column)"
    }
}

/// A syntax error, positioned for the editor gutter.
public struct SQLParseError: Error, Sendable, Equatable {
    public let message: String
    /// 1-based line, or `nil` when the error is not tied to a token.
    public let line: Int?
    /// 1-based column.
    public let column: Int?
    /// UTF-16 offset of the offending token, for placing an editor marker.
    public let offset: Int?

    public init(message: String, line: Int? = nil, column: Int? = nil, offset: Int? = nil) {
        self.message = message
        self.line = line
        self.column = column
        self.offset = offset
    }

    /// An error positioned at `token`.
    public init(_ message: String, at token: SQLToken) {
        self.init(message: message, line: token.line, column: token.column, offset: token.offset)
    }

    public var localizedDescription: String { message }
}

extension SQLParseError: CustomStringConvertible {
    public var description: String {
        guard let line, let column else { return message }
        return "\(message) at line \(line), column \(column)"
    }
}
