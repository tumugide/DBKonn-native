import DBKonnCore
import Foundation
import Logging
import NIOCore
import PostgresNIO

/// Postgres over a single `PostgresConnection`.
///
/// Every value is bound as *untyped text* (bytea excepted), so the server
/// infers each parameter's type from context exactly as it would for a
/// literal. That keeps `uuid_col > $1`, `ts_col = $1`, and enum comparisons
/// working for keyset bounds and filter values, where a typed `text` bind would
/// fail with "operator does not exist".
public actor PostgresDriver: DatabaseConnection {
    public nonisolated let engine = DbEngine.postgres

    private let connection: PostgresConnection
    /// Kept to open the short-lived side connection that cancels a query.
    private nonisolated let configuration: PostgresConnection.Configuration
    private nonisolated let backendPID: Int64?
    private let logger: Logger
    private let tunnel: SSHTunnel?
    private var transactionOpen = false
    private var closed = false
    private var typeNames: [UInt32: String] = [:]

    /// Connect using `config`, whose password is already filled in.
    ///
    /// - Parameter tunnel: an open SSH tunnel to dial through. The driver
    ///   owns it from here on and closes it in ``close()``.
    public init(config: ConnectionConfig, tunnel: SSHTunnel? = nil) async throws {
        var logger = Logger(label: "dbkonn.postgres")
        logger.logLevel = .warning
        self.logger = logger
        self.tunnel = tunnel

        let endpoint = Endpoint(config: config, tunnel: tunnel)
        let tls: PostgresConnection.Configuration.TLS
        switch config.resolvedTLS {
        case .disabled:
            tls = .disable
        case .prefer:
            tls = .prefer(try TLSContextFactory.context(.prefer, identity: nil)!)
        case let policy:
            tls = .require(try TLSContextFactory.context(policy, identity: config.resolvedClientIdentity)!)
        }

        var configuration = PostgresConnection.Configuration(
            host: endpoint.host, port: endpoint.port,
            username: config.username ?? "postgres",
            password: config.password,
            database: config.database ?? "postgres",
            tls: tls)
        configuration.options.connectTimeout = .seconds(15)
        configuration.options.additionalStartupParameters = [("application_name", "DBKonn")]
        // Through a tunnel the dialled host is 127.0.0.1; verify the
        // certificate against the real server name instead.
        if tunnel != nil { configuration.options.tlsServerName = endpoint.serverName }
        self.configuration = configuration

        do {
            connection = try await PostgresConnection.connect(
                configuration: configuration, id: Self.nextID(), logger: logger)
        } catch {
            throw Self.connectError(error)
        }
        let pid = try? await connection.query("SELECT pg_backend_pid()::int8", logger: logger)
            .collect().first?.decode(Int64.self)
        backendPID = pid
    }

    private static let idCounter = LockedCounter()
    private static func nextID() -> Int { idCounter.next() }

    // MARK: - Execution

    public func execute(sql: String, binds: [RowValue]) async throws -> QueryResult {
        try await execute(sql: sql, binds: binds, maxRows: nil)
    }

    public func execute(sql: String, binds: [RowValue], maxRows: Int?) async throws -> QueryResult {
        guard !closed else { throw DBKonnError.connection("The Postgres connection is closed") }
        guard !connection.isClosed else { throw DBKonnError.connectionLostBeforeSending }
        var bindings = PostgresBindings(capacity: binds.count)
        for value in binds {
            switch value {
            case .null: bindings.appendNull()
            case .binary(let data): bindings.append(ByteBuffer(bytes: data))
            default: bindings.append(UntypedText(Self.bindText(value)))
            }
        }
        let query = PostgresQuery(unsafeSQL: sql, binds: bindings)

        let clock = ContinuousClock()
        let start = clock.now
        do {
            return try await withTaskCancellationHandler {
                try await run(query, returnsRows: StatementClassifier.statementReturnsRows(sql),
                    maxRows: maxRows.flatMap { $0 > 0 ? $0 : nil }, start: start, clock: clock)
            } onCancel: {
                Task { await self.cancelRunningQuery() }
            }
        } catch {
            throw Self.queryError(error)
        }
    }

    private func run(
        _ query: PostgresQuery, returnsRows: Bool, maxRows: Int?,
        start: ContinuousClock.Instant, clock: ContinuousClock
    ) async throws -> QueryResult {
        if returnsRows {
            // The async sequence carries column metadata even for zero rows.
            let sequence = try await connection.query(query, logger: logger)
            var rows: [[RowValue]] = []
            var truncated = false
            for try await row in sequence {
                // One row past the cap proves there is more.
                if let maxRows, rows.count >= maxRows {
                    truncated = true
                    break
                }
                rows.append(row.map { PostgresValueDecoder.decode($0.bytes, oid: $0.dataType.rawValue) })
            }
            if truncated, !transactionOpen {
                // Leaving the loop makes PostgresNIO discard the remaining
                // rows (the connection stays usable), but the server would
                // still produce and send all of them. Ask it to stop. Not in
                // a transaction: a cancelled statement there would leave the
                // transaction aborted. Awaited, so the cancel cannot land on
                // the next statement.
                await cancelRunningQuery()
            }
            let columns = await columnInfo(sequence.columns.map { ($0.name, $0.dataType) })
            return QueryResult(
                columns: columns, rows: rows, rowCount: rows.count,
                executionTimeMs: (clock.now - start).millisecondsUInt64, truncated: truncated)
        }

        // The future-based API is the one that exposes the command tag, and
        // with it the affected-row count.
        let future: EventLoopFuture<PostgresQueryResult> = connection.query(query, logger: logger)
        let result = try await future.get()
        trackTransaction(result.metadata.command, sql: query.sql)
        let rows = result.rows.map { row in
            row.map { PostgresValueDecoder.decode($0.bytes, oid: $0.dataType.rawValue) }
        }
        let elapsed = (clock.now - start).millisecondsUInt64
        if let first = result.rows.first {
            let columns = await columnInfo(first.map { ($0.columnName, $0.dataType) })
            return QueryResult(columns: columns, rows: rows, rowCount: rows.count, executionTimeMs: elapsed)
        }
        return QueryResult(executionTimeMs: elapsed, affectedRows: UInt64(result.metadata.rows ?? 0))
    }

    /// A user running `BEGIN` / `COMMIT` in the editor changes the session's
    /// transaction state too; follow it from the command tag.
    private func trackTransaction(_ command: String, sql: String) {
        switch command.uppercased() {
        case "BEGIN", "START TRANSACTION": transactionOpen = true
        case "ROLLBACK" where Self.isRollbackToSavepoint(sql): break
        case "COMMIT", "ROLLBACK", "END", "ABORT": transactionOpen = false
        default: break
        }
    }

    /// `ROLLBACK TO [SAVEPOINT] x` carries the plain `ROLLBACK` tag but
    /// leaves the transaction open.
    static func isRollbackToSavepoint(_ sql: String) -> Bool {
        let words = StatementClassifier.stripLeadingNoise(sql).uppercased()
            .split(whereSeparator: { $0.isWhitespace }).prefix(3)
        guard words.first == "ROLLBACK" else { return false }
        let rest = words.dropFirst().drop { $0 == "WORK" || $0 == "TRANSACTION" }
        return rest.first == "TO"
    }

    /// The text form of a bound value, as Postgres would parse a literal.
    private static func bindText(_ value: RowValue) -> String {
        switch value {
        case .bool(let b): b ? "true" : "false"
        case .float(let f): f.isNaN ? "NaN" : f.isInfinite ? (f < 0 ? "-Infinity" : "Infinity") : "\(f)"
        default: value.displayText
        }
    }

    private func columnInfo(_ columns: [(name: String, type: PostgresDataType)]) async -> [ColumnInfo] {
        await resolveTypeNames(columns.map(\.type))
        return columns.map {
            ColumnInfo(name: $0.name, dataType: typeName($0.type), nullable: true, isPrimaryKey: false)
        }
    }

    private func typeName(_ type: PostgresDataType) -> String {
        if let known = type.knownSQLName { return known.lowercased() }
        return typeNames[type.rawValue] ?? "oid \(type.rawValue)"
    }

    /// Look up names for user-defined types (enums, domains, extension types)
    /// once per connection. Failure is harmless — the name stays an OID —
    /// and expected inside an aborted transaction.
    private func resolveTypeNames(_ types: [PostgresDataType]) async {
        let unknown = Set(types.filter { $0.knownSQLName == nil && typeNames[$0.rawValue] == nil }.map(\.rawValue))
        guard !unknown.isEmpty, !transactionOpen else { return }
        let list = "{" + unknown.map(String.init).joined(separator: ",") + "}"
        var bindings = PostgresBindings()
        bindings.append(UntypedText(list))
        let query = PostgresQuery(
            unsafeSQL: "SELECT oid::int8, format_type(oid, NULL) FROM pg_catalog.pg_type WHERE oid = ANY($1::oid[])",
            binds: bindings)
        guard let rows = try? await connection.query(query, logger: logger).collect() else { return }
        for row in rows {
            if let (oid, name) = try? row.decode((Int64, String).self) {
                typeNames[UInt32(truncatingIfNeeded: oid)] = name
            }
        }
    }

    // MARK: - Errors

    /// PSQLError's `description` is deliberately generic, to avoid leaking
    /// query text into logs. The user needs the server's message, so build it
    /// from the fields.
    static func queryError(_ error: any Error) -> DBKonnError {
        if error is CancellationError { return .query("Query cancelled") }
        if let error = error as? DBKonnError { return error }
        guard let psql = error as? PSQLError else { return .driver(String(describing: error)) }
        if let info = psql.serverInfo {
            if info[.sqlState] == "57014" { return .query("Query cancelled") }
            // Terminated by an administrator, a crash or a shutdown: the
            // server says so and then closes the session.
            if ["57P01", "57P02", "57P05", "25P03"].contains(info[.sqlState]) {
                return .connectionLost(serverMessage(info))
            }
            return .query(serverMessage(info))
        }
        switch psql.code {
        case .queryCancelled:
            return .query("Query cancelled")
        case .serverClosedConnection, .clientClosedConnection, .connectionError, .uncleanShutdown:
            return .connection("The connection to the server was lost\(underlying(psql))")
        default:
            return .driver("\(psql.code)\(underlying(psql))")
        }
    }

    static func connectError(_ error: any Error) -> DBKonnError {
        guard let psql = error as? PSQLError else {
            return .connection(String(describing: error))
        }
        if let info = psql.serverInfo { return .connection(serverMessage(info)) }
        switch psql.code {
        case .sslUnsupported:
            return .tls("The server does not support TLS, but this connection requires it")
        case .authMechanismRequiresPassword:
            return .connection("The server requires a password")
        case .unsupportedAuthMechanism:
            return .connection("The server asked for an authentication method DBKonn does not support")
        default:
            return .connection("Could not connect\(underlying(psql))")
        }
    }

    private static func serverMessage(_ info: PSQLError.ServerInfo) -> String {
        var message = info[.message] ?? "Server error"
        if let state = info[.sqlState] { message += " (SQLSTATE \(state))" }
        if let detail = info[.detail] { message += "\nDETAIL: \(detail)" }
        if let hint = info[.hint] { message += "\nHINT: \(hint)" }
        return message
    }

    private static func underlying(_ error: PSQLError) -> String {
        error.underlying.map { ": \($0)" } ?? ""
    }

    // MARK: - Cancellation and lifecycle

    /// Postgres cancels a statement from *another* session. PostgresNIO has no
    /// public CancelRequest, so open a short-lived connection with the same
    /// credentials and call `pg_cancel_backend` — any role may cancel its own
    /// backends.
    public nonisolated func cancelRunningQuery() async {
        guard let pid = backendPID else { return }
        var logger = Logger(label: "dbkonn.postgres.cancel")
        logger.logLevel = .critical
        guard let side = try? await PostgresConnection.connect(
            configuration: configuration, id: Self.nextID(), logger: logger)
        else { return }
        // Written in, not interpolated: PostgresQuery's interpolation binds
        // an Int as int8, and there is no pg_cancel_backend(bigint). The pid
        // is a number the server gave us.
        _ = try? await side.query(PostgresQuery(unsafeSQL: "SELECT pg_cancel_backend(\(pid))"), logger: logger).collect()
        try? await side.close()
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        if transactionOpen {
            _ = try? await connection.query("ROLLBACK", logger: logger).collect()
        }
        try? await connection.close()
        await tunnel?.close()
    }

    // MARK: - Transactions

    public var isInTransaction: Bool { transactionOpen }

    public func beginTransaction() async throws {
        guard !transactionOpen else { throw DBKonnError.driver("A transaction is already active") }
        _ = try await execute(sql: "BEGIN")
        transactionOpen = true
    }

    public func commitTransaction() async throws {
        guard transactionOpen else { throw DBKonnError.driver("No active transaction") }
        _ = try await execute(sql: "COMMIT")
        transactionOpen = false
    }

    public func rollbackTransaction() async throws {
        guard transactionOpen else { throw DBKonnError.driver("No active transaction") }
        _ = try await execute(sql: "ROLLBACK")
        transactionOpen = false
    }

    // MARK: - Metadata

    public func testConnection() async throws {
        _ = try await execute(sql: "SELECT 1")
    }

    public func listDatabases() async throws -> [String] {
        try await execute(
            sql: "SELECT datname FROM pg_catalog.pg_database WHERE NOT datistemplate ORDER BY datname"
        ).rows.compactMap { $0.first?.textValue }
    }

    public func createDatabase(_ name: String) async throws {
        try AlterBuilder.validateDatabaseName(name)
        _ = try await execute(sql: "CREATE DATABASE \(SQLQuoting.quoteIdentifier(.postgres, name))")
    }

    /// From `pg_namespace` rather than `information_schema.schemata`, which
    /// hides schemas the role has no explicit USAGE grant on.
    public func listSchemas() async throws -> [SchemaInfo] {
        try await execute(sql: """
            SELECT nspname FROM pg_catalog.pg_namespace
            WHERE nspname NOT IN ('pg_catalog', 'information_schema')
              AND nspname NOT LIKE 'pg\\_toast%' AND nspname NOT LIKE 'pg\\_temp%'
            ORDER BY nspname
            """
        ).rows.compactMap { $0.first?.textValue.map(SchemaInfo.init(name:)) }
    }

    /// Tables, views, materialized views, foreign tables, routines, and
    /// triggers, from the catalogs — `information_schema.tables` filters to
    /// objects the role has privileges on and omits several of these kinds.
    public func listTables(schema: String?) async throws -> [TableInfo] {
        let result = try await execute(
            sql: """
                SELECT obj_schema, obj_name, obj_type, row_est FROM (
                    SELECT n.nspname AS obj_schema, c.relname AS obj_name,
                           CASE c.relkind
                             WHEN 'r' THEN 'table' WHEN 'p' THEN 'table' WHEN 'v' THEN 'view'
                             WHEN 'm' THEN 'materialized view' WHEN 'f' THEN 'foreign table'
                           END AS obj_type,
                           CASE WHEN c.reltuples < 0 THEN NULL ELSE c.reltuples::int8 END AS row_est
                    FROM pg_catalog.pg_class c
                    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = $1 AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
                    UNION ALL
                    SELECT n.nspname, p.proname,
                           CASE p.prokind WHEN 'p' THEN 'procedure' ELSE 'function' END, NULL
                    FROM pg_catalog.pg_proc p
                    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
                    WHERE n.nspname = $1 AND p.prokind IN ('f', 'p')
                    UNION ALL
                    SELECT n.nspname, t.tgname, 'trigger', NULL
                    FROM pg_catalog.pg_trigger t
                    JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
                    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = $1 AND NOT t.tgisinternal
                ) objs
                ORDER BY obj_type, obj_name
                """,
            binds: [.text(schema ?? "public")])
        return result.rows.map {
            TableInfo(
                schema: $0[0].textValue ?? "", name: $0[1].textValue ?? "",
                tableType: $0[2].textValue ?? "", rowCountEstimate: $0[3].integerValue)
        }
    }

    public func objectDDL(schema: String?, name: String, kind: ObjectKind) async throws -> String {
        let schema = schema ?? "public"
        switch kind {
        case .view, .materializedView:
            let result = try await execute(
                sql: """
                    SELECT pg_get_viewdef(c.oid, true), c.relkind::text
                    FROM pg_catalog.pg_class c
                    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = $1 AND c.relname = $2 AND c.relkind IN ('v', 'm')
                    """,
                binds: [.text(schema), .text(name)])
            guard let row = result.rows.first, let body = row[0].textValue else {
                throw DBKonnError.query("No view named \(name)")
            }
            let keyword = row[1].textValue == "m" ? "MATERIALIZED VIEW" : "VIEW"
            return "CREATE \(keyword) \(TableQueryBuilder.qualifiedName(engine: .postgres, schema: schema, table: name)) AS\n\(body)"
        case .function, .procedure:
            // Overloads share a name; show the first signature.
            return try await single(
                """
                SELECT pg_get_functiondef(p.oid) FROM pg_catalog.pg_proc p
                JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
                WHERE n.nspname = $1 AND p.proname = $2 ORDER BY p.oid LIMIT 1
                """, [.text(schema), .text(name)], missing: "No routine named \(name)")
        case .trigger:
            return try await single(
                """
                SELECT pg_get_triggerdef(t.oid) FROM pg_catalog.pg_trigger t
                JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
                JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                WHERE n.nspname = $1 AND t.tgname = $2 AND NOT t.tgisinternal LIMIT 1
                """, [.text(schema), .text(name)], missing: "No trigger named \(name)")
        case .table:
            return try await tableDDL(schema: schema, name: name, foreign: false)
        case .foreignTable:
            return try await tableDDL(schema: schema, name: name, foreign: true)
        }
    }

    /// `CREATE TABLE` (or `CREATE FOREIGN TABLE … SERVER …`) plus indexes and
    /// comments, rebuilt from the catalogs.
    private func tableDDL(schema: String, name: String, foreign: Bool) async throws -> String {
        let binds: [RowValue] = [.text(schema), .text(name)]
        let tableFilter = """
            c.relname = $2 AND n.nspname = $1 AND c.relkind \(foreign ? "= 'f'" : "IN ('r', 'p')")
            """
        let join = """
            FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            """
        let header = try await execute(
            sql: """
                SELECT obj_description(c.oid, 'pg_class'),
                       CASE WHEN c.relkind = 'p' THEN pg_get_partkeydef(c.oid) END
                \(join) WHERE \(tableFilter)
                """, binds: binds)
        guard let head = header.rows.first else { throw DBKonnError.query("No table named \(name)") }

        let columnRows = try await execute(
            sql: """
                SELECT a.attname, format_type(a.atttypid, a.atttypmod), a.attnotnull,
                       pg_get_expr(d.adbin, d.adrelid), a.attidentity::text, a.attgenerated::text,
                       col_description(c.oid, a.attnum)
                \(join)
                JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
                LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = c.oid AND d.adnum = a.attnum
                WHERE \(tableFilter) ORDER BY a.attnum
                """, binds: binds)
        let constraintRows = try await execute(
            sql: """
                SELECT k.conname, k.contype::text, pg_get_constraintdef(k.oid, true)
                \(join)
                JOIN pg_catalog.pg_constraint k ON k.conrelid = c.oid AND k.contype IN ('p', 'u', 'c', 'f', 'x')
                WHERE \(tableFilter) ORDER BY k.conname
                """, binds: binds)
        let indexRows = try await execute(
            sql: """
                SELECT pg_get_indexdef(i.indexrelid)
                \(join)
                JOIN pg_catalog.pg_index i ON i.indrelid = c.oid
                WHERE \(tableFilter)
                  AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint k
                                  WHERE k.conindid = i.indexrelid AND k.contype IN ('p', 'u', 'x'))
                ORDER BY i.indexrelid::regclass::text
                """, binds: binds)

        var foreignTable: PostgresDDLBuilder.ForeignTable?
        var columnOptions: [String: [PostgresDDLBuilder.Option]] = [:]
        if foreign {
            let server = try await execute(
                sql: """
                    SELECT s.srvname
                    \(join)
                    JOIN pg_catalog.pg_foreign_table ft ON ft.ftrelid = c.oid
                    JOIN pg_catalog.pg_foreign_server s ON s.oid = ft.ftserver
                    WHERE \(tableFilter)
                    """, binds: binds)
            guard let serverName = server.rows.first?.first?.textValue else {
                throw DBKonnError.query("No foreign table named \(name)")
            }
            let tableOptions = try await execute(
                sql: """
                    SELECT o.option_name, o.option_value
                    \(join)
                    JOIN pg_catalog.pg_foreign_table ft ON ft.ftrelid = c.oid
                    CROSS JOIN LATERAL pg_catalog.pg_options_to_table(ft.ftoptions) o
                    WHERE \(tableFilter) ORDER BY o.option_name
                    """, binds: binds)
            foreignTable = PostgresDDLBuilder.ForeignTable(
                server: serverName,
                options: tableOptions.rows.map {
                    .init(name: $0[0].textValue ?? "", value: $0[1].textValue ?? "")
                })
            let perColumn = try await execute(
                sql: """
                    SELECT a.attname, o.option_name, o.option_value
                    \(join)
                    JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
                    CROSS JOIN LATERAL pg_catalog.pg_options_to_table(a.attfdwoptions) o
                    WHERE \(tableFilter) ORDER BY a.attnum, o.option_name
                    """, binds: binds)
            for row in perColumn.rows {
                columnOptions[row[0].textValue ?? "", default: []].append(
                    .init(name: row[1].textValue ?? "", value: row[2].textValue ?? ""))
            }
        }

        let table = PostgresDDLBuilder.Table(
            schema: schema, name: name,
            columns: columnRows.rows.map {
                let columnName = $0[0].textValue ?? ""
                return PostgresDDLBuilder.Column(
                    name: columnName, type: $0[1].textValue ?? "",
                    notNull: $0[2] == .bool(true) || $0[2].textValue == "t",
                    defaultExpr: $0[3].textValue, identity: $0[4].textValue ?? "",
                    generated: $0[5].textValue ?? "", comment: $0[6].textValue,
                    options: columnOptions[columnName] ?? [])
            },
            constraints: constraintRows.rows.map {
                PostgresDDLBuilder.Constraint(
                    name: $0[0].textValue ?? "", kind: $0[1].textValue ?? "", definition: $0[2].textValue ?? "")
            },
            indexes: indexRows.rows.compactMap { $0[0].textValue },
            comment: head[0].textValue, partitionKey: head[1].textValue, foreign: foreignTable)
        return PostgresDDLBuilder.build(table)
    }

    private func single(_ sql: String, _ binds: [RowValue], missing: String) async throws -> String {
        guard let text = try await execute(sql: sql, binds: binds).rows.first?.first?.textValue else {
            throw DBKonnError.query(missing)
        }
        return text
    }

    public func describeTable(schema: String?, table: String) async throws -> TableDetails {
        let binds: [RowValue] = [.text(schema ?? "public"), .text(table)]
        let columnRows = try await execute(
            sql: """
                SELECT c.column_name, c.data_type, c.udt_name, c.is_nullable, c.column_default,
                       c.character_maximum_length::int8,
                       EXISTS (
                         SELECT 1 FROM information_schema.table_constraints tc
                         JOIN information_schema.key_column_usage kcu
                           ON tc.constraint_name = kcu.constraint_name
                          AND tc.table_schema = kcu.table_schema
                         WHERE tc.constraint_type = 'PRIMARY KEY'
                           AND kcu.table_schema = c.table_schema
                           AND kcu.table_name = c.table_name
                           AND kcu.column_name = c.column_name
                       ),
                       (SELECT pg_catalog.format_type(a.atttypid, a.atttypmod)
                          FROM pg_catalog.pg_attribute a
                          JOIN pg_catalog.pg_class k ON k.oid = a.attrelid
                          JOIN pg_catalog.pg_namespace s ON s.oid = k.relnamespace
                         WHERE s.nspname = c.table_schema AND k.relname = c.table_name
                           AND a.attname = c.column_name)
                FROM information_schema.columns c
                WHERE c.table_schema = $1 AND c.table_name = $2
                ORDER BY c.ordinal_position
                """,
            binds: binds
        ).rows

        let enumRows = try await execute(
            sql: """
                SELECT c.column_name, e.enumlabel::text
                FROM information_schema.columns c
                JOIN pg_catalog.pg_namespace n ON n.nspname = c.udt_schema
                JOIN pg_catalog.pg_type t
                  ON t.typname = c.udt_name AND t.typnamespace = n.oid AND t.typtype = 'e'
                JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
                WHERE c.table_schema = $1 AND c.table_name = $2
                ORDER BY c.column_name, e.enumsortorder
                """,
            binds: binds
        ).rows
        var enumValues: [String: [String]] = [:]
        for row in enumRows {
            enumValues[row[0].textValue ?? "", default: []].append(row[1].textValue ?? "")
        }

        let columns = columnRows.map { row -> ColumnInfo in
            let name = row[0].textValue ?? ""
            let labels = enumValues[name]
            return ColumnInfo(
                name: name,
                dataType: labels != nil ? "enum (\(row[2].textValue ?? ""))" : (row[1].textValue ?? ""),
                nullable: row[3].textValue == "YES",
                isPrimaryKey: row[6] == .bool(true),
                defaultValue: row[4].textValue,
                // Read at full width: the Rust driver read this `integer` as an
                // i64, so it always failed and came back nil.
                maxLength: row[5].integerValue,
                enumValues: labels,
                fullType: row[7].textValue)
        }

        let indexRows = try await execute(
            sql: """
                SELECT i.relname, array_agg(a.attname::text ORDER BY x.ordinality),
                       ix.indisunique, ix.indisprimary
                FROM pg_catalog.pg_class t
                JOIN pg_catalog.pg_index ix ON t.oid = ix.indrelid
                JOIN pg_catalog.pg_class i ON i.oid = ix.indexrelid
                JOIN pg_catalog.pg_namespace n ON n.oid = t.relnamespace
                JOIN LATERAL unnest(ix.indkey) WITH ORDINALITY AS x(attnum, ordinality) ON true
                JOIN pg_catalog.pg_attribute a ON a.attrelid = t.oid AND a.attnum = x.attnum
                WHERE n.nspname = $1 AND t.relname = $2
                GROUP BY i.relname, ix.indisunique, ix.indisprimary
                ORDER BY i.relname
                """,
            binds: binds
        ).rows
        let indexes = indexRows.map {
            IndexInfo(
                name: $0[0].textValue ?? "", columns: Self.strings($0[1]),
                isUnique: $0[2] == .bool(true), isPrimary: $0[3] == .bool(true))
        }
        return TableDetails(columns: columns, indexes: indexes)
    }

    /// The whole schema in eight catalog queries. Mirrors
    /// ``describeTable(schema:table:)`` and ``listForeignKeys(schema:table:)``
    /// column for column, adding check and unique constraints and which
    /// defaults are `serial`.
    public func schemaStructure(
        schema: String?, tables: [String], progress: @escaping @Sendable (Int, Int) async -> Void
    ) async throws -> [TableStructure] {
        let binds: [RowValue] = [.text(schema ?? "public")]
        let wanted = Set(tables)
        let phases = 8
        func step(_ phase: Int) async throws {
            try Task.checkCancellation()
            await progress(phase, phases)
        }

        try await step(0)
        let columnRows = try await execute(
            sql: """
                SELECT c.table_name::text, c.column_name::text, c.data_type::text, c.udt_name::text,
                       c.is_nullable::text, c.column_default::text, c.character_maximum_length::int8,
                       pg_catalog.format_type(a.atttypid, a.atttypmod)
                FROM information_schema.columns c
                JOIN pg_catalog.pg_namespace s ON s.nspname = c.table_schema
                JOIN pg_catalog.pg_class k ON k.relnamespace = s.oid AND k.relname = c.table_name
                JOIN pg_catalog.pg_attribute a
                  ON a.attrelid = k.oid AND a.attname = c.column_name AND NOT a.attisdropped
                WHERE c.table_schema = $1
                ORDER BY c.table_name, c.ordinal_position
                """,
            binds: binds
        ).rows

        try await step(1)
        let primaryRows = try await execute(
            sql: """
                SELECT t.relname::text, a.attname::text
                FROM pg_catalog.pg_index ix
                JOIN pg_catalog.pg_class t ON t.oid = ix.indrelid
                JOIN pg_catalog.pg_namespace n ON n.oid = t.relnamespace
                JOIN pg_catalog.pg_attribute a ON a.attrelid = t.oid AND a.attnum = ANY (ix.indkey)
                WHERE ix.indisprimary AND n.nspname = $1
                """,
            binds: binds
        ).rows
        var primary = Set<String>()
        for row in primaryRows { primary.insert((row[0].textValue ?? "") + "\u{0}" + (row[1].textValue ?? "")) }

        try await step(2)
        let enumRows = try await execute(
            sql: """
                SELECT c.table_name::text, c.column_name::text, e.enumlabel::text
                FROM information_schema.columns c
                JOIN pg_catalog.pg_namespace n ON n.nspname = c.udt_schema
                JOIN pg_catalog.pg_type t
                  ON t.typname = c.udt_name AND t.typnamespace = n.oid AND t.typtype = 'e'
                JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
                WHERE c.table_schema = $1
                ORDER BY c.table_name, c.column_name, e.enumsortorder
                """,
            binds: binds
        ).rows
        var enumValues: [String: [String]] = [:]
        for row in enumRows {
            enumValues[(row[0].textValue ?? "") + "\u{0}" + (row[1].textValue ?? ""), default: []]
                .append(row[2].textValue ?? "")
        }

        try await step(3)
        let indexRows = try await execute(
            sql: """
                SELECT t.relname::text, i.relname::text, array_agg(a.attname::text ORDER BY x.ordinality),
                       ix.indisunique, ix.indisprimary
                FROM pg_catalog.pg_class t
                JOIN pg_catalog.pg_index ix ON t.oid = ix.indrelid
                JOIN pg_catalog.pg_class i ON i.oid = ix.indexrelid
                JOIN pg_catalog.pg_namespace n ON n.oid = t.relnamespace
                JOIN LATERAL unnest(ix.indkey) WITH ORDINALITY AS x(attnum, ordinality) ON true
                JOIN pg_catalog.pg_attribute a ON a.attrelid = t.oid AND a.attnum = x.attnum
                WHERE n.nspname = $1
                GROUP BY t.relname, i.relname, ix.indisunique, ix.indisprimary
                ORDER BY t.relname, i.relname
                """,
            binds: binds
        ).rows

        try await step(4)
        let keyRows = try await execute(
            sql: """
                SELECT con.conname::text, cn.nspname::text, cl.relname::text,
                       (SELECT array_agg(la.attname::text ORDER BY u.ord)
                          FROM unnest(con.conkey) WITH ORDINALITY u(attnum, ord)
                          JOIN pg_catalog.pg_attribute la
                            ON la.attrelid = con.conrelid AND la.attnum = u.attnum),
                       rn.nspname::text, rl.relname::text,
                       (SELECT array_agg(ra.attname::text ORDER BY u2.ord)
                          FROM unnest(con.confkey) WITH ORDINALITY u2(attnum, ord)
                          JOIN pg_catalog.pg_attribute ra
                            ON ra.attrelid = con.confrelid AND ra.attnum = u2.attnum)
                FROM pg_catalog.pg_constraint con
                JOIN pg_catalog.pg_class cl ON cl.oid = con.conrelid
                JOIN pg_catalog.pg_namespace cn ON cn.oid = cl.relnamespace
                JOIN pg_catalog.pg_class rl ON rl.oid = con.confrelid
                JOIN pg_catalog.pg_namespace rn ON rn.oid = rl.relnamespace
                WHERE con.contype = 'f' AND cn.nspname = $1
                ORDER BY cl.relname, con.conname
                """,
            binds: binds
        ).rows

        try await step(5)
        let constraintRows = try await execute(
            sql: """
                SELECT cl.relname::text, con.conname::text, con.contype::text,
                       pg_catalog.pg_get_constraintdef(con.oid)::text
                FROM pg_catalog.pg_constraint con
                JOIN pg_catalog.pg_class cl ON cl.oid = con.conrelid
                JOIN pg_catalog.pg_namespace cn ON cn.oid = cl.relnamespace
                WHERE con.contype IN ('c', 'u') AND cn.nspname = $1
                ORDER BY cl.relname, con.conname
                """,
            binds: binds
        ).rows

        try await step(6)
        let serialRows = try await execute(
            sql: """
                SELECT c.relname::text, a.attname::text
                FROM pg_catalog.pg_depend d
                JOIN pg_catalog.pg_class sq ON sq.oid = d.objid AND sq.relkind = 'S'
                JOIN pg_catalog.pg_class c ON c.oid = d.refobjid
                JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum = d.refobjsubid
                WHERE d.deptype = 'a'
                  AND d.classid = 'pg_catalog.pg_class'::regclass
                  AND d.refclassid = 'pg_catalog.pg_class'::regclass
                  AND n.nspname = $1
                """,
            binds: binds
        ).rows
        var owned = Set<String>()
        for row in serialRows { owned.insert((row[0].textValue ?? "") + "\u{0}" + (row[1].textValue ?? "")) }

        try await step(7)
        var byTable: [String: TableStructure] = [:]
        for name in wanted { byTable[name] = TableStructure(name: name, columns: [], serialColumns: []) }
        for row in columnRows {
            let table = row[0].textValue ?? "", name = row[1].textValue ?? ""
            guard byTable[table] != nil else { continue }
            let key = table + "\u{0}" + name
            let labels = enumValues[key]
            let defaultValue = row[5].textValue
            byTable[table]!.columns.append(ColumnInfo(
                name: name,
                dataType: labels != nil ? "enum (\(row[3].textValue ?? ""))" : (row[2].textValue ?? ""),
                nullable: row[4].textValue == "YES",
                isPrimaryKey: primary.contains(key),
                defaultValue: defaultValue,
                maxLength: row[6].integerValue,
                enumValues: labels,
                fullType: row[7].textValue))
            if owned.contains(key), defaultValue?.hasPrefix("nextval(") == true {
                byTable[table]!.serialColumns?.insert(name)
            }
        }
        for row in constraintRows {
            let table = row[0].textValue ?? ""
            guard byTable[table] != nil else { continue }
            let name = row[1].textValue ?? ""
            if row[2].textValue == "u" {
                byTable[table]!.uniqueConstraints.insert(name)
            } else {
                var expression = row[3].textValue ?? ""
                if expression.hasPrefix("CHECK ") { expression.removeFirst("CHECK ".count) }
                byTable[table]!.checks.append(CheckConstraintInfo(name: name, expression: expression))
            }
        }
        for row in indexRows {
            let table = row[0].textValue ?? ""
            guard byTable[table] != nil else { continue }
            byTable[table]!.indexes.append(IndexInfo(
                name: row[1].textValue ?? "", columns: Self.strings(row[2]),
                isUnique: row[3] == .bool(true), isPrimary: row[4] == .bool(true)))
        }
        for row in keyRows {
            let table = row[2].textValue ?? ""
            guard byTable[table] != nil else { continue }
            byTable[table]!.foreignKeys.append(ForeignKeyInfo(
                name: row[0].textValue ?? "", schema: row[1].textValue ?? "",
                localTable: table, localColumns: Self.strings(row[3]),
                foreignSchema: row[4].textValue ?? "", foreignTable: row[5].textValue ?? "",
                foreignColumns: Self.strings(row[6])))
        }
        await progress(phases, phases)
        return tables.compactMap { byTable[$0] }
    }

    /// Every FK where the table is the child *or* the parent, columns in
    /// positional order.
    public func listForeignKeys(schema: String?, table: String) async throws -> [ForeignKeyInfo] {
        let rows = try await execute(
            sql: """
                SELECT con.conname::text, cn.nspname::text, cl.relname::text,
                       (SELECT array_agg(la.attname::text ORDER BY u.ord)
                          FROM unnest(con.conkey) WITH ORDINALITY u(attnum, ord)
                          JOIN pg_catalog.pg_attribute la
                            ON la.attrelid = con.conrelid AND la.attnum = u.attnum),
                       rn.nspname::text, rl.relname::text,
                       (SELECT array_agg(ra.attname::text ORDER BY u2.ord)
                          FROM unnest(con.confkey) WITH ORDINALITY u2(attnum, ord)
                          JOIN pg_catalog.pg_attribute ra
                            ON ra.attrelid = con.confrelid AND ra.attnum = u2.attnum)
                FROM pg_catalog.pg_constraint con
                JOIN pg_catalog.pg_class cl ON cl.oid = con.conrelid
                JOIN pg_catalog.pg_namespace cn ON cn.oid = cl.relnamespace
                JOIN pg_catalog.pg_class rl ON rl.oid = con.confrelid
                JOIN pg_catalog.pg_namespace rn ON rn.oid = rl.relnamespace
                WHERE con.contype = 'f'
                  AND ((cn.nspname = $1 AND cl.relname = $2) OR (rn.nspname = $1 AND rl.relname = $2))
                ORDER BY con.conname
                """,
            binds: [.text(schema ?? "public"), .text(table)]
        ).rows
        return rows.map {
            ForeignKeyInfo(
                name: $0[0].textValue ?? "", schema: $0[1].textValue ?? "",
                localTable: $0[2].textValue ?? "", localColumns: Self.strings($0[3]),
                foreignSchema: $0[4].textValue ?? "", foreignTable: $0[5].textValue ?? "",
                foreignColumns: Self.strings($0[6]))
        }
    }

    private static func strings(_ value: RowValue) -> [String] {
        guard case .json(.array(let items)) = value else { return [] }
        return items.compactMap { if case .string(let s) = $0 { s } else { nil } }
    }
}

// MARK: - Helpers

/// A value sent as text with no declared type (OID 0), so the server infers
/// the parameter's type from where it appears.
struct UntypedText: PostgresDynamicTypeEncodable {
    let text: String
    init(_ text: String) { self.text = text }

    var psqlType: PostgresDataType { PostgresDataType(0) }
    var psqlFormat: PostgresFormat { .text }

    func encode<JSONEncoder: PostgresJSONEncoder>(
        into byteBuffer: inout ByteBuffer, context: PostgresEncodingContext<JSONEncoder>
    ) {
        byteBuffer.writeString(text)
    }
}

/// A thread-safe monotonically increasing counter.
final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}
