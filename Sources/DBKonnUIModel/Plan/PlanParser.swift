import DBKonnCore
import Foundation

/// Turns each engine's plan output into a ``QueryPlan``.
public enum PlanParser {
    public static func parse(_ result: QueryResult, format: PlanFormat, analyzed: Bool) throws -> QueryPlan {
        switch format {
        case .postgresJSON: return try postgresJSON(text(of: result), analyzed: analyzed)
        case .mysqlJSON: return try mysqlJSON(text(of: result))
        case .mysqlTree: return try mysqlTree(text(of: result), analyzed: analyzed)
        case .sqliteQueryPlan: return try sqlite(result)
        case .mssqlShowplanXML: return try showplanXML(result.rows.compactMap { $0.first?.displayText })
        }
    }

    /// The first column of every row, one per line.
    static func text(of result: QueryResult) -> String {
        result.rows.compactMap { $0.first?.displayText }.joined(separator: "\n")
    }

    // MARK: - Postgres

    /// Postgres `EXPLAIN (FORMAT JSON)`: `[{"Plan": {...}, "Planning Time": …}]`.
    public static func postgresJSON(_ text: String, analyzed: Bool) throws -> QueryPlan {
        let object = try jsonObject(text)
        let top = (object as? [Any])?.first as? [String: Any] ?? object as? [String: Any]
        guard let top, let plan = top["Plan"] as? [String: Any] else {
            throw ExplainError.noPlan("The server's reply contained no plan.")
        }
        return QueryPlan(
            root: pgNode(plan), planningTimeMs: number(top["Planning Time"]),
            executionTimeMs: number(top["Execution Time"]),
            analyzed: analyzed || top["Execution Time"] != nil, raw: pretty(object, fallback: text))
    }

    private static let pgPriorityKeys = [
        "Join Type", "Index Cond", "Hash Cond", "Merge Cond", "Join Filter", "Recheck Cond", "Filter",
        "Rows Removed by Filter", "Rows Removed by Join Filter", "Rows Removed by Index Recheck",
        "Sort Key", "Sort Method", "Sort Space Used", "Sort Space Type", "Group Key", "Heap Fetches",
        "Subplan Name", "Workers Planned", "Workers Launched", "Hash Buckets", "Hash Batches",
        "Peak Memory Usage", "Scan Direction", "Parent Relationship",
    ]
    private static let pgConsumedKeys: Set<String> = [
        "Node Type", "Relation Name", "Schema", "Alias", "Index Name", "Plans", "Startup Cost", "Total Cost",
        "Plan Rows", "Plan Width", "Actual Startup Time", "Actual Total Time", "Actual Rows", "Actual Loops",
        "Strategy", "Parallel Aware", "Async Capable", "CTE Name", "Function Name", "Workers",
    ]

    private static func pgNode(_ d: [String: Any]) -> PlanNode {
        let type = d["Node Type"] as? String ?? "Node"
        var title = type
        if type == "Aggregate", let strategy = d["Strategy"] as? String, strategy != "Plain" {
            title = "Aggregate (\(strategy))"
        }
        var relation: String?
        if let name = d["Relation Name"] as? String {
            let schema = (d["Schema"] as? String).map { "\($0)." } ?? ""
            relation = schema + name
            if let alias = d["Alias"] as? String, alias != name { relation! += " \(alias)" }
        } else if let cte = d["CTE Name"] as? String {
            relation = "CTE " + cte
        } else if let function = d["Function Name"] as? String {
            relation = function + "()"
        }

        var details: [PlanDetail] = []
        let keys = pgPriorityKeys.filter { d[$0] != nil }
            + d.keys.filter { !pgConsumedKeys.contains($0) && !pgPriorityKeys.contains($0) }.sorted()
        for key in keys {
            if let text = scalarText(d[key]) { details.append(PlanDetail(key, text)) }
        }
        return PlanNode(
            title: title, relation: relation, index: d["Index Name"] as? String, details: details,
            startupCost: number(d["Startup Cost"]), totalCost: number(d["Total Cost"]),
            estimatedRows: number(d["Plan Rows"]), actualRows: number(d["Actual Rows"]),
            actualTimeMs: number(d["Actual Total Time"]), loops: number(d["Actual Loops"]),
            children: (d["Plans"] as? [[String: Any]] ?? []).map(pgNode))
    }

