import Foundation

// MARK: - Query grammar (script mode)
//
// Advisory validation of `SELECT` statements for the editor's error markers:
// the select list, `FROM` with joins, `WHERE`, `GROUP BY`, `HAVING`,
// `ORDER BY`, `LIMIT`/`OFFSET`, set operations, CTEs, and subqueries.
//
// It is deliberately *lenient*. Every dialect has clauses this does not model
// — `FOR UPDATE`, `WINDOW`, `WITH (NOLOCK)`, `TABLESAMPLE`, index hints,
// `INTO OUTFILE`. On meeting a keyword it does not know at a clause boundary it
// stops validating that query and accepts the rest, because a false error
// marker on valid SQL is worse than a missed one. What it *does* catch is the
// common typo class: a misspelt clause keyword (`FRM`, `WHER`), which shows
// up as a bare word where only a keyword, comma, or the end could appear.

extension SQLExpressionParser {
    /// Validate `tokens` as one query statement (`SELECT`, `WITH …`,
    /// `VALUES`, or a parenthesised query).
    static func validateQuery(_ tokens: [SQLToken]) throws {
        var parser = SQLExpressionParser(tokens: tokens, mode: .script)
        try parser.parseQuery()
        if let extra = parser.current {
            throw SQLParseError("Unexpected `\(extra.text)`", at: extra)
        }
    }

    /// A `( query )` whose `(` is current.
    mutating func parseSubquery() throws {
        guard let open = current, open.isLeftParen else { return }
        advance()
        try parseQuery()
        try expectPunctuation(")", opener: open)
    }

    /// query := [WITH …] term ( (UNION | INTERSECT | EXCEPT) [ALL | DISTINCT] term )*
    mutating func parseQuery() throws {
        if current?.isWord("with") == true {
            try parseWithClause()
            guard let next = current,
                  next.isWord("select") || next.isWord("values") || next.isLeftParen
            else {
                // `WITH … INSERT/UPDATE/DELETE`: the CTEs are checked, the
                // data-modifying body is not.
                skipToEndOfLevel()
                return
            }
        }
        try parseQueryTerm()
        while let op = current,
              ["union", "intersect", "except", "minus"].contains(where: op.isWord)
        {
            advance()
            _ = consumeWord("all") || consumeWord("distinct")
            try parseQueryTerm()
        }
    }

    /// `WITH [RECURSIVE] name [(cols)] AS [NOT] [MATERIALIZED] ( query ), …`
    private mutating func parseWithClause() throws {
        let with = current!
        advance()
        _ = consumeWord("recursive")
        repeat {
            try parseName(context: with)
            if current?.isLeftParen == true { try skipGroup() }
            try expectWord("as", after: with)
            _ = consumeWord("not")
            _ = consumeWord("materialized")
            guard current?.isLeftParen == true else {
                throw unexpected("expected `(` to open the CTE body", context: with)
            }
            if opensSubquery() {
                try parseSubquery()
            } else {
                try skipGroup()
            }
        } while consumePunctuation(",")
    }

    /// One `SELECT` (or `VALUES`, or parenthesised query) and its clauses.
    private mutating func parseQueryTerm() throws {
        guard let first = current else {
            throw unexpected("expected a query")
        }
        if first.isLeftParen {
            try parseSubquery()
            try parseTrailingClauses()
            return
        }
        if first.isWord("values") {
            advance()
            repeat {
                guard let open = current, open.isLeftParen else {
                    throw unexpected("expected `(` after VALUES", context: first)
                }
                advance()
                try parseExpressionList(until: ")", opener: open)
            } while consumePunctuation(",")
            try parseTrailingClauses()
            return
        }
        guard first.isWord("select") else {
            throw unexpected("expected SELECT")
        }
        advance()
        try parseSelectModifiers()
        try parseSelectList(after: first)
        try parseTrailingClauses()
    }

