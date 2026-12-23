import DBKonnCore
import DBKonnUIModel
import Foundation
import Testing

@testable import DBKonnDrivers

@Suite("Schema diff and ER layout")
struct SchemaDiffTests {
    private func database(_ statements: [String]) async throws -> SQLiteDriver {
        let db = try SQLiteDriver(path: ":memory:")
        for sql in statements { _ = try await db.execute(sql: sql) }
        return db
    }

    private func snapshot(_ db: SQLiteDriver) async throws -> SchemaSnapshot {
        try await SchemaSnapshot.load(from: db, engine: .sqlite, schema: nil)
    }

    private let newer = [
        "CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT NOT NULL, phone TEXT)",
        "CREATE UNIQUE INDEX users_email ON users(email)",
        "CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER REFERENCES users(id), total REAL DEFAULT 0)",
        "CREATE INDEX orders_user ON orders(user_id)",
    ]

    @Test("the script turns the target into the source")
    func roundTrip() async throws {
        let source = try await database(newer)
        let target = try await database(["CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT NOT NULL)"])
        let diff = SchemaDiff(source: try await snapshot(source), target: try await snapshot(target))
        #expect(diff.items.map(\.id) == ["added:orders", "changed:users"])

        let script = try #require(SchemaMigration.script(diff))
        // Comment lines go first so a heading doesn't hide its statement.
        let sql = script.split(separator: "\n").filter { !$0.hasPrefix("--") }.joined(separator: "\n")
        for statement in sql.components(separatedBy: ";") where !statement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try await target.execute(sql: statement)
        }
        let after = SchemaDiff(source: try await snapshot(source), target: try await snapshot(target))
        #expect(after.isEmpty, "\(after.items)")
    }

    @Test("drops are commented out unless asked for")
    func drops() async throws {
        let source = try await database(["CREATE TABLE a (id INTEGER)"])
        let target = try await database(["CREATE TABLE a (id INTEGER, old TEXT)", "CREATE TABLE gone (id INTEGER)"])
        let diff = SchemaDiff(source: try await snapshot(source), target: try await snapshot(target))
        let safe = try #require(SchemaMigration.script(diff))
        #expect(safe.contains(#"-- DROP TABLE "gone";"#) && safe.contains(#"-- ALTER TABLE "a" DROP COLUMN "old";"#))
        let all = try #require(SchemaMigration.script(diff, includeDrops: true))
        #expect(all.contains("\nDROP TABLE \"gone\";"))
    }

    @Test("Postgres: type, null and default changes, schemas kept apart, serials recreated")
    func postgres() throws {
        func table(_ columns: [ColumnInfo]) -> SchemaSnapshot.Table { .init(name: "t", columns: columns) }
        let id = ColumnInfo(
            name: "id", dataType: "integer", nullable: false, isPrimaryKey: true,
            defaultValue: "nextval('a.t_id_seq'::regclass)", fullType: "integer")
        var other = id
        other.defaultValue = "nextval('b.t_id_seq'::regclass)"
        let wide = ColumnInfo(
            name: "n", dataType: "numeric", nullable: false, isPrimaryKey: false, defaultValue: "1", fullType: "numeric(12,2)")
        let narrow = ColumnInfo(name: "n", dataType: "numeric", nullable: true, isPrimaryKey: false, fullType: "numeric(10,2)")
        let source = SchemaSnapshot(
            engine: .postgres, schema: "a",
            tables: [table([id, wide]), .init(name: "u", columns: [id])])
        let target = SchemaSnapshot(engine: .postgres, schema: "b", tables: [table([other, narrow])])
        let diff = SchemaDiff(source: source, target: target)
        #expect(diff.items.first { $0.table == "t" }?.details == ["n: type numeric(10,2) → numeric(12,2), becomes NOT NULL, default none → 1"])
        let script = try #require(SchemaMigration.script(diff))
        #expect(script.contains(#"ALTER TABLE "b"."t" ALTER COLUMN "n" TYPE numeric(12,2)"#))
        #expect(script.contains(#"ALTER COLUMN "n" SET NOT NULL;"#))
        #expect(script.contains(#"ALTER COLUMN "n" SET DEFAULT 1;"#))
        #expect(script.contains(#""id" serial NOT NULL"#))
        #expect(SchemaMigration.script(SchemaDiff(
            source: source, target: SchemaSnapshot(engine: .mysql, schema: nil, tables: []))) == nil)
    }

    @Test("SQLite: the bulk read matches the per-table read, and reports progress")
    func bulkMatchesPerTable() async throws {
        let db = try await database(newer + [
            "CREATE TABLE pairs (a INTEGER, b INTEGER, PRIMARY KEY (a, b), UNIQUE (a, b))",
            "CREATE TABLE kids (x INTEGER, y INTEGER, FOREIGN KEY (x, y) REFERENCES pairs (a, b))",
        ])
        let names = ["kids", "orders", "pairs", "users"]
        let steps = ProgressLog()
        let bulk = try await db.schemaStructure(schema: nil, tables: names) { done, total in await steps.add(done, total) }
        #expect(bulk.map(\.name) == names)
        for structure in bulk {
            let one = try await db.describeTable(schema: nil, table: structure.name)
            #expect(structure.columns == one.columns, "\(structure.name)")
            #expect(structure.indexes == one.indexes, "\(structure.name)")
            let keys = try await db.listForeignKeys(schema: nil, table: structure.name).filter { $0.localTable == structure.name }
            #expect(structure.foreignKeys == keys, "\(structure.name)")
        }
        let log = await steps.entries
        #expect(log.first?.0 == 0 && log.last?.0 == log.last?.1)
        // A cancelled load throws instead of finishing.
        let task = Task { () async throws -> SchemaSnapshot in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SchemaSnapshot.load(from: db, engine: .sqlite, schema: nil)
        }
        await #expect(throws: (any Error).self) { try await task.value }
    }

    @Test("SQLite: views are compared, created and replaced")
    func views() async throws {
        let source = try await database([
            "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)",
            "CREATE VIEW same AS SELECT id FROM t",
            "CREATE VIEW  changed AS   SELECT id, n FROM t",
            "CREATE VIEW fresh AS SELECT n FROM t",
        ])
        let target = try await database([
            "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)",
            "CREATE VIEW same AS\nSELECT id\nFROM t",
            "CREATE VIEW changed AS SELECT id FROM t",
            "CREATE VIEW stale AS SELECT id FROM t",
        ])
        let diff = SchemaDiff(source: try await snapshot(source), target: try await snapshot(target))
        #expect(diff.items.map(\.id) == ["changed:changed", "added:fresh", "removed:stale"])
        let script = try #require(SchemaMigration.script(diff))
        #expect(script.contains("-- DROP VIEW \"stale\";"))
        let sql = script.split(separator: "\n").filter { !$0.hasPrefix("--") }.joined(separator: "\n")
        for statement in sql.components(separatedBy: ";") where !statement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try await target.execute(sql: statement)
        }
        let after = SchemaDiff(source: try await snapshot(source), target: try await snapshot(target))
        #expect(after.items.map(\.id) == ["removed:stale"], "\(after.items)")
        // Views of different engines are not comparable.
        let other = SchemaSnapshot(engine: .postgres, schema: "public", tables: [], views: ["changed"],
                                   viewDefinitions: ["changed": "CREATE VIEW changed AS SELECT 1"])
        #expect(SchemaDiff(source: try await snapshot(source), target: other).items.filter { $0.kind == .changed }.isEmpty)
    }

    @Test("Postgres: checks, unique constraints and serial are compared and migrated")
    func postgresConstraints() throws {
        let id = ColumnInfo(
            name: "id", dataType: "integer", nullable: false, isPrimaryKey: true,
            defaultValue: "nextval('t_id_seq'::regclass)", fullType: "integer")
        let plain = ColumnInfo(name: "id", dataType: "integer", nullable: false, isPrimaryKey: true, fullType: "integer")
        let email = ColumnInfo(name: "email", dataType: "text", nullable: true, isPrimaryKey: false, fullType: "text")
        let unique = IndexInfo(name: "t_email_key", columns: ["email"], isUnique: true, isPrimary: false)
        let source = SchemaSnapshot(engine: .postgres, schema: "public", tables: [
            .init(name: "t", columns: [id, email], indexes: [unique],
                  checks: [.init(name: "t_id_pos", expression: "((id > 0))"), .init(name: "t_changed", expression: "((id < 10))")],
                  uniqueConstraints: ["t_email_key"], serialColumns: ["id"]),
        ])
        let target = SchemaSnapshot(engine: .postgres, schema: "public", tables: [
            .init(name: "t", columns: [plain, email],
                  indexes: [IndexInfo(name: "t_email_idx", columns: ["email"], isUnique: true, isPrimary: false)],
                  checks: [.init(name: "t_changed", expression: "((id < 5))"), .init(name: "t_old", expression: "((email <> ''))")],
                  serialColumns: []),
        ])
        let diff = SchemaDiff(source: source, target: target)
        let details = try #require(diff.items.first).details
        #expect(details.contains("id: becomes serial"), "\(details)")
        #expect(details.contains("add unique constraint (email)") && details.contains("drop index unique (email)"), "\(details)")
        #expect(details.contains("add check t_id_pos ((id > 0))") && details.contains("drop check t_old ((email <> ''))"), "\(details)")
        let safe = try #require(SchemaMigration.script(diff))
        #expect(safe.contains(#"ALTER TABLE "public"."t" ADD CONSTRAINT "t_id_pos" CHECK ((id > 0));"#))
        #expect(safe.contains(#"ADD CONSTRAINT "t_email_key" UNIQUE ("email");"#))
        #expect(safe.contains(#"CREATE SEQUENCE "public"."t_id_seq" OWNED BY "public"."t"."id";"#))
        // A check whose expression changed is replaced, not left to collide.
        #expect(safe.contains("\nALTER TABLE \"public\".\"t\" DROP CONSTRAINT \"t_changed\";"))
        #expect(safe.contains(#"-- ALTER TABLE "public"."t" DROP CONSTRAINT "t_old";"#))
        #expect(try #require(SchemaMigration.script(diff, includeDrops: true)).contains("\nALTER TABLE \"public\".\"t\" DROP CONSTRAINT \"t_old\";"))
        // A nextval default that is not an owned sequence stays a default.
        var borrowed = source
        borrowed.tables[0].serialColumns = []
        let create = try #require(SchemaMigration.script(SchemaDiff(
            source: borrowed, target: SchemaSnapshot(engine: .postgres, schema: "public", tables: []))))
        #expect(create.contains(#""id" integer NOT NULL DEFAULT nextval('t_id_seq'::regclass)"#), Comment(rawValue: create))
        // Same checks spelled differently are the same.
        var respelled = target
        respelled.tables[0].checks = [.init(name: "x", expression: "(ID  >  0)"), .init(name: "y", expression: "((id < 10))"),]
        var matching = source
        matching.tables[0].checks = [.init(name: "t_id_pos", expression: "((id > 0))"), .init(name: "z", expression: "id < 10")]
        let same = SchemaDiff(source: matching, target: respelled).items.first?.details ?? []
        #expect(!same.contains { $0.contains("check") }, "\(same)")
    }

    @Test("referenced tables sit left of the tables pointing at them; cycles terminate")
    func layout() async throws {
        let db = try await database(newer + [
            "CREATE TABLE lonely (x INTEGER)",
            "CREATE TABLE a (id INTEGER PRIMARY KEY, b INTEGER REFERENCES b(id))",
            "CREATE TABLE b (id INTEGER PRIMARY KEY, a INTEGER REFERENCES a(id))",
        ])
        let layout = ERLayout(try await snapshot(db))
        let nodes = Dictionary(uniqueKeysWithValues: layout.nodes.map { ($0.id, $0) })
        #expect(nodes.count == 5 && layout.edges.count == 3)
        #expect(try #require(nodes["users"]).x < (try #require(nodes["orders"]).x))
        // No two boxes overlap.
        for (i, p) in layout.nodes.enumerated() {
            for q in layout.nodes.dropFirst(i + 1) {
                let apart = p.x + p.width <= q.x || q.x + q.width <= p.x || p.y + p.height <= q.y || q.y + q.height <= p.y
                #expect(apart, "\(p.id) overlaps \(q.id)")
            }
        }
        let keys = ERLayout(try await snapshot(db), keysOnly: true)
        #expect(keys.nodes.first { $0.id == "users" }?.hidden == 2)
    }
}

