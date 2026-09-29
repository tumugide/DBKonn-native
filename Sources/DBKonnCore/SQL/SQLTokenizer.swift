import Foundation

/// A dialect-aware SQL lexer.
///
/// One tokenizer serves three consumers: the editor's syntax highlighter, the
/// statement splitter, and the validator. That is deliberate — it guarantees
/// the highlighter and the validator can never disagree about where a string
/// literal or a comment ends.
///
/// The scan runs over UTF-16 code units. Every character with syntactic
/// meaning in SQL is ASCII, so nothing is lost, and offsets come out in the
/// unit `NSTextView` uses.
public struct SQLTokenizer: Sendable {
    public let dialect: DbEngine
    private let keywords: Set<String>

    public init(dialect: DbEngine) {
        self.dialect = dialect
        self.keywords = SQLKeywords.keywords(for: dialect)
    }

    /// Tokenize `sql`. The result always ends with one ``SQLTokenKind/endOfInput``
    /// token positioned just past the last character.
    public func tokenize(_ sql: String) -> [SQLToken] {
        var scanner = Scanner(dialect: dialect, keywords: keywords, units: Array(sql.utf16))
        return scanner.run()
    }
}

// MARK: - Scanner

/// Mutable cursor over the source. Internal to the tokenizer.
private struct Scanner {
    let dialect: DbEngine
    let keywords: Set<String>
    let units: [UInt16]

    var i = 0
    var line = 1
    var column = 1
    var out: [SQLToken] = []

    init(dialect: DbEngine, keywords: Set<String>, units: [UInt16]) {
        self.dialect = dialect
        self.keywords = keywords
        self.units = units
    }

    // MARK: Cursor

    var atEnd: Bool { i >= units.count }

    func peek(_ ahead: Int = 0) -> UInt16? {
        let j = i + ahead
        return j >= 0 && j < units.count ? units[j] : nil
    }

    func peekIs(_ ahead: Int, _ c: Unicode.Scalar) -> Bool {
        peek(ahead) == UInt16(c.value)
    }

    func peekSatisfies(_ ahead: Int, _ predicate: (UInt16) -> Bool) -> Bool {
        peek(ahead).map(predicate) ?? false
    }

    mutating func advance(_ n: Int = 1) {
        var remaining = n
        while remaining > 0 && i < units.count {
            let u = units[i]
            if u == LF {
                line += 1
                column = 1
            } else if !UTF16.isTrailSurrogate(u) {
                // A surrogate pair is one scalar, so only its lead advances
                // the column.
                column += 1
            }
            i += 1
            remaining -= 1
        }
    }

    func text(_ start: Int, _ end: Int) -> String {
        String(decoding: units[start..<end], as: UTF16.self)
    }

    mutating func emit(
        _ kind: SQLTokenKind, from start: Int, line startLine: Int, column startColumn: Int,
        value: String? = nil, terminated: Bool = true
    ) {
        out.append(
            SQLToken(
                kind: kind, text: text(start, i), value: value,
                line: startLine, column: startColumn,
                offset: start, length: i - start, isTerminated: terminated
            )
        )
    }

    // MARK: Main loop