    /// `DISTINCT [ON (…)]`, `ALL`, T-SQL `TOP n [PERCENT] [WITH TIES]`, and
    /// MySQL's `SQL_…` / `STRAIGHT_JOIN` hints.
    private mutating func parseSelectModifiers() throws {
        let mysqlHints = [
            "sql_calc_found_rows", "sql_no_cache", "sql_cache", "sql_small_result",
            "sql_big_result", "sql_buffer_result", "straight_join", "high_priority",
            "distinctrow",
        ]
        while let word = current {
            if word.isWord("distinct") {
                advance()
                if consumeWord("on") { try skipGroup() }
            } else if word.isWord("all") || mysqlHints.contains(where: word.isWord) {
                advance()
            } else if word.isWord("top") {
                advance()
                // Unparenthesised, TOP takes only a literal or variable —
                // parsing an expression would read `TOP 10 * FROM` as a
                // multiplication.
                if current?.isLeftParen == true {
                    try skipGroup()
                } else if let n = current, n.kind == .numericLiteral || n.kind == .bindParameter {
                    advance()
                } else {
                    throw unexpected("expected a row count after TOP", context: word)
                }
                _ = consumeWord("percent")
                if current?.isWord("with") == true, peek()?.isWord("ties") == true {
                    advance()
                    advance()
                }
            } else {
                return
            }
        }
    }

    /// item := `*` | expression [ [AS] alias ], comma-separated.
    private mutating func parseSelectList(after select: SQLToken) throws {
        repeat {
            guard let item = current else {
                throw unexpected("expected a select-list item", context: select)
            }
            if item.isOperator("*") {
                advance()
            } else {
                try parseExpression()
                try parseAlias()
            }
            try rejectStrayWord()
        } while consumePunctuation(",")
    }

    /// `[AS] alias`. An alias without `AS` must be a plain or quoted
    /// identifier; after `AS` any word, or a string (MySQL, SQL Server).
    private mutating func parseAlias() throws {
        if let asToken = current, asToken.isWord("as") {
            advance()
            guard let alias = current,
                  alias.isIdentifierLike || alias.kind == .keyword || alias.kind == .stringLiteral
            else {
                throw unexpected("expected an alias after AS", context: asToken)
            }
            advance()
        } else if let alias = current, alias.isIdentifierLike || alias.kind == .stringLiteral {
            advance()
        }
    }

    /// After a complete item, a bare word can only be a mistake: a misspelt
    /// keyword (`SELECT * FRM t`) or a missing comma (`SELECT a b c`).
    private mutating func rejectStrayWord() throws {
        guard let token = current else { return }
        switch token.kind {
        case .identifier, .quotedIdentifier, .stringLiteral, .numericLiteral, .bindParameter:
            throw SQLParseError(
                "Unexpected `\(token.text)` — a misspelt keyword or a missing comma?", at: token)
        default:
            return
        }
    }

    /// Clauses after the select list. Unknown keywords end validation of this
    /// query (see the note at the top of this file).
    private mutating func parseTrailingClauses() throws {
        while let token = current {
            if token.isRightParen || token.isSemicolon { return }
            guard token.kind == .keyword || token.kind == .identifier else {
                try rejectStrayWord()
                throw SQLParseError("Unexpected `\(token.text)`", at: token)
            }

            switch token.text.lowercased() {
            case "from":
                advance()
                try parseFromList(after: token)
            case "where", "having", "qualify":
                advance()
                try parseExpression()
            case "group":
                advance()
                try expectWord("by", after: token)
                try parseGroupingList(after: token)
            case "order":
                advance()
                try expectWord("by", after: token)
                try parseOrderList()
            case "limit":
                advance()
                if !consumeWord("all") { try parseValue(context: token) }
                if consumePunctuation(",") || consumeWord("offset") { try parseValue(context: token) }
            case "offset":
                advance()
                try parseValue(context: token)
                _ = consumeWord("rows") || consumeWord("row")
            case "union", "intersect", "except", "minus":
                return
            default:
                if token.kind == .identifier,
                   !Self.dialectClauseWords.contains(token.text.lowercased())
                {
                    // A bare word where a clause keyword belongs.
                    try rejectStrayWord()
                }
                // FETCH, FOR, INTO, WINDOW, OPTION, LOCK, …: accept the rest.
                skipToEndOfLevel()
                return
            }
        }
    }

