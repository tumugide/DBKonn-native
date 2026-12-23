import Foundation

/// One labelled fact on a plan node ("Filter: (a > 1)").
public struct PlanDetail: Sendable, Equatable {
    public var label: String
    public var value: String

    public init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }
}

/// One operation in an execution plan.
public struct PlanNode: Sendable, Equatable, Identifiable {
    /// Pre-order position in the tree; unique within a plan.
    public var id: Int = 0
    public var title: String
    public var relation: String?
    public var index: String?
    public var details: [PlanDetail] = []
    public var startupCost: Double?
    public var totalCost: Double?
    /// Cost the node adds itself, when the engine reports it directly
    /// (MySQL). Otherwise derived from the children's totals.
    public var ownCost: Double?
    public var estimatedRows: Double?
    public var actualRows: Double?
    /// Time per loop until the node finished, in milliseconds.
    public var actualTimeMs: Double?
    public var loops: Double?
    /// Something worth a second look, e.g. a full table scan.
    public var warning: String?
    public var children: [PlanNode] = []

    // Filled in by `QueryPlan.init`.
    public internal(set) var selfCost: Double?
    public internal(set) var selfTimeMs: Double?
    /// 0...1: this node's share of the plan's most expensive node.
    public internal(set) var heat: Double = 0

    public init(
        title: String, relation: String? = nil, index: String? = nil, details: [PlanDetail] = [],
        startupCost: Double? = nil, totalCost: Double? = nil, ownCost: Double? = nil,
        estimatedRows: Double? = nil, actualRows: Double? = nil, actualTimeMs: Double? = nil,
        loops: Double? = nil, warning: String? = nil, children: [PlanNode] = []
    ) {
        self.title = title
        self.relation = relation
        self.index = index
        self.details = details
        self.startupCost = startupCost
        self.totalCost = totalCost
        self.ownCost = ownCost
        self.estimatedRows = estimatedRows
        self.actualRows = actualRows
        self.actualTimeMs = actualTimeMs
        self.loops = loops
        self.warning = warning
        self.children = children
    }

    /// Time including all loops.
    public var totalTimeMs: Double? { actualTimeMs.map { $0 * (loops ?? 1) } }

    /// One of the plan's most expensive operations.
    public var isHot: Bool { heat >= QueryPlan.hotThreshold }
}

/// A node and its depth, in display order.
public struct PlanRow: Sendable, Equatable, Identifiable {
    public var node: PlanNode
    public var depth: Int
    public var id: Int { node.id }
}

public enum PlanFormat: Sendable, Equatable {
    case postgresJSON
    case mysqlJSON
    case mysqlTree
    case sqliteQueryPlan
    /// SQL Server `SET SHOWPLAN_XML ON`: one XML document per row.
    case mssqlShowplanXML
}

/// A parsed execution plan: a tree of operations with costs, rows and
/// (when the statement was run) timings, plus the raw text it came from.
public struct QueryPlan: Sendable, Equatable {
    /// Nodes at or above this share of the most expensive node are flagged.
    public static let hotThreshold = 0.5

    public var root: PlanNode
    public var planningTimeMs: Double?
    public var executionTimeMs: Double?
    /// Whether the statement was executed, so rows and times are measured.
    public var analyzed: Bool
    public var raw: String

    /// Pre-order walk of the tree, finalised: ids assigned and self cost,
    /// self time and heat computed.
    public init(
        root: PlanNode, planningTimeMs: Double? = nil, executionTimeMs: Double? = nil,
        analyzed: Bool = false, raw: String
    ) {
        var root = root
        var counter = 0
        Self.finalize(&root, counter: &counter)
        // Rank by measured time when there is any, else by cost.
        let all = Self.flatten(root)
        let useTime = all.contains { $0.selfTimeMs != nil }
        let useCost = all.contains { $0.selfCost != nil }
        func metric(_ n: PlanNode) -> Double {
            useTime ? (n.selfTimeMs ?? 0) : useCost ? (n.selfCost ?? 0) : 0
        }
        let peak = all.map(metric).max() ?? 0
        if peak > 0 { Self.applyHeat(&root, peak: peak, metric: metric) }
        self.root = root
        self.planningTimeMs = planningTimeMs
        self.executionTimeMs = executionTimeMs
        self.analyzed = analyzed
        self.raw = raw
    }

    public var rows: [PlanRow] {
        var out: [PlanRow] = []
        func walk(_ node: PlanNode, _ depth: Int) {
            out.append(PlanRow(node: node, depth: depth))
            for child in node.children { walk(child, depth + 1) }
        }
        walk(root, 0)
        return out
    }

    public var nodeCount: Int { Self.flatten(root).count }

    /// The costliest operations, most expensive first.
    public var hotspots: [PlanNode] {
        Self.flatten(root).filter(\.isHot).sorted { $0.heat > $1.heat }
    }

    // MARK: - Finalising

    private static func flatten(_ node: PlanNode) -> [PlanNode] {
        [node] + node.children.flatMap(flatten)
    }

    private static func finalize(_ node: inout PlanNode, counter: inout Int) {
        node.id = counter
        counter += 1
        for index in node.children.indices {
            finalize(&node.children[index], counter: &counter)
        }
        if let own = node.ownCost {
            node.selfCost = own
        } else if let total = node.totalCost {
            let below = node.children.compactMap(\.totalCost).reduce(0, +)
            node.selfCost = max(0, total - below)
        }
        if let total = node.totalTimeMs {
            let below = node.children.compactMap(\.totalTimeMs).reduce(0, +)
            node.selfTimeMs = max(0, total - below)
        }
    }

    private static func applyHeat(_ node: inout PlanNode, peak: Double, metric: (PlanNode) -> Double) {
        node.heat = min(1, metric(node) / peak)
        for index in node.children.indices {
            applyHeat(&node.children[index], peak: peak, metric: metric)
        }
    }
}
