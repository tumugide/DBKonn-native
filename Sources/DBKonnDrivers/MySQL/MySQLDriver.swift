import DBKonnCore
import Foundation
import Logging
import MySQLNIO
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSL

/// MySQL and MariaDB over a single `MySQLConnection`.
///
/// Statements without binds go through the text protocol, which runs
/// anything; statements with binds are server-side prepared, so values never
/// enter the SQL text. See `MySQLWire.swift` for why DBKonn speaks both
/// directly rather than through MySQLNIO's query helpers.
public actor MySQLDriver: DatabaseConnection {
    public nonisolated let engine = DbEngine.mysql

    private let connection: MySQLConnection
    private let logger: Logger
    private let tunnel: SSHTunnel?
    /// Opens another session with the same settings, to cancel a query.
    private nonisolated let sideConnection: @Sendable () async throws -> MySQLConnection
    private nonisolated let connectionID: Int64?
    private var transactionOpen = false
    private var closed = false

    /// Connect using `config`, whose password is already filled in.
    ///
    /// - Parameter tunnel: an open SSH tunnel to dial through. The driver
    ///   owns it from here on and closes it in ``close()``.
    public init(config: ConnectionConfig, tunnel: SSHTunnel? = nil) async throws {
        let logger = {
            var logger = Logger(label: "dbkonn.mysql")
            logger.logLevel = .warning
            return logger
        }()
        self.logger = logger
        self.tunnel = tunnel

        let endpoint = Endpoint(config: config, tunnel: tunnel)
        let policy = config.resolvedTLS
        let tls = try TLSContextFactory.configuration(policy, identity: config.resolvedClientIdentity)
        let username = config.username ?? "root"
        let password = config.password
        let database = config.database ?? ""

        let open: @Sendable () async throws -> MySQLConnection = {
            do {
                return try await endpoint.connectToFirstReachable { address in
                    do {
                        return try await Self.handshake(
                            address, username: username, database: database, password: password,
                            tls: tls, serverHostname: endpoint.serverName, logger: logger)
                    } catch where policy == .prefer && tls != nil && Self.isTLSFailure(error) {
                        // `prefer` means what it means in libpq and the MySQL
                        // CLI: a TLS handshake the server cannot complete
                        // (old TLS versions, odd certificates) falls back to
                        // plaintext instead of failing the connection.
                        return try await Self.handshake(
                            address, username: username, database: database, password: password,
                            tls: nil, serverHostname: endpoint.serverName, logger: logger)
                    }
                }
            } catch {
                throw Self.connectError(error, endpoint: endpoint)
            }
        }
        sideConnection = open
        connection = try await open()

        // MySQLNIO quietly continues in plaintext when the server offers no
        // TLS; `require` must not.
        if policy.isEncrypted, policy != .prefer, !(await Self.usesTLS(connection)) {
            try? await connection.close().get()
            throw DBKonnError.tls("The server does not support TLS, but this connection requires it")
        }

        let id = try? await Self.runText("SELECT CONNECTION_ID()", on: connection, logger: logger)
        connectionID = id?.rows.first?.first.flatMap { $0 }.flatMap { buffer -> Int64? in
            var buffer = buffer
            return buffer.readString(length: buffer.readableBytes).flatMap { Int64($0) }
        }
    }

    /// The handshake has no timeout of its own: a server (or tunnel) that
    /// accepts the socket and then says nothing would hang it forever.
    static let handshakeTimeout: Duration = .seconds(20)

    private static func handshake(
        _ address: SocketAddress, username: String, database: String, password: String?,
        tls: TLSConfiguration?, serverHostname: String?, logger: Logger
    ) async throws -> MySQLConnection {
        try await Deadline.run(
            handshakeTimeout,
            onTimeout: ChannelError.connectTimeout(.seconds(Int64(handshakeTimeout.components.seconds))),
            abandoned: { connection in try? await connection.close().get() }
        ) {
            try await MySQLConnection.connect(
                to: address, username: username, database: database, password: password,
                tlsConfiguration: tls, serverHostname: serverHostname, logger: logger,
                on: MultiThreadedEventLoopGroup.singleton.any()
            ).get()
        }
    }

    private static func isTLSFailure(_ error: any Error) -> Bool {
        error is NIOSSLError || error is BoringSSLError
    }

    private static func usesTLS(_ connection: MySQLConnection) async -> Bool {
        (try? await connection.channel.pipeline.handler(type: NIOSSLClientHandler.self).get()) != nil
    }

    // MARK: - Execution

    public func execute(sql: String, binds: [RowValue]) async throws -> QueryResult {
        try await execute(sql: sql, binds: binds, maxRows: nil)
    }

    public func execute(sql: String, binds: [RowValue], maxRows: Int?) async throws -> QueryResult {
        guard !closed else { throw DBKonnError.connection("The MySQL connection is closed") }
        guard !connection.isClosed else { throw DBKonnError.connectionLostBeforeSending }
        let clock = ContinuousClock()
        let start = clock.now
        let raw: MySQLRawResult
        // Past the cap the rest of the rows are skipped unread and the
        // statement is killed from a side session, so the server stops
        // producing them. Awaited below so the kill cannot hit a later
        // statement.
        let cap = maxRows.flatMap { $0 > 0 ? $0 : nil }
        let killer = NIOLockedValueBox<Task<Void, Never>?>(nil)
        let kill: @Sendable () -> Void = {
            killer.withLockedValue { $0 = Task { await self.cancelRunningQuery() } }
        }
        let onTruncate: (@Sendable () -> Void)? = cap == nil ? nil : kill
        do {
            raw = try await withTaskCancellationHandler {
                if binds.isEmpty {
                    let command = MySQLTextQuery(sql: sql, maxRows: cap, onTruncate: onTruncate)
                    try await connection.send(command, logger: logger).get()
                    return command.result
                }
                let command = MySQLPreparedQuery(sql: sql, binds: binds, maxRows: cap, onTruncate: onTruncate)
                try await connection.send(command, logger: logger).get()
                return command.result
            } onCancel: {
                Task { await self.cancelRunningQuery() }
            }
        } catch {
            await killer.withLockedValue { $0 }?.value
            throw Self.queryError(error)
        }
        await killer.withLockedValue { $0 }?.value
        if !raw.interrupted { transactionOpen = raw.status.contains(.SERVER_STATUS_IN_TRANS) }
        let elapsed = (clock.now - start).millisecondsUInt64

        guard raw.hasResultSet else {
            return QueryResult(executionTimeMs: elapsed, affectedRows: raw.affectedRows ?? 0)
        }
        let columns = raw.columns.map {
            ColumnInfo(name: $0.name, dataType: MySQLValueDecoder.typeName($0), nullable: true, isPrimaryKey: false)
        }
        let rows = raw.rows.map { values in
            zip(values, raw.columns).map { MySQLValueDecoder.decode($0, column: $1, format: raw.format) }
        }
        return QueryResult(
            columns: columns, rows: rows, rowCount: rows.count, executionTimeMs: elapsed, truncated: raw.truncated)
    }

    private static func runText(_ sql: String, on connection: MySQLConnection, logger: Logger) async throws -> MySQLRawResult {
        let command = MySQLTextQuery(sql: sql)
        try await connection.send(command, logger: logger).get()
        return command.result
    }

    // MARK: - Errors

    static func queryError(_ error: any Error) -> DBKonnError {
        if error is CancellationError { return .query("Query cancelled") }
        if let error = error as? DBKonnError { return error }
        if let error = error as? MySQLError {
            switch error {
            case .closed: return .connectionLost()
            // Shutdown, KILL (MariaDB, MySQL) and the idle timeout: the
            // server says so and then closes the session.
            case .server(let packet) where [1053, 1927, 3169, 4031].contains(packet.errorCode.rawValue):
                return .connectionLost(packet.errorMessage)
            case .server(let packet): return .query("\(packet.errorMessage) (MySQL \(packet.errorCode.rawValue))")
            default: return .driver(error.message)
            }
        }
        if error is ChannelError || error is IOError {
            return .connectionLost("\(error)")
        }
        // How a killed session ends over TLS: the socket closes without the
        // TLS goodbye.
        if let error = error as? NIOSSLError, case .uncleanShutdown = error { return .connectionLost() }
        return .driver(String(describing: error))
    }

    private static func connectError(_ error: any Error, endpoint: Endpoint) -> DBKonnError {
        if let error = error as? DBKonnError { return error }
        let place = "\(endpoint.host):\(endpoint.port)"
        if let error = error as? MySQLError {
            switch error {
            case .server(let packet): return .connection(packet.errorMessage)
            case .unsupportedAuthPlugin(let name):
                return .connection("""
                    The server asked for the \(name) authentication plugin, which DBKonn does not support. \
                    Use caching_sha2_password (MySQL) or mysql_native_password (MariaDB) for this user.
                    """)
            case .secureConnectionRequired:
                return .connection("The server only accepts this login over TLS. Set SSL mode to Prefer or Require.")
            default: return .connection(error.message)
            }
        }
        if let error = error as? NIOSSLError { return .tls("TLS handshake failed: \(error)") }
        if let error = error as? BoringSSLError { return .tls("TLS handshake failed: \(error)") }
        if case ChannelError.connectTimeout? = error as? ChannelError {
            return .connection("Timed out connecting to \(place). Check the host, the port, and any firewall or VPN in between.")
        }
        if error is NIOConnectionError {
            return .connection("Could not connect to \(place): the connection was refused. Is MySQL running and listening on this port?")
        }
        return .connection("Could not connect to \(place): \(error)")
    }

    // MARK: - Cancellation and lifecycle

    /// `KILL QUERY` from a second session: MySQL has no in-band cancel.
    public nonisolated func cancelRunningQuery() async {
        guard let id = connectionID, let side = try? await sideConnection() else { return }
        _ = try? await Self.runText("KILL QUERY \(id)", on: side, logger: side.logger)
        try? await side.close().get()
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        if transactionOpen {
            _ = try? await Self.runText("ROLLBACK", on: connection, logger: logger)
        }
        try? await connection.close().get()
        await tunnel?.close()
    }

    // MARK: - Transactions

    public var isInTransaction: Bool { transactionOpen }

    public func beginTransaction() async throws {
        guard !transactionOpen else { throw DBKonnError.driver("A transaction is already active") }
        _ = try await execute(sql: "START TRANSACTION")
    }

    public func commitTransaction() async throws {
        guard transactionOpen else { throw DBKonnError.driver("No active transaction") }
        _ = try await execute(sql: "COMMIT")
    }

    public func rollbackTransaction() async throws {
        guard transactionOpen else { throw DBKonnError.driver("No active transaction") }
        _ = try await execute(sql: "ROLLBACK")
    }

    // MARK: - Metadata
    //
    // A `nil` schema means the session's current database, resolved on the
    // server with `COALESCE(?, DATABASE())` so a `USE` in the editor is
    // honoured.

    private func schemaBind(_ schema: String?) -> RowValue {
        schema.flatMap { $0.isEmpty ? nil : .text($0) } ?? .null
    }

    public func testConnection() async throws {
        _ = try await execute(sql: "SELECT 1")
    }

    public func listDatabases() async throws -> [String] {
        try await execute(sql: "SHOW DATABASES").rows.compactMap { $0.first?.textValue }
    }

    public func createDatabase(_ name: String) async throws {
        try AlterBuilder.validateDatabaseName(name)
        _ = try await execute(sql: "CREATE DATABASE \(SQLQuoting.quoteIdentifier(.mysql, name))")
    }

    /// MySQL's databases are its schemas.
    public func listSchemas() async throws -> [SchemaInfo] {
        try await listDatabases().map(SchemaInfo.init(name:))
    }

    public func listTables(schema: String?) async throws -> [TableInfo] {
        let result = try await execute(
            sql: """
                SELECT obj_schema, obj_name, obj_type, obj_rows FROM (
                    SELECT TABLE_SCHEMA AS obj_schema, TABLE_NAME AS obj_name,
                           LOWER(TABLE_TYPE) AS obj_type, TABLE_ROWS AS obj_rows
                    FROM information_schema.TABLES
                    UNION ALL
                    SELECT ROUTINE_SCHEMA, ROUTINE_NAME, LOWER(ROUTINE_TYPE), NULL
                    FROM information_schema.ROUTINES
                    UNION ALL
                    SELECT TRIGGER_SCHEMA, TRIGGER_NAME, 'trigger', NULL
                    FROM information_schema.TRIGGERS
                ) objs
                WHERE obj_schema = COALESCE(?, DATABASE())
                ORDER BY obj_type, obj_name
                """,
            binds: [schemaBind(schema)])
        return result.rows.map {
            let type = ($0[2].textValue ?? "").replacingOccurrences(of: "base table", with: "table")
            return TableInfo(
                schema: $0[0].textValue ?? "", name: $0[1].textValue ?? "",
                // TABLE_ROWS is an InnoDB estimate; NULL for views.
                tableType: type, rowCountEstimate: type == "table" ? $0[3].integerValue : nil)
        }
    }

    public func objectDDL(schema: String?, name: String, kind: ObjectKind) async throws -> String {
        let qualified = TableQueryBuilder.qualifiedName(engine: .mysql, schema: schema, table: name)
        switch kind {
        case .table:
            return try await showCreate("SHOW CREATE TABLE \(qualified)", column: 1, name: name)
        case .view:
            return try await showCreate("SHOW CREATE VIEW \(qualified)", column: 1, name: name)
        case .function:
            return try await showCreate("SHOW CREATE FUNCTION \(qualified)", column: 2, name: name)
        case .procedure:
            return try await showCreate("SHOW CREATE PROCEDURE \(qualified)", column: 2, name: name)
        case .trigger:
            // SHOW CREATE TRIGGER's columns differ between MySQL and MariaDB;
            // information_schema.TRIGGERS is stable.
            let result = try await execute(
                sql: """
                    SELECT ACTION_TIMING, EVENT_MANIPULATION, EVENT_OBJECT_TABLE, ACTION_STATEMENT
                    FROM information_schema.TRIGGERS
                    WHERE TRIGGER_SCHEMA = COALESCE(?, DATABASE()) AND TRIGGER_NAME = ?
                    """,
                binds: [schemaBind(schema), .text(name)])
            guard let row = result.rows.first else { throw DBKonnError.query("No trigger named \(name)") }
            return """
                CREATE TRIGGER \(SQLQuoting.quoteIdentifier(.mysql, name)) \(row[0].displayText) \
                \(row[1].displayText) ON \(SQLQuoting.quoteIdentifier(.mysql, row[2].textValue ?? "")) FOR EACH ROW
                \(row[3].displayText)
                """
        case .materializedView, .foreignTable:
            throw DBKonnError.unsupported("MySQL has no '\(kind.rawValue)' objects")
        }
    }

    private func showCreate(_ sql: String, column: Int, name: String) async throws -> String {
        guard let row = try await execute(sql: sql).rows.first, row.count > column,
              let text = row[column].textValue
        else { throw DBKonnError.query("No definition returned for \(name)") }
        return text
    }

    public func describeTable(schema: String?, table: String) async throws -> TableDetails {
        let binds: [RowValue] = [schemaBind(schema), .text(table)]
        let columnRows = try await execute(
            sql: """
                SELECT COLUMN_NAME, DATA_TYPE, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT,
                       CHARACTER_MAXIMUM_LENGTH, COLUMN_KEY
                FROM information_schema.COLUMNS
                WHERE TABLE_SCHEMA = COALESCE(?, DATABASE()) AND TABLE_NAME = ?
                ORDER BY ORDINAL_POSITION
                """,
            binds: binds
        ).rows
        let columns = columnRows.map { row -> ColumnInfo in
            let columnType = row[2].textValue ?? ""
            let enumValues = MySQLEnumParser.parseEnumType(columnType)
            return ColumnInfo(
                name: row[0].textValue ?? "",
                dataType: enumValues != nil || columnType == "tinyint(1)" ? columnType : (row[1].textValue ?? ""),
                nullable: row[3].textValue == "YES",
                isPrimaryKey: row[6].textValue == "PRI",
                defaultValue: row[4].textValue,
                maxLength: row[5].integerValue,
                enumValues: enumValues,
                fullType: columnType.isEmpty ? nil : columnType)
        }

        let indexRows = try await execute(
            sql: """
                SELECT INDEX_NAME, COLUMN_NAME, NON_UNIQUE
                FROM information_schema.STATISTICS
                WHERE TABLE_SCHEMA = COALESCE(?, DATABASE()) AND TABLE_NAME = ?
                ORDER BY INDEX_NAME, SEQ_IN_INDEX
                """,
            binds: binds
        ).rows
        var indexes: [IndexInfo] = []
        for row in indexRows {
            let name = row[0].textValue ?? ""
            let column = row[1].textValue ?? ""
            if indexes.last?.name == name {
                indexes[indexes.count - 1].columns.append(column)
            } else {
                indexes.append(IndexInfo(
                    name: name, columns: [column],
                    isUnique: row[2].integerValue == 0, isPrimary: name == "PRIMARY"))
            }
        }
        return TableDetails(columns: columns, indexes: indexes)
    }

    /// The whole database in four `information_schema` queries (five with
    /// check constraints, which MySQL only has from 8.0.16 and MariaDB from
    /// 10.2).
    public func schemaStructure(
        schema: String?, tables: [String], progress: @escaping @Sendable (Int, Int) async -> Void
    ) async throws -> [TableStructure] {
        let binds: [RowValue] = [schemaBind(schema)]
        let phases = 5
        func step(_ phase: Int) async throws {
            try Task.checkCancellation()
            await progress(phase, phases)
        }
        var byTable: [String: TableStructure] = [:]
        for name in tables { byTable[name] = TableStructure(name: name, columns: []) }

        try await step(0)
        let columnRows = try await execute(
            sql: """
                SELECT TABLE_NAME, COLUMN_NAME, DATA_TYPE, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT,
                       CHARACTER_MAXIMUM_LENGTH, COLUMN_KEY
                FROM information_schema.COLUMNS
                WHERE TABLE_SCHEMA = COALESCE(?, DATABASE())
                ORDER BY TABLE_NAME, ORDINAL_POSITION
                """,
            binds: binds
        ).rows
        for row in columnRows {
            let table = row[0].textValue ?? ""
            guard byTable[table] != nil else { continue }
            let columnType = row[3].textValue ?? ""
            let enumValues = MySQLEnumParser.parseEnumType(columnType)
            byTable[table]!.columns.append(ColumnInfo(
                name: row[1].textValue ?? "",
                dataType: enumValues != nil || columnType == "tinyint(1)" ? columnType : (row[2].textValue ?? ""),
                nullable: row[4].textValue == "YES",
                isPrimaryKey: row[7].textValue == "PRI",
                defaultValue: row[5].textValue,
                maxLength: row[6].integerValue,
                enumValues: enumValues,
                fullType: columnType.isEmpty ? nil : columnType))
        }

        try await step(1)
        let indexRows = try await execute(
            sql: """
                SELECT TABLE_NAME, INDEX_NAME, COLUMN_NAME, NON_UNIQUE
                FROM information_schema.STATISTICS
                WHERE TABLE_SCHEMA = COALESCE(?, DATABASE())
                ORDER BY TABLE_NAME, INDEX_NAME, SEQ_IN_INDEX
                """,
            binds: binds
        ).rows
        for row in indexRows {
            let table = row[0].textValue ?? ""
            guard byTable[table] != nil else { continue }
            let name = row[1].textValue ?? "", column = row[2].textValue ?? ""
            if byTable[table]!.indexes.last?.name == name {
                byTable[table]!.indexes[byTable[table]!.indexes.count - 1].columns.append(column)
            } else {
                byTable[table]!.indexes.append(IndexInfo(
                    name: name, columns: [column],
                    isUnique: row[3].integerValue == 0, isPrimary: name == "PRIMARY"))
            }
        }

        try await step(2)
        let keyRows = try await execute(
            sql: """
                SELECT CONSTRAINT_NAME, TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME,
                       REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME
                FROM information_schema.KEY_COLUMN_USAGE
                WHERE REFERENCED_TABLE_NAME IS NOT NULL AND TABLE_SCHEMA = COALESCE(?, DATABASE())
                ORDER BY TABLE_NAME, CONSTRAINT_NAME, ORDINAL_POSITION
                """,
            binds: binds
        ).rows
        for row in keyRows {
            let name = row[0].textValue ?? "", localSchema = row[1].textValue ?? ""
            let table = row[2].textValue ?? ""
            guard byTable[table] != nil else { continue }
            if let last = byTable[table]!.foreignKeys.last, last.name == name {
                let i = byTable[table]!.foreignKeys.count - 1
                byTable[table]!.foreignKeys[i].localColumns.append(row[3].textValue ?? "")
                byTable[table]!.foreignKeys[i].foreignColumns.append(row[6].textValue ?? "")
            } else {
                byTable[table]!.foreignKeys.append(ForeignKeyInfo(
                    name: name, schema: localSchema, localTable: table,
                    localColumns: [row[3].textValue ?? ""],
                    foreignSchema: row[4].textValue ?? "", foreignTable: row[5].textValue ?? "",
                    foreignColumns: [row[6].textValue ?? ""]))
            }
        }

        try await step(3)
        // Older servers have no CHECK_CONSTRAINTS table: no checks, no error.
        if let checkRows = try? await execute(
            sql: """
                SELECT tc.TABLE_NAME, cc.CONSTRAINT_NAME, cc.CHECK_CLAUSE
                FROM information_schema.CHECK_CONSTRAINTS cc
                JOIN information_schema.TABLE_CONSTRAINTS tc
                  ON tc.CONSTRAINT_SCHEMA = cc.CONSTRAINT_SCHEMA AND tc.CONSTRAINT_NAME = cc.CONSTRAINT_NAME
                 AND tc.CONSTRAINT_TYPE = 'CHECK'
                WHERE tc.TABLE_SCHEMA = COALESCE(?, DATABASE())
                ORDER BY tc.TABLE_NAME, cc.CONSTRAINT_NAME
                """,
            binds: binds
        ).rows {
            for row in checkRows {
                let table = row[0].textValue ?? ""
                guard byTable[table] != nil else { continue }
                byTable[table]!.checks.append(CheckConstraintInfo(
                    name: row[1].textValue ?? "", expression: row[2].textValue ?? ""))
            }
        }
        await progress(phases, phases)
        return tables.compactMap { byTable[$0] }
    }

    /// Both directions, one row per column pair, grouped here so column
    /// order never depends on `GROUP_CONCAT`.
    public func listForeignKeys(schema: String?, table: String) async throws -> [ForeignKeyInfo] {
        let rows = try await execute(
            sql: """
                SELECT CONSTRAINT_NAME, TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME,
                       REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME
                FROM information_schema.KEY_COLUMN_USAGE
                WHERE REFERENCED_TABLE_NAME IS NOT NULL
                  AND ((TABLE_SCHEMA = COALESCE(?, DATABASE()) AND TABLE_NAME = ?)
                    OR (REFERENCED_TABLE_SCHEMA = COALESCE(?, DATABASE()) AND REFERENCED_TABLE_NAME = ?))
                ORDER BY CONSTRAINT_NAME, TABLE_SCHEMA, TABLE_NAME, ORDINAL_POSITION
                """,
            binds: [schemaBind(schema), .text(table), schemaBind(schema), .text(table)]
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
