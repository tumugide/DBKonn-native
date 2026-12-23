import Foundation

/// Best-effort check for whether a SQL statement produces a result set. Every
/// driver's `execute` uses it to route between "fetch rows" and "execute and
/// report affected count".
///
/// This deliberately is *not* built on the parser: it must work on statements
/// the parser would reject (the editor sends partially-typed SQL to the server
/// and lets the server be the judge), and it must be cheap enough to run on
/// every execution.
public enum StatementClassifier {
    /// Leading keywords that always yield a result set.
    private static let rowReturningKeywords: Set<String> = [
        "select", "with", "show", "explain", "describe", "desc", "pragma",
        "table", "values", "call", "exec", "execute", "analyze",
    ]

    /// Leading keywords that yield a result set only with a `RETURNING` clause.
    private static let returningCapableKeywords: Set<String> = [
        "insert", "update", "delete", "merge",
    ]

    /// Statements that can't change data or schema. Anything not listed is
    /// treated as a change: asking too often beats missing a `DROP`.
    private static let harmlessKeywords: Set<String> = [
        "select", "show", "explain", "describe", "desc", "pragma", "values", "table",
        "begin", "start", "commit", "end", "rollback", "savepoint", "release",
        "set", "use", "declare",
    ]

    private static let changingWords = [
        "insert", "update", "delete", "merge", "drop", "alter", "create",
        "truncate", "grant", "revoke", "into", "replace",
    ]

    /// Whether running this could change data or schema. Used to confirm
    /// before writing to a connection marked as production.
    public static func changesData(_ sql: String) -> Bool {
        let lower = String(stripLeadingNoise(sql)).lowercased()
        let leading = String(lower.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
        if leading.isEmpty { return false }
        let words = lower.split(whereSeparator: { !($0.isLetter || $0 == "_") }).map(String.init)
        switch leading {
        case "pragma":
            return lower.contains("=")
        case "with", "explain":
            // `WITH x AS (...) DELETE ...` and `EXPLAIN ANALYZE UPDATE ...`
            // run their statement, so look at the words they carry.
            return words.contains { changingWords.contains($0) }
        case "select":
            // SELECT … INTO creates a table on Postgres and SQL Server.
            return words.contains("into")
        default:
            break
        }
        return !harmlessKeywords.contains(leading)
    }

    /// `COMMIT`, `ROLLBACK` (also to a savepoint) and their synonyms. They
    /// resolve no names, and must get through even when the schema to
    /// resolve names in could not be selected.
    public static func endsTransaction(_ sql: String) -> Bool {
        let leading = stripLeadingNoise(sql).prefix { $0.isLetter }.lowercased()
        return ["commit", "rollback", "end", "abort"].contains(leading)
    }

    public static func statementReturnsRows(_ sql: String) -> Bool {
        let lower = String(stripLeadingNoise(sql)).lowercased()
        let leading = String(lower.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))

        if rowReturningKeywords.contains(leading) { return true }
        if returningCapableKeywords.contains(leading) {
            return containsReturningKeyword(lower)
        }
        return false
    }

    /// Trim leading whitespace and SQL line (`-- …`) / block (`/* … */`)
    /// comments from the front of a statement.
    public static func stripLeadingNoise(_ sql: String) -> Substring {
        var s = sql[...].drop(while: { $0.isWhitespace || $0.isNewline })
        while true {
            if s.hasPrefix("--") {
                let rest = s.dropFirst(2)
                guard let nl = rest.firstIndex(of: "\n") else { return ""[...] }
                s = rest[rest.index(after: nl)...].drop(while: { $0.isWhitespace || $0.isNewline })
            } else if s.hasPrefix("/*") {
                let rest = s.dropFirst(2)
                guard let end = rest.range(of: "*/") else { return ""[...] }
                s = rest[end.upperBound...].drop(while: { $0.isWhitespace || $0.isNewline })
            } else {
                return s
            }
        }
    }

    /// Whether a lowercased statement has a `RETURNING` clause outside of any
    /// string or quoted-identifier literal. Good enough to catch real
    /// `RETURNING` clauses without being fooled by the word appearing inside a
    /// quoted value.
    static func containsReturningKeyword(_ lower: String) -> Bool {
        let chars = Array(lower)
        let word = Array("returning")
        var inSingle = false
        var inDouble = false
        var inBacktick = false

        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "'" && !inDouble && !inBacktick {
                inSingle.toggle()
            } else if c == "\"" && !inSingle && !inBacktick {
                inDouble.toggle()
            } else if c == "`" && !inSingle && !inDouble {
                inBacktick.toggle()
            } else if !inSingle && !inDouble && !inBacktick,
                      matches(word, in: chars, at: i),
                      !isWordChar(i > 0 ? chars[i - 1] : nil),
                      !isWordChar(i + word.count < chars.count ? chars[i + word.count] : nil)
            {
                return true
            }
            i += 1
        }
        return false
    }

    private static func matches(_ word: [Character], in chars: [Character], at i: Int) -> Bool {
        guard i + word.count <= chars.count else { return false }
        for (offset, expected) in word.enumerated() where chars[i + offset] != expected {
            return false
        }
        return true
    }

    private static func isWordChar(_ c: Character?) -> Bool {
        guard let c else { return false }
        return c.isLetter || c.isNumber || c == "_"
    }
}