    mutating func run() -> [SQLToken] {
        while !atEnd {
            let start = i, startLine = line, startColumn = column
            let c = units[i]

            if isWhitespace(c) {
                advance()
                continue
            }

            // `--` line comment. Checked before operators so `1=1--x` cannot
            // hide a comment inside an operator run.
            if c == MINUS, peekIs(1, "-") {
                skipToEndOfLine()
                emit(.comment, from: start, line: startLine, column: startColumn)
                continue
            }

            // `#` line comment: MySQL only. MySQL treats `#` as a comment
            // anywhere, so no position heuristic is safe here — `1=1#x` must be
            // seen as a comment by the filter guard exactly as the server
            // would see it. Postgres' `#` operators never reach this branch.
            if c == HASH, dialect == .mysql {
                skipToEndOfLine()
                emit(.comment, from: start, line: startLine, column: startColumn)
                continue
            }

            // `/* … */` block comment. MySQL's executable `/*! … */` form is a
            // comment here too; the filter guard rejects every comment, so it
            // cannot smuggle a statement past validation.
            if c == SLASH, peekIs(1, "*") {
                advance(2)
                var terminated = false
                while !atEnd {
                    if units[i] == STAR, peekIs(1, "/") {
                        advance(2)
                        terminated = true
                        break
                    }
                    advance()
                }
                emit(.comment, from: start, line: startLine, column: startColumn,
                     terminated: terminated)
                continue
            }

            // Postgres dollar-quoted string: `$$ … $$` or `$tag$ … $tag$`.
            if c == DOLLAR, dialect == .postgres, let tag = dollarQuoteTag(at: i) {
                advance(tag.count)
                let bodyStart = i
                var bodyEnd = units.count
                var terminated = false
                while !atEnd {
                    if units[i] == DOLLAR, dollarQuoteTag(at: i) == tag {
                        bodyEnd = i
                        advance(tag.count)
                        terminated = true
                        break
                    }
                    advance()
                }
                emit(.stringLiteral, from: start, line: startLine, column: startColumn,
                     value: text(bodyStart, min(bodyEnd, units.count)), terminated: terminated)
                continue
            }

            // Prefixed strings: `E'…'` `N'…'` `X'…'` `B'…'` `U&'…'`.
            if let prefix = stringPrefix(at: i) {
                advance(prefix.length)
                let (value, terminated) = scanQuoted(
                    quote: QUOTE, backslashEscapes: prefix.backslashEscapes)
                emit(.stringLiteral, from: start, line: startLine, column: startColumn,
                     value: value, terminated: terminated)
                continue
            }

            // Single-quoted string. MySQL treats `\` as an escape by default
            // (unless NO_BACKSLASH_ESCAPES is set, which is not observable
            // here, so the conservative reading is the default one).
            if c == QUOTE {
                let (value, terminated) = scanQuoted(
                    quote: QUOTE, backslashEscapes: dialect == .mysql)
                emit(.stringLiteral, from: start, line: startLine, column: startColumn,
                     value: value, terminated: terminated)
                continue
            }

            // Double-quoted: an identifier everywhere except MySQL, where it is
            // a string literal with the same escaping as `'…'`.
            if c == DQUOTE {
                let isMySQL = dialect == .mysql
                let (value, terminated) = scanQuoted(quote: DQUOTE, backslashEscapes: isMySQL)
                emit(isMySQL ? .stringLiteral : .quotedIdentifier,
                     from: start, line: startLine, column: startColumn,
                     value: value, terminated: terminated)
                continue
            }

            if c == BACKTICK, dialect == .mysql || dialect == .sqlite {
                let (value, terminated) = scanQuoted(quote: BACKTICK, backslashEscapes: false)
                emit(.quotedIdentifier, from: start, line: startLine, column: startColumn,
                     value: value, terminated: terminated)
                continue
            }

            if c == LBRACKET, dialect == .mssql || dialect == .sqlite {
                let (value, terminated) = scanBracketed()
                emit(.quotedIdentifier, from: start, line: startLine, column: startColumn,
                     value: value, terminated: terminated)
                continue
            }

            if isDigit(c) || (c == DOT && peekSatisfies(1, isDigit) && !previousIsValue) {
                scanNumber()
                emit(.numericLiteral, from: start, line: startLine, column: startColumn)
                continue
            }

            if let kind = scanParameterOrVariable() {
                emit(kind, from: start, line: startLine, column: startColumn)
                continue
            }

            if isIdentifierStart(c) {
                while !atEnd, isIdentifierPart(units[i]) { advance() }
                let word = text(start, i)
                emit(keywords.contains(word.lowercased()) ? .keyword : .identifier,
                     from: start, line: startLine, column: startColumn)
                continue
            }

            // `::` (Postgres cast) and `:=` (assignment) are single operators.
            if c == COLON, peekIs(1, ":") || peekIs(1, "=") {
                advance(2)
                emit(.operatorSymbol, from: start, line: startLine, column: startColumn)
                continue
            }

            if isPunctuation(c) {
                advance()
                emit(.punctuation, from: start, line: startLine, column: startColumn)
                continue
            }

            if isOperatorChar(c) {
                scanOperator()
                emit(.operatorSymbol, from: start, line: startLine, column: startColumn)
                continue
            }

            // Unrecognised character: surface it as an operator so the parser
            // reports a position for it rather than silently dropping it.
            advance(UTF16.isLeadSurrogate(c) ? 2 : 1)
            emit(.operatorSymbol, from: start, line: startLine, column: startColumn)
        }

        out.append(
            SQLToken(
                kind: .endOfInput, text: "", line: line, column: column,
                offset: units.count, length: 0
            )
        )
        return out
    }

