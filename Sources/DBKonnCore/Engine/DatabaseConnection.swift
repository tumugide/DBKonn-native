import Foundation

/// The kind of a schema object, as listed in the sidebar and passed to
/// ``DatabaseConnection/objectDDL(schema:name:kind:)``.
///
/// Raw values are the `TableInfo.tableType` strings the drivers emit, which
/// were part of the Rust app's wire format and persisted session state.
public enum ObjectKind: String, Sendable, Codable, CaseIterable {
    case table
    case view
    case materializedView = "materialized view"
    case foreignTable = "foreign table"
    case function
    case procedure
    case trigger

    /// Whether rows can be browsed in the grid.
    public var isBrowsable: Bool {
        switch self {
        case .table, .view, .materializedView, .foreignTable: true
        case .function, .procedure, .trigger: false
        }
    }
}

extension TableInfo {
    /// The object kind, or `nil` for a type string this build does not know.
    public var kind: ObjectKind? { ObjectKind(rawValue: tableType) }
}

/// A validated `WHERE` fragment plus the values bound into it.
///
/// The fragment is the filter bar's output. Its placeholders use the
/// engine's bind syntax (`$1` for Postgres, `?` for MySQL/SQLite, `@p1` for
/// SQL Server) and are numbered from 1; drivers append their own binds (a
/// keyset bound) after these.
public struct RowFilter: Sendable, Equatable {
    public var clause: String
    public var binds: [RowValue]

    public init(_ clause: String, binds: [RowValue] = []) {
        self.clause = clause
        self.binds = binds
    }