    // MARK: - MySQL JSON

    /// `EXPLAIN FORMAT=JSON`: nested `query_block` / `nested_loop` / `table`.
    public static func mysqlJSON(_ text: String) throws -> QueryPlan {
        let object = try jsonObject(text)
        guard let dict = object as? [String: Any] else {
            throw ExplainError.noPlan("The server's reply contained no plan.")
        }
        let nodes = mysqlWalk(dict)
        guard let first = nodes.first else { throw ExplainError.noPlan("The server's reply contained no plan.") }
        let root = nodes.count == 1 ? first : PlanNode(title: "Plan", ownCost: 0, children: nodes)
        return QueryPlan(root: root, analyzed: false, raw: pretty(object, fallback: text))
    }

    private static func mysqlOperationTitle(_ key: String, _ sub: [String: Any]) -> String? {
        switch key {
        case "ordering_operation": (sub["using_filesort"] as? Bool) == true ? "Sort (filesort)" : "Ordering"
        case "grouping_operation": (sub["using_temporary_table"] as? Bool) == true ? "Group (temporary table)" : "Group"
        case "duplicates_removal": "Distinct"
        case "buffer_result": "Buffer result"
        case "windowing": "Window"
        default: nil
        }
    }

    private static func mysqlWalk(_ obj: [String: Any]) -> [PlanNode] {
        var nodes: [PlanNode] = []
        if let table = obj["table"] as? [String: Any] { nodes.append(mysqlTable(table)) }
        if let loop = obj["nested_loop"] as? [[String: Any]] {
            let inner = loop.flatMap(mysqlWalk)
            nodes += inner.count > 1 ? [PlanNode(title: "Nested loop", ownCost: 0, children: inner)] : inner
        }
        for key in ["ordering_operation", "grouping_operation", "duplicates_removal", "buffer_result", "windowing"] {
            if let sub = obj[key] as? [String: Any], let title = mysqlOperationTitle(key, sub) {
                nodes.append(PlanNode(title: title, ownCost: 0, children: mysqlWalk(sub)))
            }
        }
        if let union = obj["union_result"] as? [String: Any] {
            let specs = (union["query_specifications"] as? [[String: Any]] ?? []).flatMap(mysqlWalk)
            nodes.append(PlanNode(title: "Union", ownCost: 0, children: specs))
        }
        if let block = obj["query_block"] as? [String: Any] {
            var title = "Query block"
            if let id = number(block["select_id"]) { title += " #\(Int(id))" }
            let cost = number((block["cost_info"] as? [String: Any])?["query_cost"])
            var children = mysqlWalk(block)
            if children.isEmpty, let message = block["message"] as? String { children = [PlanNode(title: message)] }
            nodes.append(PlanNode(title: title, totalCost: cost, ownCost: 0, children: children))
        }
        for key in ["subqueries", "attached_subqueries", "optimized_away_subqueries"] {
            for sub in obj[key] as? [[String: Any]] ?? [] {
                let kind = (sub["dependent"] as? Bool) == true ? "Dependent subquery" : "Subquery"
                nodes.append(PlanNode(title: kind, ownCost: 0, children: mysqlWalk(sub)))
            }
        }
        return nodes
    }