    // MARK: Character classes

    /// Letters, `_`, and anything non-ASCII (every engine accepts Unicode
    /// letters in unquoted identifiers). MySQL also allows a leading `$`;
    /// SQL Server's `#temp` / `##global` temporary tables start with `#`.
    func isIdentifierStart(_ u: UInt16) -> Bool {
        if isASCIILetter(u) || u == UNDERSCORE { return true }
        if u >= 0x80 { return !isWhitespace(u) }
        if u == DOLLAR { return dialect == .mysql }
        if u == HASH { return dialect == .mssql }
        return false
    }

    func isIdentifierPart(_ u: UInt16) -> Bool {
        isIdentifierStart(u) || isDigit(u) || u == DOLLAR || (u == HASH && dialect == .mssql)
    }

    func isPunctuation(_ u: UInt16) -> Bool {
        switch u {
        case COMMA, SEMICOLON, LPAREN, RPAREN, DOT, LBRACE, RBRACE, LBRACKET, RBRACKET, COLON:
            true
        default:
            false
        }
    }

    /// Whether the previous token ends a value, so a following `.5` is member
    /// access rather than a number.
    var previousIsValue: Bool {
        guard let last = out.last(where: { $0.kind != .comment }) else { return false }
        switch last.kind {
        case .identifier, .quotedIdentifier, .numericLiteral, .stringLiteral, .bindParameter:
            return true
        case .punctuation:
            return last.isRightParen || last.isPunctuation("]")
        default:
            return false
        }
    }

    // MARK: Scanners

    mutating func skipToEndOfLine() {
        while !atEnd, units[i] != LF { advance() }
    }

    /// Reads a quoted body whose opening delimiter is at the cursor. A doubled
    /// delimiter is an escaped delimiter in every dialect.
    mutating func scanQuoted(quote: UInt16, backslashEscapes: Bool) -> (String, Bool) {
        advance()  // opening delimiter
        var value: [UInt16] = []
        while !atEnd {
            let c = units[i]
            if c == BACKSLASH, backslashEscapes {
                advance()
                guard let escaped = peek() else { break }
                value.append(contentsOf: unescape(escaped))
                advance()
                continue
            }
            if c == quote {
                if peek(1) == quote {
                    value.append(quote)
                    advance(2)
                    continue
                }
                advance()
                return (String(decoding: value, as: UTF16.self), true)
            }
            value.append(c)
            advance()
        }
        return (String(decoding: value, as: UTF16.self), false)
    }

    /// `[name]`, with `]]` as the escaped closing bracket.
    mutating func scanBracketed() -> (String, Bool) {
        advance()  // `[`
        var value: [UInt16] = []
        while !atEnd {
            let c = units[i]
            if c == RBRACKET {
                if peek(1) == RBRACKET {
                    value.append(RBRACKET)
                    advance(2)
                    continue
                }
                advance()
                return (String(decoding: value, as: UTF16.self), true)
            }
            value.append(c)
            advance()
        }
        return (String(decoding: value, as: UTF16.self), false)
    }

    /// A string-literal prefix at `j`: `E'` (Postgres escape string), `N'`
    /// (national), `X'` (hex blob), `B'` (bit string), `U&'` (Postgres
    /// Unicode escapes). Not a prefix when it is the tail of a longer word.
    func stringPrefix(at j: Int) -> (length: Int, backslashEscapes: Bool)? {
        if j > 0, isIdentifierPart(units[j - 1]) { return nil }
        let c = units[j] | 0x20  // ASCII lowercase
        if c == 0x75 /* u */, dialect == .postgres, peekIs(1, "&"), peekIs(2, "'") {
            return (2, false)
        }
        guard peekIs(1, "'") else { return nil }
        switch c {
        case 0x65 /* e */: return dialect == .postgres ? (1, true) : nil
        case 0x6E /* n */: return (1, dialect == .mysql)
        case 0x78 /* x */: return (1, false)
        case 0x62 /* b */: return dialect == .mssql ? nil : (1, false)
        default: return nil
        }
    }

