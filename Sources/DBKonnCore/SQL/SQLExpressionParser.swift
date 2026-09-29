import Foundation

/// A recursive-descent parser for a single SQL value expression — the grammar
/// of a `WHERE` clause.
///
/// This is the parser behind the filter guard. It accepts everything the
/// filter bar generates (all 14 operators, `ESCAPE`, `LOWER(…)` wrapping,
/// `AND`/`OR` chains) plus ordinary hand-written predicates: arithmetic,
/// function calls, `CASE`, `CAST`, `::` casts, `IS [NOT] DISTINCT FROM`,
/// `BETWEEN`, row values, and typed literals such as `DATE '2024-01-01'`.
///
/// It deliberately does **not** accept subqueries. The only producer of
/// `WHERE` fragments is the structured filter compiler, which never emits one,
/// and refusing `SELECT` outright keeps the guard's reasoning simple: nothing
/// that parses here can read another table or open a second statement.
///
/// It validates structure only. It builds no AST, and does not type-check —
/// the server does that.
public struct SQLExpressionParser {
    /// How much of SQL the parser admits.
    public enum Mode: Sendable {
        /// The filter guard: a single expression, strictly parsed, with no
        /// subqueries.
        case filter
        /// Advisory editor validation: subqueries are allowed and parsed,
        /// function arguments are skipped rather than checked (they hold the
        /// most dialect-specific syntax — `EXTRACT(YEAR FROM …)`,
        /// `TRIM(BOTH …)` — and a false error marker is worse than none), and
        /// window/aggregate suffixes are understood.
        case script
    }

    let tokens: [SQLToken]
    var index: Int
    let mode: Mode

    /// - Parameter tokens: the expression's tokens, with comments and the
    ///   end-of-input marker already removed.
    public init(tokens: [SQLToken], mode: Mode = .filter) {
        self.tokens = tokens
        self.index = 0
        self.mode = mode
    }

    /// Parse the tokens as exactly one boolean expression.
    ///
    /// - Throws: ``SQLParseError`` at the first token that does not fit, or at
    ///   the end of the input when the expression stops early.
    public static func parseBooleanExpression(_ tokens: [SQLToken]) throws {
        var parser = SQLExpressionParser(tokens: tokens)
        guard !tokens.isEmpty else {
            throw SQLParseError(message: "Expected an expression")
        }
        try parser.parseExpression()
        if let extra = parser.current {
            throw SQLParseError("Unexpected `\(extra.text)` after a complete expression", at: extra)
        }
    }

    // MARK: - Cursor

    var current: SQLToken? { index < tokens.count ? tokens[index] : nil }

    func peek(_ ahead: Int = 1) -> SQLToken? {
        let j = index + ahead
        return j < tokens.count ? tokens[j] : nil
    }

    mutating func advance() { index += 1 }

    mutating func consumeWord(_ word: String) -> Bool {
        guard current?.isWord(word) == true else { return false }
        advance()
        return true
    }

    mutating func consumePunctuation(_ char: Character) -> Bool {
        guard current?.isPunctuation(char) == true else { return false }
        advance()
        return true
    }

    mutating func expectWord(_ word: String, after context: SQLToken) throws {
        guard consumeWord(word) else {
            throw unexpected("expected `\(word.uppercased())`", context: context)
        }
    }

    /// Step past a parenthesised group whose `(` is current, without looking
    /// inside it.
    mutating func skipGroup() throws {
        guard let open = current, open.isLeftParen else { return }
        var depth = 0
        while let token = current {
            if token.isLeftParen { depth += 1 }
            if token.isRightParen { depth -= 1 }
            advance()
            if depth == 0 { return }
        }
        throw SQLParseError("Unclosed `(`", at: open)
    }

    /// Whether the `(` at the cursor opens a subquery.
    func opensSubquery() -> Bool {
        guard current?.isLeftParen == true else { return false }
        var ahead = 1
        while peek(ahead)?.isLeftParen == true { ahead += 1 }
        guard let word = peek(ahead) else { return false }
        return word.isKeyword("select") || word.isKeyword("with") || word.isKeyword("values")
    }

    mutating func expectPunctuation(_ char: Character, opener: SQLToken) throws {
        guard consumePunctuation(char) else {
            if let token = current {
                throw SQLParseError("Expected `\(char)` but found `\(token.text)`", at: token)
            }
            throw SQLParseError("Unclosed `\(opener.text)`", at: opener)
        }
    }

