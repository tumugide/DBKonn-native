import DBKonnCore
import Foundation
import Testing

@testable import DBKonnDrivers

// Ports of the 9 `core/tests/pg_integration.rs` tests, plus native additions.
//
// Opt-in, like the Rust suite: they run only when TEST_PG_HOST or
// TEST_PG_USER is set. `docker compose up -d postgres` and
// `source scripts/integration-env.sh` provide both.

enum PostgresTestConfig {
    static let config: ConnectionConfig? = {
        let env = ProcessInfo.processInfo.environment
        guard env["TEST_PG_HOST"] != nil || env["TEST_PG_USER"] != nil else { return nil }
        return ConnectionConfig(
            id: "test-pg", name: "Test Postgres", engine: .postgres,
            host: env["TEST_PG_HOST"] ?? "localhost",
            port: env["TEST_PG_PORT"].flatMap(UInt16.init) ?? 5432,
            username: env["TEST_PG_USER"] ?? "postgres",
            password: env["TEST_PG_PASS"],
            database: env["TEST_PG_DB"] ?? "postgres",
            sslMode: .prefer)
    }()

    static func connect() async throws -> PostgresDriver {
        try await PostgresDriver(config: config!)
    }
}

private func ints(_ result: QueryResult, column: Int = 0) -> [Int64] {
    result.rows.compactMap { $0[column].integerValue }
}

@Suite(
    "Postgres driver", .serialized,
    .enabled(if: PostgresTestConfig.config != nil, "set TEST_PG_HOST / TEST_PG_USER to enable"))
struct PostgresIntegrationTests {
    @Test("connects and pings")  // test_pg_connect
    func connect() async throws {
        let db = try await PostgresTestConfig.connect()
        try await db.testConnection()
        await db.close()
    }

    @Test("lists schemas")  // test_pg_list_schemas
    func listSchemas() async throws {
        let db = try await PostgresTestConfig.connect()
        #expect(try await db.listSchemas().contains { $0.name == "public" })
        await db.close()
    }

    @Test("lists databases")  // test_pg_list_databases
    func listDatabases() async throws {
        let db = try await PostgresTestConfig.connect()
        #expect(try await !db.listDatabases().isEmpty)
        await db.close()
    }

    @Test("decodes the common Postgres types")  // test_pg_comprehensive_types
    func comprehensiveTypes() async throws {
        let db = try await PostgresTestConfig.connect()
        _ = try? await db.execute(sql: "DROP TABLE IF EXISTS dbkonn_type_test")
        _ = try? await db.execute(sql: "DROP TYPE IF EXISTS dbkonn_status")
        _ = try await db.execute(sql: "CREATE TYPE dbkonn_status AS ENUM ('active', 'inactive', 'pending')")
        _ = try await db.execute(sql: """
            CREATE TABLE dbkonn_type_test (
                id          UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
                name        TEXT        NOT NULL,
                code        VARCHAR(10),
                score       NUMERIC(10,4),
                active      BOOLEAN,
                int_val     INTEGER,
                big_val     BIGINT,
                real_val    REAL,
                dbl_val     DOUBLE PRECISION,
                created_at  TIMESTAMPTZ DEFAULT NOW(),
                updated_at  TIMESTAMP   DEFAULT NOW(),
                birth_date  DATE        DEFAULT CURRENT_DATE,
                tags        TEXT[],
                meta        JSONB,
                status      dbkonn_status,
                raw_bytes   BYTEA
            )
            """)
        _ = try await db.execute(sql: """
            INSERT INTO dbkonn_type_test
                (name, code, score, active, int_val, big_val, real_val, dbl_val,
                 tags, meta, status, raw_bytes)
            VALUES ('Test Row', 'ABC', 123.4567, true, 42, 9999999999, 3.14, 2.718281828,
                    ARRAY['alpha','beta','gamma'], '{"key":"val","n":1}', 'active', '\\xDEADBEEF')
            """)

        let result = try await db.execute(sql: "SELECT * FROM dbkonn_type_test")
        #expect(result.rowCount == 1)
        let row = result.rows[0]
        func get(_ name: String) -> RowValue {
            row[result.columns.firstIndex { $0.name == name }!]
        }

        #expect(get("id").textValue?.count == 36)
        #expect(get("name") == .text("Test Row"))
        #expect(get("score") == .text("123.4567"))  // exact, not a Double
        #expect(get("active") == .bool(true))
        #expect(get("int_val") == .integer(42))
        #expect(get("big_val") == .integer(9_999_999_999))
        #expect(get("dbl_val") == .float(2.718281828))
        #expect(get("created_at").textValue?.hasSuffix("+00:00") == true)
        #expect(get("updated_at").textValue?.count == 26)  // YYYY-MM-DD HH:MM:SS.ffffff
        #expect(get("tags") == .json(.array([.string("alpha"), .string("beta"), .string("gamma")])))
        #expect(get("meta") == .json(.object(["key": .string("val"), "n": .integer(1)])))
        #expect(get("status") == .text("active"))
        #expect(get("raw_bytes") == .binary(Data([0xDE, 0xAD, 0xBE, 0xEF])))

        // Column types are readable names, including the user-defined enum.
        let types = Dictionary(uniqueKeysWithValues: result.columns.map { ($0.name, $0.dataType) })
        #expect(types["int_val"] == "integer")
        #expect(types["status"] == "dbkonn_status")

        _ = try await db.execute(sql: "DROP TABLE dbkonn_type_test")
        _ = try await db.execute(sql: "DROP TYPE dbkonn_status")
        await db.close()
    }

