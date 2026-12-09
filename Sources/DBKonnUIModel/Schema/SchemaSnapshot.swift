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
        public var id: String { name }

        public init(
            name: String, columns: [ColumnInfo], indexes: [IndexInfo] = [], foreignKeys: [ForeignKeyInfo] = []
        ) {
            self.name = name
            self.columns = columns
            self.indexes = indexes
            self.foreignKeys = foreignKeys
        }
    }

    public var engine: DbEngine
    public var schema: String?
    public var tables: [Table]
    /// Views are compared by name only.
    public var views: [String]

    public init(engine: DbEngine, schema: String?, tables: [Table], views: [String] = []) {
        self.engine = engine
        self.schema = schema
        self.tables = tables
        self.views = views
    }

    /// Reads the whole schema, one table at a time so progress can be shown
    /// and the load can be cancelled between tables.
    public static func load(
        from connection: any DatabaseConnection, engine: DbEngine, schema: String?,
        progress: @MainActor @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> SchemaSnapshot {
        let objects = try await connection.listTables(schema: schema)
        let names = objects.filter { $0.kind == .table }.map(\.name).sorted()
        var tables: [Table] = []
        for (i, name) in names.enumerated() {
            try Task.checkCancellation()
            await progress(i, names.count)
            let details = try await connection.describeTable(schema: schema, table: name)
            let keys = try await connection.listForeignKeys(schema: schema, table: name)
            tables.append(Table(
                name: name, columns: details.columns, indexes: details.indexes,
                foreignKeys: keys.filter {
                    // Both directions come back; another schema's same-named
                    // table is not this one.
                    $0.localTable == name && ($0.schema.isEmpty || schema == nil || $0.schema == schema)
                }))
        }
        let views = objects.filter { $0.kind == .view || $0.kind == .materializedView }.map(\.name).sorted()
        return SchemaSnapshot(engine: engine, schema: schema, tables: tables, views: views)
    }
}
