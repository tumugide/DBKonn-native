import DBKonnCore
import Foundation
import Testing

@testable import DBKonnDrivers

// The Rust app had no MySQL integration suite; these mirror the Postgres
// ports. Opt-in: set TEST_MYSQL_HOST or TEST_MYSQL_USER
// (`docker compose up -d mysql`, `source scripts/integration-env.sh`).

enum MySQLTestConfig {
    static let config: ConnectionConfig? = {
        let env = ProcessInfo.processInfo.environment
        guard env["TEST_MYSQL_HOST"] != nil || env["TEST_MYSQL_USER"] != nil else { return nil }
        return ConnectionConfig(
            id: "test-mysql", name: "Test MySQL", engine: .mysql,
            host: env["TEST_MYSQL_HOST"] ?? "localhost",
            port: env["TEST_MYSQL_PORT"].flatMap(UInt16.init) ?? 3306,
            username: env["TEST_MYSQL_USER"] ?? "root",
            password: env["TEST_MYSQL_PASS"],
            database: env["TEST_MYSQL_DB"] ?? "mysql",
            sslMode: .prefer)
    }()

    static func connect() async throws -> MySQLDriver {
        try await MySQLDriver(config: config!)
    }
}

@Suite(
    "MySQL driver", .serialized,
    .enabled(if: MySQLTestConfig.config != nil, "set TEST_MYSQL_HOST / TEST_MYSQL_USER to enable"))
struct MySQLIntegrationTests {
    @Test("connects, pings, and lists databases as schemas")
    func connect() async throws {
        let db = try await MySQLTestConfig.connect()
        try await db.testConnection()
        let schemas = try await db.listSchemas().map(\.name)
        #expect(schemas.contains("information_schema"))
        #expect(try await db.listDatabases() == schemas)
        await db.close()
    }

    @Test("decodes MySQL types in both the text and binary protocols")
    func types() async throws {
        let db = try await MySQLTestConfig.connect()
        _ = try await db.execute(sql: "DROP TABLE IF EXISTS dbkonn_types")
        _ = try await db.execute(sql: """
            CREATE TABLE dbkonn_types (
                id INT PRIMARY KEY, flag TINYINT(1), small SMALLINT UNSIGNED, big BIGINT UNSIGNED,
                price DECIMAL(12,4), ratio DOUBLE, f FLOAT, d DATE, dt DATETIME(3), t TIME,
                status ENUM('on','off'), doc JSON, bin VARBINARY(4), body TEXT, b BIT(8)
            )
            """)
        _ = try await db.execute(sql: """
            INSERT INTO dbkonn_types VALUES (1, 1, 65535, 18446744073709551615, 12345.6789, 0.5, 1.5,
                '2024-02-29', '2024-02-29 13:45:01.250', '-838:59:59', 'off', '{"b":2,"a":[1]}',
                X'DEADBEEF', 'héllo', b'10100101')
            """)
        let expected: [RowValue] = [
            .integer(1), .bool(true), .integer(65535), .text("18446744073709551615"), .text("12345.6789"),
            .float(0.5), .float(1.5), .text("2024-02-29"), .text("2024-02-29 13:45:01.250"),
            .text("-838:59:59"), .text("off"), .json(.object(["a": .array([.integer(1)]), "b": .integer(2)])),
            .binary(Data([0xDE, 0xAD, 0xBE, 0xEF])), .text("héllo"), .integer(0xA5),
        ]
        // No binds: text protocol.
        let text = try await db.execute(sql: "SELECT * FROM dbkonn_types")
        #expect(text.rows.first == expected)
        // A bind: binary protocol, same values.
        let binary = try await db.execute(sql: "SELECT * FROM dbkonn_types WHERE id = ?", binds: [.integer(1)])
        #expect(binary.rows.first == expected)
        #expect(binary.columns.map(\.dataType).prefix(3) == ["int", "tinyint(1)", "smallint"])
        _ = try await db.execute(sql: "DROP TABLE dbkonn_types")
        await db.close()
    }