    @Test("paginates and counts")  // test_pg_pagination
    func pagination() async throws {
        let db = try await PostgresTestConfig.connect()
        _ = try? await db.execute(sql: "DROP TABLE IF EXISTS dbkonn_page_test")
        _ = try await db.execute(sql: "CREATE TABLE dbkonn_page_test (id SERIAL PRIMARY KEY, val TEXT)")
        _ = try await db.execute(sql: """
            INSERT INTO dbkonn_page_test (val) SELECT 'item_' || gs FROM generate_series(1, 20) gs
            """)
        let page = try await db.fetchRows(
            schema: "public", table: "dbkonn_page_test", page: PageRequest(limit: 5, orderBy: "id"))
        #expect(page.rowCount == 5)
        #expect(try await db.countRows(schema: "public", table: "dbkonn_page_test") == 20)
        _ = try await db.execute(sql: "DROP TABLE dbkonn_page_test")
        await db.close()
    }

    @Test("filters with a WHERE fragment")  // test_pg_filter
    func filter() async throws {
        let db = try await PostgresTestConfig.connect()
        _ = try? await db.execute(sql: "DROP TABLE IF EXISTS dbkonn_filter_test")
        _ = try await db.execute(sql: "CREATE TABLE dbkonn_filter_test (id SERIAL, cat TEXT, val INT)")
        _ = try await db.execute(sql: "INSERT INTO dbkonn_filter_test (cat, val) VALUES ('A',10),('B',20),('A',30)")
        let filtered = try await db.fetchRows(
            schema: "public", table: "dbkonn_filter_test", page: .default, filter: RowFilter("cat = 'A'"))
        #expect(filtered.rowCount == 2)
        #expect(
            try await db.countRows(schema: "public", table: "dbkonn_filter_test", filter: RowFilter("cat = 'B'")) == 1)
        // Bound form: an untyped text bind compared with an integer column.
        #expect(
            try await db.countRows(
                schema: "public", table: "dbkonn_filter_test",
                filter: RowFilter("\"val\" >= $1", binds: [.text("20")])) == 2)
        _ = try await db.execute(sql: "DROP TABLE dbkonn_filter_test")
        await db.close()
    }

    @Test("describes a table")  // test_pg_describe_table
    func describeTable() async throws {
        let db = try await PostgresTestConfig.connect()
        _ = try? await db.execute(sql: "DROP TABLE IF EXISTS dbkonn_desc_test")
        _ = try await db.execute(sql: """
            CREATE TABLE dbkonn_desc_test (
                id   SERIAL PRIMARY KEY,
                name VARCHAR(40) NOT NULL,
                val  NUMERIC(10,2) DEFAULT 0
            )
            """)
        let details = try await db.describeTable(schema: "public", table: "dbkonn_desc_test")
        #expect(details.columns.contains { $0.name == "id" && $0.isPrimaryKey })
        #expect(details.columns.contains { $0.name == "name" && !$0.nullable })
        #expect(!details.indexes.isEmpty)
        #expect(details.indexes.contains { $0.isPrimary && $0.columns == ["id"] })
        // The Rust driver always returned nil here (wrong integer width).
        #expect(details.columns.first { $0.name == "name" }?.maxLength == 40)
        _ = try await db.execute(sql: "DROP TABLE dbkonn_desc_test")
        await db.close()
    }

    @Test("lists foreign keys in both directions")  // test_pg_foreign_keys_bidirectional
    func foreignKeysBidirectional() async throws {
        let db = try await PostgresTestConfig.connect()
        _ = try? await db.execute(sql: "DROP TABLE IF EXISTS dbkonn_fk_child CASCADE")
        _ = try? await db.execute(sql: "DROP TABLE IF EXISTS dbkonn_fk_parent CASCADE")
        _ = try await db.execute(sql: """
            CREATE TABLE dbkonn_fk_parent (id INT PRIMARY KEY, code VARCHAR(20) UNIQUE, name TEXT)
            """)
        _ = try await db.execute(sql: """
            CREATE TABLE dbkonn_fk_child (
                id          INT PRIMARY KEY,
                parent_id   INT NOT NULL REFERENCES dbkonn_fk_parent(id),
                parent_code VARCHAR(20) REFERENCES dbkonn_fk_parent(code)
            )
            """)

        let childKeys = try await db.listForeignKeys(schema: "public", table: "dbkonn_fk_child")
        #expect(childKeys.count == 2)
        for key in childKeys {
            #expect(key.localTable == "dbkonn_fk_child")
            #expect(key.foreignTable == "dbkonn_fk_parent")
            #expect(key.foreignSchema == "public")
            #expect(key.localColumns.count == key.foreignColumns.count)
        }
        let byLocal = Dictionary(uniqueKeysWithValues: childKeys.map { ($0.localColumns[0], $0) })
        #expect(byLocal["parent_id"]?.foreignColumns == ["id"])
        #expect(byLocal["parent_code"]?.foreignColumns == ["code"])

        let parentKeys = try await db.listForeignKeys(schema: "public", table: "dbkonn_fk_parent")
        #expect(parentKeys.count == 2)
        #expect(parentKeys.allSatisfy { $0.localTable == "dbkonn_fk_child" && $0.foreignTable == "dbkonn_fk_parent" })

        _ = try await db.execute(sql: "DROP TABLE dbkonn_fk_child CASCADE")
        _ = try await db.execute(sql: "DROP TABLE dbkonn_fk_parent CASCADE")
        await db.close()
    }

    @Test("pages with a keyset cursor, with and without a filter")  // test_pg_keyset_pagination
    func keysetPagination() async throws {
        let db = try await PostgresTestConfig.connect()
        _ = try? await db.execute(sql: "DROP TABLE IF EXISTS dbkonn_keyset_test CASCADE")
        _ = try await db.execute(sql: "CREATE TABLE dbkonn_keyset_test (id INT PRIMARY KEY, payload TEXT)")
        _ = try await db.execute(sql: """
            INSERT INTO dbkonn_keyset_test (id, payload) SELECT g, 'row-' || g FROM generate_series(1, 25) g
            """)
        func page(desc: Bool = false, after: Int64? = nil, filter: String? = nil) async throws -> QueryResult {
            try await db.fetchRows(
                schema: "public", table: "dbkonn_keyset_test",
                page: PageRequest(
                    limit: 10, orderBy: "id", orderDesc: desc,
                    keyset: after.map { Keyset(column: "id", value: .integer($0), ascending: !desc) }),
                filter: filter.map { RowFilter($0) })
        }
        #expect(ints(try await page()) == Array(1...10))
        #expect(ints(try await page(after: 10)) == Array(11...20))
        let last = try await page(after: 20)
        #expect(last.rowCount == 5)
        #expect(ints(last).first == 21)
        #expect(ints(try await page(desc: true)).first == 25)
        #expect(ints(try await page(desc: true, after: 16)).first == 15)

        let f1 = try await page(filter: "payload LIKE 'row-1%'")
        #expect(f1.rowCount == 10)
        #expect(ints(f1).first == 1)
        #expect(ints(f1).last == 18)
        #expect(ints(try await page(after: 18, filter: "payload LIKE 'row-1%'")) == [19])

        _ = try await db.execute(sql: "DROP TABLE dbkonn_keyset_test CASCADE")
        await db.close()
    }
}