    /// `FROM` items, separated by commas and joins.
    private mutating func parseFromList(after from: SQLToken) throws {
        repeat {
            try parseTableReference(after: from)
            while try parseJoin() {}
        } while consumePunctuation(",")
    }

    /// `[NATURAL] [INNER | LEFT | RIGHT | FULL | CROSS] [OUTER] JOIN ref
    /// [ON expr | USING (cols)]`, or `CROSS | OUTER APPLY ref`.
    /// Returns whether a join was consumed.
    private mutating func parseJoin() throws -> Bool {
        let start = index
        guard let first = current else { return false }
        _ = consumeWord("natural")
        _ = consumeWord("inner") || consumeWord("left") || consumeWord("right")
            || consumeWord("full") || consumeWord("cross")
        _ = consumeWord("outer")
        if consumeWord("join") || consumeWord("straight_join") {
            try parseTableReference(after: first)
            if let on = current, on.isWord("on") {
                advance()
                try parseExpression()
            } else if consumeWord("using") {
                try skipGroup()
            }
            return true
        }
        if consumeWord("apply") {
            try parseTableReference(after: first)
            return true
        }
        index = start
        return false
    }

    /// name [ (args) ] [ [AS] alias [ (cols) ] ], or ( query ) alias.
    private mutating func parseTableReference(after context: SQLToken) throws {
        _ = consumeWord("lateral") || consumeWord("only")
        guard let token = current else {
            throw unexpected("expected a table", context: context)
        }
        if token.isLeftParen {
            if opensSubquery() {
                try parseSubquery()
            } else {
                try skipGroup()  // a parenthesised join
            }
        } else {
            try parseName(context: context)
            if current?.isLeftParen == true { try skipGroup() }  // table function
        }

        if let alias = current, alias.isWord("as") {
            advance()
            try parseName(context: alias)
        } else if let alias = current, alias.isIdentifierLike,
                  !Self.dialectClauseWords.contains(alias.text.lowercased())
        {
            advance()
        } else {
            return
        }
        if current?.isLeftParen == true { try skipGroup() }  // column aliases
    }

    /// `GROUP BY` items, including `GROUPING SETS (…)` and MySQL's
    /// `WITH ROLLUP`.
    private mutating func parseGroupingList(after group: SQLToken) throws {
        repeat {
            if current?.isWord("grouping") == true, peek()?.isWord("sets") == true {
                advance()
                advance()
                try skipGroup()
            } else {
                try parseExpression()
            }
        } while consumePunctuation(",")
        if current?.isWord("with") == true,
           peek()?.isWord("rollup") == true || peek()?.isWord("cube") == true
        {
            advance()
            advance()
        }
    }

    /// `ORDER BY expr [ASC | DESC] [NULLS FIRST | LAST]`, comma-separated.
    private mutating func parseOrderList() throws {
        repeat {
            try parseExpression()
            _ = consumeWord("asc") || consumeWord("desc")
            if consumeWord("nulls") {
                _ = consumeWord("first") || consumeWord("last")
            }
        } while consumePunctuation(",")
    }

    /// Clause words some dialect does not reserve, so they lex as plain
    /// identifiers. Seeing one ends validation instead of raising an error.
    static let dialectClauseWords: Set<String> = [
        "tablesample", "window", "qualify", "sample", "pivot", "unpivot", "lock",
        "fetch", "for", "into", "option", "connect", "start", "returning", "partition",
        "use", "ignore", "force", "procedure",
    ]

    /// Advance to the `)` closing the current nesting level (not consumed),
    /// or to the end of input.
    mutating func skipToEndOfLevel() {
        var depth = 0
        while let token = current {
            if token.isLeftParen { depth += 1 }
            if token.isRightParen {
                if depth == 0 { return }
                depth -= 1
            }
            advance()
        }
    }
}
