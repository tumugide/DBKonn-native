import Foundation

/// The kind of statement, from its leading keyword. Used by the editor to
/// label result tabs.
public enum SQLStatementKind: String, Sendable, Equatable {
    case select
    case insert
    case update
    case delete
    case create
    case alter
    case drop
    case truncate
    case merge
    case with
    case show
    case explain
    case describe
    case call
    case set
    case transaction
    case grant
    case other
}

/// A deliberately narrow SQL parser.
///
/// ## Why this is narrow
///
/// The Rust app used `sqlparser`, a full SQL grammar for every dialect.
/// Nothing comparable exists for Swift, and porting one is out of proportion
/// to what the app needs. This parser guarantees exactly three things:
///
/// 1. **A statement boundary is where it appears to be.** Statements split on
///    top-level semicolons; the tokenizer guarantees a `;` inside a literal,
///    quoted identifier, or comment never splits.
/// 2. **A `WHERE` fragment is exactly one well-formed boolean expression** with
///    no terminator, comment, or subquery. This is the security-critical
///    property, enforced by ``SQLExpressionParser`` via
///    ``SQLValidator/validateWhereClause(_:engine:)`` — SQL Server's batch
///    path executes stacked statements.
/// 3. **An editor-visible syntax error has a usable line and column.** Script
///    validation catches the mistakes a user makes mid-edit — a misspelt
///    leading keyword, unbalanced parentheses, an unterminated literal, a
///    dangling operator — and positions them.
///
/// It does not build an AST for whole statements, and it does not validate
/// every clause of all four dialects. The server remains the authority on
/// whether a statement is valid; script validation is advisory.
public struct SQLParser: Sendable {
    public let dialect: DbEngine

    public init(dialect: DbEngine) {
        self.dialect = dialect
    }

    /// Every token, comments and the trailing ``SQLTokenKind/endOfInput``
    /// included. Callers checking for comments (the filter guard) must use
    /// this rather than ``tokens(for:)``, which would hide exactly what they
    /// are looking for.
    public func allTokens(for sql: String) -> [SQLToken] {
        SQLTokenizer(dialect: dialect).tokenize(sql)
    }

    /// Tokens with comments and the end-of-input marker removed.
    public func tokens(for sql: String) -> [SQLToken] {
        allTokens(for: sql).filter { $0.kind != .comment && $0.kind != .endOfInput }
    }

    /// The kind of the first statement at or after UTF-16 `offset`, ignoring
    /// leading comments. `nil` when the next token cannot start a statement.
    public func statementKind(at offset: Int, in sql: String) -> SQLStatementKind? {
        guard let first = tokens(for: sql).first(where: { $0.offset >= offset }),
              first.kind == .keyword || first.kind == .identifier
        else { return nil }
        let word = first.text.lowercased()
        switch word {
        case "begin", "start", "commit", "rollback", "savepoint", "release":
            return .transaction
        case "desc":
            return .describe
        case "exec", "execute":
            return .call
        default:
            return SQLStatementKind(rawValue: word) ?? .other
        }
    }

    /// Split a script into statements and check each one's overall shape.
    ///
    /// The whole script is tokenized once, so every reported line and column
    /// is absolute: a marker for an error in the third statement lands on the
    /// right editor line.
    ///
    /// - Throws: ``SQLParseError`` positioned at the offending token.
    @discardableResult
    public func parse(_ sql: String) throws -> [SQLStatementSpan] {
        let all = allTokens(for: sql)
        try rejectUnterminated(all)
        let statements = SQLStatementSplitter.split(sql, tokens: all)
        for statement in statements {
            try validateShape(Array(statement.tokens))
        }
        return statements.map(\.span)
    }

    // MARK: - Statement shape