    /// An error at the current token, or at the end of input after `context`.
    func unexpected(_ what: String, context: SQLToken? = nil) -> SQLParseError {
        if let token = current {
            return SQLParseError("Unexpected `\(token.text)`: \(what)", at: token)
        }
        let anchor = context ?? tokens.last
        guard let anchor else { return SQLParseError(message: "Unexpected end of expression") }
        return SQLParseError(
            message: "Unexpected end of expression after `\(anchor.text)`: \(what)",
            line: anchor.line, column: anchor.column, offset: anchor.offset
        )
    }

    // MARK: - Boolean layer

    /// expression := and ( (OR | XOR) and )*
    mutating func parseExpression() throws {
        try parseAnd()
        while current?.isWord("or") == true || current?.isWord("xor") == true {
            advance()
            try parseAnd()
        }
    }

    /// and := not ( AND not )*
    private mutating func parseAnd() throws {
        try parseNot()
        while consumeWord("and") {
            try parseNot()
        }
    }

    /// not := NOT not | predicate
    private mutating func parseNot() throws {
        if consumeWord("not") {
            try parseNot()
        } else {
            try parsePredicate()
        }
    }

    /// predicate := value ( comparison | IS … | [NOT] IN … | [NOT] BETWEEN … |
    ///              [NOT] LIKE … )*
    private mutating func parsePredicate() throws {
        try parseValue()

        while let token = current {
            // Postgres' `ISNULL` / `NOTNULL` postfix forms.
            if token.isWord("isnull") || token.isWord("notnull") {
                advance()
                continue
            }

            if token.isWord("is") {
                advance()
                _ = consumeWord("not")
                if consumeWord("distinct") {
                    try expectWord("from", after: token)
                    try parseValue()
                } else if let value = current,
                          ["null", "true", "false", "unknown"].contains(where: value.isWord)
                {
                    advance()
                } else {
                    throw unexpected("`IS` must be followed by NULL, TRUE, FALSE, or DISTINCT FROM",
                                     context: token)
                }
                continue
            }

            // Everything below may be negated: `NOT IN`, `NOT LIKE`, …
            var negation: SQLToken?
            if token.isWord("not"), let next = peek(), Self.negatablePredicates.contains(
                where: next.isWord)
            {
                negation = token
                advance()
            }
            guard let op = current else { break }

            if op.isWord("in") {
                advance()
                try parseInList(after: op)
            } else if op.isWord("between") {
                advance()
                _ = consumeWord("symmetric") || consumeWord("asymmetric")
                try parseValue()
                try expectWord("and", after: op)
                try parseValue()
            } else if Self.patternOperators.contains(where: op.isWord) {
                advance()
                if op.isWord("similar") { try expectWord("to", after: op) }
                try parseValue()
                if let escape = current, escape.isWord("escape") {
                    advance()
                    try parseValue(context: escape)
                }
            } else if negation != nil {
                throw unexpected("expected IN, BETWEEN, or LIKE after NOT", context: negation)
            } else {
                break
            }
        }
    }

    private static let negatablePredicates = [
        "in", "between", "like", "ilike", "rlike", "regexp", "glob", "match", "similar",
    ]

    private static let patternOperators = [
        "like", "ilike", "rlike", "regexp", "glob", "match", "similar",
    ]

    /// `IN ( value, … )`. A subquery is refused by the caller before parsing.
    private mutating func parseInList(after op: SQLToken) throws {
        guard let open = current, open.isLeftParen else {
            throw unexpected("`IN` must be followed by a parenthesised list", context: op)
        }
        if mode == .script, opensSubquery() {
            try parseSubquery()
            return
        }
        advance()
        try parseExpressionList(until: ")", opener: open)
    }

    // MARK: - Value layer

    /// value := unary ( binaryOperator unary )*
    mutating func parseValue(context: SQLToken? = nil) throws {
        try parseUnary(context: context)
        while let op = current {
            if op.kind == .operatorSymbol, op.text != "::" {
                advance()
                try parseUnary(context: op)
            } else if op.isWord("div") || op.isWord("mod") {
                // MySQL's keyword arithmetic operators.
                advance()
                try parseUnary(context: op)
            } else if op.isWord("collate") {
                advance()
                try parseName(context: op)
            } else if op.isWord("at"), peek()?.isWord("time") == true {
                // Postgres `ts AT TIME ZONE 'UTC'`.
                advance()
                advance()
                try expectWord("zone", after: op)
                try parseUnary(context: op)
            } else {
                break
            }
        }
    }

    /// unary := ('-' | '+' | '~' | '!') unary | primary postfix*
    private mutating func parseUnary(context: SQLToken?) throws {
        if let token = current, token.kind == .operatorSymbol,
           ["-", "+", "~", "!", "@", "|/", "||/"].contains(token.text)
        {
            advance()
            try parseUnary(context: token)
            return
        }
        try parsePrimary(context: context)
        try parsePostfix()
    }

