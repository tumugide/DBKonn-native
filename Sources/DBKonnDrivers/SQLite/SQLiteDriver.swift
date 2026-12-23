import DBKonnCore
import Dispatch
import Foundation
import SQLite3

/// SQLite through the system `libsqlite3`.
///
/// SQLite's C API is synchronous, so the actor runs on its own serial dispatch
/// queue rather than Swift's cooperative pool: a long query then blocks one
/// dedicated thread instead of starving the pool every other task shares.
public actor SQLiteDriver: DatabaseConnection {
    public nonisolated let engine = DbEngine.sqlite

    private let queue: DispatchSerialQueue
    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    /// The `sqlite3*` handle. `nonisolated(unsafe)` only so that
    /// ``cancelRunningQuery()`` can reach it from another thread:
    /// `sqlite3_interrupt` is documented as safe to call concurrently, and
    /// nothing else touches the handle off the actor.
    private nonisolated(unsafe) var db: OpaquePointer?

    private let path: String

    /// Open the database at `path`, or an in-memory database for `:memory:`
    /// or an empty path.
    ///
    /// A missing file is an error rather than a silently created empty
    /// database — matching the Rust driver, whose sqlx options did not set
    /// `create_if_missing`. A mistyped path must not look like an empty
    /// database.
    public init(path: String) throws {
        let path = path.isEmpty ? ":memory:" : path
        self.path = path
        self.queue = DispatchSerialQueue(label: "dbkonn.sqlite", qos: .userInitiated)

        var handle: OpaquePointer?
        // No SQLITE_OPEN_URI: a path containing `?` or `#` must name a file,
        // not be parsed as URI parameters.
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
            | (path == ":memory:" ? SQLITE_OPEN_CREATE : 0)
        let status = sqlite3_open_v2(path, &handle, flags, nil)
        guard status == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) }
                ?? String(cString: sqlite3_errstr(status))
            sqlite3_close_v2(handle)
            throw DBKonnError.connection("\(message) (\(path))")
        }
        self.db = handle
        // Without a busy timeout, a concurrent writer returns SQLITE_BUSY at
        // once instead of waiting for the lock.
        sqlite3_busy_timeout(handle, 5_000)
        // sqlx enabled foreign-key enforcement by default; keep behaviour.
        sqlite3_exec(handle, "PRAGMA foreign_keys = ON", nil, nil, nil)
    }

    public init(config: ConnectionConfig) throws {
        try self.init(path: config.resolvedSQLitePath)
    }

    deinit {
        if let db { sqlite3_close_v2(db) }
    }

    private func handle() throws -> OpaquePointer {
        guard let db else { throw DBKonnError.connection("The SQLite connection is closed") }
        return db
    }

    // MARK: - Execution

    public func execute(sql: String, binds: [RowValue]) async throws -> QueryResult {
        try await execute(sql: sql, binds: binds, maxRows: nil)
    }

    public func execute(sql: String, binds: [RowValue], maxRows: Int?) async throws -> QueryResult {
        try await withTaskCancellationHandler {
            try executeNow(sql: sql, binds: binds, maxRows: maxRows)
        } onCancel: {
            self.interrupt()
        }
    }

    /// Run every statement in `sql`. With binds, `sql` must be exactly one
    /// statement — there is no sound way to distribute binds across a script.
    ///
    /// The result is the last statement that produced a result set, or, when
    /// none did, the total number of rows changed by the script. The Rust
    /// driver needed two code paths (sqlx's prepared path silently ran only
    /// the first statement of a script); stepping `sqlite3_prepare_v2`'s tail
    /// handles both.
    ///
    /// With `maxRows`, stepping stops as soon as one row past the cap shows
    /// there is more; the statement is then finalized (which abandons the
    /// rest of the scan) and the result is flagged ``QueryResult/truncated``.
    private func executeNow(sql: String, binds: [RowValue], maxRows: Int? = nil) throws -> QueryResult {
        let db = try handle()
        let clock = ContinuousClock()
        let start = clock.now

        var resultSet: (columns: [ColumnInfo], rows: [[RowValue]], truncated: Bool)?
        var changed: Int64 = 0
        var ranAnyStatement = false
        var truncated = false
        let cap = maxRows.flatMap { $0 > 0 ? $0 : nil }

        try sql.withCString { base in
            var cursor: UnsafePointer<CChar>? = base
            while let current = cursor, current.pointee != 0 {
                if Task.isCancelled { throw CancellationError() }
                var statement: OpaquePointer?
                var tail: UnsafePointer<CChar>?
                guard sqlite3_prepare_v2(db, current, -1, &statement, &tail) == SQLITE_OK else {
                    throw lastError(db)
                }
                cursor = tail
                // Whitespace or a comment prepares to no statement.
                guard let statement else { continue }
                defer { sqlite3_finalize(statement) }

                if !binds.isEmpty {
                    if ranAnyStatement {
                        throw DBKonnError.query("Parameterized SQL must be a single statement")
                    }
                    try bind(binds, to: statement, db: db)
                }
                ranAnyStatement = true

                truncated = false  // belongs to this statement's result set only
                let before = sqlite3_total_changes64(db)
                let columnCount = Int(sqlite3_column_count(statement))
                var rows: [[RowValue]] = []
                loop: while true {
                    switch sqlite3_step(statement) {
                    case SQLITE_ROW:
                        if let cap, rows.count >= cap {
                            truncated = true
                            break loop
                        }
                        rows.append((0..<columnCount).map { value(statement, Int32($0)) })
                    case SQLITE_DONE:
                        break loop
                    default:
                        throw lastError(db)
                    }
                }
                if columnCount > 0 {
                    resultSet = (columns(statement, count: columnCount, firstRow: rows.first), rows, truncated)
                } else {
                    changed += sqlite3_total_changes64(db) - before
                }
            }
        }

        let elapsed = clock.now - start
        if let resultSet {
            return QueryResult(
                columns: resultSet.columns, rows: resultSet.rows,
                rowCount: resultSet.rows.count, executionTimeMs: elapsed.millisecondsUInt64,
                truncated: resultSet.truncated)
        }
        return QueryResult(
            executionTimeMs: elapsed.millisecondsUInt64, affectedRows: UInt64(max(0, changed)))
    }

    private func bind(_ binds: [RowValue], to statement: OpaquePointer, db: OpaquePointer) throws {
        let expected = Int(sqlite3_bind_parameter_count(statement))
        guard expected == binds.count else {
            throw DBKonnError.query("Expected \(expected) bound values, got \(binds.count)")
        }
        for (offset, value) in binds.enumerated() {
            let index = Int32(offset + 1)
            let status: Int32
            switch value.bindValue {
            case .null: status = sqlite3_bind_null(statement, index)
            case .bool(let b): status = sqlite3_bind_int64(statement, index, b ? 1 : 0)
            case .integer(let i): status = sqlite3_bind_int64(statement, index, i)
            case .double(let d): status = sqlite3_bind_double(statement, index, d)
            case .text(let s): status = sqlite3_bind_text(statement, index, s, -1, SQLITE_TRANSIENT)
            case .blob(let data):
                status = data.withUnsafeBytes {
                    sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), SQLITE_TRANSIENT)
                }
            }
            guard status == SQLITE_OK else { throw lastError(db) }
        }
    }

    private func columns(_ statement: OpaquePointer, count: Int, firstRow: [RowValue]?) -> [ColumnInfo] {
        (0..<count).map { i in
            let name = sqlite3_column_name(statement, Int32(i)).map { String(cString: $0) } ?? "?"
            // Declared type for table columns; for expressions, the storage
            // class of the first value — what sqlx reported as the type name.
            let declared = sqlite3_column_decltype(statement, Int32(i)).map { String(cString: $0) }
            let type = declared ?? firstRow.map { Self.storageClassName($0[i]) } ?? ""
            return ColumnInfo(name: name, dataType: type, nullable: true, isPrimaryKey: false)
        }
    }

    private static func storageClassName(_ value: RowValue) -> String {
        switch value {
        case .null: "NULL"
        case .bool, .integer: "INTEGER"
        case .float: "REAL"
        case .text, .json: "TEXT"
        case .binary: "BLOB"
        }
    }

    /// A cell by its storage class — what SQLite actually holds, whatever the
    /// column claims — except that a `BOOLEAN` declaration maps 0/1 to a Bool.
    private func value(_ statement: OpaquePointer, _ i: Int32) -> RowValue {
        switch sqlite3_column_type(statement, i) {
        case SQLITE_NULL:
            return .null
        case SQLITE_INTEGER:
            let n = sqlite3_column_int64(statement, i)
            if let declared = sqlite3_column_decltype(statement, i),
               String(cString: declared).uppercased().hasPrefix("BOOL")
            {
                return .bool(n != 0)
            }
            return .integer(n)
        case SQLITE_FLOAT:
            return .float(sqlite3_column_double(statement, i))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, i))
            guard count > 0, let bytes = sqlite3_column_blob(statement, i) else { return .binary(Data()) }
            return .binary(Data(bytes: bytes, count: count))
        default:
            guard let text = sqlite3_column_text(statement, i) else { return .null }
            let count = Int(sqlite3_column_bytes(statement, i))
            return .text(String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self))
        }
    }

    private func lastError(_ db: OpaquePointer) -> DBKonnError {
        if sqlite3_errcode(db) == SQLITE_INTERRUPT {
            return .query("Query cancelled")
        }
        return .query(String(cString: sqlite3_errmsg(db)))
    }

    // MARK: - Cancellation and lifecycle

    public nonisolated func cancelRunningQuery() async {
        interrupt()
    }

    private nonisolated func interrupt() {
        if let db { sqlite3_interrupt(db) }
    }

    public func close() async {
        guard let db else { return }
        if sqlite3_get_autocommit(db) == 0 {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        }
        sqlite3_close_v2(db)
        self.db = nil
    }

    // MARK: - Transactions

    public var isInTransaction: Bool {
        guard let db else { return false }
        return sqlite3_get_autocommit(db) == 0
    }

    public func beginTransaction() async throws {
        guard !isInTransaction else { throw DBKonnError.driver("A transaction is already active") }
        _ = try executeNow(sql: "BEGIN", binds: [])
    }

    public func commitTransaction() async throws {
        guard isInTransaction else { throw DBKonnError.driver("No active transaction") }
        _ = try executeNow(sql: "COMMIT", binds: [])
    }

    public func rollbackTransaction() async throws {
        guard isInTransaction else { throw DBKonnError.driver("No active transaction") }
        _ = try executeNow(sql: "ROLLBACK", binds: [])
    }

    // MARK: - Metadata

    public func testConnection() async throws {
        _ = try executeNow(sql: "SELECT 1", binds: [])
    }

    /// The attached databases (`main`, `temp`, and any `ATTACH`ed file).
    public func listDatabases() async throws -> [String] {
        try executeNow(sql: "PRAGMA database_list", binds: []).rows.compactMap { $0[1].textValue }
    }

    public func createDatabase(_ name: String) async throws {
        throw DBKonnError.unsupported(
            "SQLite has no separate CREATE DATABASE — each database is its own file")
    }

    public func listSchemas() async throws -> [SchemaInfo] {
        [SchemaInfo(name: "main")]
    }

    public func listTables(schema: String?) async throws -> [TableInfo] {
        let master = "\(schemaPrefix(schema))sqlite_master"
        let result = try executeNow(
            sql: """
                SELECT name, type FROM \(master)
                WHERE type IN ('table', 'view', 'trigger') AND name NOT LIKE 'sqlite_%'
                ORDER BY name
                """,
            binds: [])
        return result.rows.map {
            TableInfo(schema: schema ?? "main", name: $0[0].textValue ?? "", tableType: $0[1].textValue ?? "")
        }
    }

    public func objectDDL(schema: String?, name: String, kind: ObjectKind) async throws -> String {
        // sqlite_master keeps each CREATE statement verbatim.
        let result = try executeNow(
            sql: "SELECT sql FROM \(schemaPrefix(schema))sqlite_master WHERE type = ? AND name = ?",
            binds: [.text(kind.rawValue), .text(name)])
        guard let ddl = result.rows.first?.first?.textValue else {
            throw DBKonnError.query("No \(kind.rawValue) named \(name) in sqlite_master")
        }
        return ddl
    }

    public func describeTable(schema: String?, table: String) async throws -> TableDetails {
        let quoted = SQLQuoting.quoteIdentifier(.sqlite, table)
        // table_info: cid, name, type, notnull, dflt_value, pk
        let columns = try pragma("table_info", quoted, schema: schema).map { row in
            ColumnInfo(
                name: row[1].textValue ?? "",
                dataType: row[2].textValue ?? "",
                nullable: row[3].integerValue == 0,
                isPrimaryKey: (row[5].integerValue ?? 0) > 0,
                defaultValue: row[4].isNull ? nil : row[4].displayText
            )
        }

        // index_list: seq, name, unique, origin, partial
        var indexes: [IndexInfo] = []
        for row in try pragma("index_list", quoted, schema: schema) {
            let name = row[1].textValue ?? ""
            // index_info: seqno, cid, name
            let indexColumns = try pragma(
                "index_info", SQLQuoting.quoteIdentifier(.sqlite, name), schema: schema
            ).compactMap { $0[2].textValue }
            indexes.append(
                IndexInfo(
                    name: name, columns: indexColumns,
                    isUnique: row[2].integerValue != 0, isPrimary: row[3].textValue == "pk"))
        }
        return TableDetails(columns: columns, indexes: indexes)
    }

    /// `PRAGMA foreign_key_list(t)` lists only the FKs where `t` is the child,
    /// so incoming keys are found by scanning every other table's list.
    public func listForeignKeys(schema: String?, table: String) async throws -> [ForeignKeyInfo] {
        var result = try childKeys(of: table, schema: schema)
        let others = try executeNow(
            sql: "SELECT name FROM \(schemaPrefix(schema))sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
            binds: []
        ).rows.compactMap { $0[0].textValue }
        for other in others where other != table {
            result += try childKeys(of: other, schema: schema).filter { $0.foreignTable == table }
        }
        return result
    }

    /// Four queries over the `pragma_*` table-valued functions instead of a
    /// pragma call per table and per index. Checks are not read: SQLite only
    /// keeps them inside the `CREATE TABLE` text.
    public func schemaStructure(
        schema: String?, tables: [String], progress: @escaping @Sendable (Int, Int) async -> Void
    ) async throws -> [TableStructure] {
        let master = "\(schemaPrefix(schema))sqlite_master"
        // pragma_*(name, schema): the schema is an optional trailing argument.
        let tail = schema.map { _ in ", ?" } ?? ""
        let binds: [RowValue] = schema.map { [.text($0)] } ?? []
        let phases = 4
        func step(_ phase: Int) async throws {
            try Task.checkCancellation()
            await progress(phase, phases)
        }
        var byTable: [String: TableStructure] = [:]
        for name in tables { byTable[name] = TableStructure(name: name, columns: []) }

        try await step(0)
        for row in try executeNow(
            sql: """
                SELECT m.name, p.name, p.type, p."notnull", p.dflt_value, p.pk
                FROM \(master) m, pragma_table_info(m.name\(tail)) p
                WHERE m.type = 'table' ORDER BY m.name, p.cid
                """,
            binds: binds
        ).rows {
            let table = row[0].textValue ?? ""
            guard byTable[table] != nil else { continue }
            byTable[table]!.columns.append(ColumnInfo(
                name: row[1].textValue ?? "", dataType: row[2].textValue ?? "",
                nullable: row[3].integerValue == 0, isPrimaryKey: (row[5].integerValue ?? 0) > 0,
                defaultValue: row[4].isNull ? nil : row[4].displayText))
        }

        try await step(1)
        var seen = Set<String>()
        for row in try executeNow(
            sql: """
                SELECT m.name, il.name, il."unique", il.origin, ii.name
                FROM \(master) m, pragma_index_list(m.name\(tail)) il, pragma_index_info(il.name\(tail)) ii
                WHERE m.type = 'table' ORDER BY m.name, il.seq, ii.seqno
                """,
            binds: binds + binds
        ).rows {
            let table = row[0].textValue ?? "", name = row[1].textValue ?? ""
            guard byTable[table] != nil else { continue }
            if seen.insert(table + "\u{0}" + name).inserted {
                byTable[table]!.indexes.append(IndexInfo(
                    name: name, columns: [], isUnique: row[2].integerValue != 0, isPrimary: row[3].textValue == "pk"))
            }
            // Expression indexes have a NULL column name.
            if let column = row[4].textValue {
                byTable[table]!.indexes[byTable[table]!.indexes.count - 1].columns.append(column)
            }
        }

        try await step(2)
        var keyIDs: [String: [Int64: Int]] = [:]
        for row in try executeNow(
            sql: """
                SELECT m.name, f.id, f."table", f."from", f."to"
                FROM \(master) m, pragma_foreign_key_list(m.name\(tail)) f
                WHERE m.type = 'table' ORDER BY m.name, f.id, f.seq
                """,
            binds: binds
        ).rows {
            let table = row[0].textValue ?? ""
            guard byTable[table] != nil else { continue }
            let id = row[1].integerValue ?? 0
            let from = row[3].textValue ?? "", to = row[4].textValue ?? ""
            if let i = keyIDs[table]?[id] {
                byTable[table]!.foreignKeys[i].localColumns.append(from)
                byTable[table]!.foreignKeys[i].foreignColumns.append(to)
            } else {
                keyIDs[table, default: [:]][id] = byTable[table]!.foreignKeys.count
                byTable[table]!.foreignKeys.append(ForeignKeyInfo(
                    name: "fk_\(table)_\(id)", schema: "", localTable: table, localColumns: [from],
                    foreignSchema: "", foreignTable: row[2].textValue ?? "", foreignColumns: [to]))
            }
        }
        try await step(3)
        await progress(phases, phases)
        return tables.compactMap { byTable[$0] }
    }

    private func childKeys(of table: String, schema: String?) throws -> [ForeignKeyInfo] {
        // foreign_key_list: id, seq, table, from, to, …
        var byID: [(id: Int64, key: ForeignKeyInfo)] = []
        for row in try pragma("foreign_key_list", SQLQuoting.quoteIdentifier(.sqlite, table), schema: schema) {
            let id = row[0].integerValue ?? 0
            let from = row[3].textValue ?? ""
            // `to` is NULL when the FK targets the parent's primary key implicitly.
            let to = row[4].textValue ?? ""
            if let i = byID.firstIndex(where: { $0.id == id }) {
                byID[i].key.localColumns.append(from)
                byID[i].key.foreignColumns.append(to)
            } else {
                byID.append((id, ForeignKeyInfo(
                    name: "fk_\(table)_\(id)", schema: "", localTable: table, localColumns: [from],
                    foreignSchema: "", foreignTable: row[2].textValue ?? "", foreignColumns: [to])))
            }
        }
        return byID.sorted { $0.id < $1.id }.map(\.key)
    }

    private func pragma(_ name: String, _ argument: String, schema: String?) throws -> [[RowValue]] {
        try executeNow(sql: "PRAGMA \(schemaPrefix(schema))\(name)(\(argument))", binds: []).rows
    }

    private func schemaPrefix(_ schema: String?) -> String {
        guard let schema, !schema.isEmpty else { return "" }
        return SQLQuoting.quoteIdentifier(.sqlite, schema) + "."
    }
}

/// SQLite's "copy the buffer now" destructor sentinel, which Swift cannot
/// import as a constant.
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
