import DBKonnCore
import Foundation

/// A table named in a statement's `FROM` / `JOIN` / `UPDATE` / `INTO`.
public struct SQLTableReference: Sendable, Equatable {
    public var schema: String?
    public var name: String
    public var alias: String?

    public init(schema: String? = nil, name: String, alias: String? = nil) {
        self.schema = schema
        self.name = name
        self.alias = alias
    }

    /// What the statement calls this table: its alias, else its name.
    public var qualifier: String { alias ?? name }
}

/// What the caret is positioned to receive.
public enum SQLCompletionKind: Sendable, Equatable {
    /// Inside a string, comment or number: offer nothing.
    case none
    /// The start of a statement, or after a clause that takes only keywords.
    case keyword
    /// After `FROM`, `JOIN`, `INTO`, `UPDATE`, `TABLE`: a table, view or schema.
    case tableName
    /// Anywhere an expression goes: columns in scope, functions, keywords.
    case expression
    /// After `x.` or `x.y.`: `path` holds the names before the final dot.
    case qualified(path: [String])
}

/// The analysis of a script at a caret. Pure data: ``SQLCompletionAnalyzer``
/// produces it, ``SQLCompletionEngine`` turns it into suggestions.
public struct SQLCompletionContext: Sendable, Equatable {
    public var kind: SQLCompletionKind
    /// The word typed so far, without any opening quote.
    public var prefix: String
    /// UTF-16 range an accepted suggestion replaces: the whole partial word,
    /// including an opening quote and a closing one that already follows.
    public var replaceRange: Range<Int>
    /// Whether the partial word began with an identifier quote.
    public var isQuoted: Bool
    /// Tables the statement under the caret reads or writes.
    public var tables: [SQLTableReference]

    public init(
        kind: SQLCompletionKind, prefix: String = "", replaceRange: Range<Int>,
        isQuoted: Bool = false, tables: [SQLTableReference] = []
    ) {
        self.kind = kind
        self.prefix = prefix
        self.replaceRange = replaceRange
        self.isQuoted = isQuoted
        self.tables = tables
    }

    /// Worth showing without being asked: the user is mid-word, or just typed
    /// a `.`. Anything else waits for ⌃Space.
    public var triggersAutomatically: Bool {
        if case .none = kind { return false }
        if case .qualified = kind { return true }
        return !prefix.isEmpty
    }
}

public enum SQLCompletionAnalyzer {
    /// Analyse `sql` with the caret at UTF-16 offset `caret`.
    public static func analyze(_ sql: String, caret: Int, dialect: DbEngine) -> SQLCompletionContext {
        let length = sql.utf16.count
        let caret = max(0, min(caret, length))
        let here = caret..<caret
        let all = SQLTokenizer(dialect: dialect).tokenize(sql).filter { $0.kind != .endOfInput }

        // Inside text that is not SQL: nothing to complete.
        for token in all {
            switch token.kind {
            case .stringLiteral, .comment, .numericLiteral, .bindParameter:
                let inside: Bool
                if token.kind == .comment && token.text.hasPrefix("--") || !token.isTerminated {
                    inside = token.offset < caret && caret <= token.endOffset
                } else if token.kind == .numericLiteral || token.kind == .bindParameter {
                    inside = token.offset < caret && caret <= token.endOffset
                } else {
                    inside = token.offset < caret && caret < token.endOffset
                }
                if inside { return SQLCompletionContext(kind: .none, replaceRange: here) }
            default:
                break
            }
        }

        // The statement under the caret: between the `;` before it and the
        // `;` after it.
        var statement: [SQLToken] = []
        for token in all where token.kind != .comment {
            if token.isSemicolon {
                if token.offset < caret { statement.removeAll(); continue }
                break
            }
            statement.append(token)
        }

        // The partial word: an identifier or keyword the caret is in or just
        // after, or an unterminated quoted identifier.
        var partial: SQLToken?
        if let token = statement.first(where: {
            $0.offset < caret && caret <= $0.endOffset
                && ($0.kind == .identifier || $0.kind == .keyword
                    || ($0.kind == .quotedIdentifier && ($0.endOffset == caret || !$0.isTerminated)))
        }) {
            partial = token
        }
        // A terminated quoted identifier ending exactly at the caret is a
        // finished word, not a partial one.
        if let token = partial, token.kind == .quotedIdentifier, token.isTerminated { partial = nil }

        var prefix = ""
        var range = here
        var isQuoted = false
        if let token = partial {
            if token.kind == .quotedIdentifier {
                isQuoted = true
                let typed = String(utf16Slice(sql, token.offset + 1, caret) ?? "")
                prefix = typed
                var end = token.endOffset
                if !token.isTerminated { end = caret }
                range = token.offset..<max(end, caret)
            } else {
                prefix = utf16Slice(sql, token.offset, caret) ?? ""
                range = token.offset..<token.endOffset
                // Mid-word: replace the whole word only when nothing follows
                // the caret that is part of it.
                if caret < token.endOffset { range = token.offset..<token.endOffset }
            }
        }
        let partialStart = partial?.offset ?? caret
        let before = statement.filter { $0.endOffset <= partialStart }
        let tables = tableReferences(in: statement, excluding: partial)

        func ctx(_ kind: SQLCompletionKind) -> SQLCompletionContext {
            SQLCompletionContext(
                kind: kind, prefix: prefix, replaceRange: range, isQuoted: isQuoted, tables: tables)
        }

        guard let last = before.last else { return ctx(.keyword) }

        // `x.` / `x.y.`
        if last.isDot {
            var path: [String] = []
            var index = before.count - 1
            while index >= 1, before[index].isDot, before[index - 1].isIdentifierLike {
                path.insert(before[index - 1].value, at: 0)
                index -= 2
            }
            return path.isEmpty ? SQLCompletionContext(kind: .none, replaceRange: here) : ctx(.qualified(path: path))
        }
        // `::` casts and similar operators: types, not worth guessing.
        if last.isOperator("::") { return SQLCompletionContext(kind: .none, replaceRange: here) }

        let clause = currentClause(before)
        switch clause.keyword {
        case "from", "join", "update", "into", "table", "truncate":
            let afterKeyword = last.kind == .keyword
                && ["from", "join", "update", "into", "table", "truncate", "only"].contains(last.text.lowercased())
            let afterComma = last.isComma && clause.keyword == "from"
            if afterKeyword || afterComma { return ctx(.tableName) }
            // `INSERT INTO t (` takes columns.
            if last.isLeftParen && clause.keyword == "into" { return ctx(.expression) }
            if last.isComma && clause.keyword == "into" { return ctx(.expression) }
            return ctx(.keyword)
        case nil:
            return ctx(.keyword)
        default:
            // A name just typed in a select list or condition is followed by
            // an operator or keyword, but both are served by `.expression`.
            return ctx(.expression)
        }
    }

