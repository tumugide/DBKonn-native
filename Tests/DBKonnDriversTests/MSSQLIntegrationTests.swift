import DBKonnCore
import Foundation
import Testing

@testable import DBKonnDrivers
@testable import DBKonnUIModel

// The Rust app had no SQL Server integration suite; these mirror the
// Postgres ports. Opt-in: set TEST_MSSQL_HOST or TEST_MSSQL_USER
// (`docker compose up -d mssql`, `source scripts/integration-env.sh`).
//
// The Docker image's certificate is self-signed, so the tests use `prefer`:
// on SQL Server, `require` verifies the certificate.

enum MSSQLTestConfig {
    static let config: ConnectionConfig? = {
        let env = ProcessInfo.processInfo.environment
        guard env["TEST_MSSQL_HOST"] != nil || env["TEST_MSSQL_USER"] != nil else { return nil }
        return ConnectionConfig(
            id: "test-mssql", name: "Test SQL Server", engine: .mssql,
            host: env["TEST_MSSQL_HOST"] ?? "localhost",
            port: env["TEST_MSSQL_PORT"].flatMap(UInt16.init) ?? 1433,
            username: env["TEST_MSSQL_USER"] ?? "sa",
            password: env["TEST_MSSQL_PASS"],
            database: env["TEST_MSSQL_DB"] ?? "master",
            sslMode: .prefer)
    }()

    static func connect() async throws -> MSSQLDriver {
        try await MSSQLDriver(config: config!)
    }
}

@Suite(
    "SQL Server driver", .serialized,
    .enabled(if: MSSQLTestConfig.config != nil, "set TEST_MSSQL_HOST / TEST_MSSQL_USER to enable"))
struct MSSQLIntegrationTests {
    @Test("connects, pings, and lists databases and schemas")
    func connect() async throws {
        let db = try await MSSQLTestConfig.connect()
        try await db.testConnection()
        #expect(try await db.listDatabases().contains("master"))
        let schemas = try await db.listSchemas().map(\.name)
        #expect(schemas.contains("dbo"))
        #expect(!schemas.contains("db_owner"))
        await db.close()
    }

