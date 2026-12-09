import DBKonnCore
import DBKonnUIModel
import Testing

@testable import DBKonnDrivers

/// Grid edits staged and saved together: what gets staged, the SQL it
/// becomes, and that saving is all-or-nothing on a real database.
@Suite("Staged grid edits")
struct PendingChangesTests {
    static let columns = [
        ColumnInfo(name: "id", dataType: "INTEGER", nullable: false, isPrimaryKey: true),
        ColumnInfo(name: "email", dataType: "VARCHAR(100)", nullable: true, isPrimaryKey: false),
        ColumnInfo(name: "score", dataType: "INTEGER", nullable: true, isPrimaryKey: false),
    ]
    static let rows: [[RowValue]] = [
        [.integer(1), .text("ann@example.com"), .integer(10)],
        [.integer(2), .text("bob@example.com"), .null],
        [.integer(3), .text("cy@example.com"), .integer(30)],
    ]

    // MARK: - Staging

    @Test("setting a cell back to its loaded value drops the change")
    func revertByValue() {
        var pending = PendingChanges()
        pending.set(row: 0, column: 1, to: .value(.text("new@example.com")), original: Self.rows[0][1])
        #expect(pending.count == 1)
        pending.set(row: 0, column: 1, to: .value(.text("ann@example.com")), original: Self.rows[0][1])
        #expect(pending.isEmpty)
        // Typed text for a number matches the loaded number.
        pending.set(row: 0, column: 2, to: EditValue.parse("10", dataType: "INTEGER"), original: Self.rows[0][2])
        #expect(pending.isEmpty)
        // An empty field is not NULL: only NULL matches NULL.
        pending.set(row: 1, column: 2, to: .value(.text("")), original: .null)
        #expect(pending.count == 1)
    }

    @Test("deleting a row drops its edits; deleting it again keeps it")
    func deletion() {
        var pending = PendingChanges()
        pending.set(row: 1, column: 1, to: .value(.text("x")), original: Self.rows[1][1])
        pending.toggleDeletion([1])
        #expect(pending.edits.isEmpty && pending.deletions == [1])
        // A row marked for deletion takes no edits.
        pending.set(row: 1, column: 1, to: .value(.text("y")), original: Self.rows[1][1])
        #expect(pending.edits.isEmpty)
        pending.toggleDeletion([1])
        #expect(pending.isEmpty)
        // A mixed selection is deleted, not toggled.
        pending.toggleDeletion([0])
        pending.toggleDeletion([0, 2])
        #expect(pending.deletions == [0, 2])
    }

    @Test("statements run deletes, then updates, then inserts; the preview writes values in")
    func statementOrder() throws {
        var pending = PendingChanges()
        pending.insert([0: .value(.integer(9)), 1: .value(.text("o'neil@example.com"))])
        pending.set(row: 0, column: 2, to: .value(.integer(11)), original: Self.rows[0][2])
        pending.toggleDeletion([2])
        let statements = try pending.statements(
            engine: .postgres, schema: "public", table: "people", columns: Self.columns, rows: Self.rows)
        #expect(statements.map { $0.kind } == [PendingChanges.Kind.delete, .update, .insert])
        #expect(statements[1].sql.sql == #"UPDATE "public"."people" SET "score" = $1 WHERE "id" = $2"#)
        #expect(statements[1].sql.binds == [.integer(11), .integer(1)])

        let preview = try pending.statements(
            engine: .postgres, schema: "public", table: "people", columns: Self.columns, rows: Self.rows, inline: true)
        #expect(preview.allSatisfy { $0.sql.binds.isEmpty })
        #expect(preview[0].sql.sql == #"DELETE FROM "public"."people" WHERE "id" = 3"#)
        #expect(preview[2].sql.sql.hasSuffix("VALUES (9, 'o''neil@example.com')"))
    }

    // MARK: - Saving

    private func seed(_ db: any DatabaseConnection, engine: DbEngine) async throws -> ([ColumnInfo], [[RowValue]]) {
        _ = try? await db.execute(sql: "DROP TABLE pc_people")
        _ = try await db.execute(sql: "CREATE TABLE pc_people (id INTEGER PRIMARY KEY, email VARCHAR(100), score INTEGER)")
        for row in Self.rows {
            let p = (1...3).map { TableQueryBuilder.placeholder(engine: engine, index: $0) }
            _ = try await db.execute(sql: "INSERT INTO pc_people VALUES (\(p.joined(separator: ", ")))", binds: row)
        }
        let columns = try await db.describeTable(schema: nil, table: "pc_people").columns
        return (columns, try await all(db))
    }

    private func all(_ db: any DatabaseConnection) async throws -> [[RowValue]] {
        let page = PageRequest(limit: 100, offset: 0, orderBy: "id", orderDesc: false)
        return try await db.fetchRows(schema: nil, table: "pc_people", page: page, filter: nil).rows
    }

    private func ids(_ db: any DatabaseConnection) async throws -> [Int64] {
        try await all(db).compactMap { $0.first?.integerValue }
    }