    private static func mysqlTable(_ t: [String: Any]) -> PlanNode {
        let access = (t["access_type"] as? String) ?? ""
        let titles = [
            "ALL": "Full table scan", "index": "Full index scan", "range": "Index range scan",
            "ref": "Index lookup", "eq_ref": "Unique index lookup", "ref_or_null": "Index lookup (or NULL)",
            "const": "Constant lookup", "system": "System row", "fulltext": "Full-text search",
            "index_merge": "Index merge", "unique_subquery": "Unique subquery lookup",
            "index_subquery": "Index subquery lookup",
        ]
        var details: [PlanDetail] = []
        func add(_ label: String, _ value: Any?) { if let text = scalarText(value) { details.append(PlanDetail(label, text)) } }
        add("Condition", t["attached_condition"])
        add("Index condition", t["index_condition"])
        add("Possible keys", t["possible_keys"])
        add("Key length", t["key_length"])
        add("Key parts", t["used_key_parts"])
        add("Ref", t["ref"])
        add("Filtered %", t["filtered"])
        add("Rows produced", t["rows_produced_per_join"])
        if (t["using_index"] as? Bool) == true { details.append(PlanDetail("Covering index", "yes")) }
        add("Message", t["message"])

        let cost = t["cost_info"] as? [String: Any]
        let own = [number(cost?["read_cost"]), number(cost?["eval_cost"])].compactMap { $0 }.reduce(0, +)
        var children: [PlanNode] = []
        if let sub = t["materialized_from_subquery"] as? [String: Any] { children = mysqlWalk(sub) }
        return PlanNode(
            title: titles[access] ?? (access.isEmpty ? "Table" : access),
            relation: t["table_name"] as? String, index: t["key"] as? String, details: details,
            totalCost: number(cost?["prefix_cost"]), ownCost: cost == nil ? nil : own,
            estimatedRows: number(t["rows_examined_per_scan"]) ?? number(t["rows"]),
            warning: access == "ALL" ? "Reads every row of the table" : nil, children: children)
    }

    // MARK: - MySQL EXPLAIN ANALYZE (tree text)