    // MARK: - Clauses

    /// Words that start a clause.
    private static let structural: Set<String> = [
        "select", "from", "join", "where", "on", "group", "order", "having", "set", "into",
        "update", "values", "using", "returning", "limit", "offset", "table", "truncate",
        "union", "intersect", "except", "delete", "insert", "with", "top",
    ]

    /// The nearest clause keyword before the caret, skipping balanced
    /// parentheses. `nil` at the start of a statement.
    private static func currentClause(_ tokens: [SQLToken]) -> (keyword: String?, index: Int?) {
        var depth = 0
        var index = tokens.count - 1
        while index >= 0 {
            let token = tokens[index]
            if token.isRightParen {
                depth += 1
            } else if token.isLeftParen {
                if depth > 0 { depth -= 1 }
            } else if depth == 0, token.kind == .keyword {
                let word = token.text.lowercased()
                if structural.contains(word) {
                    // `ORDER BY` / `GROUP BY` carry their own `BY`.
                    return (word, index)
                }
            }
            index -= 1
        }
        return (nil, nil)
    }

    // MARK: - Tables in scope

    private static let tableIntroducers: Set<String> = ["from", "join", "update", "into", "table"]

    /// Every table the statement names after `FROM` / `JOIN` / `UPDATE` /
    /// `INTO`, with aliases. Subqueries are scanned too (aliases are
    /// resolved by name, not by scope), and `partial` — the word being typed —
    /// is never mistaken for a table.
    static func tableReferences(in tokens: [SQLToken], excluding partial: SQLToken?) -> [SQLTableReference] {
        let tokens = tokens.filter { $0.offset != partial?.offset }
        var refs: [SQLTableReference] = []
        var index = 0

        /// Parse `[catalog.][schema.]name [AS] [alias]` at `index`.
        func parseReference() -> SQLTableReference? {
            guard index < tokens.count, tokens[index].isIdentifierLike else { return nil }
            var parts = [tokens[index].value]
            index += 1
            while index + 1 < tokens.count, tokens[index].isDot, tokens[index + 1].isIdentifierLike {
                parts.append(tokens[index + 1].value)
                index += 2
            }
            var ref = SQLTableReference(
                schema: parts.count >= 2 ? parts[parts.count - 2] : nil, name: parts[parts.count - 1])
            if index < tokens.count {
                let next = tokens[index]
                if next.kind == .keyword, next.text.lowercased() == "as",
                   index + 1 < tokens.count, tokens[index + 1].isIdentifierLike
                {
                    ref.alias = tokens[index + 1].value
                    index += 2
                } else if next.isIdentifierLike {
                    ref.alias = next.value
                    index += 1
                }
            }
            return ref
        }

        while index < tokens.count {
            let token = tokens[index]
            guard token.kind == .keyword, tableIntroducers.contains(token.text.lowercased()) else {
                index += 1
                continue
            }
            let introducer = token.text.lowercased()
            index += 1
            // `DELETE FROM ONLY t`, `INSERT INTO t`.
            if index < tokens.count, tokens[index].kind == .keyword, tokens[index].text.lowercased() == "only" {
                index += 1
            }
            guard let first = parseReference() else { continue }
            refs.append(first)
            // `FROM a, b x, c` — a comma-separated list.
            if introducer == "from" {
                while index < tokens.count, tokens[index].isComma {
                    index += 1
                    guard let next = parseReference() else { break }
                    refs.append(next)
                }
            }
        }
        return refs
    }

    // MARK: - Helpers

    private static func utf16Slice(_ s: String, _ from: Int, _ to: Int) -> String? {
        let u = s.utf16
        guard from <= to, to <= u.count,
              let a = u.index(u.startIndex, offsetBy: from, limitedBy: u.endIndex),
              let b = u.index(u.startIndex, offsetBy: to, limitedBy: u.endIndex)
        else { return nil }
        return String(u[a..<b])
    }
}
