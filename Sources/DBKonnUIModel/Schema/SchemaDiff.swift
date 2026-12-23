import DBKonnCore
import Foundation

/// What differs between two schemas, read as "what the target needs in order
/// to look like the source".
public struct SchemaDiff: Sendable, Equatable {
    public enum Kind: String, Sendable { case added, removed, changed }

    public struct Item: Sendable, Equatable, Identifiable {
        /// `added`: only in the source. `removed`: only in the target.
        public var kind: Kind
        public var table: String
        /// One line per difference, for reading.
        public var details: [String]
        /// A view rather than a table.
        public var isView = false
        public var id: String { "\(kind.rawValue):\(table)" }
    }

    public var items: [Item]
    public var source: SchemaSnapshot
    public var target: SchemaSnapshot

    public var isEmpty: Bool { items.isEmpty }

    public init(source: SchemaSnapshot, target: SchemaSnapshot) {
        self.source = source
        self.target = target
        var items: [Item] = []
        let theirs = Dictionary(target.tables.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let ours = Set(source.tables.map(\.name))
        for table in source.tables {
            guard let other = theirs[table.name] else {
                items.append(Item(kind: .added, table: table.name, details: ["\(table.columns.count) columns"]))
                continue
            }
            let details = Self.compare(table, other, source: source, target: target)
            if !details.isEmpty { items.append(Item(kind: .changed, table: table.name, details: details)) }
        }
        for table in target.tables where !ours.contains(table.name) {
            items.append(Item(kind: .removed, table: table.name, details: ["\(table.columns.count) columns"]))
        }
        for view in Set(source.views).subtracting(target.views) {
            items.append(Item(kind: .added, table: view, details: ["view"], isView: true))
        }
        for view in Set(target.views).subtracting(source.views) {
            items.append(Item(kind: .removed, table: view, details: ["view"], isView: true))
        }
        // Another engine's definitions are written in another dialect.
        if source.engine == target.engine {
            for view in Set(source.views).intersection(target.views) {
                guard let a = source.viewDefinitions[view], let b = target.viewDefinitions[view],
                      SchemaSnapshot.normalizedDefinition(a, schema: source.schema)
                        != SchemaSnapshot.normalizedDefinition(b, schema: target.schema)
                else { continue }
                items.append(Item(kind: .changed, table: view, details: ["view definition differs"], isView: true))
            }
        }
        self.items = items.sorted { ($0.table, $0.kind.rawValue) < ($1.table, $1.kind.rawValue) }
    }

    // MARK: - Comparing

    static func type(_ column: ColumnInfo) -> String {
        if let full = column.fullType, !full.isEmpty { return full }
        if let length = column.maxLength, !column.dataType.contains("(") { return "\(column.dataType)(\(length))" }
        return column.dataType
    }

    /// A default without the schema's own name in it, so `nextval('a.seq')`
    /// and `nextval('b.seq')` compare equal across schemas.
    static func normalizedDefault(_ value: String?, schema: String?) -> String? {
        guard let value else { return nil }
        guard let schema, !schema.isEmpty else { return value }
        return value.replacingOccurrences(of: "'\(schema).", with: "'")
            .replacingOccurrences(of: "'\"\(schema)\".", with: "'")
    }

    /// Keys and indexes are matched by what they do, not by name: SQLite
    /// numbers its own, and two servers rarely agree.
    static func signature(_ index: IndexInfo, in table: SchemaSnapshot.Table? = nil) -> String {
        let kind = index.isUnique ? (table?.isUniqueConstraint(index) == true ? "unique constraint " : "unique ") : ""
        return "\(kind)(\(index.columns.joined(separator: ", ")))"
    }

    /// A check's expression without the spelling that varies: case, spaces,
    /// quoting and wrapping parentheses. Checks are matched on this, not on
    /// their (often generated) names.
    static func normalizedCheck(_ check: CheckConstraintInfo) -> String {
        var text = String(check.expression.lowercased().filter { !$0.isWhitespace && $0 != "`" && $0 != "\"" })
        while text.hasPrefix("("), text.hasSuffix(")"), isWrapped(text) { text = String(text.dropFirst().dropLast()) }
        return text
    }

    /// Whether the first `(` closes at the very end.
    static func isWrapped(_ text: String) -> Bool {
        var depth = 0
        for (i, c) in text.enumerated() {
            if c == "(" { depth += 1 } else if c == ")" {
                depth -= 1
                if depth == 0 { return i == text.count - 1 }
            }
        }
        return false
    }

    static func signature(_ key: ForeignKeyInfo, schema: String?) -> String {
        let other = key.foreignSchema.isEmpty || key.foreignSchema == schema ? "" : "\(key.foreignSchema)."
        return "(\(key.localColumns.joined(separator: ", "))) → \(other)\(key.foreignTable)"
            + "(\(key.foreignColumns.joined(separator: ", ")))"
    }

    static func columnChanges(
        _ source: ColumnInfo, _ target: ColumnInfo, sourceSchema: String?, targetSchema: String?,
        sourceSerial: Bool = false, targetSerial: Bool = false
    ) -> [String] {
        var changes: [String] = []
        if type(source).lowercased() != type(target).lowercased() {
            changes.append("type \(type(target)) → \(type(source))")
        }
        if source.nullable != target.nullable {
            changes.append(source.nullable ? "becomes nullable" : "becomes NOT NULL")
        }
        if sourceSerial != targetSerial {
            // A serial's default is its own sequence; comparing it would only
            // say the same thing again.
            changes.append(sourceSerial ? "becomes serial" : "no longer serial")
        } else if !sourceSerial {
            let new = normalizedDefault(source.defaultValue, schema: sourceSchema)
            let old = normalizedDefault(target.defaultValue, schema: targetSchema)
            if new != old { changes.append("default \(old ?? "none") → \(new ?? "none")") }
        }
        if source.enumValues != target.enumValues, source.enumValues != nil, target.enumValues != nil {
            changes.append("enum values differ")
        }
        return changes
    }

    private static func compare(
        _ a: SchemaSnapshot.Table, _ b: SchemaSnapshot.Table, source: SchemaSnapshot, target: SchemaSnapshot
    ) -> [String] {
        var details: [String] = []
        let theirs = Dictionary(b.columns.map { ($0.name, $0) }, uniquingKeysWith: { x, _ in x })
        for column in a.columns {
            guard let other = theirs[column.name] else {
                details.append("add column \(column.name) \(a.isSerial(column) ? "serial" : type(column))")
                continue
            }
            let changes = columnChanges(
                column, other, sourceSchema: source.schema, targetSchema: target.schema,
                sourceSerial: a.isSerial(column), targetSerial: b.isSerial(other))
            if !changes.isEmpty { details.append("\(column.name): \(changes.joined(separator: ", "))") }
        }
        let ours = Set(a.columns.map(\.name))
        for column in b.columns where !ours.contains(column.name) { details.append("drop column \(column.name)") }

        let pk = { (t: SchemaSnapshot.Table) in t.columns.filter(\.isPrimaryKey).map(\.name) }
        if pk(a) != pk(b) { details.append("primary key (\(pk(b).joined(separator: ", "))) → (\(pk(a).joined(separator: ", ")))") }

        let aIndexes = a.indexes.filter { !$0.isPrimary }.map { signature($0, in: a) }
        let bIndexes = b.indexes.filter { !$0.isPrimary }.map { signature($0, in: b) }
        details += aIndexes.filter { !bIndexes.contains($0) }.map { "add \($0.hasPrefix("unique constraint") ? "" : "index ")\($0)" }
        details += bIndexes.filter { !aIndexes.contains($0) }.map { "drop \($0.hasPrefix("unique constraint") ? "" : "index ")\($0)" }

        let aChecks = Dictionary(a.checks.map { (normalizedCheck($0), $0) }, uniquingKeysWith: { x, _ in x })
        let bChecks = Dictionary(b.checks.map { (normalizedCheck($0), $0) }, uniquingKeysWith: { x, _ in x })
        details += a.checks.filter { bChecks[normalizedCheck($0)] == nil }.map { "add check \($0.name) \($0.expression)" }
        details += b.checks.filter { aChecks[normalizedCheck($0)] == nil }.map { "drop check \($0.name) \($0.expression)" }

        let aKeys = a.foreignKeys.map { signature($0, schema: source.schema) }
        let bKeys = b.foreignKeys.map { signature($0, schema: target.schema) }
        details += aKeys.filter { !bKeys.contains($0) }.map { "add foreign key \($0)" }
        details += bKeys.filter { !aKeys.contains($0) }.map { "drop foreign key \($0)" }
        return details
    }
}