/// The same round trip on real servers: build two schemas, run the generated
/// script on the older one, and nothing should differ afterwards.
@Suite("Schema diff on live servers", .serialized)
struct SchemaDiffLiveTests {
    private func run(_ db: any DatabaseConnection, _ statements: [String]) async throws {
        for sql in statements where !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try await db.execute(sql: sql, binds: [])
        }
    }

    private func statements(_ script: String) -> [String] {
        script.split(separator: "\n").filter { !$0.hasPrefix("--") }.joined(separator: "\n").components(separatedBy: ";")
    }

    private func tables(_ prefix: String, new: Bool) -> [String] {
        [
            "CREATE TABLE \(prefix)users (id serial PRIMARY KEY, email varchar(\(new ? 200 : 50)) NOT NULL, "
                + "score numeric(12,\(new ? 4 : 2)) \(new ? "NOT NULL DEFAULT 0" : "")"
                + (new ? ", state varchar(10) DEFAULT 'new')" : ")"),
        ] + (new ? [
            "CREATE UNIQUE INDEX users_email ON \(prefix)users (email)",
            "CREATE TABLE \(prefix)orders (id serial PRIMARY KEY, user_id integer, total numeric(8,2))",
        ] : [])
    }

    @Test("Postgres", .enabled(if: PostgresTestConfig.config != nil, "set TEST_PG_HOST to enable"))
    func postgres() async throws {
        let db = try await PostgresTestConfig.connect()
        try await run(db, ["DROP SCHEMA IF EXISTS diff_a CASCADE", "DROP SCHEMA IF EXISTS diff_b CASCADE",
                           "CREATE SCHEMA diff_a", "CREATE SCHEMA diff_b"])
        try await run(db, tables("diff_a.", new: true) + tables("diff_b.", new: false))
        try await run(db, [
            "ALTER TABLE diff_a.orders ADD FOREIGN KEY (user_id) REFERENCES diff_a.users (id)",
            "ALTER TABLE diff_a.users ADD CONSTRAINT users_score_pos CHECK (score >= 0)",
            "ALTER TABLE diff_a.users ADD CONSTRAINT users_state_uq UNIQUE (state)",
            "ALTER TABLE diff_a.orders ADD CONSTRAINT orders_total CHECK (total > 0)",
            "ALTER TABLE diff_b.users ADD CONSTRAINT users_score_pos CHECK (score > 100)",
            "CREATE VIEW diff_a.active AS SELECT id, email FROM diff_a.users WHERE score > 1",
            "CREATE VIEW diff_b.active AS SELECT id FROM diff_b.users",
            "CREATE VIEW diff_a.fresh AS SELECT id FROM diff_a.orders",
        ])
        func diff() async throws -> SchemaDiff {
            SchemaDiff(
                source: try await SchemaSnapshot.load(from: db, engine: .postgres, schema: "diff_a"),
                target: try await SchemaSnapshot.load(from: db, engine: .postgres, schema: "diff_b"))
        }
        let before = try await diff()
        #expect(before.items.map(\.id) == ["changed:active", "added:fresh", "added:orders", "changed:users"])
        let users = try #require(before.items.first { $0.table == "users" })
        #expect(users.details.contains { $0.hasPrefix("add unique constraint") }, "\(users.details)")
        #expect(users.details.contains { $0.hasPrefix("add check users_score_pos") }
            && users.details.contains { $0.hasPrefix("drop check users_score_pos") }, "\(users.details)")
        let script = try #require(SchemaMigration.script(before))
        #expect(script.contains("ADD CONSTRAINT \"users_state_uq\" UNIQUE"), "\(script)")
        #expect(script.contains("CREATE OR REPLACE VIEW \"diff_b\".\"active\""), "\(script)")
        try await run(db, statements(script))
        let after = try await diff()
        #expect(after.isEmpty, "\(after.items)\n\(script)")
        // The bulk read agrees with the per-table one.
        let bulk = try await db.schemaStructure(schema: "diff_a", tables: ["users", "orders"], progress: { _, _ in })
        for structure in bulk {
            let one = try await db.describeTable(schema: "diff_a", table: structure.name)
            #expect(structure.columns == one.columns && structure.indexes == one.indexes, "\(structure.name)")
            let keys = try await db.listForeignKeys(schema: "diff_a", table: structure.name).filter { $0.localTable == structure.name }
            #expect(structure.foreignKeys == keys)
        }
        let id = try #require(bulk.first { $0.name == "users" })
        #expect(id.serialColumns == ["id"] && id.uniqueConstraints.contains("users_state_uq"))
        try await run(db, ["DROP SCHEMA diff_a CASCADE", "DROP SCHEMA diff_b CASCADE"])
        await db.close()
    }

    @Test("MySQL", .enabled(if: MySQLTestConfig.config != nil, "set TEST_MYSQL_HOST to enable"))
    func mysql() async throws {
        let db = try await MySQLTestConfig.connect()
        try await run(db, ["DROP DATABASE IF EXISTS diff_a", "DROP DATABASE IF EXISTS diff_b",
                           "CREATE DATABASE diff_a", "CREATE DATABASE diff_b"])
        let mysql = { (list: [String]) in list.map { $0.replacingOccurrences(of: "serial PRIMARY KEY", with: "int PRIMARY KEY") } }
        try await run(db, mysql(tables("diff_a.", new: true) + tables("diff_b.", new: false)))
        try await run(db, [
            "ALTER TABLE diff_a.orders ADD FOREIGN KEY (user_id) REFERENCES diff_a.users (id)",
            "ALTER TABLE diff_a.users ADD CONSTRAINT users_score_pos CHECK (score >= 0)",
            "ALTER TABLE diff_a.users ADD UNIQUE KEY users_state_uq (state)",
            "ALTER TABLE diff_b.users ADD CONSTRAINT users_score_pos CHECK (score > 100)",
            "CREATE VIEW diff_a.active AS SELECT id, email FROM diff_a.users WHERE score > 1",
            "CREATE VIEW diff_b.active AS SELECT id FROM diff_b.users",
            "CREATE VIEW diff_a.fresh AS SELECT id FROM diff_a.orders",
        ])
        func diff() async throws -> SchemaDiff {
            SchemaDiff(
                source: try await SchemaSnapshot.load(from: db, engine: .mysql, schema: "diff_a"),
                target: try await SchemaSnapshot.load(from: db, engine: .mysql, schema: "diff_b"))
        }
        let before = try await diff()
        #expect(before.items.map(\.id) == ["changed:active", "added:fresh", "added:orders", "changed:users"], "\(before.items)")
        let script = try #require(SchemaMigration.script(before))
        // The script names no database: it runs against the target's own.
        try await run(db, ["USE diff_b"] + statements(script))
        let after = try await diff()
        #expect(after.isEmpty, "\(after.items)\n\(script)")
        let bulk = try await db.schemaStructure(schema: "diff_a", tables: ["users", "orders"], progress: { _, _ in })
        for structure in bulk {
            let one = try await db.describeTable(schema: "diff_a", table: structure.name)
            #expect(structure.columns == one.columns && structure.indexes == one.indexes, "\(structure.name)")
            let keys = try await db.listForeignKeys(schema: "diff_a", table: structure.name).filter { $0.localTable == structure.name }
            #expect(structure.foreignKeys == keys)
        }
        #expect(try #require(bulk.first { $0.name == "users" }).checks.map(\.name) == ["users_score_pos"])
        try await run(db, ["DROP DATABASE diff_a", "DROP DATABASE diff_b"])
        await db.close()
    }
}

private actor ProgressLog {
    var entries: [(Int, Int)] = []
    func add(_ done: Int, _ total: Int) { entries.append((done, total)) }
}