    private func check(_ db: any DatabaseConnection, engine: DbEngine) async throws {
        var (columns, rows) = try await seed(db, engine: engine)
        func statements(_ pending: PendingChanges) throws -> [PendingChanges.Statement] {
            try pending.statements(engine: engine, schema: nil, table: "pc_people", columns: columns, rows: rows)
        }

        // A mixed batch lands whole.
        var pending = PendingChanges()
        pending.set(row: 0, column: 1, to: .value(.text("ann@new.com")), original: rows[0][1])
        pending.set(row: 1, column: 2, to: .value(.integer(20)), original: rows[1][2])
        pending.toggleDeletion([2])
        pending.insert([0: .value(.integer(4)), 1: .value(.text("dee@example.com"))])
        try await PendingChanges.apply(try statements(pending), on: db, engine: engine)
        rows = try await all(db)
        #expect(rows.compactMap { $0.first?.integerValue } == [1, 2, 4])
        #expect(rows[0][1].displayText == "ann@new.com")
        #expect(rows[1][2].integerValue == 20)
        #expect(rows[2][2].isNull)  // left to its default
        #expect(await db.isInTransaction == false)

        // A failing statement undoes the ones before it.
        pending = PendingChanges()
        pending.set(row: 0, column: 1, to: .value(.text("should@not.stick")), original: rows[0][1])
        pending.insert([0: .value(.integer(2))])  // duplicate key
        await #expect(throws: PendingChanges.Failure.self) {
            try await PendingChanges.apply(try statements(pending), on: db, engine: engine)
        }
        #expect(try await all(db)[0][1].displayText == "ann@new.com")
        #expect(await db.isInTransaction == false)

        // A row changed elsewhere since it was loaded fails the batch.
        pending = PendingChanges()
        pending.insert([0: .value(.integer(5))])
        pending.set(row: 2, column: 1, to: .value(.text("gone")), original: rows[2][1])
        let stale = try statements(pending)
        _ = try await db.execute(sql: "DELETE FROM pc_people WHERE id = 4")
        do {
            try await PendingChanges.apply(stale, on: db, engine: engine)
            Issue.record("a stale update saved")
        } catch let failure as PendingChanges.Failure {
            #expect(failure.message.contains("changed or was removed"))
        }
        #expect(try await ids(db) == [1, 2])

        // Inside the user's transaction a failure undoes only the batch, and
        // the transaction stays open with the user's own work in it.
        rows = try await all(db)
        try await db.beginTransaction()
        _ = try await db.execute(sql: "INSERT INTO pc_people (id) VALUES (7)")
        pending = PendingChanges()
        pending.insert([0: .value(.integer(8))])
        pending.insert([0: .value(.integer(1))])  // duplicate key
        await #expect(throws: PendingChanges.Failure.self) {
            try await PendingChanges.apply(try statements(pending), on: db, engine: engine)
        }
        #expect(await db.isInTransaction)
        #expect(try await ids(db) == [1, 2, 7])
        pending = PendingChanges()
        pending.insert([0: .value(.integer(9))])
        try await PendingChanges.apply(try statements(pending), on: db, engine: engine)
        #expect(try await ids(db) == [1, 2, 7, 9])
        try await db.rollbackTransaction()
        #expect(try await ids(db) == [1, 2])

        _ = try await db.execute(sql: "DROP TABLE pc_people")
    }

    @Test("SQLite saves all or nothing")
    func sqlite() async throws {
        let db = try SQLiteDriver(config: ConnectionConfig(engine: .sqlite, filePath: ":memory:"))
        try await check(db, engine: .sqlite)
        await db.close()
    }

    @Test("MySQL saves all or nothing", .enabled(if: MySQLAuthMatrix.port != nil, "set TEST_MYSQL_AUTH_PORT to enable"))
    func mysql() async throws {
        var config = MySQLAuthMatrix.config(host: "127.0.0.1", user: "root", password: nil, ssl: .prefer)
        config.database = "demo"
        let db = try await MySQLDriver(config: config)
        try await check(db, engine: .mysql)
        await db.close()
    }

    @Test("Postgres saves all or nothing", .enabled(if: PostgresTestConfig.config != nil, "set TEST_PG_HOST to enable"))
    func postgres() async throws {
        let db = try await PostgresDriver(config: PostgresTestConfig.config!)
        try await check(db, engine: .postgres)
        await db.close()
    }
}

@Suite("Postgres transaction tracking")
struct PostgresTransactionTrackingTests {
    @Test("ROLLBACK TO a savepoint keeps the transaction open")
    func rollbackToSavepoint() {
        #expect(PostgresDriver.isRollbackToSavepoint("ROLLBACK TO SAVEPOINT a"))
        #expect(PostgresDriver.isRollbackToSavepoint("  rollback transaction to a"))
        #expect(PostgresDriver.isRollbackToSavepoint("-- undo\nROLLBACK WORK TO a"))
        #expect(!PostgresDriver.isRollbackToSavepoint("ROLLBACK"))
        #expect(!PostgresDriver.isRollbackToSavepoint("ROLLBACK TRANSACTION"))
    }
}