    /// The dollar-quote delimiter (`$$` or `$tag$`) starting at `j`, or `nil`
    /// when the `$` starts something else such as a `$1` bind parameter.
    ///
    /// The tag excludes `$`, which is otherwise an identifier character —
    /// without that, `$$` would swallow its own closing `$`.
    func dollarQuoteTag(at j: Int) -> [UInt16]? {
        var k = j + 1
        if k < units.count, isDigit(units[k]) { return nil }
        while k < units.count, units[k] != DOLLAR, isIdentifierPart(units[k]) { k += 1 }
        guard k < units.count, units[k] == DOLLAR else { return nil }
        return Array(units[j...k])
    }

    mutating func scanNumber() {
        // Hex (`0x1F`) and binary (`0b101`) literals.
        if units[i] == 0x30, let n = peek(1), n | 0x20 == 0x78, peekSatisfies(2, isHexDigit) {
            advance(2)
            while !atEnd, isHexDigit(units[i]) { advance() }
            return
        }
        if units[i] == 0x30, let n = peek(1), n | 0x20 == 0x62, dialect != .mssql,
           let d = peek(2), d == 0x30 || d == 0x31
        {
            advance(2)
            while !atEnd, units[i] == 0x30 || units[i] == 0x31 { advance() }
            return
        }
        while !atEnd, isDigit(units[i]) || units[i] == UNDERSCORE { advance() }
        // Fractional part. `1.` is a valid number; `t.col` never reaches here
        // because it starts with an identifier.
        if !atEnd, units[i] == DOT, !peekSatisfies(1, { isIdentifierStart($0) }) {
            advance()
            while !atEnd, isDigit(units[i]) { advance() }
        }
        // Exponent, only when well-formed so `1e` stays `1` followed by `e`.
        if let e = peek(), e | 0x20 == 0x65 {
            var look = 1
            if let s = peek(1), s == PLUS || s == MINUS { look = 2 }
            if let d = peek(look), isDigit(d) {
                advance(look)
                while !atEnd, isDigit(units[i]) { advance() }
            }
        }
    }

    /// Bind parameters and session variables. Returns the token kind when one
    /// was consumed.
    mutating func scanParameterOrVariable() -> SQLTokenKind? {
        let c = units[i]
        switch c {
        case QUESTION:
            // Postgres `?|` / `?&` are JSONB operators, not parameters.
            if dialect == .postgres, let n = peek(1), n == PIPE || n == AMP { return nil }
            advance()
            return .bindParameter
        case DOLLAR:
            guard peekSatisfies(1, isDigit) else { return nil }
            advance()
            while !atEnd, isDigit(units[i]) { advance() }
            return .bindParameter
        case AT:
            // Postgres uses `@` only as an operator (`@>`, `<@`, `@@`).
            guard dialect != .postgres else { return nil }
            if peekIs(1, "@"), peekSatisfies(2, { isIdentifierStart($0) }) {
                // `@@ROWCOUNT` / `@@global.x`: a server variable, not a bind.
                advance(2)
                while !atEnd, isIdentifierPart(units[i]) { advance() }
                return .identifier
            }
            guard peekSatisfies(1, { isIdentifierStart($0) }) else { return nil }
            advance()
            while !atEnd, isIdentifierPart(units[i]) { advance() }
            return .bindParameter
        case COLON:
            // `:name` is a named parameter (SQLite, and client-side elsewhere).
            guard peekSatisfies(1, { isIdentifierStart($0) }) else { return nil }
            advance()
            while !atEnd, isIdentifierPart(units[i]) { advance() }
            return .bindParameter
        default:
            return nil
        }
    }