    /// Whether the filter restricts anything.
    public var isEmpty: Bool { clause.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// One open database session.
///
/// Every driver is an `actor`, so calls on one connection are serialized by
/// the compiler: this is the Rust `DbConnection` plus its
/// `TokioMutex<Option<Transaction>>`, with the locking discipline enforced by
/// the type system. Each actor owns exactly one physical connection, so a
/// transaction begun here is the transaction every later call runs in —
/// including ``countRows(schema:table:filter:)``, which the Rust app ran on a
/// different pooled connection on three of four engines.
///
/// Failures throw ``DBKonnError``. ``QueryResult/error`` is reserved for UI
/// code that wants to show a failed statement as a result tab.
public protocol DatabaseConnection: Actor {
    /// The engine, readable without hopping onto the actor.
    nonisolated var engine: DbEngine { get }

    /// Round-trip a trivial query to prove the session is alive.
    func testConnection() async throws

    func listDatabases() async throws -> [String]
    /// - Throws: if `name` fails ``AlterBuilder/validateDatabaseName(_:)`` —
    ///   DDL names cannot be bound, so the charset is the injection guard.
    func createDatabase(_ name: String) async throws
    func listSchemas() async throws -> [SchemaInfo]
    func listTables(schema: String?) async throws -> [TableInfo]
    func describeTable(schema: String?, table: String) async throws -> TableDetails
    /// Foreign keys in both directions: where `table` is the child *and* where
    /// it is the parent.
    func listForeignKeys(schema: String?, table: String) async throws -> [ForeignKeyInfo]

    /// Run SQL, binding `binds` to its placeholders. With no binds, drivers
    /// that can run a multi-statement script do so.
    func execute(sql: String, binds: [RowValue]) async throws -> QueryResult

    /// ``execute(sql:binds:)`` that stops reading once `maxRows` rows of the
    /// result set have arrived and reports ``QueryResult/truncated``. Drivers
    /// stop the fetch itself (and cancel the rest server-side where the
    /// protocol allows) instead of buffering everything and trimming. `nil`
    /// means no cap. The default implementation trims after the fact, for
    /// conformers that cannot stop early.
    func execute(sql: String, binds: [RowValue], maxRows: Int?) async throws -> QueryResult

    /// Columns, indexes, outgoing foreign keys and check constraints of the
    /// named tables, read in a handful of catalog queries instead of several
    /// per table. `progress` is called with (done, total) as phases finish.
    /// The default implementation loops over ``describeTable(schema:table:)``
    /// and ``listForeignKeys(schema:table:)``; it knows nothing of checks.
    func schemaStructure(
        schema: String?, tables: [String], progress: @escaping @Sendable (Int, Int) async -> Void
    ) async throws -> [TableStructure]

    /// The `CREATE …` text for a view, routine, or trigger.
    func objectDDL(schema: String?, name: String, kind: ObjectKind) async throws -> String

    func beginTransaction() async throws
    func commitTransaction() async throws
    func rollbackTransaction() async throws
    var isInTransaction: Bool { get }

    /// Ask the server to abandon the statement currently running on this
    /// connection. Best effort, callable from any context — it deliberately
    /// does not wait for the actor, which is busy running that statement.
    nonisolated func cancelRunningQuery() async

    /// Roll back any open transaction and release the connection.
    func close() async

    /// Run `sql` (`SET search_path …`, `USE …`) to make `schema` the one
    /// unqualified names resolve in, for as long as this connection lives. A
    /// connection that replaces its session restores the setting before
    /// anything else runs on the new one, and puts it back when a rollback
    /// reverts it. The person's own later `SET search_path` / `USE` replaces it.
    ///
    /// When this throws, statements fail rather than run in another schema,
    /// until a context can be set.
    ///
    /// The default implementation only runs `sql`: a single physical session
    /// has nothing to restore.
    func setSessionContext(_ sql: String, schema: String) async throws

    /// The context the next statement runs in, or `nil` while it is the one
    /// the server started the session with (or is not tracked).
    var sessionContext: SessionContext? { get }
}

// MARK: - Shared behaviour

extension DatabaseConnection {
    public func setSessionContext(_ sql: String, schema: String) async throws {
        _ = try await execute(sql: sql, binds: [])
    }

    public var sessionContext: SessionContext? { nil }

    public func execute(sql: String) async throws -> QueryResult {
        try await execute(sql: sql, binds: [])
    }

    public func execute(sql: String, binds: [RowValue], maxRows: Int?) async throws -> QueryResult {
        var result = try await execute(sql: sql, binds: binds)
        if let maxRows, maxRows > 0, result.rows.count > maxRows {
            result.rows = Array(result.rows.prefix(maxRows))
            result.rowCount = maxRows
            result.truncated = true
        }
        return result
    }

    public func schemaStructure(
        schema: String?, tables: [String], progress: @escaping @Sendable (Int, Int) async -> Void
    ) async throws -> [TableStructure] {
        var result: [TableStructure] = []
        for (i, name) in tables.enumerated() {
            try Task.checkCancellation()
            await progress(i, tables.count)
            let details = try await describeTable(schema: schema, table: name)
            let keys = try await listForeignKeys(schema: schema, table: name)
            result.append(TableStructure(
                name: name, columns: details.columns, indexes: details.indexes,
                foreignKeys: keys.filter {
                    // Both directions come back; another schema's same-named
                    // table is not this one.
                    $0.localTable == name && ($0.schema.isEmpty || schema == nil || $0.schema == schema)
                }))
        }
        return result
    }

    /// Apply one structure change and return the SQL that ran, which the UI
    /// shows as confirmation.
    public func alterTable(
        schema: String?, table: String, _ request: AlterRequest
    ) async throws -> String {
        let sql = try AlterBuilder.buildAlterSQL(
            engine: engine, schema: schema, table: table, request: request)
        _ = try await execute(sql: sql)
        return sql
    }

    /// One page of a table, optionally filtered.
    ///
    /// When the result carries no column metadata (some engines only describe
    /// columns alongside a first row), the table's declared columns are
    /// substituted so the grid can still draw its header.
    public func fetchRows(
        schema: String?, table: String, page: PageRequest, filter: RowFilter? = nil
    ) async throws -> QueryResult {
        let query = try TableQueryBuilder.selectPage(
            engine: engine, schema: schema, table: table, page: page, filter: filter)
        var result = try await execute(sql: query.sql, binds: query.binds)
        if result.columns.isEmpty {
            result.columns = try await describeTable(schema: schema, table: table).columns
        }
        return result
    }

    /// `COUNT(*)` for a table, optionally filtered. Runs on this connection,
    /// so inside an open transaction it counts the transaction's view.
    public func countRows(
        schema: String?, table: String, filter: RowFilter? = nil
    ) async throws -> Int64 {
        let query = try TableQueryBuilder.count(
            engine: engine, schema: schema, table: table, filter: filter)
        let result = try await execute(sql: query.sql, binds: query.binds)
        guard let cell = result.rows.first?.first else {
            throw DBKonnError.query("COUNT(*) returned no rows")
        }
        switch cell {
        case .integer(let n): return n
        case .text(let s) where Int64(s) != nil: return Int64(s)!
        case .float(let f): return Int64(f)
        default: throw DBKonnError.query("COUNT(*) returned \(cell)")
        }
    }
}

/// A table's `CHECK` constraint.
public struct CheckConstraintInfo: Sendable, Equatable, Codable {
    public var name: String
    /// The boolean expression, without the `CHECK` keyword.
    public var expression: String

    public init(name: String, expression: String) {
        self.name = name
        self.expression = expression
    }
}

/// Everything ``DatabaseConnection/schemaStructure(schema:tables:progress:)``
/// reads about one table.
public struct TableStructure: Sendable, Equatable {
    public var name: String
    public var columns: [ColumnInfo]
    public var indexes: [IndexInfo]
    /// Only the keys this table owns (it is the child).
    public var foreignKeys: [ForeignKeyInfo]
    public var checks: [CheckConstraintInfo]
    /// Names of indexes that exist because of a `UNIQUE` constraint. Only
    /// engines that tell constraints from unique indexes fill this in.
    public var uniqueConstraints: Set<String>
    /// Columns whose default is the next value of a sequence the column owns
    /// (Postgres `serial`). `nil` when the engine did not say.
    public var serialColumns: Set<String>?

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
}

/// A connection that can be kept warm between uses: pinged when idle, and
/// replaced if the ping finds it dead. TablePlus' "keep connection alive"
/// does the same every 30 seconds.
public protocol KeepAlive: Sendable {
    func keepAlive() async
}