    @Test("empty results keep their columns; writes report affected rows")
    func affectedRows() async throws {
        let db = try await MySQLTestConfig.connect()
        _ = try await db.execute(sql: "DROP TABLE IF EXISTS dbkonn_rows")
        _ = try await db.execute(sql: "CREATE TABLE dbkonn_rows (id INT PRIMARY KEY, name VARCHAR(20))")
        let empty = try await db.execute(sql: "SELECT id, name FROM dbkonn_rows WHERE id = ?", binds: [.integer(9)])
        #expect(empty.columns.map(\.name) == ["id", "name"])
        #expect(empty.rows.isEmpty)

        let insert = try await db.execute(
            sql: "INSERT INTO dbkonn_rows VALUES (?, ?), (?, ?)",
            binds: [.integer(1), .text("a"), .integer(2), .null])
        #expect(insert.affectedRows == 2)
        // UPDATE's OK packet carries a "Rows matched" info string.
        let update = try await db.execute(sql: "UPDATE dbkonn_rows SET name = ? WHERE id = ?", binds: [.text("z"), .integer(1)])
        #expect(update.affectedRows == 1)
        let none = try await db.execute(sql: "UPDATE dbkonn_rows SET name = 'q' WHERE id = 99")
        #expect(none.affectedRows == 0)

        await #expect(throws: DBKonnError.self) {
            try await db.execute(sql: "INSERT INTO dbkonn_rows VALUES (1, 'dup')")
        }
        // The connection is still in sync after an error.
        #expect(try await db.execute(sql: "SELECT COUNT(*) FROM dbkonn_rows").rows.first?.first == .integer(2))
        _ = try await db.execute(sql: "DROP TABLE dbkonn_rows")
        await db.close()
    }

    @Test("pages, counts, filters, and describes")
    func browse() async throws {
        let db = try await MySQLTestConfig.connect()
        _ = try await db.execute(sql: "DROP TABLE IF EXISTS dbkonn_child")
        _ = try await db.execute(sql: "DROP TABLE IF EXISTS dbkonn_parent")
        _ = try await db.execute(sql: "CREATE TABLE dbkonn_parent (id INT PRIMARY KEY, label ENUM('x','y'))")
        _ = try await db.execute(sql: """
            CREATE TABLE dbkonn_child (id INT PRIMARY KEY, parent_id INT, UNIQUE KEY uq_parent (parent_id, id),
                CONSTRAINT fk_parent FOREIGN KEY (parent_id) REFERENCES dbkonn_parent (id))
            """)
        _ = try await db.execute(sql: "INSERT INTO dbkonn_parent VALUES (1,'x'),(2,'y'),(3,'x')")

        let page = try await db.fetchRows(schema: nil, table: "dbkonn_parent", page: PageRequest(limit: 2, offset: 0, orderBy: "id"))
        #expect(page.rows.map { $0[0] } == [.integer(1), .integer(2)])
        let filtered = try await db.countRows(schema: nil, table: "dbkonn_parent", filter: RowFilter("`label` = ?", binds: [.text("x")]))
        #expect(filtered == 2)

        let details = try await db.describeTable(schema: nil, table: "dbkonn_parent")
        #expect(details.columns[1].enumValues == ["x", "y"])
        #expect(details.columns[0].isPrimaryKey)
        let childIndexes = try await db.describeTable(schema: nil, table: "dbkonn_child").indexes
        #expect(childIndexes.first { $0.name == "uq_parent" }?.columns == ["parent_id", "id"])

        let keys = try await db.listForeignKeys(schema: nil, table: "dbkonn_parent")
        #expect(keys.map(\.name) == ["fk_parent"])
        #expect(keys.first?.localTable == "dbkonn_child")

        let tables = try await db.listTables(schema: nil).map(\.name)
        #expect(tables.contains("dbkonn_parent"))
        let ddl = try await db.objectDDL(schema: nil, name: "dbkonn_parent", kind: .table)
        #expect(ddl.hasPrefix("CREATE TABLE"))

        _ = try await db.execute(sql: "DROP TABLE dbkonn_child")
        _ = try await db.execute(sql: "DROP TABLE dbkonn_parent")
        await db.close()
    }

    @Test("tracks transactions from the server status, including editor BEGIN/COMMIT")
    func transactions() async throws {
        let db = try await MySQLTestConfig.connect()
        try await db.beginTransaction()
        #expect(await db.isInTransaction)
        try await db.rollbackTransaction()
        #expect(await !db.isInTransaction)
        _ = try await db.execute(sql: "BEGIN")
        #expect(await db.isInTransaction)
        _ = try await db.execute(sql: "COMMIT")
        #expect(await !db.isInTransaction)
        await db.close()
    }

    @Test("cancelling a running query stops it on the server")
    func cancel() async throws {
        let db = try await MySQLTestConfig.connect()
        let task = Task { try await db.execute(sql: "SELECT SLEEP(30)") }
        try await Task.sleep(for: .milliseconds(500))
        await db.cancelRunningQuery()
        // KILL QUERY makes SLEEP return 1 early rather than raise.
        let started = ContinuousClock.now
        _ = try? await task.value
        #expect(ContinuousClock.now - started < .seconds(10))
        try await db.testConnection()
        await db.close()
    }
}
