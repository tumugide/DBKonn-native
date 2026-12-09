import DBKonnCore
import Foundation
import Testing

@testable import DBKonnDrivers

// The row cap is applied by the driver while reading, and a statement that
// outlives its deadline is cancelled at the server. SQLite proves both
// without a server; the Postgres/MySQL/MSSQL paths are covered by the
// env-gated integration suites and by the unit checks here.

private func memory() throws -> SQLiteDriver {
    try SQLiteDriver(path: ":memory:")
}

private struct Timeout: Error {}

/// A query that runs for many seconds unless interrupted.
private let endless = """
    WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 2000000000)
    SELECT count(*) FROM c
    """

@Suite("Row cap and cancellation")
struct RowCapAndCancelTests {
    private func seeded(_ count: Int) async throws -> SQLiteDriver {
        let db = try memory()
        _ = try await db.execute(sql: "CREATE TABLE n (v INTEGER)")
        _ = try await db.execute(sql: """
            WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < \(count))
            INSERT INTO n SELECT x FROM c
            """)
        return db
    }

    @Test("stops reading at the cap and flags the result")
    func capsAtDriver() async throws {
        let db = try await seeded(100)
        let result = try await db.execute(sql: "SELECT v FROM n ORDER BY v", binds: [], maxRows: 10)
        #expect(result.rows.count == 10 && result.rowCount == 10)
        #expect(result.truncated)
        #expect(result.rows.last?.first == .integer(10))
        // The connection is still usable afterwards.
        #expect(try await db.execute(sql: "SELECT count(*) FROM n").rows[0][0] == .integer(100))
    }

    @Test("a result exactly at the cap is not truncated")
    func exactlyCap() async throws {
        let db = try await seeded(10)
        let result = try await db.execute(sql: "SELECT v FROM n", binds: [], maxRows: 10)
        #expect(result.rows.count == 10 && !result.truncated)
    }

    @Test("no cap, or a zero cap, reads everything")
    func uncapped() async throws {
        let db = try await seeded(50)
        #expect(try await db.execute(sql: "SELECT v FROM n", binds: [], maxRows: nil).rows.count == 50)
        let zero = try await db.execute(sql: "SELECT v FROM n", binds: [], maxRows: 0)
        #expect(zero.rows.count == 50 && !zero.truncated)
    }

    @Test("a capped scan does not run to the end")
    func cappedScanIsShort() async throws {
        let db = try memory()
        let start = ContinuousClock.now
        let result = try await db.execute(
            sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT x FROM c",
            binds: [], maxRows: 5)
        #expect(result.truncated && result.rows.count == 5)
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test("capping forwards through ResilientConnection")
    func resilientForwards() async throws {
        let inner = try await seeded(30)
        let resilient = ResilientConnection(engine: .sqlite, connection: inner) { try memory() }
        let result = try await resilient.execute(sql: "SELECT v FROM n", binds: [], maxRows: 7)
        #expect(result.rows.count == 7 && result.truncated)
    }

    @Test("the default implementation trims after the fact")
    func protocolDefault() async throws {
        let db = try await seeded(20)
        let viaDefault = try await DefaultOnly(db).execute(sql: "SELECT v FROM n", binds: [], maxRows: 3)
        #expect(viaDefault.rows.count == 3 && viaDefault.rowCount == 3 && viaDefault.truncated)
    }

    @Test("a deadline interrupts SQLite and frees the connection")
    func deadlineInterrupts() async throws {
        let db = try memory()
        let start = ContinuousClock.now
        do {
            _ = try await Deadline.run(.milliseconds(150), onTimeout: Timeout()) {
                try await db.execute(sql: endless)
            }
            Issue.record("expected the deadline to fire")
        } catch is Timeout {}
        // The actor is serial: this only returns promptly if the interrupt
        // really stopped the long statement.
        #expect(try await db.execute(sql: "SELECT 1").rows[0][0] == .integer(1))
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test("cancelRunningQuery interrupts a running statement")
    func explicitCancel() async throws {
        let db = try memory()
        let running = Task { try await db.execute(sql: endless) }
        try await Task.sleep(for: .milliseconds(150))
        await db.cancelRunningQuery()
        do {
            _ = try await running.value
            Issue.record("expected a cancellation error")
        } catch let error as DBKonnError {
            #expect("\(error)".contains("cancel"))
        }
        #expect(try await db.execute(sql: "SELECT 1").rows.count == 1)
    }

    @Test("MSSQL streams only plain SELECTs")
    func mssqlStreamsPlainSelect() {
        #expect(MSSQLDriver.isPlainSelect("  -- c\nSELECT * FROM t"))
        #expect(!MSSQLDriver.isPlainSelect("SELECT * INTO copy FROM t"))
        #expect(!MSSQLDriver.isPlainSelect("EXEC sp_who"))
        #expect(!MSSQLDriver.isPlainSelect("WITH c AS (SELECT 1) DELETE FROM t"))
    }
}

/// A connection that implements only the required `execute`, so the protocol's
/// default `maxRows` implementation is what runs.
private actor DefaultOnly: DatabaseConnection {
    nonisolated var engine: DbEngine { inner.engine }
    private let inner: SQLiteDriver
    init(_ inner: SQLiteDriver) { self.inner = inner }
    func testConnection() async throws { try await inner.testConnection() }
    func listDatabases() async throws -> [String] { try await inner.listDatabases() }
    func createDatabase(_ name: String) async throws { try await inner.createDatabase(name) }
    func listSchemas() async throws -> [SchemaInfo] { try await inner.listSchemas() }
    func listTables(schema: String?) async throws -> [TableInfo] { try await inner.listTables(schema: schema) }
    func describeTable(schema: String?, table: String) async throws -> TableDetails {
        try await inner.describeTable(schema: schema, table: table)
    }
    func listForeignKeys(schema: String?, table: String) async throws -> [ForeignKeyInfo] {
        try await inner.listForeignKeys(schema: schema, table: table)
    }
    func execute(sql: String, binds: [RowValue]) async throws -> QueryResult {
        try await inner.execute(sql: sql, binds: binds)
    }
    func objectDDL(schema: String?, name: String, kind: ObjectKind) async throws -> String {
        try await inner.objectDDL(schema: schema, name: name, kind: kind)
    }
    func beginTransaction() async throws {}
    func commitTransaction() async throws {}
    func rollbackTransaction() async throws {}
    var isInTransaction: Bool { false }
    nonisolated func cancelRunningQuery() async {}
    func close() async {}
}
