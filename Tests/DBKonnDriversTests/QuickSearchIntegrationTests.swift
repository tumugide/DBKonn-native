import DBKonnCore
import DBKonnUIModel
import Testing

@testable import DBKonnDrivers

/// The search field's SQL, run for real: what a person types finds the rows
/// they expect, and `%`, `_` and `\` are literal.
@Suite("Quick search against real databases")
struct QuickSearchIntegrationTests {
    static let rows: [(Int, String, String)] = [
        (1, "Ann@Example.com", "2024-01-05"),
        (2, "bob@example.com", "2023-07-14"),
        (3, "100%_off\\deal", "2024-11-30"),
        (42, "zed@other.org", "2022-02-02"),
    ]

    private func seed(_ db: any DatabaseConnection, engine: DbEngine) async throws -> [ColumnInfo] {
        _ = try? await db.execute(sql: "DROP TABLE qs_people")
        let dateType = engine == .mysql ? "DATE" : "TEXT"
        _ = try await db.execute(sql: "CREATE TABLE qs_people (id INTEGER PRIMARY KEY, email VARCHAR(100), joined \(dateType))")
        for row in Self.rows {
            let p = (1...3).map { TableQueryBuilder.placeholder(engine: engine, index: $0) }
            _ = try await db.execute(
                sql: "INSERT INTO qs_people VALUES (\(p.joined(separator: ", ")))",
                binds: [.integer(Int64(row.0)), .text(row.1), .text(row.2)])
        }
        return try await db.describeTable(schema: nil, table: "qs_people").columns
    }

    private func ids(_ db: any DatabaseConnection, engine: DbEngine, columns: [ColumnInfo], _ search: QuickSearch) async throws -> [Int64] {
        let filter = WhereCompiler.compile([], engine: engine, search: search, columns: columns)
        let page = PageRequest(limit: 100, offset: 0, orderBy: "id", orderDesc: false)
        return try await db.fetchRows(schema: nil, table: "qs_people", page: page, filter: filter)
            .rows.compactMap { $0.first?.integerValue }
    }

    private func check(_ db: any DatabaseConnection, engine: DbEngine) async throws {
        let columns = try await seed(db, engine: engine)
        #expect(try await ids(db, engine: engine, columns: columns, QuickSearch(text: "example")) == [1, 2])
        #expect(try await ids(db, engine: engine, columns: columns, QuickSearch(text: "ANN")) == [1])
        #expect(try await ids(db, engine: engine, columns: columns, QuickSearch(text: "2024")) == [1, 3])
        #expect(try await ids(db, engine: engine, columns: columns, QuickSearch(text: "42")) == [])  // the primary key is excluded from the default search
        #expect(try await ids(db, engine: engine, columns: columns, QuickSearch(text: "%_off\\")) == [3])
        #expect(try await ids(db, engine: engine, columns: columns, QuickSearch(text: "_")) == [3])
        #expect(try await ids(db, engine: engine, columns: columns,
                              QuickSearch(text: "bob@example.com", column: "email", match: .equals)) == [2])
        #expect(try await ids(db, engine: engine, columns: columns,
                              QuickSearch(text: "zed", column: "email", match: .startsWith)) == [42])
        #expect(try await ids(db, engine: engine, columns: columns,
                              QuickSearch(text: ".org", column: "email", match: .endsWith)) == [42])
        #expect(try await ids(db, engine: engine, columns: columns,
                              QuickSearch(text: "4", column: "id", match: .equals)) == [])
        _ = try await db.execute(sql: "DROP TABLE qs_people")
    }

    @Test("SQLite")
    func sqlite() async throws {
        let db = try SQLiteDriver(config: ConnectionConfig(engine: .sqlite, filePath: ":memory:"))
        try await check(db, engine: .sqlite)
        await db.close()
    }

    @Test("MySQL", .enabled(if: MySQLAuthMatrix.port != nil, "set TEST_MYSQL_AUTH_PORT to enable"))
    func mysql() async throws {
        var config = MySQLAuthMatrix.config(host: "127.0.0.1", user: "root", password: nil, ssl: .prefer)
        config.database = "demo"
        let db = try await MySQLDriver(config: config)
        try await check(db, engine: .mysql)
        await db.close()
    }
}

extension QuickSearchIntegrationTests {
    @Test("Postgres", .enabled(if: PostgresTestConfig.config != nil, "set TEST_PG_HOST to enable"))
    func postgres() async throws {
        let db = try await PostgresDriver(config: PostgresTestConfig.config!)
        try await check(db, engine: .postgres)
        await db.close()
    }
}
