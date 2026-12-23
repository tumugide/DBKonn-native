import DBKonnCore
import Foundation

/// Decides whether a SELECT can be continued with `OFFSET` paging, and builds
/// the follow-up statement. Deliberately conservative: anything that already
/// shapes its own row window, locks, writes or is not one plain query is left
/// to "Raise cap & re-run".
public enum ResultPaging {
    /// Rows kept in one result no matter how often "Load more" is pressed —
    /// the largest row-cap choice — so memory stays bounded.
    public static let maxLoadedRows = 1_000_000
    /// Rows fetched per "Load more".
    public static let maxPageSize = 10_000

    /// Words that, anywhere in the statement, make appended paging unsafe or
    /// invalid (`top`, SQL Server only).
    private static let forbidden: Set<String> = [
        "limit", "offset", "fetch", "into", "for", "option", "insert", "update", "delete", "merge", "lock",
    ]

    /// The rows to ask for per page given the configured cap.
    public static func pageSize(rowCap: Int) -> Int {
        rowCap > 0 ? min(rowCap, maxPageSize) : maxPageSize
    }

    /// `statement` with a window of `pageSize + 1` rows starting at `offset`
    /// (one extra, to learn whether more follow), or nil when paging it is
    /// not safe.
    public static func nextPage(engine: DbEngine, statement: String, offset: Int, pageSize: Int) -> String? {
        guard offset >= 0, pageSize > 0, isPageable(engine: engine, statement: statement) else { return nil }
        var body = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        while body.hasSuffix(";") {
            body = String(body.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // A newline first: the statement may end in a `--` comment.
        switch engine {
        case .mssql: return body + "\nOFFSET \(offset) ROWS FETCH NEXT \(pageSize + 1) ROWS ONLY"
        case .postgres, .mysql, .sqlite: return body + "\nLIMIT \(pageSize + 1) OFFSET \(offset)"
        }
    }

    public static func isPageable(engine: DbEngine, statement: String) -> Bool {
        let tokens = SQLTokenizer(dialect: engine).tokenize(statement).filter {
            $0.kind != .comment && $0.kind != .endOfInput
        }
        guard let first = tokens.first, tokens.allSatisfy(\.isTerminated) else { return false }
        let head = first.text.lowercased()
        guard head == "select" || head == "with" else { return false }

        var depth = 0
        var sawSelect = false
        var topLevelOrderBy = false
        var previous = ""
        for (index, token) in tokens.enumerated() {
            let word = token.text.lowercased()
            switch token.kind {
            case .punctuation:
                if word == "(" { depth += 1 } else if word == ")" { depth -= 1 }
                if word == ";" {
                    // Only a trailing terminator is fine.
                    if tokens[(index + 1)...].contains(where: { !($0.kind == .punctuation && $0.text == ";") }) {
                        return false
                    }
                }
            case .keyword, .identifier:
                if forbidden.contains(word) || (engine == .mssql && word == "top") { return false }
                if word == "select" { sawSelect = true }
                if word == "by", previous == "order", depth == 0 { topLevelOrderBy = true }
                previous = word
                continue
            default: break
            }
            previous = word
        }
        guard sawSelect, depth == 0 else { return false }
        // SQL Server's OFFSET/FETCH is part of ORDER BY and invalid without it.
        return engine != .mssql || topLevelOrderBy
    }

    /// Whether the plain `LIMIT/OFFSET` pages are only stable with an ORDER BY.
    public static func hasTopLevelOrderBy(engine: DbEngine, statement: String) -> Bool {
        let tokens = SQLTokenizer(dialect: engine).tokenize(statement).filter { $0.kind != .comment }
        var depth = 0
        for (index, token) in tokens.enumerated() {
            if token.kind == .punctuation {
                if token.text == "(" { depth += 1 } else if token.text == ")" { depth -= 1 }
            } else if depth == 0, token.text.lowercased() == "order",
                index + 1 < tokens.count, tokens[index + 1].text.lowercased() == "by"
            {
                return true
            }
        }
        return false
    }
}

extension QueryLimits {
    /// The next larger row cap to offer for "Raise cap & re-run", or nil when
    /// the cap is already at the largest bounded choice (or unlimited).
    public static func nextRowCap(after cap: Int) -> Int? {
        guard cap > 0 else { return nil }
        return rowCapChoices.filter { $0 > cap && $0 <= ResultPaging.maxLoadedRows }.min()
    }
}
