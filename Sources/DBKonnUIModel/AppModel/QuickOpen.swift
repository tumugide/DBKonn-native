import DBKonnCore
import Foundation

/// An action as ⌘P lists it: its current title ("Hide Sidebar" or "Show
/// Sidebar") beside what it does.
public struct QuickAction: Sendable, Equatable {
    public let action: AppAction
    public let title: String

    public init(_ action: AppAction, title: String? = nil) {
        self.action = action
        self.title = title ?? action.title
    }
}

public enum QuickOpenItem: Sendable, Equatable {
    case table(TableInfo)
    case action(QuickAction)
}

/// Finds tables and actions by a few typed letters, for ⌘P.
public enum QuickOpen {
    /// How well the letters fit, best last. Tables and actions are compared
    /// on this first, so an exact action still beats a scattered table.
    enum Quality: Int, Comparable {
        case scattered, secondary, contains, prefix, exact
        static func < (a: Quality, b: Quality) -> Bool { a.rawValue < b.rawValue }
    }

    struct Match {
        let quality: Quality
        /// Breaks ties within one quality; higher is better.
        let score: Int
    }

    /// Tables shown at once. Actions follow them, however many there are.
    public static let tableLimit = 200

    /// Tables and actions for ⌘P, best first, tables ahead of actions that
    /// match equally well. An empty query lists tables, then actions; a
    /// leading ">" leaves only actions.
    public static func find(_ query: String, tables: [TableInfo], actions: [QuickAction]) -> [QuickOpenItem] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix(">") {
            let text = trimmed.dropFirst().trimmingCharacters(in: .whitespaces).lowercased()
            return rank(text, in: actions).map { .action($0.item) }
        }
        let text = parse(query).text
        // Both lists are already sorted best first, so this is a merge.
        let foundTables = rankTables(query, in: tables, includeSystem: false).prefix(tableLimit)
        var foundActions = rank(text, in: actions)[...]
        var out: [QuickOpenItem] = []
        for (table, match) in foundTables {
            while let next = foundActions.first, next.match.quality > match.quality {
                out.append(.action(next.item))
                foundActions.removeFirst()
            }
            out.append(.table(table))
        }
        return out + foundActions.map { .action($0.item) }
    }

    /// An empty query keeps the actions in their given order.
    private static func rank(_ text: String, in actions: [QuickAction]) -> [(item: QuickAction, match: Match)] {
        guard !text.isEmpty else { return actions.map { ($0, Match(quality: .exact, score: 0)) } }
        return actions
            .compactMap { item -> (item: QuickAction, match: Match)? in
                // The dots of "Import…" are not something anyone types.
                let title = item.title.lowercased().replacingOccurrences(of: "…", with: "")
                if let match = match(text, in: title, qualified: title), match.quality > .secondary {
                    return (item, match)
                }
                if item.action.keywords.contains(where: { $0.hasPrefix(text) }) {
                    return (item, Match(quality: .secondary, score: -title.count))
                }
                return match(text, in: title, qualified: title).map { (item, $0) }
            }
            .sorted { a, b in
                (b.match.quality, b.match.score, a.item.title) < (a.match.quality, a.match.score, b.item.title)
            }
    }

    /// Catalog and internal tables. Hidden unless asked for: nobody opens
    /// `pg_type` by accident, and 200 of them bury the real tables.
    public static func isSystem(_ table: TableInfo) -> Bool {
        let schema = table.schema.lowercased()
        if schema == "information_schema" || schema == "pg_catalog" || schema == "pg_toast"
            || schema.hasPrefix("pg_temp") || schema.hasPrefix("pg_toast_temp")
            || schema == "sys" || schema == "mysql" || schema == "performance_schema"
            || schema == "guest" && table.name.lowercased().hasPrefix("sys") {
            return true
        }
        let name = table.name.lowercased()
        return name.hasPrefix("sqlite_") || name.hasPrefix("spt_") || name.hasPrefix("sys")
            && schema == "dbo" && name.hasPrefix("sysdiagrams")
    }

    /// Best matches first. An empty query lists everything in name order.
    /// Typing a system schema's name (`pg_catalog.`, `sys`) or `-s` lets
    /// system tables in too.
    public static func search(_ query: String, in tables: [TableInfo], includeSystem: Bool = false) -> [TableInfo] {
        rankTables(query, in: tables, includeSystem: includeSystem).map(\.table)
    }

    /// The letters to look for, and whether `-s` asked for system tables.
    private static func parse(_ query: String) -> (text: String, system: Bool) {
        let text = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard text.hasSuffix(" -s") || text == "-s" else { return (text, false) }
        return (String(text.dropLast(text == "-s" ? 2 : 3)).trimmingCharacters(in: .whitespaces), true)
    }

    private static func rankTables(
        _ query: String, in tables: [TableInfo], includeSystem: Bool
    ) -> [(table: TableInfo, match: Match)] {
        let (text, askedForSystem) = parse(query)
        let system = includeSystem || askedForSystem
        let wantsSystem = system || tables.contains { isSystem($0) && text.contains($0.schema.lowercased()) && !text.isEmpty }
        let pool = wantsSystem ? tables : tables.filter { !isSystem($0) }
        guard !text.isEmpty else {
            return pool.sorted { ($0.schema, $0.name) < ($1.schema, $1.name) }
                .map { ($0, Match(quality: .exact, score: 0)) }
        }
        return pool
            .compactMap { table -> (table: TableInfo, match: Match)? in
                let qualified = table.schema.isEmpty ? table.name : "\(table.schema).\(table.name)"
                return match(text, in: table.name.lowercased(), qualified: qualified.lowercased()).map { (table, $0) }
            }
            .sorted { a, b in
                (b.match.quality, b.match.score, a.table.name) < (a.match.quality, a.match.score, b.table.name)
            }
    }

    /// Nil when the letters don't appear in order.
    static func match(_ query: String, in name: String, qualified: String) -> Match? {
        if name == query { return Match(quality: .exact, score: 0) }
        if name.hasPrefix(query) { return Match(quality: .prefix, score: -name.count) }
        if name.contains(query) { return Match(quality: .contains, score: -name.count) }
        if qualified.contains(query) { return Match(quality: .secondary, score: -qualified.count) }
        // Letters in order, e.g. "usrord" for user_orders; word starts count extra.
        var points = 0, last = -2
        var it = name.startIndex
        for ch in query {
            guard let found = name[it...].firstIndex(of: ch) else { return nil }
            let pos = name.distance(from: name.startIndex, to: found)
            let atWordStart = pos == 0 || !name[name.index(before: found)].isLetter && !name[name.index(before: found)].isNumber
            points += atWordStart ? 12 : (pos == last + 1 ? 8 : 2)
            last = pos
            it = name.index(after: found)
        }
        return Match(quality: .scattered, score: points - name.count)
    }
}
