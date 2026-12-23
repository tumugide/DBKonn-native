import DBKonnCore
import Foundation

extension PlanParser {
    /// SQL Server `SHOWPLAN_XML`: `<ShowPlanXML><BatchSequence><Batch><Statements>
    /// <StmtSimple><QueryPlan><RelOp>…`. Every `RelOp` becomes a ``PlanNode``;
    /// operator-specific children (`NestedLoops`, `Hash`, `Sort`, …) are
    /// transparent, their nested `RelOp`s are the node's children.
    ///
    /// `documents` holds one XML text per plan (one per statement batch the
    /// server answered). Several statements, or several documents, hang under a
    /// synthetic "Batch" root.
    public static func showplanXML(_ documents: [String]) throws -> QueryPlan {
        var statements: [ShowplanReader.Statement] = []
        var raws: [String] = []
        for document in documents {
            // Some drivers hand the XML over with a byte-order mark.
            let text = document.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}").union(.whitespacesAndNewlines))
            guard !text.isEmpty else { continue }
            let reader = ShowplanReader()
            let parser = XMLParser(data: Data(text.utf8))
            parser.delegate = reader
            guard parser.parse() else {
                throw ExplainError.noPlan(
                    "The plan XML could not be read: \(parser.parserError?.localizedDescription ?? "malformed").")
            }
            statements += reader.statements
            raws.append(prettyXML(text))
        }
        let planned = statements.filter { $0.root != nil }
        guard !planned.isEmpty else {
            throw ExplainError.noPlan("The server's reply contained no plan. Statements such as SET or DECLARE have none.")
        }
        let roots = planned.map(\.finishedRoot)
        let root: PlanNode
        if roots.count == 1 {
            root = roots[0]
        } else {
            root = PlanNode(
                title: "Batch", details: [PlanDetail("Statements", "\(roots.count)")], ownCost: 0, children: roots)
        }
        return QueryPlan(root: root, analyzed: false, raw: raws.joined(separator: "\n\n"))
    }

    private static func prettyXML(_ text: String) -> String {
        guard let document = try? XMLDocument(xmlString: text, options: [.nodePreserveWhitespace]),
            let data = Optional(document.xmlData(options: [.nodePrettyPrint])),
            let pretty = String(data: data, encoding: .utf8)
        else { return text }
        return pretty
    }
}

/// SAX reader for one SHOWPLAN_XML document.
final class ShowplanReader: NSObject, XMLParserDelegate {
    struct Statement {
        var text: String?
        var subtreeCost: Double?
        var estimatedRows: Double?
        var root: PlanNode?
        var missingIndexes: [String] = []
        var warnings: [String] = []

        /// The root with statement-level findings attached.
        var finishedRoot: PlanNode {
            var node = root!
            if let text, !text.isEmpty {
                node.details.insert(PlanDetail("Statement", collapse(text, limit: 300)), at: 0)
            }
            for index in missingIndexes { node.details.append(PlanDetail("Missing index", index)) }
            let all = warnings + (missingIndexes.isEmpty ? [] : ["Missing index suggested"])
            if !all.isEmpty {
                node.warning = ([node.warning].compactMap { $0 } + all).joined(separator: "; ")
            }
            return node
        }
    }

    private struct Builder {
        var attributes: [String: String]
        var relation: String?
        var index: String?
        var details: [PlanDetail] = []
        var warnings: [String] = []
        var actualRows: Double?
        var children: [PlanNode] = []
    }

    private(set) var statements: [Statement] = []
    private var current: Statement?
    private var stack: [Builder] = []
    /// Element names from the root down, to tell where an element sits.
    private var path: [String] = []
    private var missingImpact: String?
    private var missingTable: String?
    private var missingGroups: [(usage: String, columns: [String])] = []