    @Test("decodes SQL Server types")
    func types() async throws {
        let db = try await MSSQLTestConfig.connect()
        let result = try await db.execute(sql: """
            SELECT CAST(1 AS bit) AS b, CAST(7 AS tinyint) AS ti, CAST(-5 AS smallint) AS si,
                   CAST(9000000000 AS bigint) AS bi, CAST(12345.6789 AS decimal(12,4)) AS dec,
                   CAST(0.1 AS real) AS r, CAST(2.5 AS float) AS f, CAST('2024-02-29' AS date) AS d,
                   CAST('2024-02-29 13:45:01.25' AS datetime2(2)) AS dt2,
                   CAST('2024-02-29 13:45:01 +05:30' AS datetimeoffset(0)) AS dto,
                   CAST('6F9619FF-8B86-D011-B42D-00C04FC964FF' AS uniqueidentifier) AS g,
                   N'héllo' AS nv, CAST(0xDEADBEEF AS varbinary(4)) AS vb, CAST(NULL AS int) AS n
            """)
        #expect(result.rows.first == [
            .bool(true), .integer(7), .integer(-5), .integer(9_000_000_000), .text("12345.6789"),
            .float(0.1), .float(2.5), .text("2024-02-29"), .text("2024-02-29 13:45:01.25"),
            .text("2024-02-29 13:45:01 +05:30"), .text("6F9619FF-8B86-D011-B42D-00C04FC964FF"),
            .text("héllo"), .binary(Data([0xDE, 0xAD, 0xBE, 0xEF])), .null,
        ])
        #expect(result.columns.map(\.dataType).prefix(4) == ["bit", "tinyint", "smallint", "bigint"])
        await db.close()
    }

    @Test("binds @p1… parameters, reports affected rows and server errors")
    func bindsAndErrors() async throws {
        let db = try await MSSQLTestConfig.connect()
        _ = try await db.execute(sql: "IF OBJECT_ID('dbo.dbkonn_rows') IS NOT NULL DROP TABLE dbo.dbkonn_rows")
        _ = try await db.execute(sql: "CREATE TABLE dbo.dbkonn_rows (id int PRIMARY KEY, name nvarchar(20))")
        let empty = try await db.execute(sql: "SELECT id, name FROM dbo.dbkonn_rows WHERE id = @p1", binds: [.integer(9)])
        #expect(empty.columns.map(\.name) == ["id", "name"])

        let insert = try await db.execute(
            sql: "INSERT INTO dbo.dbkonn_rows VALUES (@p1, @p2), (@p3, @p4)",
            binds: [.integer(1), .text("a"), .integer(2), .null])
        #expect(insert.affectedRows == 2)
        let update = try await db.execute(sql: "UPDATE dbo.dbkonn_rows SET name = @p1 WHERE id = 99", binds: [.text("q")])
        #expect(update.affectedRows == 0)

        await #expect(throws: DBKonnError.self) {
            try await db.execute(sql: "INSERT INTO dbo.dbkonn_rows VALUES (1, N'dup')")
        }
        #expect(try await db.countRows(schema: nil, table: "dbkonn_rows") == 2)
        _ = try await db.execute(sql: "DROP TABLE dbo.dbkonn_rows")
        await db.close()
    }

    @Test("pages with OFFSET/FETCH and a keyset, and describes")
    func browse() async throws {
        let db = try await MSSQLTestConfig.connect()
        _ = try await db.execute(sql: "IF OBJECT_ID('dbo.dbkonn_child') IS NOT NULL DROP TABLE dbo.dbkonn_child")
        _ = try await db.execute(sql: "IF OBJECT_ID('dbo.dbkonn_parent') IS NOT NULL DROP TABLE dbo.dbkonn_parent")
        _ = try await db.execute(sql: "CREATE TABLE dbo.dbkonn_parent (id int PRIMARY KEY, label nvarchar(10) NOT NULL)")
        _ = try await db.execute(sql: """
            CREATE TABLE dbo.dbkonn_child (id int PRIMARY KEY, parent_id int,
                CONSTRAINT fk_parent FOREIGN KEY (parent_id) REFERENCES dbo.dbkonn_parent (id))
            """)
        _ = try await db.execute(sql: "INSERT INTO dbo.dbkonn_parent VALUES (1, N'x'), (2, N'y'), (3, N'x')")

        let page = try await db.fetchRows(schema: nil, table: "dbkonn_parent", page: PageRequest(limit: 2, offset: 1, orderBy: "id"))
        #expect(page.rows.map { $0[0] } == [.integer(2), .integer(3)])
        let keyset = PageRequest(limit: 5, keyset: Keyset(column: "id", value: .integer(1), ascending: true))
        let next = try await db.fetchRows(
            schema: nil, table: "dbkonn_parent", page: keyset, filter: RowFilter("[label] = @p1", binds: [.text("x")]))
        #expect(next.rows.map { $0[0] } == [.integer(3)])

        let details = try await db.describeTable(schema: nil, table: "dbkonn_parent")
        #expect(details.columns.map(\.name) == ["id", "label"])
        #expect(details.columns[0].isPrimaryKey)
        #expect(details.columns[1].maxLength == 10)
        #expect(details.indexes.contains { $0.isPrimary && $0.columns == ["id"] })

        let keys = try await db.listForeignKeys(schema: nil, table: "dbkonn_parent")
        #expect(keys.map(\.name) == ["fk_parent"])
        #expect(keys.first?.localColumns == ["parent_id"])

        _ = try await db.execute(sql: "DROP TABLE dbo.dbkonn_child")
        _ = try await db.execute(sql: "DROP TABLE dbo.dbkonn_parent")
        await db.close()
    }

    @Test("tracks transactions from ENVCHANGE, including editor BEGIN TRAN")
    func transactions() async throws {
        let db = try await MSSQLTestConfig.connect()
        try await db.beginTransaction()
        #expect(await db.isInTransaction)
        try await db.rollbackTransaction()
        #expect(await !db.isInTransaction)
        _ = try await db.execute(sql: "BEGIN TRAN")
        #expect(await db.isInTransaction)
        _ = try await db.execute(sql: "COMMIT")
        #expect(await !db.isInTransaction)
        await db.close()
    }

    @Test("cancelling a running query stops it")
    func cancel() async throws {
        let db = try await MSSQLTestConfig.connect()
        let task = Task { try await db.execute(sql: "WAITFOR DELAY '00:00:30'") }
        try await Task.sleep(for: .milliseconds(500))
        let started = ContinuousClock.now
        await db.cancelRunningQuery()
        await #expect(throws: DBKonnError.self) { try await task.value }
        #expect(ContinuousClock.now - started < .seconds(10))
        try await db.testConnection()
        await db.close()
    }
}

@Suite("SQL Server plan requests")
struct MSSQLShowplanMarkerTests {
    @Test func markerMatchesTheUIModel() {
        #expect(MSSQLDriver.showplanMarker == ExplainRequest.showplanMarker)
    }
}

@Suite(
    "SQL Server showplan", .serialized,
    .enabled(if: MSSQLTestConfig.config != nil, "set TEST_MSSQL_HOST / TEST_MSSQL_USER to enable"))
struct MSSQLShowplanIntegrationTests {
    @Test("returns a parseable plan and leaves the session in normal mode")
    func plan() async throws {
        let db = try await MSSQLTestConfig.connect()
        let request = try ExplainRequest.build(
            engine: .mssql, statement: "SELECT name FROM sys.objects WHERE object_id = 1", analyze: false)
        let raw = try await db.execute(sql: request.sql)
        let plan = try PlanParser.parse(raw, format: request.format, analyzed: false)
        #expect(plan.nodeCount >= 1)
        // Plan-only mode is off: the statement really runs afterwards.
        let after = try await db.execute(sql: "SELECT 41 + 1 AS answer")
        #expect(after.rows.first?.first == .integer(42))
        // A failing statement still switches it off.
        _ = try? await db.execute(sql: ExplainRequest.showplanMarker + "SELECT * FROM no_such_table_xyz")
        let again = try await db.execute(sql: "SELECT 7 AS n")
        #expect(again.rows.first?.first == .integer(7))
        await db.close()
    }
}