    /// A run of operator characters, stopping before anything that starts a
    /// comment and trimming a trailing `+`/`-` so `a=-1` lexes as `=` then
    /// `-1` (the Postgres rule, applied to every dialect).
    mutating func scanOperator() {
        let start = i
        while !atEnd, isOperatorChar(units[i]) {
            if units[i] == MINUS, peekIs(1, "-") { break }
            if units[i] == SLASH, peekIs(1, "*") { break }
            if units[i] == HASH, dialect == .mysql { break }
            if i > start, units[i] == QUESTION { break }
            advance()
        }
        guard i - start > 1 else { return }
        let run = units[start..<i]
        let last = run.last!
        if last == PLUS || last == MINUS {
            let special: Set<UInt16> = [TILDE, BANG, AT, HASH, PERCENT, CARET, AMP, PIPE, QUESTION]
            if !run.contains(where: special.contains) {
                // Back off to the longest prefix not ending in `+`/`-`.
                var end = i
                while end - start > 1, units[end - 1] == PLUS || units[end - 1] == MINUS {
                    end -= 1
                }
                rewind(to: end)
            }
        }
    }

    /// Move the cursor back within the current line. Only used to shorten an
    /// operator run, which never spans a newline.
    mutating func rewind(to j: Int) {
        column -= i - j
        i = j
    }

    func unescape(_ u: UInt16) -> [UInt16] {
        switch u {
        case 0x6E: [LF]  // n
        case 0x74: [0x09]  // t
        case 0x72: [0x0D]  // r
        case 0x30: [0x00]  // 0
        case 0x62: [0x08]  // b
        case 0x5A: [0x1A]  // Z
        default: [u]
        }
    }
}

// MARK: - Character classes

private func isWhitespace(_ u: UInt16) -> Bool {
    switch u {
    case 0x20, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0xA0, 0x1680, 0x2000...0x200A,
         0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF:
        true
    default:
        false
    }
}

private func isDigit(_ u: UInt16) -> Bool { u >= 0x30 && u <= 0x39 }

private func isHexDigit(_ u: UInt16) -> Bool {
    isDigit(u) || (u >= 0x41 && u <= 0x46) || (u >= 0x61 && u <= 0x66)
}

private func isASCIILetter(_ u: UInt16) -> Bool {
    (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A)
}

private func isOperatorChar(_ u: UInt16) -> Bool {
    switch u {
    case PLUS, MINUS, STAR, SLASH, PERCENT, LT, GT, EQ, BANG, TILDE, AMP, PIPE, CARET,
         HASH, AT, QUESTION:
        true
    default:
        false
    }
}

// MARK: - Code units

private let LF: UInt16 = 0x0A
private let BANG: UInt16 = 0x21
private let DQUOTE: UInt16 = 0x22
private let HASH: UInt16 = 0x23
private let DOLLAR: UInt16 = 0x24
private let PERCENT: UInt16 = 0x25
private let AMP: UInt16 = 0x26
private let QUOTE: UInt16 = 0x27
private let LPAREN: UInt16 = 0x28
private let RPAREN: UInt16 = 0x29
private let STAR: UInt16 = 0x2A
private let PLUS: UInt16 = 0x2B
private let COMMA: UInt16 = 0x2C
private let MINUS: UInt16 = 0x2D
private let DOT: UInt16 = 0x2E
private let SLASH: UInt16 = 0x2F
private let COLON: UInt16 = 0x3A
private let SEMICOLON: UInt16 = 0x3B
private let LT: UInt16 = 0x3C
private let EQ: UInt16 = 0x3D
private let GT: UInt16 = 0x3E
private let QUESTION: UInt16 = 0x3F
private let AT: UInt16 = 0x40
private let LBRACKET: UInt16 = 0x5B
private let BACKSLASH: UInt16 = 0x5C
private let RBRACKET: UInt16 = 0x5D
private let CARET: UInt16 = 0x5E
private let UNDERSCORE: UInt16 = 0x5F
private let BACKTICK: UInt16 = 0x60
private let LBRACE: UInt16 = 0x7B
private let PIPE: UInt16 = 0x7C
private let RBRACE: UInt16 = 0x7D
private let TILDE: UInt16 = 0x7E
