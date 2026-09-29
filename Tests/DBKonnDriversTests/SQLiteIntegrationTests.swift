import DBKonnCore
import Foundation
import Testing

@testable import DBKonnDrivers

// Ports of the 14 `core/tests/sqlite_integration.rs` tests, against an
// in-memory database — no external setup. Each names its Rust original.

private func memory() throws -> SQLiteDriver {
    try SQLiteDriver(config: ConnectionConfig(id: "test-sqlite", engine: .sqlite, filePath: ":memory:"))
}

@Suite("SQLite driver")
struct SQLiteIntegrationTests {
    @Test("connects and pings")  // test_sqlite_connect_and_ping
    func connectAndPing() async throws {
        try await memory().testConnection()
    }

    @Test("runs a basic query")  // test_sqlite_basic_query
    func basicQuery() async throws {
        let db = try memory()
        _ = try await db.execute(sql: """
            CREATE TABLE users (
                id      INTEGER PRIMARY KEY,
                name    TEXT    NOT NULL,
                score   REAL,
                active  INTEGER DEFAULT 1
            )
            """)
        _ = try await db.execute(sql: "INSERT INTO users VALUES (1,'Alice',9.5,1),(2,'Bob',7.3,0)")

        let result = try await db.execute(sql: "SELECT * FROM users ORDER BY id")
        #expect(result.error == nil)
        #expect(result.columns.count == 4)
        #expect(result.rowCount == 2)
        #expect(result.executionTimeMs < 5_000)
        #expect(result.rows[0][0] == .integer(1))
        #expect(result.rows[0][1] == .text("Alice"))
        #expect(result.rows[0][2] == .float(9.5))
        #expect(result.rows[0][3] == .integer(1))
        #expect(result.rows[1][3] == .integer(0))
    }

    @Test("distinguishes NULL from text")  // test_sqlite_null_handling
    func nullHandling() async throws {
        let db = try memory()
        _ = try await db.execute(sql: "CREATE TABLE nullable_test (id INTEGER, val TEXT)")
        _ = try await db.execute(sql: "INSERT INTO nullable_test VALUES (1, NULL), (2, 'present')")
        let result = try await db.execute(sql: "SELECT * FROM nullable_test ORDER BY id")
        #expect(result.rowCount == 2)
        #expect(result.rows[0][1] == .null)
        #expect(result.rows[1][1] == .text("present"))
    }

    @Test("returns blobs as bytes")  // test_sqlite_blob_handling
    func blobHandling() async throws {
        // The Rust driver returned a pre-truncated "0x…" string; the native
        // value is the real bytes, and the hex preview is a view concern.
        let db = try memory()
        _ = try await db.execute(sql: "CREATE TABLE blob_test (id INTEGER, data BLOB)")
        _ = try await db.execute(sql: "INSERT INTO blob_test VALUES (1, X'deadbeef0102030405')")
        let result = try await db.execute(sql: "SELECT * FROM blob_test")
        #expect(result.rows[0][1] == .binary(Data([0xDE, 0xAD, 0xBE, 0xEF, 1, 2, 3, 4, 5])))
        #expect(result.rows[0][1].displayText == "deadbeef0102030405")
    }

    @Test("lists tables and views")  // test_sqlite_list_tables
    func listTables() async throws {
        let db = try memory()
        _ = try await db.execute(sql: "CREATE TABLE alpha (id INTEGER)")
        _ = try await db.execute(sql: "CREATE TABLE beta  (id INTEGER)")
        _ = try await db.execute(sql: "CREATE VIEW gamma AS SELECT id FROM alpha")
        let tables = try await db.listTables(schema: nil)
        #expect(tables.map(\.name) == ["alpha", "beta", "gamma"])
        #expect(tables.map(\.kind) == [.table, .table, .view])
    }

    @Test("describes a table")  // test_sqlite_describe_table
    func describeTable() async throws {
        let db = try memory()
        _ = try await db.execute(sql: """
            CREATE TABLE described (
                id    INTEGER PRIMARY KEY,
                name  TEXT    NOT NULL,
                score REAL    DEFAULT 0.0,
                data  BLOB
            )
            """)
        let columns = try await db.describeTable(schema: nil, table: "described").columns
        #expect(columns.map(\.name) == ["id", "name", "score", "data"])
        #expect(columns[0].isPrimaryKey)
        #expect(!columns[1].nullable)
        #expect(columns[2].defaultValue == "0.0")
    }

    @Test("paginates with LIMIT/OFFSET and counts")  // test_sqlite_pagination
    func pagination() async throws {
        let db = try memory()
        _ = try await db.execute(sql: "CREATE TABLE pager (id INTEGER PRIMARY KEY)")
        for i in 1...10 {
            _ = try await db.execute(sql: "INSERT INTO pager VALUES (?)", binds: [.integer(Int64(i))])
        }
        let p1 = try await db.fetchRows(
            schema: nil, table: "pager", page: PageRequest(limit: 3, offset: 0, orderBy: "id"))
        #expect(p1.rowCount == 3)
        #expect(p1.rows[0][0] == .integer(1))

        let p2 = try await db.fetchRows(
            schema: nil, table: "pager", page: PageRequest(limit: 3, offset: 3, orderBy: "id"))
        #expect(p2.rowCount == 3)
        #expect(p2.rows[0][0] == .integer(4))

        #expect(try await db.countRows(schema: nil, table: "pager") == 10)
    }

