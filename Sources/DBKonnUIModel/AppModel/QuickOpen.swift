import DBKonnCore
import Foundation

/// Finds tables by a few typed letters, for ⌘P.
public enum QuickOpen {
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
        var text = query.trimmingCharacters(in: .whitespaces).lowercased()
        var system = includeSystem
        if text.hasSuffix(" -s") || text == "-s" {
            system = true
            text = String(text.dropLast(text == "-s" ? 2 : 3)).trimmingCharacters(in: .whitespaces)
        }
        let wantsSystem = system || tables.contains { isSystem($0) && text.contains($0.schema.lowercased()) && !text.isEmpty }
        let pool = wantsSystem ? tables : tables.filter { !isSystem($0) }
        guard !text.isEmpty else {
            return pool.sorted { ($0.schema, $0.name) < ($1.schema, $1.name) }
        }
        return pool
            .compactMap { table -> (TableInfo, Int)? in
                let qualified = table.schema.isEmpty ? table.name : "\(table.schema).\(table.name)"
                guard let score = score(text, in: table.name.lowercased(), qualified: qualified.lowercased())
                else { return nil }
                return (table, score)
            }
            .sorted { ($1.1, $0.0.name) < ($0.1, $1.0.name) }
            .map(\.0)
    }

    /// Higher is better; nil when the letters don't appear in order.
    static func score(_ query: String, in name: String, qualified: String) -> Int? {
        if name == query { return 1000 }
        if name.hasPrefix(query) { return 900 - name.count }
        if name.contains(query) { return 700 - name.count }
        if qualified.contains(query) { return 600 - qualified.count }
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
        return 100 + points - name.count
    }
}