    private static let statementElements: Set<String> = [
        "StmtSimple", "StmtCond", "StmtCursor", "StmtReceive", "StmtUseDb",
    ]

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String]
    ) {
        defer { path.append(name) }
        switch name {
        case _ where Self.statementElements.contains(name):
            current = Statement(
                text: attributes["StatementText"], subtreeCost: Self.number(attributes["StatementSubTreeCost"]),
                estimatedRows: Self.number(attributes["StatementEstRows"]))
        case "RelOp":
            stack.append(Builder(attributes: attributes))
        case "Object":
            guard !stack.isEmpty, !path.contains("MissingIndexes") else { return }
            // The first object is the one the operator reads.
            if stack[stack.count - 1].relation == nil {
                let parts = ["Schema", "Table"].compactMap { attributes[$0] }
                if !parts.isEmpty { stack[stack.count - 1].relation = parts.joined(separator: ".") }
                if let alias = attributes["Alias"], alias != attributes["Table"] {
                    stack[stack.count - 1].relation? += " \(alias)"
                }
                stack[stack.count - 1].index = attributes["Index"]
            }
        case "Warnings":
            // Boolean flags live on the element itself.
            let flags = attributes.filter { $0.value == "true" || $0.value == "1" }.keys.sorted().map(Self.humanize)
            addWarnings(flags)
        case "SpillToTempDb", "NoJoinPredicate", "PlanAffectingConvert", "ColumnsWithNoStatistics", "Wait",
            "UnmatchedIndexes", "FullUpdateForOnlineIndexBuild", "SpatialGuess", "ColumnsWithStaleStatistics":
            guard path.last == "Warnings" else { return }
            addWarnings([Self.warningText(name, attributes)])
        case "ColumnReference":
            if path.last == "ColumnsWithNoStatistics" || path.last == "ColumnsWithStaleStatistics" {
                if let column = attributes["Column"], !stack.isEmpty || current != nil {
                    appendToLastWarning(column)
                }
            }
        case "MissingIndexGroup":
            missingImpact = attributes["Impact"]
        case "MissingIndex":
            missingTable = [attributes["Database"], attributes["Schema"], attributes["Table"]]
                .compactMap { $0 }.joined(separator: ".")
            missingGroups = []
        case "ColumnGroup":
            missingGroups.append((attributes["Usage"] ?? "", []))
        case "Column" where path.last == "ColumnGroup":
            if let column = attributes["Name"], !missingGroups.isEmpty {
                missingGroups[missingGroups.count - 1].columns.append(column)
            }
        case "Predicate", "SeekPredicates", "SeekPredicateNew", "SeekPredicate", "ProbeColumn", "DefinedValues":
            break
        case "ScalarOperator":
            guard !stack.isEmpty, let text = attributes["ScalarString"], !text.isEmpty else { return }
            // Only the top scalar of a predicate; nested ones repeat parts of it.
            guard let owner = predicateOwner() else { return }
            stack[stack.count - 1].details.append(PlanDetail(owner, Self.collapse(text, limit: 400)))
        case "RunTimeCountersPerThread":
            if let rows = Self.number(attributes["ActualRows"]), !stack.isEmpty {
                stack[stack.count - 1].actualRows = (stack[stack.count - 1].actualRows ?? 0) + rows
            }
        default:
            break
        }
    }

    func parser(
        _ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?
    ) {
        path.removeLast()
        switch name {
        case "RelOp":
            guard let builder = stack.popLast() else { return }
            let node = makeNode(builder)
            if stack.isEmpty {
                // The statement's root operator (a second one is a sibling
                // we cannot attach; keep the first).
                if current?.root == nil { current?.root = node }
            } else {
                stack[stack.count - 1].children.append(node)
            }
        case "MissingIndex":
            let groups = missingGroups.filter { !$0.columns.isEmpty }.map {
                "\($0.usage.capitalized): \($0.columns.joined(separator: ", "))"
            }
            let impact = missingImpact.map { "impact \($0)% — " } ?? ""
            current?.missingIndexes.append("\(impact)\(missingTable ?? "?") (\(groups.joined(separator: "; ")))")
        case _ where Self.statementElements.contains(name):
            if let statement = current { statements.append(statement) }
            current = nil
        default:
            break
        }
    }

    // MARK: - Nodes

    private func makeNode(_ b: Builder) -> PlanNode {
        let a = b.attributes
        let physical = a["PhysicalOp"] ?? "Operator"
        let logical = a["LogicalOp"]
        var title = physical
        if let logical, logical != physical, !logical.isEmpty,
            !physical.localizedCaseInsensitiveContains(logical)
        {
            title += " (\(logical))"
        }
        var details = b.details
        if a["Parallel"] == "true" || a["Parallel"] == "1" { details.insert(PlanDetail("Parallel", "yes"), at: 0) }
        if let mode = a["EstimatedExecutionMode"] { details.append(PlanDetail("Execution mode", mode)) }
        if let size = a["AvgRowSize"] { details.append(PlanDetail("Avg row size", "\(size) B")) }
        if let rebinds = Self.number(a["EstimateRebinds"]), rebinds > 0 {
            details.append(PlanDetail("Estimated rebinds", Self.compact(rebinds)))
        }
        var warnings = b.warnings
        if ["Table Scan", "Clustered Index Scan"].contains(physical),
            !b.details.contains(where: { $0.label == "Predicate" })
        {
            warnings.append("Reads the whole table")
        }
        if physical == "Key Lookup" || physical == "RID Lookup" {
            warnings.append("Looks up each row in the base table")
        }
        // Own cost is I/O + CPU of this operator alone; the subtree cost
        // includes the children.
        let io = Self.number(a["EstimateIO"]), cpu = Self.number(a["EstimateCPU"])
        let own = (io == nil && cpu == nil) ? nil : (io ?? 0) + (cpu ?? 0)
        return PlanNode(
            title: title, relation: b.relation, index: b.index, details: details,
            totalCost: Self.number(a["EstimatedTotalSubtreeCost"]), ownCost: own,
            estimatedRows: Self.number(a["EstimateRows"]), actualRows: b.actualRows,
            warning: warnings.isEmpty ? nil : warnings.joined(separator: "; "), children: b.children)
    }

    private func addWarnings(_ items: [String]) {
        guard !items.isEmpty else { return }
        if !stack.isEmpty {
            stack[stack.count - 1].warnings += items
        } else {
            current?.warnings += items
        }
    }

    private func appendToLastWarning(_ column: String) {
        if !stack.isEmpty, !stack[stack.count - 1].warnings.isEmpty {
            stack[stack.count - 1].warnings[stack[stack.count - 1].warnings.count - 1] += " \(column)"
        } else if var statement = current, !statement.warnings.isEmpty {
            statement.warnings[statement.warnings.count - 1] += " \(column)"
            current = statement
        }
    }

    /// The label for a `ScalarOperator` that is the direct payload of a
    /// predicate element, else nil.
    private func predicateOwner() -> String? {
        // …, "Predicate", "ScalarOperator"  or  "SeekPredicateNew","SeekKeys","Prefix","RangeColumns"…
        guard let parent = path.last else { return nil }
        switch parent {
        case "Predicate": return "Predicate"
        case "SeekPredicate", "SeekPredicateNew": return "Seek predicate"
        case "RangeExpressions", "StartRange", "EndRange": return "Seek predicate"
        case "ProbeColumn": return nil
        case "Residual": return "Residual predicate"
        default: return nil
        }
    }

    // MARK: - Helpers

    private static func warningText(_ name: String, _ a: [String: String]) -> String {
        switch name {
        case "SpillToTempDb": return "Spills to tempdb"
        case "NoJoinPredicate": return "No join predicate"
        case "PlanAffectingConvert":
            let issue = a["ConvertIssue"].map(humanize) ?? "Conversion"
            return "\(issue) affects the plan" + (a["Expression"].map { ": \(collapse($0, limit: 120))" } ?? "")
        case "ColumnsWithNoStatistics": return "No statistics on:"
        case "ColumnsWithStaleStatistics": return "Stale statistics on:"
        case "Wait": return "Wait \(a["WaitType"] ?? "") \(a["WaitTime"].map { "\($0) ms" } ?? "")"
        default: return humanize(name)
        }
    }

    /// "NoJoinPredicate" → "No join predicate".
    static func humanize(_ identifier: String) -> String {
        if identifier.contains(" ") { return identifier }
        var out = ""
        for (index, ch) in identifier.enumerated() {
            if ch.isUppercase, index > 0 { out += " " + String(ch).lowercased() } else { out.append(ch) }
        }
        return out
    }

    static func number(_ text: String?) -> Double? { text.flatMap { Double($0) } }

    static func compact(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.2f", value)
    }

    static func collapse(_ text: String, limit: Int) -> String { collapseText(text, limit: limit) }
}

private func collapse(_ text: String, limit: Int) -> String { ShowplanReader.collapseText(text, limit: limit) }

extension ShowplanReader {
    /// Whitespace runs to one space, capped.
    static func collapseText(_ text: String, limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }
}
