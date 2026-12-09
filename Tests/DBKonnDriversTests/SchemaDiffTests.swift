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
        try await run(db, ["ALTER TABLE diff_a.orders ADD FOREIGN KEY (user_id) REFERENCES diff_a.users (id)"])
        func diff() async throws -> SchemaDiff {
            SchemaDiff(
                source: try await SchemaSnapshot.load(from: db, engine: .postgres, schema: "diff_a"),
                target: try await SchemaSnapshot.load(from: db, engine: .postgres, schema: "diff_b"))
        }
        let before = try await diff()
        #expect(before.items.map(\.id) == ["added:orders", "changed:users"])
        let script = try #require(SchemaMigration.script(before))
        try await run(db, statements(script))
        let after = try await diff()
        #expect(after.isEmpty, "\(after.items)\n\(script)")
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
        try await run(db, ["ALTER TABLE diff_a.orders ADD FOREIGN KEY (user_id) REFERENCES diff_a.users (id)"])
        func diff() async throws -> SchemaDiff {
            SchemaDiff(
                source: try await SchemaSnapshot.load(from: db, engine: .mysql, schema: "diff_a"),
                target: try await SchemaSnapshot.load(from: db, engine: .mysql, schema: "diff_b"))
        }
        let before = try await diff()
        let script = try #require(SchemaMigration.script(before))
        // The script names no database: it runs against the target's own.
        try await run(db, ["USE diff_b"] + statements(script))
        let after = try await diff()
        #expect(after.isEmpty, "\(after.items)\n\(script)")
        try await run(db, ["DROP DATABASE diff_a", "DROP DATABASE diff_b"])
        await db.close()
    }
}