    /// `EXPLAIN ANALYZE` / `EXPLAIN FORMAT=TREE`: indented `-> operation  (cost=… rows=…)`.
    public static func mysqlTree(_ text: String, analyzed: Bool) throws -> QueryPlan {
        var items: [(depth: Int, node: PlanNode)] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let indent = line.prefix(while: { $0 == " " }).count
            let body = line.dropFirst(indent)
            guard body.hasPrefix("->") else { continue }
            items.append((indent / 4, mysqlTreeNode(String(body.dropFirst(2)).trimmingCharacters(in: .whitespaces))))
        }
        guard !items.isEmpty else { throw ExplainError.noPlan("The server's reply contained no plan.") }
        var index = 0
        let roots = buildTree(items, &index, depth: items[0].depth)
        let root = roots.count == 1 ? roots[0] : PlanNode(title: "Plan", ownCost: 0, children: roots)
        return QueryPlan(root: root, analyzed: analyzed, raw: text)
    }

    private static func buildTree(_ items: [(depth: Int, node: PlanNode)], _ i: inout Int, depth: Int) -> [PlanNode] {
        var result: [PlanNode] = []
        while i < items.count, items[i].depth >= depth {
            var node = items[i].node
            let nodeDepth = items[i].depth
            i += 1
            node.children = buildTree(items, &i, depth: nodeDepth + 1)
            result.append(node)
        }
        return result
    }

    private static let numberPattern = "[0-9]+(?:\\.[0-9]+)?(?:[eE][+-]?[0-9]+)?"

    private static func mysqlTreeNode(_ line: String) -> PlanNode {
        var head = line
        if let range = line.range(of: "  (") { head = String(line[..<range.lowerBound]) }

        var cost: Double?, rows: Double?, actualTime: Double?, actualRows: Double?, loops: Double?
        if let m = captures("cost=(\(numberPattern)) rows=(\(numberPattern))", in: line) {
            cost = Double(m[0]); rows = Double(m[1])
        }
        if let m = captures(
            "actual time=(\(numberPattern))\\.\\.(\(numberPattern)) rows=(\(numberPattern)) loops=(\(numberPattern))", in: line)
        {
            actualTime = Double(m[1]); actualRows = Double(m[2]); loops = Double(m[3])
        }

        var title = head
        var details: [PlanDetail] = []
        let colon = head.range(of: ": ")
        let on = head.range(of: " on ")
        if let colon, on == nil || colon.lowerBound < on!.lowerBound {
            title = String(head[..<colon.lowerBound])
            details.append(PlanDetail("Condition", String(head[colon.upperBound...])))
        }
        var relation: String?
        var index: String?
        if let on = title.range(of: " on ") {
            var rest = String(title[on.upperBound...])
            title = String(title[..<on.lowerBound])
            if let using = rest.range(of: " using ") {
                let after = String(rest[using.upperBound...])
                rest = String(rest[..<using.lowerBound])
                let parts = after.split(separator: " ", maxSplits: 1).map(String.init)
                index = parts.first
                if parts.count > 1 { details.append(PlanDetail("Condition", parts[1])) }
            }
            relation = rest
        }
        if line.contains("(never executed)") { details.append(PlanDetail("Executed", "never")) }
        return PlanNode(
            title: title, relation: relation, index: index, details: details, totalCost: cost,
            estimatedRows: rows, actualRows: actualRows, actualTimeMs: actualTime, loops: loops,
            warning: title == "Table scan" ? "Reads every row of the table" : nil)
    }

    // MARK: - SQLite

    /// `EXPLAIN QUERY PLAN` rows: `(id, parent, notused, detail)`.
    static func sqlite(_ result: QueryResult) throws -> QueryPlan {
        let rows: [(id: Int, parent: Int, detail: String)] = result.rows.compactMap { row in
            guard row.count >= 2, let id = row[0].integerValue, let parent = row[1].integerValue else { return nil }
            return (Int(id), Int(parent), row.last?.displayText ?? "")
        }
        return try sqlite(rows: rows)
    }

    public static func sqlite(rows: [(id: Int, parent: Int, detail: String)]) throws -> QueryPlan {
        guard !rows.isEmpty else { throw ExplainError.noPlan("SQLite returned no plan.") }
        func children(of parent: Int) -> [PlanNode] {
            rows.filter { $0.parent == parent }.map { row in
                var node = sqliteNode(row.detail)
                node.children = children(of: row.id)
                return node
            }
        }
        let raw = rows.map { "\($0.id)\t\($0.parent)\t\($0.detail)" }.joined(separator: "\n")
        return QueryPlan(root: PlanNode(title: "Query plan", children: children(of: 0)), analyzed: false, raw: raw)
    }

    private static func sqliteNode(_ detail: String) -> PlanNode {
        let words = detail.split(separator: " ").map(String.init)
        guard let first = words.first, first == "SCAN" || first == "SEARCH" else { return PlanNode(title: detail) }
        var rest = Array(words.dropFirst())
        if rest.first == "TABLE" { rest.removeFirst() }
        let relation = rest.first
        var index: String?
        var details: [PlanDetail] = []
        if let using = detail.range(of: " USING ") {
            let tail = String(detail[using.upperBound...])
            if tail.hasPrefix("INTEGER PRIMARY KEY") {
                index = "rowid"
            } else if let range = tail.range(of: "INDEX ") {
                let name = tail[range.upperBound...].prefix(while: { $0 != " " })
                index = String(name)
            }
            if let open = tail.firstIndex(of: "(") { details.append(PlanDetail("Condition", String(tail[open...]))) }
        }
        let scanning = first == "SCAN" && index == nil && relation != "CONSTANT" && !detail.contains(" USING ")
        return PlanNode(
            title: first == "SCAN" ? "Scan" : "Search", relation: relation, index: index, details: details,
            warning: scanning ? "Reads every row of the table" : nil)
    }

    // MARK: - Helpers

    private static func jsonObject(_ text: String) throws -> Any {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
        else { throw ExplainError.noPlan("The server's reply was not a JSON plan.") }
        return object
    }

    private static func pretty(_ object: Any, fallback: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8)
        else { return fallback }
        return text
    }

    private static func number(_ value: Any?) -> Double? {
        switch value {
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID(): n.doubleValue
        case let s as String: Double(s)
        default: nil
        }
    }

    /// A value worth showing as text: strings, numbers, booleans, and lists
    /// of those. Nested objects are dropped.
    private static func scalarText(_ value: Any?) -> String? {
        switch value {
        case let s as String: return s.isEmpty ? nil : s
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            let d = n.doubleValue
            return d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : String(d)
        case let list as [Any]:
            let parts = list.compactMap { scalarText($0) }
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        default: return nil
        }
    }

    private static func captures(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return nil }
        return (1..<match.numberOfRanges).compactMap { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) }
        }
    }
}
