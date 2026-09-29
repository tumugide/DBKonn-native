import Foundation

/// SQL validation: advisory script checks for the editor, and the filter guard.
///
/// ## The filter guard
///
/// The filter bar compiles structured rules into a `WHERE` fragment, which is
/// interpolated into a generated `SELECT … WHERE <fragment>` (and the matching
/// `COUNT(*)`). It is built by trusted code, but it is an interpolation sink —
/// and on SQL Server, whose batch path executes stacked statements, a fragment
/// that escapes its slot is code execution. So it is treated as untrusted and
/// gated here before it reaches a driver.
///
/// The Rust guard wrapped the fragment in `SELECT 1 FROM t WHERE …` and asked
/// `sqlparser` whether that was exactly one statement. This one is stricter:
///
/// * no statement terminator, so a stacked statement cannot survive;
/// * no comment of any kind — which also neutralises MySQL's executable
///   `/*! … */` form, and a `--` that would swallow the generated
///   `ORDER BY` / `LIMIT` tail;
/// * no subquery or set operation (`SELECT`, `FROM`, `UNION`, `INTO`, …);
/// * no unterminated literal;
/// * and what remains must parse as exactly one boolean expression.
///
/// Parameter binding is the primary defence for values; this is the backstop
/// for the one place binding cannot reach.
public enum SQLValidator {
    /// Validate a script for the editor, reporting a position on failure.
    ///
    /// Advisory only: the UI marks the error but still lets the user run the
    /// statement, because the server may accept dialect this parser does not
    /// model.
    public static func validateSQL(_ sql: String, engine: DbEngine) -> Result<Void, SQLParseError> {
        do {
            try SQLParser(dialect: engine).parse(sql)
            return .success(())
        } catch let error as SQLParseError {
            return .failure(error)
        } catch {
            return .failure(SQLParseError(message: "\(error)"))
        }
    }

    /// Keywords that could open a second query or redirect output. A quoted
    /// identifier with one of these names is a `.quotedIdentifier` token, not
    /// a keyword, and is unaffected.
    private static let forbiddenFilterWords: Set<String> = [
        "select", "from", "union", "intersect", "except", "into", "exists", "values",
        "table", "insert", "update", "delete", "merge", "drop", "create", "alter",
        "truncate", "exec", "execute", "call", "declare", "waitfor", "shutdown",
        "grant", "revoke",
    ]

    /// Validate a `WHERE` clause fragment.
    ///
    /// - Returns: `.success` for an empty fragment (no filter) or a single
    ///   well-formed boolean expression.
    public static func validateWhereClause(
        _ clause: String,
        engine: DbEngine
    ) -> Result<Void, DBKonnError> {
        let trimmed = clause.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .success(()) }

        func reject(_ reason: String, at token: SQLToken? = nil) -> Result<Void, DBKonnError> {
            let position = token.map { " (line \($0.line), column \($0.column))" } ?? ""
            return .failure(.query("Invalid filter clause: \(reason)\(position)"))
        }

        // Every check below runs on the *full* token stream. Filtering
        // comments out first would hide the very thing being looked for.
        let tokens = SQLTokenizer(dialect: engine).tokenize(trimmed)
            .filter { $0.kind != .endOfInput }

        if let comment = tokens.first(where: { $0.kind == .comment }) {
            return reject("comments are not allowed", at: comment)
        }
        if let open = tokens.first(where: { !$0.isTerminated }) {
            return reject("unterminated literal", at: open)
        }
        // A `;` inside a string literal is part of a `.stringLiteral` token and
        // never reaches this check as punctuation.
        if let terminator = tokens.first(where: \.isSemicolon) {
            return reject("statement terminators are not allowed", at: terminator)
        }
        for (i, token) in tokens.enumerated()
        where (token.kind == .keyword || token.kind == .identifier)
            && forbiddenFilterWords.contains(token.text.lowercased())
        {
            // `IS [NOT] DISTINCT FROM` is the one place `FROM` belongs in an
            // expression, and there it cannot introduce a table.
            if token.isWord("from"), i > 0, tokens[i - 1].isWord("distinct") { continue }
            return reject("`\(token.text)` is not allowed in a filter expression", at: token)
        }

        do {
            try SQLExpressionParser.parseBooleanExpression(tokens)
            return .success(())
        } catch let error as SQLParseError {
            return .failure(.query("Invalid filter clause: \(error)"))
        } catch {
            return .failure(.query("Invalid filter clause: \(error)"))
        }
    }

    /// Throwing form of ``validateWhereClause(_:engine:)``, for drivers.
    public static func requireValidWhereClause(_ clause: String, engine: DbEngine) throws {
        try validateWhereClause(clause, engine: engine).get()
    }
}