    @Test("filters with a WHERE fragment")  // test_sqlite_filter_where_clause
    func filterWhereClause() async throws {
        let db = try memory()
        _ = try await db.execute(sql: "CREATE TABLE items (id INTEGER, cat TEXT, val REAL)")
        _ = try await db.execute(sql: "INSERT INTO items VALUES (1,'A',10.0),(2,'B',20.0),(3,'A',30.0)")

        let filtered = try await db.fetchRows(
            schema: nil, table: "items", page: .default, filter: RowFilter("cat = 'A'"))
        #expect(filtered.rowCount == 2)
        #expect(try await db.countRows(schema: nil, table: "items", filter: RowFilter("cat = 'B'")) == 1)

        // The same filter with a bound value — the native filter bar's form.
        let bound = try await db.countRows(
            schema: nil, table: "items", filter: RowFilter("\"cat\" = ?", binds: [.text("A")]))
        #expect(bound == 2)
    }

    @Test("sorts descending")  // test_sqlite_descending_sort
    func descendingSort() async throws {
        let db = try memory()
        _ = try await db.execute(sql: "CREATE TABLE sorted (n INTEGER)")
        _ = try await db.execute(sql: "INSERT INTO sorted VALUES (3),(1),(4),(1),(5)")
        let result = try await db.fetchRows(
            schema: nil, table: "sorted", page: PageRequest(orderBy: "n", orderDesc: true))
        #expect(result.rows[0][0] == .integer(5))
    }

    @Test("reports affected rows")  // test_sqlite_affected_rows
    func affectedRows() async throws {
        let db = try memory()
        _ = try await db.execute(sql: "CREATE TABLE affected (id INTEGER)")
        _ = try await db.execute(sql: "INSERT INTO affected VALUES (1),(2),(3)")
        let result = try await db.execute(sql: "DELETE FROM affected WHERE id > 1")
        #expect(result.error == nil)
        #expect(result.affectedRows == 2)

        // DDL reports 0, not the previous statement's count — the stale-count
        // trap of `sqlite3_changes`.
        #expect(try await db.execute(sql: "CREATE TABLE other (x)").affectedRows == 0)
    }

    @Test("validates SQLite SQL")  // test_sql_validator_sqlite
    func validatorSQLite() {
        func valid(_ sql: String) -> Bool {
            if case .success = SQLValidator.validateSQL(sql, engine: .sqlite) { return true }
            return false
        }
        #expect(valid("SELECT * FROM users WHERE id = 1"))
        #expect(valid("INSERT INTO t (a,b) VALUES (1,'x')"))
        #expect(valid("UPDATE t SET a = 2 WHERE b = 'x'"))
        #expect(!valid("SELECT * FRM users"), "FRM should be invalid")
        #expect(!valid("SELCT 1"), "SELCT should be invalid")
    }

    @Test("validates Postgres-specific syntax")  // test_sql_validator_postgres_dialect
    func validatorPostgresDialect() {
        func valid(_ sql: String) -> Bool {
            if case .success = SQLValidator.validateSQL(sql, engine: .postgres) { return true }
            return false
        }
        #expect(valid("SELECT id::text FROM t"))
        #expect(valid("SELECT * FROM t LIMIT 10 OFFSET 5"))
    }

    @Test("lists foreign keys in both directions")  // test_sqlite_foreign_keys_bidirectional
    func foreignKeysBidirectional() async throws {
        let db = try memory()
        _ = try await db.execute(sql: """
            CREATE TABLE kf_parent (id INTEGER PRIMARY KEY, code TEXT UNIQUE, name TEXT);
            CREATE TABLE kf_child (
                id          INTEGER PRIMARY KEY,
                parent_id   INTEGER NOT NULL REFERENCES kf_parent(id),
                parent_code TEXT REFERENCES kf_parent(code)
            );
            """)

        let childKeys = try await db.listForeignKeys(schema: nil, table: "kf_child")
        #expect(childKeys.count == 2)
        #expect(childKeys.allSatisfy { $0.localTable == "kf_child" && $0.foreignTable == "kf_parent" })
        let byLocal = Dictionary(uniqueKeysWithValues: childKeys.map { ($0.localColumns[0], $0) })
        #expect(byLocal["parent_id"]?.foreignColumns == ["id"])
        #expect(byLocal["parent_code"]?.foreignColumns == ["code"])

        let parentKeys = try await db.listForeignKeys(schema: nil, table: "kf_parent")
        #expect(parentKeys.count == 2)
        #expect(parentKeys.allSatisfy { $0.localTable == "kf_child" && $0.foreignTable == "kf_parent" })
    }

