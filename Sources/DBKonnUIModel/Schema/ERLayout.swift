import DBKonnCore
import Foundation

/// Places tables for an entity-relationship diagram: referenced tables on the
/// left, the tables that point at them to the right, and unrelated ones in a
/// block underneath.
public struct ERLayout: Sendable, Equatable {
    public struct Row: Sendable, Equatable, Identifiable {
        public var name: String
        public var type: String
        public var isPrimaryKey: Bool
        public var isForeignKey: Bool
        public var id: String { name }
    }

    public struct Node: Sendable, Equatable, Identifiable {
        public var id: String
        public var rows: [Row]
        /// Columns left out by "keys only".
        public var hidden: Int
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double
    }

    public struct Edge: Sendable, Equatable, Identifiable {
        public var id: String
        /// The child table and column that hold the key.
        public var from: String
        public var fromColumn: String
        public var to: String
        public var toColumn: String
    }

    public static let headerHeight = 28.0
    public static let rowHeight = 18.0
    public static let nodeWidth = 230.0
    static let columnGap = 90.0
    static let rowGap = 28.0
    /// A column of tables taller than this wraps into another.
    static let maxColumnHeight = 1800.0

    public var nodes: [Node]
    public var edges: [Edge]
    public var width: Double
    public var height: Double

    public init(_ snapshot: SchemaSnapshot, keysOnly: Bool = false) {
        let names = Set(snapshot.tables.map(\.name))
        var edges: [Edge] = []
        var parents: [String: Set<String>] = [:]
        var linked: Set<String> = []
        for table in snapshot.tables {
            for key in table.foreignKeys where names.contains(key.foreignTable) {
                guard let from = key.localColumns.first else { continue }
                edges.append(Edge(
                    id: "\(table.name).\(key.name)", from: table.name, fromColumn: from,
                    to: key.foreignTable, toColumn: key.foreignColumns.first ?? ""))
                linked.formUnion([table.name, key.foreignTable])
                if key.foreignTable != table.name { parents[table.name, default: []].insert(key.foreignTable) }
            }
        }

        // Depth = longest chain of references. A cycle stops where it closes.
        var depth: [String: Int] = [:]
        var visiting: Set<String> = []
        func rank(_ name: String) -> Int {
            if let known = depth[name] { return known }
            guard visiting.insert(name).inserted else { return 0 }
            defer { visiting.remove(name) }
            let value = (parents[name] ?? []).sorted().map { rank($0) + 1 }.max() ?? 0
            depth[name] = value
            return value
        }

        func node(_ table: SchemaSnapshot.Table) -> Node {
            let foreign = Set(table.foreignKeys.flatMap(\.localColumns))
            let all = table.columns.map {
                Row(name: $0.name, type: $0.dataType, isPrimaryKey: $0.isPrimaryKey, isForeignKey: foreign.contains($0.name))
            }
            let rows = keysOnly ? all.filter { $0.isPrimaryKey || $0.isForeignKey } : all
            let hidden = all.count - rows.count
            let height = Self.headerHeight + Double(rows.count + (hidden > 0 ? 1 : 0)) * Self.rowHeight + 6
            return Node(id: table.name, rows: rows, hidden: hidden, x: 0, y: 0, width: Self.nodeWidth, height: height)
        }

        var layers: [Int: [Node]] = [:]
        var loose: [Node] = []
        for table in snapshot.tables.sorted(by: { $0.name < $1.name }) {
            if linked.contains(table.name) { layers[rank(table.name), default: []].append(node(table)) }
            else { loose.append(node(table)) }
        }

        var placed: [Node] = []
        var centers: [String: Double] = [:]
        var x = Self.rowGap
        var bottom = 0.0
        for key in layers.keys.sorted() {
            // Order by where the referenced tables already sit, which keeps
            // most lines short and untangled.
            let ordered = layers[key]!.enumerated().sorted { a, b in
                let weight = { (n: Node) -> Double in
                    let ys = (parents[n.id] ?? []).compactMap { centers[$0] }
                    return ys.isEmpty ? .greatestFiniteMagnitude : ys.reduce(0, +) / Double(ys.count)
                }
                return (weight(a.element), a.offset) < (weight(b.element), b.offset)
            }.map(\.element)
            var y = Self.rowGap
            for var n in ordered {
                if y > Self.rowGap, y + n.height > Self.maxColumnHeight {
                    x += Self.nodeWidth + Self.rowGap
                    y = Self.rowGap
                }
                n.x = x
                n.y = y
                centers[n.id] = y + n.height / 2
                y += n.height + Self.rowGap
                bottom = max(bottom, y)
                placed.append(n)
            }
            x += Self.nodeWidth + Self.columnGap
        }

        // Unrelated tables, in a grid below.
        let perRow = max(Int((max(x, 1200) - Self.rowGap) / (Self.nodeWidth + Self.rowGap)), 1)
        var y = bottom + (placed.isEmpty ? Self.rowGap : Self.rowGap * 2)
        for start in stride(from: 0, to: loose.count, by: perRow) {
            var tallest = 0.0
            for (i, var n) in loose[start..<min(start + perRow, loose.count)].enumerated() {
                n.x = Self.rowGap + Double(i) * (Self.nodeWidth + Self.rowGap)
                n.y = y
                tallest = max(tallest, n.height)
                placed.append(n)
            }
            y += tallest + Self.rowGap
        }

        self.nodes = placed
        self.edges = edges
        self.width = (placed.map { $0.x + $0.width }.max() ?? 0) + Self.rowGap
        self.height = (placed.map { $0.y + $0.height }.max() ?? 0) + Self.rowGap
    }

    /// The vertical offset of a column's line inside its node, or the header's
    /// when the column is not shown.
    public static func anchorOffset(of column: String, in node: Node) -> Double {
        guard let i = node.rows.firstIndex(where: { $0.name == column }) else { return headerHeight / 2 }
        return headerHeight + (Double(i) + 0.5) * rowHeight + 3
    }
}