    /// Postgres `::type` casts and `[i]` / `[a:b]` subscripts.
    private mutating func parsePostfix() throws {
        while let token = current {
            if token.isOperator("::") {
                advance()
                try parseTypeName(context: token)
            } else if token.isPunctuation("[") {
                // `a[1]`, `a[1:2]`, and `ARRAY[1, 2]`.
                advance()
                if !(current?.isPunctuation("]") ?? false) {
                    if !(current?.isPunctuation(":") ?? false) { try parseExpression() }
                    if consumePunctuation(":"), !(current?.isPunctuation("]") ?? false) {
                        try parseExpression()
                    }
                    while consumePunctuation(",") { try parseExpression() }
                }
                try expectPunctuation("]", opener: token)
            } else if token.isDot, let field = peek(), field.isIdentifierLike || field.isOperator("*") {
                // `(composite).field`
                advance()
                advance()
            } else {
                return
            }
        }
    }

    // MARK: - Primary layer

    private mutating func parsePrimary(context: SQLToken?) throws {
        guard let token = current else {
            throw unexpected("expected a value", context: context)
        }

        switch token.kind {
        case .numericLiteral, .stringLiteral, .bindParameter:
            advance()
            return
        case .punctuation where token.isLeftParen:
            if mode == .script, opensSubquery() {
                try parseSubquery()
                return
            }
            // A grouped expression or a row value: `(a, b) = (1, 2)`.
            advance()
            try parseExpressionList(until: ")", opener: token)
            return
        case .quotedIdentifier, .identifier, .keyword:
            break
        default:
            throw unexpected("expected a value", context: context)
        }

        // Literal keywords.
        if ["null", "true", "false", "unknown", "default"].contains(where: token.isWord) {
            advance()
            return
        }
        if token.isWord("case") {
            try parseCase()
            return
        }
        if (token.isWord("cast") || token.isWord("try_cast")), peek()?.isLeftParen == true {
            advance()
            let open = current!
            advance()
            try parseExpression()
            try expectWord("as", after: token)
            try parseTypeName(context: token)
            try expectPunctuation(")", opener: open)
            return
        }
        if token.isWord("interval"), let next = peek(), next.kind != .punctuation
            || !next.isLeftParen
        {
            // `INTERVAL '1 day'` (standard) or `INTERVAL 1 DAY` (MySQL).
            advance()
            try parseUnary(context: token)
            if let unit = current, unit.kind == .identifier || unit.kind == .keyword,
               Self.intervalUnits.contains(unit.text.lowercased())
            {
                advance()
            }
            return
        }
        // Typed literals: `DATE '2024-01-01'`, `TIMESTAMP '…'`.
        if token.kind != .quotedIdentifier, peek()?.kind == .stringLiteral,
           Self.typedLiteralPrefixes.contains(token.text.lowercased())
        {
            advance()
            advance()
            return
        }

        if mode == .script, token.isWord("exists"), peek()?.isLeftParen == true {
            advance()
            try parseSubquery()
            return
        }

        try parseName(context: context)

        // Function call.
        if let open = current, open.isLeftParen {
            if mode == .script {
                try skipGroup()
                try parseCallSuffixes()
            } else {
                advance()
                try parseArguments(opener: open)
            }
        }
    }

    /// `FILTER (WHERE …)`, `WITHIN GROUP (ORDER BY …)`, `OVER (…)` / `OVER w`,
    /// and MySQL's `MATCH (…) AGAINST (…)` after a function call.
    private mutating func parseCallSuffixes() throws {
        while let word = current {
            if (word.isWord("filter") || word.isWord("against")), peek()?.isLeftParen == true {
                advance()
                try skipGroup()
            } else if word.isWord("within"), peek()?.isWord("group") == true {
                advance()
                advance()
                try skipGroup()
            } else if word.isWord("over") {
                advance()
                if current?.isLeftParen == true {
                    try skipGroup()
                } else {
                    try parseName(context: word)
                }
            } else {
                return
            }
        }
    }

    /// A possibly qualified name: `col`, `t.col`, `schema.t.col`, `t.*`.
    mutating func parseName(context: SQLToken?) throws {
        guard let token = current, isNameToken(token) else {
            throw unexpected("expected a value", context: context)
        }
        advance()
        while let dot = current, dot.isDot {
            advance()
            if let star = current, star.isOperator("*") {
                advance()
                return
            }
            guard let part = current, isNameToken(part) || part.kind == .keyword else {
                throw unexpected("expected a name after `.`", context: dot)
            }
            advance()
        }
    }