// No Rust counterparts.
@Suite(
    "Postgres driver additions", .serialized,
    .enabled(if: PostgresTestConfig.config != nil, "set TEST_PG_HOST / TEST_PG_USER to enable"))
struct PostgresDriverAdditionTests {
    @Test("decodes less common types the way psql shows them")
    func extendedTypes() async throws {
        let db = try await PostgresTestConfig.connect()
        let result = try await db.execute(sql: """
            SELECT '12:34:56.5'::time, '1 year 2 months 3 days 04:05:06'::interval,
                   '192.168.0.1/24'::inet, '10.0.0.0/8'::cidr, '[1,5)'::int4range,
                   '{{1,2},{3,4}}'::int[], 12.5::money, B'1011'::bit(4),
                   '-0.000123'::numeric, 'NaN'::numeric, '1999-12-31 23:59:59'::timestamp,
                   '0044-03-15 BC'::date, '{"a":[1,2]}'::json, '08:00:00+02'::timetz
            """)
        #expect(result.rows[0] == [
            .text("12:34:56.5"), .text("1 year 2 mons 3 days 04:05:06"),
            .text("192.168.0.1/24"), .text("10.0.0.0/8"), .text("[1,5)"),
            .json(.array([.array([.integer(1), .integer(2)]), .array([.integer(3), .integer(4)])])),
            .text("12.50"), .text("1011"),
            .text("-0.000123"), .text("NaN"), .text("1999-12-31 23:59:59.000000"),
            .text("0044-03-15 BC"), .json(.object(["a": .array([.integer(1), .integer(2)])])),
            .text("08:00:00+02"),
        ])
        await db.close()
    }

    @Test("binds values as untyped text so the server infers types")
    func untypedBinds() async throws {
        let db = try await PostgresTestConfig.connect()
        let result = try await db.execute(
            // `$6 IS NULL` alone gives the server nothing to infer a type
            // from (libpq fails the same way), so it is cast.
            sql: "SELECT $1::uuid, $2 > now(), $3::int + 1, $4::bool, $5::bytea, $6::text IS NULL",
            binds: [
                .text("7c8e6d8a-8f4f-4b8e-9d3b-1a2b3c4d5e6f"), .text("2000-01-01"), .integer(41),
                .bool(true), .binary(Data([1, 2])), .null,
            ])
        #expect(result.rows[0] == [
            .text("7c8e6d8a-8f4f-4b8e-9d3b-1a2b3c4d5e6f"), .bool(false), .integer(42),
            .bool(true), .binary(Data([1, 2])), .bool(true),
        ])
        await db.close()
    }

    @Test("reports affected rows and server errors")
    func affectedRowsAndErrors() async throws {
        let db = try await PostgresTestConfig.connect()
        _ = try? await db.execute(sql: "DROP TABLE IF EXISTS dbkonn_affected")
        _ = try await db.execute(sql: "CREATE TABLE dbkonn_affected (id INT)")
        #expect(try await db.execute(sql: "INSERT INTO dbkonn_affected SELECT generate_series(1, 3)").affectedRows == 3)
        // UPDATE matching nothing reports 0 — the optimistic-concurrency signal.
        #expect(try await db.execute(sql: "UPDATE dbkonn_affected SET id = 9 WHERE id = 99").affectedRows == 0)
        let returning = try await db.execute(sql: "DELETE FROM dbkonn_affected WHERE id = 1 RETURNING id")
        #expect(returning.rows == [[.integer(1)]])
        // An empty result still names its columns.
        #expect(try await db.execute(sql: "SELECT id FROM dbkonn_affected WHERE false").columns.map(\.name) == ["id"])

        await #expect {
            try await db.execute(sql: "SELECT * FROM dbkonn_no_such_table")
        } throws: { error in
            guard case DBKonnError.query(let message) = error else { return false }
            return message.contains("does not exist") && message.contains("42P01")
        }
        _ = try await db.execute(sql: "DROP TABLE dbkonn_affected")
        await db.close()
    }

    @Test("transactions are per connection, and counts see them")
    func transactions() async throws {
        let db = try await PostgresTestConfig.connect()
        _ = try? await db.execute(sql: "DROP TABLE IF EXISTS dbkonn_txn")
        _ = try await db.execute(sql: "CREATE TABLE dbkonn_txn (id INT)")
        try await db.beginTransaction()
        _ = try await db.execute(sql: "INSERT INTO dbkonn_txn VALUES (1)")
        #expect(try await db.countRows(schema: nil, table: "dbkonn_txn") == 1)
        try await db.rollbackTransaction()
        #expect(try await db.countRows(schema: nil, table: "dbkonn_txn") == 0)
        #expect(await !db.isInTransaction)
        _ = try await db.execute(sql: "DROP TABLE dbkonn_txn")
        await db.close()
    }

    @Test("cancelling a running query stops it on the server")
    func cancellation() async throws {
        let db = try await PostgresTestConfig.connect()
        let clock = ContinuousClock()
        let start = clock.now
        let task = Task { try await db.execute(sql: "SELECT pg_sleep(30)") }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: DBKonnError.query("Query cancelled")) { try await task.value }
        #expect(clock.now - start < .seconds(10))
        try await db.testConnection()
        await db.close()
    }

    @Test("objects and DDL")
    func objectDDL() async throws {
        let db = try await PostgresTestConfig.connect()
        _ = try? await db.execute(sql: "DROP VIEW IF EXISTS dbkonn_view")
        _ = try await db.execute(sql: "CREATE VIEW dbkonn_view AS SELECT 1 AS one")
        #expect(try await db.listTables(schema: "public").contains { $0.name == "dbkonn_view" && $0.kind == .view })
        let ddl = try await db.objectDDL(schema: "public", name: "dbkonn_view", kind: .view)
        #expect(ddl.hasPrefix("CREATE VIEW \"public\".\"dbkonn_view\" AS"))
        _ = try await db.execute(sql: "DROP VIEW dbkonn_view")
        await db.close()
    }

    @Test("table DDL rebuilds identity, PK, unique, check, FK and indexes")
    func tableDDLConstraints() async throws {
        let db = try await PostgresTestConfig.connect()
        for table in ["dbkonn_ddl_child", "dbkonn_ddl_parent"] {
            _ = try? await db.execute(sql: "DROP TABLE IF EXISTS \(table) CASCADE")
        }
        _ = try await db.execute(sql: """
            CREATE TABLE dbkonn_ddl_parent (
                id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
                code text NOT NULL UNIQUE
            )
            """)
        _ = try await db.execute(sql: """
            CREATE TABLE dbkonn_ddl_child (
                id integer GENERATED BY DEFAULT AS IDENTITY,
                parent_id integer NOT NULL REFERENCES dbkonn_ddl_parent (id) ON DELETE CASCADE,
                qty integer DEFAULT 1 CHECK (qty > 0),
                note text,
                CONSTRAINT dbkonn_ddl_child_pk PRIMARY KEY (id)
            )
            """)
        _ = try await db.execute(sql: "CREATE INDEX dbkonn_ddl_child_note_idx ON dbkonn_ddl_child (note)")

        let parent = try await db.objectDDL(schema: "public", name: "dbkonn_ddl_parent", kind: .table)
        #expect(parent.contains("CREATE TABLE \"public\".\"dbkonn_ddl_parent\""))
        #expect(parent.contains("\"id\" integer GENERATED ALWAYS AS IDENTITY NOT NULL"))
        #expect(parent.contains("PRIMARY KEY (id)"))
        #expect(parent.contains("UNIQUE (code)"))

        let child = try await db.objectDDL(schema: "public", name: "dbkonn_ddl_child", kind: .table)
        #expect(child.contains("GENERATED BY DEFAULT AS IDENTITY"))
        #expect(child.contains("CONSTRAINT \"dbkonn_ddl_child_pk\" PRIMARY KEY (id)"))
        #expect(child.contains("CHECK (qty > 0)"))
        #expect(child.contains("FOREIGN KEY (parent_id) REFERENCES dbkonn_ddl_parent(id) ON DELETE CASCADE"))
        #expect(child.contains("CREATE INDEX dbkonn_ddl_child_note_idx ON public.dbkonn_ddl_child USING btree (note)"))
        #expect(child.contains("DEFAULT 1"))

        // The script is valid SQL: recreate both tables from it and get the same DDL back.
        _ = try await db.execute(sql: "DROP TABLE dbkonn_ddl_child")
        _ = try await db.execute(sql: "DROP TABLE dbkonn_ddl_parent CASCADE")
        for script in [parent, child] {
            for statement in SQLStatementSplitter.split(script, dialect: .postgres).map(\.text) {
                _ = try await db.execute(sql: statement)
            }
        }
        #expect(try await db.objectDDL(schema: "public", name: "dbkonn_ddl_parent", kind: .table) == parent)
        #expect(try await db.objectDDL(schema: "public", name: "dbkonn_ddl_child", kind: .table) == child)

        _ = try await db.execute(sql: "DROP TABLE dbkonn_ddl_child")
        _ = try await db.execute(sql: "DROP TABLE dbkonn_ddl_parent")
        await db.close()
    }

    @Test("row cap stops the fetch and the connection stays usable")
    func rowCap() async throws {
        let db = try await PostgresTestConfig.connect()
        let result = try await db.execute(
            sql: "SELECT g FROM generate_series(1, 5000000) g", binds: [], maxRows: 25)
        #expect(result.rows.count == 25 && result.truncated)
        try await db.testConnection()
        await db.close()
    }
}