    @Test("pages with a keyset cursor")  // test_sqlite_keyset_pagination
    func keysetPagination() async throws {
        let db = try memory()
        _ = try await db.execute(sql: "CREATE TABLE ks_tbl (id INTEGER PRIMARY KEY)")
        _ = try await db.execute(sql: """
            INSERT INTO ks_tbl (id)
            WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 25)
            SELECT x FROM cnt
            """)
        func page(_ desc: Bool, _ keyset: Keyset? = nil) async throws -> QueryResult {
            try await db.fetchRows(
                schema: nil, table: "ks_tbl",
                page: PageRequest(limit: 10, orderBy: "id", orderDesc: desc, keyset: keyset))
        }
        #expect(try await page(false).rows[0][0] == .integer(1))
        #expect(
            try await page(false, Keyset(column: "id", value: .integer(10), ascending: true)).rows[0][0]
                == .integer(11))
        #expect(try await page(true).rows[0][0] == .integer(25))
        #expect(
            try await page(true, Keyset(column: "id", value: .integer(16), ascending: false)).rows[0][0]
                == .integer(15))
    }
}

// No Rust counterparts: behaviour the native driver adds or fixes.
@Suite("SQLite driver additions")
struct SQLiteDriverAdditionTests {
    @Test("a count inside a transaction sees the transaction")
    func countRespectsTransaction() async throws {
        // Rust's count_rows bypassed the transaction on 3 of 4 engines.
        let db = try memory()
        _ = try await db.execute(sql: "CREATE TABLE t (x)")
        try await db.beginTransaction()
        #expect(await db.isInTransaction)
        _ = try await db.execute(sql: "INSERT INTO t VALUES (1)")
        #expect(try await db.countRows(schema: nil, table: "t") == 1)
        try await db.rollbackTransaction()
        #expect(try await db.countRows(schema: nil, table: "t") == 0)
        await #expect(throws: DBKonnError.self) { try await db.commitTransaction() }
    }

    @Test("empty results still carry column metadata")
    func emptyResultColumns() async throws {
        let db = try memory()
        _ = try await db.execute(sql: "CREATE TABLE t (a INTEGER, b TEXT)")
        let result = try await db.execute(sql: "SELECT * FROM t")
        #expect(result.columns.map(\.name) == ["a", "b"])
        #expect(result.columns.map(\.dataType) == ["INTEGER", "TEXT"])
    }

    @Test("binds every value type")
    func bindsValues() async throws {
        let db = try memory()
        let result = try await db.execute(
            sql: "SELECT ?, ?, ?, ?, ?, ?",
            binds: [.null, .bool(true), .integer(.max), .float(1.5), .text("it's"), .binary(Data([1, 2]))])
        #expect(result.rows[0] == [.null, .integer(1), .integer(.max), .float(1.5), .text("it's"), .binary(Data([1, 2]))])
        // A wrong number of binds is refused rather than silently NULL-filled.
        await #expect(throws: DBKonnError.self) {
            try await db.execute(sql: "SELECT ?, ?", binds: [.integer(1)])
        }
    }

    @Test("a missing file is an error, not a new empty database")
    func missingFile() {
        #expect(throws: DBKonnError.self) {
            try SQLiteDriver(path: "/nonexistent-dir/\(UUID().uuidString).sqlite")
        }
    }

    @Test("cancelling a running query interrupts it")
    func cancellation() async throws {
        let db = try memory()
        let task = Task {
            // A recursive CTE that would run for a very long time.
            try await db.execute(sql: """
                WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r)
                SELECT count(*) FROM r
                """)
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        // The connection is still usable afterwards.
        try await db.testConnection()
    }

    @Test("runs a script and returns the last result set")
    func scripts() async throws {
        let db = try memory()
        let result = try await db.execute(sql: """
            CREATE TABLE s (x); INSERT INTO s VALUES (1), (2); SELECT count(*) AS n FROM s;
            """)
        #expect(result.columns.map(\.name) == ["n"])
        #expect(result.rows == [[.integer(2)]])
        await #expect(throws: DBKonnError.self) {
            try await db.execute(sql: "SELECT ?; SELECT 2", binds: [.integer(1)])
        }
    }

    @Test("the registry replaces and closes connections")
    func registry() async throws {
        let registry = ConnectionRegistry { config in try SQLiteDriver(config: config) }
        let config = ConnectionConfig(id: "a", engine: .sqlite)
        let first = try await registry.connect(config)
        let second = try await registry.connect(config)
        #expect(first !== second)
        // The replaced connection was closed.
        await #expect(throws: DBKonnError.self) { try await first.testConnection() }
        try await registry.connection("a").testConnection()
        #expect(await registry.connectedIDs == ["a"])
        await registry.disconnect("a")
        await #expect(throws: DBKonnError.self) { try await registry.connection("a") }
    }
}
