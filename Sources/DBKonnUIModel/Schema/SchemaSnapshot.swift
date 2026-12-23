import DBKonnCore
import Foundation

/// The structure of one schema, read once: what the diff compares and the
/// diagram draws.
public struct SchemaSnapshot: Sendable, Equatable {
    public struct Table: Sendable, Equatable, Identifiable {
        public var name: String
        public var columns: [ColumnInfo]
        public var indexes: [IndexInfo]
        /// Only the keys this table owns (it is the child).
        public var foreignKeys: [ForeignKeyInfo]
        public var checks: [CheckConstraintInfo]
        /// Indexes that back a `UNIQUE` constraint, where the engine says so.
        public var uniqueConstraints: Set<String>
        /// Columns that are `serial` (default is the next value of a sequence
        /// they own). `nil` when the engine did not say: a `nextval` default
        /// is then taken to mean serial.
        public var serialColumns: Set<String>?
        public var id: String { name }

        public init(
            name: String, columns: [ColumnInfo], indexes: [IndexInfo] = [], foreignKeys: [ForeignKeyInfo] = [],
            checks: [CheckConstraintInfo] = [], uniqueConstraints: Set<String> = [], serialColumns: Set<String>? = nil
        ) {
            self.name = name
            self.columns = columns
            self.indexes = indexes
            self.foreignKeys = foreignKeys
            self.checks = checks
            self.uniqueConstraints = uniqueConstraints
            self.serialColumns = serialColumns
        }

        init(_ structure: TableStructure) {
            self.init(
                name: structure.name, columns: structure.columns, indexes: structure.indexes,
                foreignKeys: structure.foreignKeys, checks: structure.checks,
                uniqueConstraints: structure.uniqueConstraints, serialColumns: structure.serialColumns)
        }

        public func isSerial(_ column: ColumnInfo) -> Bool {
            if let serialColumns { return serialColumns.contains(column.name) }
            return column.defaultValue?.hasPrefix("nextval(") == true
        }

        public func isUniqueConstraint(_ index: IndexInfo) -> Bool { uniqueConstraints.contains(index.name) }
    }

    public var engine: DbEngine
    public var schema: String?
    public var tables: [Table]
    /// Views (and materialized views), by name.
    public var views: [String]
    /// Each view's `CREATE` text as the engine reports it. Missing for a view
    /// whose definition could not be read.
    public var viewDefinitions: [String: String]

    public init(
        engine: DbEngine, schema: String?, tables: [Table], views: [String] = [],
        viewDefinitions: [String: String] = [:]
    ) {
        self.engine = engine
        self.schema = schema
        self.tables = tables
        self.views = views
        self.viewDefinitions = viewDefinitions
    }

    /// Reads the whole schema in a few bulk catalog queries, reporting
    /// (done, total) as it goes; cancelling stops it between queries.
    public static func load(
        from connection: any DatabaseConnection, engine: DbEngine, schema: String?,
        progress: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> SchemaSnapshot {
        let objects = try await connection.listTables(schema: schema)
        let names = objects.filter { $0.kind == .table }.map(\.name).sorted()
        let views = objects.filter { $0.kind == .view || $0.kind == .materializedView }.map(\.name).sorted()
        // Structure is most of the work; view definitions are the tail.
        let total = names.count + views.count
        await progress(0, total)
        let relay = ProgressRelay(progress)
        let structures = try await connection.schemaStructure(schema: schema, tables: names) { done, of in
            await relay.report(of == 0 ? 0 : done * names.count / of, total)
        }
        var viewDefinitions: [String: String] = [:]
        for (i, view) in views.enumerated() {
            try Task.checkCancellation()
            await progress(names.count + i, total)
            let kind = objects.first { $0.name == view && ($0.kind == .view || $0.kind == .materializedView) }?.kind ?? .view
            if let ddl = try? await connection.objectDDL(schema: schema, name: view, kind: kind) {
                viewDefinitions[view] = ddl
            }
        }
        await progress(total, total)
        return SchemaSnapshot(
            engine: engine, schema: schema, tables: structures.map(Table.init).sorted { $0.name < $1.name },
            views: views, viewDefinitions: viewDefinitions)
    }

    /// A view definition with the things that differ between two otherwise
    /// identical views removed: whitespace, this schema's own name, MySQL's
    /// `DEFINER`/`ALGORITHM` prefix.
    public static func normalizedDefinition(_ ddl: String, schema: String?) -> String {
        var text = ddl
        if let schema, !schema.isEmpty {
            text = text.replacingOccurrences(of: "\"\(schema)\".", with: "")
                .replacingOccurrences(of: "`\(schema)`.", with: "")
            text = text.replacingOccurrences(
                of: #"(?<![\w"`])"# + NSRegularExpression.escapedPattern(for: schema) + #"\."#,
                with: "", options: .regularExpression)
        }
        if let range = text.range(of: #"^CREATE\s+(ALGORITHM\s*=\s*\w+\s+)?(DEFINER\s*=\s*\S+\s+)?(SQL\s+SECURITY\s+\w+\s+)?"#, options: [.regularExpression, .caseInsensitive]) {
            text.replaceSubrange(range, with: "CREATE ")
        }
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// Hands a main-actor progress callback to a `@Sendable` bulk-load closure.
private struct ProgressRelay: Sendable {
    private let callback: @MainActor @Sendable (Int, Int) -> Void
    init(_ callback: @escaping @MainActor @Sendable (Int, Int) -> Void) { self.callback = callback }
    func report(_ done: Int, _ total: Int) async { await callback(done, total) }
}