    /// Words that can begin a statement in at least one supported dialect.
    private static let leadingKeywords: Set<String> = [
        // Standard and near-universal.
        "select", "with", "insert", "update", "delete", "merge", "values", "table",
        "create", "alter", "drop", "truncate", "rename", "comment",
        "grant", "revoke", "begin", "start", "commit", "rollback", "savepoint", "release",
        "explain", "analyze", "analyse", "describe", "desc", "show", "set", "reset", "use",
        "call", "prepare", "execute", "deallocate",
        // Postgres.
        "copy", "do", "vacuum", "cluster", "reindex", "refresh", "listen", "notify",
        "unlisten", "discard", "lock", "checkpoint", "security", "import", "load", "abort",
        "end", "fetch", "move", "close", "declare",
        // MySQL / MariaDB.
        "replace", "handler", "optimize", "repair", "check", "checksum", "flush", "kill",
        "unlock", "purge", "install", "uninstall", "xa", "signal", "resignal", "get",
        // SQLite.
        "pragma", "attach", "detach",
        // SQL Server (T-SQL batches).
        "exec", "if", "while", "print", "raiserror", "throw", "waitfor", "dbcc", "backup",
        "restore", "open", "deny", "bulk", "go", "try", "catch", "return", "break",
        "continue", "goto", "enable", "disable", "receive", "send", "readtext",
        "writetext", "updatetext", "setuser", "shutdown", "revert",
    ]

    private func validateShape(_ tokens: [SQLToken]) throws {
        guard let first = tokens.first else { return }

        switch first.kind {
        case .keyword, .identifier:
            if !Self.leadingKeywords.contains(first.text.lowercased()) {
                throw SQLParseError("Expected a SQL statement, found `\(first.text)`", at: first)
            }
        case .punctuation where first.isLeftParen:
            // `(SELECT 1) UNION (SELECT 2)` is a valid query; a parenthesised
            // anything-else is not a statement.
            let next = tokens.dropFirst().first { !$0.isLeftParen }
            if !(next?.isKeyword("select") ?? false) && !(next?.isKeyword("with") ?? false)
                && !(next?.isKeyword("values") ?? false)
            {
                throw SQLParseError("Expected a SQL statement, found `(`", at: first)
            }
        default:
            throw SQLParseError("Expected a SQL statement, found `\(first.text)`", at: first)
        }

        try validateBalancedGrouping(tokens)
        try validateNotTruncated(tokens)

        // Queries get clause-level checking; other statements only the shape
        // checks above.
        if first.isKeyword("select") || first.isKeyword("with") || first.isLeftParen {
            try SQLExpressionParser.validateQuery(tokens)
        }
    }

    /// Reject an unterminated string, quoted identifier, or block comment. The
    /// tokenizer runs such a token to the end of input, so everything after it
    /// would otherwise silently vanish into it.
    private func rejectUnterminated(_ tokens: [SQLToken]) throws {
        guard let bad = tokens.first(where: { !$0.isTerminated }) else { return }
        let what =
            switch bad.kind {
            case .comment: "block comment"
            case .quotedIdentifier: "quoted identifier"
            default: "string literal"
            }
        throw SQLParseError("Unterminated \(what)", at: bad)
    }

    /// Parentheses and brackets must nest. Reported at the unmatched closer, or
    /// at the opener that was never closed.
    private func validateBalancedGrouping(_ tokens: [SQLToken]) throws {
        var open: [SQLToken] = []
        for token in tokens where token.kind == .punctuation {
            switch token.text {
            case "(", "[":
                open.append(token)
            case ")", "]":
                let expected = token.text == ")" ? "(" : "["
                guard let top = open.popLast(), top.text == expected else {
                    throw SQLParseError("Unmatched `\(token.text)`", at: token)
                }
            default:
                break
            }
        }
        if let unclosed = open.last {
            throw SQLParseError("Unclosed `\(unclosed.text)`", at: unclosed)
        }
    }

    /// Reject a statement that visibly stops mid-expression: a trailing binary
    /// operator, a dangling `AND`, a trailing comma. A cheap guard for the
    /// mid-edit case, not grammar validation.
    private static let danglingKeywords: Set<String> = [
        "and", "or", "not", "like", "ilike", "in", "is", "between", "as", "on", "using",
        "set", "values", "into", "from", "where", "by", "select", "when", "then", "case",
        "else", "with", "join", "having", "union", "intersect", "except",
    ]

    private func validateNotTruncated(_ tokens: [SQLToken]) throws {
        guard let last = tokens.last else { return }
        let truncated =
            (last.kind == .operatorSymbol && last.text != "*")
            || last.isComma
            || (last.kind == .keyword && Self.danglingKeywords.contains(last.text.lowercased()))
        if truncated {
            throw SQLParseError(
                "Unexpected end of statement: incomplete after `\(last.text)`", at: last)
        }
    }
}