    /// Whether `token` can be a column or function name. Quoted identifiers and
    /// plain words always can; a keyword can unless it is structural — so
    /// `LEFT(name, 3)` and a column called `key` parse, while `FROM` does not.
    func isNameToken(_ token: SQLToken) -> Bool {
        switch token.kind {
        case .identifier, .quotedIdentifier:
            return true
        case .keyword:
            let word = token.text.lowercased()
            if Self.structuralKeywords.contains(word) { return false }
            return true
        default:
            return false
        }
    }

    /// Function arguments: `()`, `(*)`, `(DISTINCT x)`, `(a, b, …)`.
    private mutating func parseArguments(opener: SQLToken) throws {
        if consumePunctuation(")") { return }
        if let star = current, star.isOperator("*"), peek()?.isRightParen == true {
            advance()
            advance()
            return
        }
        _ = consumeWord("distinct") || consumeWord("all")
        try parseExpressionList(until: ")", opener: opener)
    }

    /// `expr, expr, … <close>` with the opener already consumed.
    mutating func parseExpressionList(until close: Character, opener: SQLToken) throws {
        repeat {
            try parseExpression()
        } while consumePunctuation(",")
        try expectPunctuation(close, opener: opener)
    }

    /// `CASE [operand] WHEN … THEN … [ELSE …] END`
    private mutating func parseCase() throws {
        let caseToken = current!
        advance()
        if !(current?.isWord("when") ?? false) {
            try parseExpression()
        }
        guard current?.isWord("when") == true else {
            throw unexpected("`CASE` needs at least one WHEN", context: caseToken)
        }
        while let when = current, when.isWord("when") {
            advance()
            try parseExpression()
            try expectWord("then", after: when)
            try parseExpression()
        }
        if consumeWord("else") {
            try parseExpression()
        }
        try expectWord("end", after: caseToken)
    }

    /// A type name after `::` or `CAST(… AS`: one or more words
    /// (`double precision`, `character varying`), an optional `(n[, m])`, an
    /// optional `WITH[OUT] TIME ZONE`, and optional `[]` array markers.
    private mutating func parseTypeName(context: SQLToken) throws {
        guard let first = current, isNameToken(first) || first.kind == .keyword else {
            throw unexpected("expected a type name", context: context)
        }
        advance()
        while let dot = current, dot.isDot, let part = peek(), part.isIdentifierLike {
            advance()
            advance()
        }
        while let word = current, word.kind == .identifier || word.kind == .keyword,
              Self.typeNameContinuations.contains(word.text.lowercased())
        {
            advance()
        }
        if let open = current, open.isLeftParen {
            advance()
            repeat {
                guard let arg = current, arg.kind == .numericLiteral
                    || arg.isWord("max") || arg.kind == .identifier
                else { throw unexpected("expected a type modifier", context: open) }
                advance()
            } while consumePunctuation(",")
            try expectPunctuation(")", opener: open)
        }
        if let with = current, with.isWord("with") || with.isWord("without"),
           peek()?.isWord("time") == true
        {
            advance()
            advance()
            try expectWord("zone", after: with)
        }
        while let open = current, open.isPunctuation("[") {
            advance()
            if let n = current, n.kind == .numericLiteral { advance() }
            try expectPunctuation("]", opener: open)
        }
    }

    // MARK: - Word lists

    /// Keywords that shape an expression or a statement and therefore can never
    /// stand in for a name. Anything else a dialect reserves (`LEFT`, `KEY`,
    /// `ROWS`, …) is accepted as a name, since it is either a function or a
    /// column the user legitimately has.
    static let structuralKeywords: Set<String> = [
        "and", "or", "not", "is", "in", "between", "like", "ilike", "escape",
        "select", "from", "where", "group", "having", "order", "limit", "offset", "fetch",
        "union", "intersect", "except", "into", "values", "as", "on", "using", "join",
        "inner", "outer", "cross", "natural", "case", "when", "then", "else", "end",
        "null", "true", "false", "distinct", "all", "insert", "update", "delete",
        "merge", "create", "alter", "drop", "truncate", "grant", "with", "set",
        "returning", "window", "over", "exists",
    ]

    private static let typedLiteralPrefixes: Set<String> = [
        "date", "time", "timestamp", "timestamptz", "timetz", "datetime",
    ]

    private static let typeNameContinuations: Set<String> = [
        "precision", "varying", "unsigned", "signed", "zerofill", "integer", "int",
    ]

    private static let intervalUnits: Set<String> = [
        "microsecond", "second", "minute", "hour", "day", "week", "month", "quarter", "year",
        "second_microsecond", "minute_microsecond", "minute_second", "hour_microsecond",
        "hour_second", "hour_minute", "day_microsecond", "day_second", "day_minute",
        "day_hour", "year_month",
    ]
}
