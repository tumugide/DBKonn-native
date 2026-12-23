import DBKonnCore
import Foundation
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOSSL
import NIOPosix
import TDSNIO

/// SQL Server over a single `TDSConnection`.
///
/// The Rust driver kept a hand-rolled pool of ten tiberius clients plus a
/// dedicated one for transactions, and health-checked every checkout because
/// a cancelled query could leave a pooled client desynced. One connection per
/// actor removes all of that: calls are serialized, a transaction is simply
/// the session's state, and cancellation is TDS's own attention signal.
///
/// Statements with binds run through `sp_executesql` with named parameters
/// `@p1`, `@p2`, …, which is what ``TableQueryBuilder`` emits.
public actor MSSQLDriver: DatabaseConnection {
    public nonisolated let engine = DbEngine.mssql

    private nonisolated let connection: TDSConnection
    private let tunnel: SSHTunnel?
    /// Follows the server's ENVCHANGE begin/commit/rollback tokens, so a
    /// `BEGIN TRAN` typed in the editor is tracked too.
    private nonisolated let transactionFlag: NIOLockedValueBox<Bool>
    private var closed = false

    /// Connect using `config`, whose password is already filled in.
    ///
    /// - Parameter tunnel: an open SSH tunnel to dial through. The driver
    ///   owns it from here on and closes it in ``close()``.
    public init(config: ConnectionConfig, tunnel: SSHTunnel? = nil) async throws {
        self.tunnel = tunnel
        let endpoint = Endpoint(config: config, tunnel: tunnel)
        let flag = NIOLockedValueBox(false)
        transactionFlag = flag
        connection = try await Self.login(config: config, endpoint: endpoint, transactionFlag: flag)
    }

    private static func login(
        config: ConnectionConfig, endpoint: Endpoint, transactionFlag flag: NIOLockedValueBox<Bool>
    ) async throws -> TDSConnection {
        let policy = config.resolvedTLS
        let logger = {
            var logger = Logger(label: "dbkonn.mssql")
            logger.logLevel = .warning
            return logger
        }()
        let id = nextID()
        let hostName = shortHostName()

        @Sendable func open(_ tls: TDSConnection.Configuration.TLS) async throws -> TDSConnection {
            var configuration = TDSConnection.Configuration(
                host: endpoint.host, port: endpoint.port,
                username: config.username ?? "sa", password: config.password ?? "",
                database: config.database.flatMap { $0.isEmpty ? nil : $0 }, tls: tls,
                applicationName: "DBKonn", clientHostName: hostName)
            configuration.options.connectTimeout = .seconds(15)
            configuration.options.tlsServerName = endpoint.serverName
            configuration.options.envChangeHandler = { change in
                switch change.type {
                case 8: flag.withLockedValue { $0 = true }  // begin transaction
                case 9, 10, 17: flag.withLockedValue { $0 = false }  // commit, rollback, ended
                default: break
                }
            }
            let ready = configuration
            return try await Deadline.run(
                loginTimeout, onTimeout: DBKonnError.connection("""
                    Timed out logging in to \(endpoint.host):\(endpoint.port). Check the host, the port, \
                    and any firewall or VPN in between.
                    """),
                abandoned: { connection in try? await connection.close() }
            ) {
                try await TDSConnection.connect(configuration: ready, id: id, logger: logger)
            }
        }

        do {
            switch policy {
            case .disabled:
                return try await open(.disable)
            case .prefer:
                do {
                    return try await open(.prefer(try TLSContextFactory.context(.prefer, identity: nil)!))
                } catch where isTLSFailure(error) {
                    // As in libpq and the MySQL CLI, `prefer` falls back to
                    // plaintext when the TLS handshake itself fails. A server
                    // that forces encryption refuses that with its own error.
                    return try await open(.disable)
                }
            default:
                // `require` encrypts without verifying the certificate, like
                // SqlClient's TrustServerCertificate=true and every other
                // engine here: SQL Server's own self-signed certificate is the
                // common case. Verification is the Verify CA / Verify Full
                // options' job.
                return try await open(
                    .require(try TLSContextFactory.context(policy, identity: config.resolvedClientIdentity)!))
            }
        } catch {
            throw connectError(error, endpoint: endpoint)
        }
    }

    /// TCP connect plus prelogin, TLS and LOGIN7. Azure's routing redirect
    /// counts as one login.
    static let loginTimeout: Duration = .seconds(30)

    private static func isTLSFailure(_ error: any Error) -> Bool {
        if error is NIOSSLError || error is BoringSSLError { return true }
        if let tds = error as? TDSSQLError, let underlying = tds.underlying {
            return underlying is NIOSSLError || underlying is BoringSSLError
        }
        return false
    }

    private static let idCounter = LockedCounter()
    private static func nextID() -> Int { idCounter.next() }

    /// `ProcessInfo.hostName` can block for seconds on a reverse DNS lookup;
    /// the LOGIN7 host name is informational, so use the local name.
    private static func shortHostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return "DBKonn" }
        let name = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return name.split(separator: ".").first.map(String.init) ?? "DBKonn"
    }

    // MARK: - Execution

    public func execute(sql: String, binds: [RowValue]) async throws -> QueryResult {
        try await execute(sql: sql, binds: binds, maxRows: nil)
    }

    public func execute(sql: String, binds: [RowValue], maxRows: Int?) async throws -> QueryResult {
        // Statements run one at a time, so a plan request (which flips the
        // session into plan-only mode for a moment) can never swallow
        // another caller's query.
        await acquireGate()
        defer { releaseGate() }
        if binds.isEmpty, sql.hasPrefix(Self.showplanMarker) {
            return try await showplan(String(sql.dropFirst(Self.showplanMarker.count)))
        }
        return try await executeUngated(sql: sql, binds: binds, maxRows: maxRows)
    }

    // MARK: - Execution plans

    /// Prefix that turns a statement into a plan request: the driver returns
    /// its estimated plan (SHOWPLAN_XML, one row per plan) instead of running
    /// it. Mirrored by `ExplainRequest` in the UI model.
    public static let showplanMarker = "/*dbkonn:showplan_xml*/"

    private var gateBusy = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []

    private func acquireGate() async {
        if !gateBusy {
            gateBusy = true
            return
        }
        await withCheckedContinuation { gateWaiters.append($0) }
    }

    private func releaseGate() {
        if gateWaiters.isEmpty {
            gateBusy = false
        } else {
            gateWaiters.removeFirst().resume()  // ownership passes straight on
        }
    }

    /// `SET SHOWPLAN_XML ON` must be alone in its batch and applies to the
    /// whole session, so: switch it on, fetch the plan, and *always* switch
    /// it off again — shielded from task cancellation. If it cannot be
    /// switched off the connection is closed, so a pooled session is never
    /// left returning plans instead of data (the resilient wrapper reconnects).
    private func showplan(_ statement: String) async throws -> QueryResult {
        guard !closed else { throw DBKonnError.connection("The SQL Server connection is closed") }
        guard !connection.isClosed else { throw DBKonnError.connectionLostBeforeSending }
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await connection.execute("SET SHOWPLAN_XML ON")
        } catch {
            throw Self.queryError(error)
        }
        var outcome: Result<[TDSResultSet], any Error>
        do {
            let result = try await withTaskCancellationHandler {
                try await connection.execute(TDSQuery(unsafeSQL: statement, binds: TDSBindings()))
            } onCancel: {
                Task { await self.cancelRunningQuery() }
            }
            outcome = .success(result.resultSets)
        } catch {
            outcome = .failure(error)
        }
        let switchedOff = await Task { await self.switchShowplanOff() }.value
        if !switchedOff {
            try? await connection.close()
            throw DBKonnError.connection("""
                Could not switch plan-only mode off again, so the connection was closed to keep it from                 returning plans instead of data. DBKonn will reconnect.
                """)
        }
        switch outcome {
        case .failure(let error): throw Self.queryError(error)
        case .success(let sets):
            // One plan per statement of the batch; each is a single-cell row.
            let rows = sets.filter { !$0.columns.isEmpty }.flatMap { set in
                set.rows.compactMap { $0.values.first.map(MSSQLValueDecoder.decode) }.map { [$0] }
            }
            return QueryResult(
                columns: [ColumnInfo(name: "Plan", dataType: "xml", nullable: false, isPrimaryKey: false)],
                rows: rows, rowCount: rows.count, executionTimeMs: (clock.now - start).millisecondsUInt64)
        }
    }

    private func switchShowplanOff() async -> Bool {
        for _ in 0..<2 {
            if (try? await connection.execute("SET SHOWPLAN_XML OFF")) != nil { return true }
            if connection.isClosed { return true }  // a dead session has no mode left to clear
        }
        return false
    }

    private func executeUngated(sql: String, binds: [RowValue], maxRows: Int?) async throws -> QueryResult {
        guard !closed else { throw DBKonnError.connection("The SQL Server connection is closed") }
        guard !connection.isClosed else { throw DBKonnError.connectionLostBeforeSending }
        var bindings = TDSBindings()
        for (index, value) in binds.enumerated() {
            bindings.append(Self.tdsData(value), name: "@p\(index + 1)")
        }
        let query = TDSQuery(unsafeSQL: sql, binds: bindings)

        let clock = ContinuousClock()
        let start = clock.now
        if let maxRows, maxRows > 0, Self.isPlainSelect(sql) {
            return try await streamed(query, maxRows: maxRows, start: start, clock: clock)
        }
        let result: TDSQueryResult
        do {
            result = try await withTaskCancellationHandler {
                try await connection.execute(query)
            } onCancel: {
                Task { await self.cancelRunningQuery() }
            }
        } catch {
            throw Self.queryError(error)
        }
        let elapsed = (clock.now - start).millisecondsUInt64

        // A batch can return several result sets (a procedure, or PRINTs
        // around a SELECT); show the first that has columns.
        let sets = result.resultSets.isEmpty
            ? [TDSResultSet(columns: result.columns, rows: result.rows, rowsAffected: result.rowsAffected)]
            : result.resultSets
        guard let set = sets.first(where: { !$0.columns.isEmpty }) else {
            return QueryResult(executionTimeMs: elapsed, affectedRows: result.rowsAffected ?? 0)
        }
        let columns = set.columns.map {
            ColumnInfo(name: $0.name, dataType: MSSQLValueDecoder.typeName($0), nullable: true, isPrimaryKey: false)
        }
        let rows = set.rows.map { $0.values.map(MSSQLValueDecoder.decode) }
        return QueryResult(columns: columns, rows: rows, rowCount: rows.count, executionTimeMs: elapsed)
    }

    /// A plain `SELECT` (not `SELECT … INTO`) is the only shape read through
    /// the row stream: it has exactly one result set and no affected-row
    /// count to lose. Everything else takes the buffered path.
    static func isPlainSelect(_ sql: String) -> Bool {
        let lower = StatementClassifier.stripLeadingNoise(sql).lowercased()
        guard lower.prefix(while: { $0.isLetter }) == "select" else { return false }
        return !lower.split(whereSeparator: { !($0.isLetter || $0 == "_") }).contains("into")
    }

    /// Reads the first result set row by row and stops at `maxRows`. Leaving
    /// the loop makes TDSNIO send an attention packet, so the server stops
    /// producing rows and the connection stays usable. A result with no rows
    /// carries no column metadata on this path.
    private func streamed(
        _ query: TDSQuery, maxRows: Int, start: ContinuousClock.Instant, clock: ContinuousClock
    ) async throws -> QueryResult {
        var columns: [ColumnInfo] = []
        var rows: [[RowValue]] = []
        var truncated = false
        do {
            try await withTaskCancellationHandler {
                let sequence = try await connection.query(query)
                for try await row in sequence {
                    if rows.count >= maxRows {
                        truncated = true
                        break
                    }
                    if columns.isEmpty {
                        columns = row.columns.map {
                            ColumnInfo(
                                name: $0.name, dataType: MSSQLValueDecoder.typeName($0), nullable: true,
                                isPrimaryKey: false)
                        }
                    }
                    rows.append(row.values.map(MSSQLValueDecoder.decode))
                }
            } onCancel: {
                Task { await self.cancelRunningQuery() }
            }
        } catch {
            throw Self.queryError(error)
        }
        return QueryResult(
            columns: columns, rows: rows, rowCount: rows.count,
            executionTimeMs: (clock.now - start).millisecondsUInt64, truncated: truncated)
    }

    private static func tdsData(_ value: RowValue) -> TDSData {
        switch value {
        case .null: .null
        case .bool(let b): .bool(b)
        case .integer(let i): .int(i)
        case .float(let f): .double(f)
        case .text(let s): .string(s)
        case .json: .string(value.displayText)
        case .binary(let d): .bytes([UInt8](d))
        }
    }

    // MARK: - Errors

    static func queryError(_ error: any Error) -> DBKonnError {
        if error is CancellationError { return .query("Query cancelled") }
        if let error = error as? DBKonnError { return error }
        guard let tds = error as? TDSSQLError else { return .driver(String(describing: error)) }
        if let info = tds.serverInfo { return .query(serverMessage(info, all: tds.serverErrors)) }
        switch tds.code {
        case .requestCancelled: return .query("Query cancelled")
        case .clientClosedConnection, .connectionError:
            return .connectionLost(tds.underlying.map { "\($0)" })
        default: return .driver("\(tds.code)\(tds.underlying.map { ": \($0)" } ?? "")")
        }
    }

    private static func connectError(_ error: any Error, endpoint: Endpoint) -> DBKonnError {
        if let error = error as? DBKonnError { return error }
        let place = "\(endpoint.host):\(endpoint.port)"
        guard let tds = error as? TDSSQLError else {
            return .connection("Could not connect to \(place): \(error)")
        }
        if let info = tds.serverInfo { return .connection(serverMessage(info, all: tds.serverErrors)) }
        let underlying = tds.underlying
        if underlying is NIOSSLError || underlying is BoringSSLError {
            return .tls("""
                TLS handshake with \(place) failed: \(underlying!). If the server uses a self-signed \
                certificate, choose SSL mode Prefer or Require without CA verification.
                """)
        }
        if underlying is NIOConnectionError || "\(underlying.map { "\($0)" } ?? "")".contains("refused") {
            return .connection("""
                Could not connect to \(place): the connection was refused. Is SQL Server running with TCP/IP \
                enabled on this port? For a named instance, enter host\\INSTANCE.
                """)
        }
        return .connection("Could not connect to \(place)\(underlying.map { ": \($0)" } ?? "")")
    }

    /// SQL Server often sends several errors for one failure (the real one,
    /// then "statement terminated"); show them all, most specific first.
    private static func serverMessage(_ info: TDSSQLError.ServerInfo, all: [TDSSQLError.ServerInfo]) -> String {
        let errors = all.isEmpty ? [info] : all
        return errors.map { "\($0.message) (Msg \($0.number), Level \($0.severity), Line \($0.lineNumber))" }
            .joined(separator: "\n")
    }

    // MARK: - Cancellation and lifecycle

    /// TDS cancels in-band: an attention packet on the same connection.
    public nonisolated func cancelRunningQuery() async {
        try? await connection.cancelCurrentRequest()
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        if isInTransaction {
            _ = try? await connection.execute("IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION")
        }
        try? await connection.close()
        await tunnel?.close()
    }

    // MARK: - Transactions

    public var isInTransaction: Bool { transactionFlag.withLockedValue { $0 } }

    public func beginTransaction() async throws {
        guard !isInTransaction else { throw DBKonnError.driver("A transaction is already active") }
        _ = try await execute(sql: "BEGIN TRANSACTION")
    }

    public func commitTransaction() async throws {
        guard isInTransaction else { throw DBKonnError.driver("No active transaction") }
        _ = try await execute(sql: "COMMIT TRANSACTION")
    }

    public func rollbackTransaction() async throws {
        guard isInTransaction else { throw DBKonnError.driver("No active transaction") }
        _ = try await execute(sql: "ROLLBACK TRANSACTION")
    }

    // MARK: - Metadata

    private func schemaBind(_ schema: String?) -> RowValue {
        .text(schema.flatMap { $0.isEmpty ? nil : $0 } ?? "dbo")
    }

    public func testConnection() async throws {
        _ = try await execute(sql: "SELECT 1")
    }

    public func listDatabases() async throws -> [String] {
        try await execute(sql: "SELECT name FROM sys.databases ORDER BY name").rows.compactMap { $0.first?.textValue }
    }

    public func createDatabase(_ name: String) async throws {
        try AlterBuilder.validateDatabaseName(name)
        _ = try await execute(sql: "CREATE DATABASE \(SQLQuoting.quoteIdentifier(.mssql, name))")
    }

    /// User schemas plus `dbo`. The fixed database-role schemas
    /// (`db_owner`, …, ids from 16384) are hidden.
    public func listSchemas() async throws -> [SchemaInfo] {
        try await execute(sql: """
            SELECT name FROM sys.schemas
            WHERE schema_id < 16384 AND name NOT IN ('sys', 'INFORMATION_SCHEMA', 'guest')
            ORDER BY name
            """
        ).rows.compactMap { $0.first?.textValue.map(SchemaInfo.init(name:)) }
    }

    /// From `sys.objects`, with a row estimate from `sys.partitions` (the
    /// Rust driver had none for SQL Server).
    public func listTables(schema: String?) async throws -> [TableInfo] {
        let result = try await execute(
            sql: """
                SELECT s.name, o.name,
                       CASE o.type WHEN 'U' THEN 'table' WHEN 'V' THEN 'view' WHEN 'P' THEN 'procedure'
                                   WHEN 'TR' THEN 'trigger' ELSE 'function' END AS obj_type,
                       CASE WHEN o.type = 'U' THEN (
                           SELECT SUM(p.rows) FROM sys.partitions p
                           WHERE p.object_id = o.object_id AND p.index_id IN (0, 1)) END
                FROM sys.objects o
                JOIN sys.schemas s ON s.schema_id = o.schema_id
                WHERE s.name = @p1 AND o.is_ms_shipped = 0
                  AND o.type IN ('U', 'V', 'P', 'TR', 'FN', 'IF', 'TF', 'FS', 'FT')
                ORDER BY obj_type, o.name
                """,
            binds: [schemaBind(schema)])
        return result.rows.map {
            TableInfo(
                schema: $0[0].textValue ?? "", name: $0[1].textValue ?? "",
                tableType: $0[2].textValue ?? "", rowCountEstimate: $0[3].integerValue)
        }
    }

    public func objectDDL(schema: String?, name: String, kind: ObjectKind) async throws -> String {
        switch kind {
        case .view, .function, .procedure, .trigger:
            let result = try await execute(
                sql: """
                    SELECT m.definition FROM sys.sql_modules m
                    JOIN sys.objects o ON o.object_id = m.object_id
                    JOIN sys.schemas s ON s.schema_id = o.schema_id
                    WHERE s.name = @p1 AND o.name = @p2
                    """,
                binds: [schemaBind(schema), .text(name)])
            guard let text = result.rows.first?.first?.textValue else {
                throw DBKonnError.query("No definition found for \(name); it may be encrypted")
            }
            return text
        case .table, .materializedView, .foreignTable:
            throw DBKonnError.unsupported(
                "SQL Server DDL reconstruction is not supported for '\(kind.rawValue)' objects")
        }
    }

    public func describeTable(schema: String?, table: String) async throws -> TableDetails {
        let binds: [RowValue] = [schemaBind(schema), .text(table)]
        let columnRows = try await execute(
            sql: """
                SELECT c.COLUMN_NAME, c.DATA_TYPE, c.IS_NULLABLE, c.COLUMN_DEFAULT,
                       CAST(c.CHARACTER_MAXIMUM_LENGTH AS bigint),
                       CAST(CASE WHEN pk.COLUMN_NAME IS NOT NULL THEN 1 ELSE 0 END AS bit),
                       CAST(c.DATA_TYPE + CASE
                         WHEN c.DATA_TYPE IN ('char', 'varchar', 'nchar', 'nvarchar', 'binary', 'varbinary')
                           THEN '(' + CASE WHEN c.CHARACTER_MAXIMUM_LENGTH < 0 THEN 'max'
                                ELSE CAST(c.CHARACTER_MAXIMUM_LENGTH AS varchar(10)) END + ')'
                         WHEN c.DATA_TYPE IN ('decimal', 'numeric')
                           THEN '(' + CAST(c.NUMERIC_PRECISION AS varchar(10)) + ',' + CAST(c.NUMERIC_SCALE AS varchar(10)) + ')'
                         WHEN c.DATA_TYPE IN ('datetime2', 'datetimeoffset', 'time')
                           THEN '(' + CAST(c.DATETIME_PRECISION AS varchar(10)) + ')'
                         ELSE '' END AS nvarchar(200))
                FROM INFORMATION_SCHEMA.COLUMNS c
                LEFT JOIN (
                    SELECT ku.TABLE_SCHEMA, ku.TABLE_NAME, ku.COLUMN_NAME
                    FROM INFORMATION_SCHEMA.TABLE_CONSTRAINTS tc
                    JOIN INFORMATION_SCHEMA.KEY_COLUMN_USAGE ku
                      ON tc.CONSTRAINT_NAME = ku.CONSTRAINT_NAME AND tc.TABLE_SCHEMA = ku.TABLE_SCHEMA
                    WHERE tc.CONSTRAINT_TYPE = 'PRIMARY KEY'
                ) pk ON pk.TABLE_SCHEMA = c.TABLE_SCHEMA AND pk.TABLE_NAME = c.TABLE_NAME
                     AND pk.COLUMN_NAME = c.COLUMN_NAME
                WHERE c.TABLE_SCHEMA = @p1 AND c.TABLE_NAME = @p2
                ORDER BY c.ORDINAL_POSITION
                """,
            binds: binds
        ).rows
        let columns = columnRows.map { row in
            ColumnInfo(
                name: row[0].textValue ?? "",
                dataType: row[1].textValue ?? "",
                nullable: row[2].textValue == "YES",
                isPrimaryKey: row[5] == .bool(true),
                defaultValue: row[3].textValue,
                // -1 is SQL Server's "(max)".
                maxLength: row[4].integerValue.flatMap { $0 < 0 ? nil : $0 },
                fullType: row[6].textValue)
        }

        let indexRows = try await execute(
            sql: """
                SELECT i.name, c.name, i.is_unique, i.is_primary_key
                FROM sys.indexes i
                JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
                JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                JOIN sys.tables t ON t.object_id = i.object_id
                JOIN sys.schemas s ON s.schema_id = t.schema_id
                WHERE s.name = @p1 AND t.name = @p2 AND i.name IS NOT NULL AND ic.is_included_column = 0
                ORDER BY i.name, ic.key_ordinal
                """,
            binds: binds
        ).rows
        var indexes: [IndexInfo] = []
        for row in indexRows {
            let name = row[0].textValue ?? ""
            if indexes.last?.name == name {
                indexes[indexes.count - 1].columns.append(row[1].textValue ?? "")
            } else {
                indexes.append(IndexInfo(
                    name: name, columns: [row[1].textValue ?? ""],
                    isUnique: row[2] == .bool(true), isPrimary: row[3] == .bool(true)))
            }
        }
        return TableDetails(columns: columns, indexes: indexes)
    }

    /// Both directions in one round trip — the Rust driver ran one extra
    /// query per constraint for its columns.
    public func listForeignKeys(schema: String?, table: String) async throws -> [ForeignKeyInfo] {
        let rows = try await execute(
            sql: """
                SELECT fk.name, sp.name, tp.name, pc.name, sr.name, tr.name, rc.name
                FROM sys.foreign_keys fk
                JOIN sys.foreign_key_columns fkc ON fkc.constraint_object_id = fk.object_id
                JOIN sys.tables tp ON tp.object_id = fk.parent_object_id
                JOIN sys.schemas sp ON sp.schema_id = tp.schema_id
                JOIN sys.tables tr ON tr.object_id = fk.referenced_object_id
                JOIN sys.schemas sr ON sr.schema_id = tr.schema_id
                JOIN sys.columns pc ON pc.object_id = fkc.parent_object_id AND pc.column_id = fkc.parent_column_id
                JOIN sys.columns rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
                WHERE (sp.name = @p1 AND tp.name = @p2) OR (sr.name = @p1 AND tr.name = @p2)
                ORDER BY fk.name, sp.name, tp.name, fkc.constraint_column_id
                """,
            binds: [schemaBind(schema), .text(table)]
        ).rows
        var keys: [ForeignKeyInfo] = []
        for row in rows {
            let name = row[0].textValue ?? "", localSchema = row[1].textValue ?? ""
            let localTable = row[2].textValue ?? ""
            if let last = keys.last, last.name == name, last.schema == localSchema, last.localTable == localTable {
                keys[keys.count - 1].localColumns.append(row[3].textValue ?? "")
                keys[keys.count - 1].foreignColumns.append(row[6].textValue ?? "")
            } else {
                keys.append(ForeignKeyInfo(
                    name: name, schema: localSchema, localTable: localTable,
                    localColumns: [row[3].textValue ?? ""],
                    foreignSchema: row[4].textValue ?? "", foreignTable: row[5].textValue ?? "",
                    foreignColumns: [row[6].textValue ?? ""]))
            }
        }
        return keys
    }
}
