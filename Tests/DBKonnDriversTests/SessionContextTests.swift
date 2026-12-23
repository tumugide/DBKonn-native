import DBKonnCore
import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import DBKonnDrivers
@testable import DBKonnUIModel

// The schema chosen for a connection must survive the session behind it being
// replaced: a statement must never reach a same-named table elsewhere.

// MARK: - A pretend Postgres / MySQL server

/// Schemas that all hold a table `t`; reading it returns the schema it was
/// found in.
private final class FakeServer: Sendable {
    struct State {
        var schemas: [String]
        var sessions: [FakeSession] = []
        /// (session number, statement), in the order they ran.
        var log: [(session: Int, sql: String)] = []
    }
    let engine: DbEngine
    let state: NIOLockedValueBox<State>

    init(_ engine: DbEngine = .postgres, schemas: [String] = ["public", "a", "b"]) {
        self.engine = engine
        state = NIOLockedValueBox(State(schemas: schemas))
    }

    func open() -> FakeSession {
        state.withLockedValue {
            let session = FakeSession(server: self, number: $0.sessions.count)
            $0.sessions.append(session)
            return session
        }
    }

    func drop(_ schema: String) { state.withLockedValue { $0.schemas.removeAll { $0 == schema } } }
    func create(_ schema: String) { state.withLockedValue { $0.schemas.append(schema) } }
    var schemas: [String] { state.withLockedValue { $0.schemas } }
    var sessionCount: Int { state.withLockedValue { $0.sessions.count } }
    var last: FakeSession { state.withLockedValue { $0.sessions.last! } }
    func statements(in session: Int) -> [String] {
        state.withLockedValue { $0.log.filter { $0.session == session }.map(\.sql) }
    }

    func connect(idle: Duration = .seconds(45)) -> ResilientConnection {
        ResilientConnection(engine: engine, connection: open(), idleCheckAfter: idle, keepAliveAfter: idle) {
            self.open()
        }
    }
}

private actor FakeSession: DatabaseConnection {
    enum Death { case alive, dead, duringNextStatement }

    nonisolated let engine: DbEngine
    nonisolated let death = NIOLockedValueBox(Death.alive)
    private let server: FakeServer
    private let number: Int
    private var path: [String]
    private var pathAtBegin: [String]?
    private var aborted = false

    init(server: FakeServer, number: Int) {
        self.server = server
        self.number = number
        engine = server.engine
        path = ["public"]
    }

    nonisolated func kill(duringNextStatement: Bool = false) {
        death.withLockedValue { $0 = duringNextStatement ? .duringNextStatement : .dead }
    }

    func execute(sql: String, binds: [RowValue]) async throws -> QueryResult {
        switch death.withLockedValue({ $0 }) {
        case .dead: throw DBKonnError.connectionLostBeforeSending
        case .duringNextStatement:
            death.withLockedValue { $0 = .dead }
            throw DBKonnError.connectionLost()
        case .alive: break
        }
        server.state.withLockedValue { $0.log.append((number, sql)) }
        let visible = path.filter { server.schemas.contains($0) }
        if sql.hasPrefix("ROLLBACK") || sql.hasPrefix("COMMIT") {
            if sql.hasPrefix("ROLLBACK") || aborted { path = pathAtBegin ?? path }
            (pathAtBegin, aborted) = (nil, false)
            return QueryResult(affectedRows: 0)
        }
        if aborted { throw DBKonnError.query("current transaction is aborted") }
        if sql.hasPrefix("BEGIN") {
            if engine == .postgres { pathAtBegin = path }
        } else if sql.hasPrefix("SET search_path TO ") {
            path = sql.dropFirst("SET search_path TO ".count).split(separator: ",").map(Self.unquote)
        } else if sql.contains("set_config") {
            path = binds[0].textValue!.split(separator: ",").map(Self.unquote)
        } else if sql.hasPrefix("USE ") {
            let name = Self.unquote(sql.dropFirst(4))
            guard server.schemas.contains(name) else { throw DBKonnError.query("Unknown database '\(name)'") }
            path = [name]
        } else if sql.contains("current_setting") {
            let json = String(decoding: try JSONEncoder().encode(visible), as: UTF8.self)
            return Self.row([.text(path.map { "\"\($0)\"" }.joined(separator: ", ")), .text(json)])
        } else if sql == "SELECT DATABASE()" {
            return Self.row([visible.first.map { .text($0) } ?? .null])
        } else if sql.hasPrefix("SELECT") {
            guard let schema = visible.first else { return try fail("relation \"t\" does not exist") }
            if sql.contains("ORDER BY") {
                return QueryResult(
                    columns: [ColumnInfo(name: "x", dataType: "text", nullable: true, isPrimaryKey: false)],
                    rows: Array(repeating: [.text(schema)], count: 3), rowCount: 3)
            }
            return Self.row([.text(schema)])
        } else if sql.hasPrefix("BAD") {
            return try fail("syntax error")
        }
        return QueryResult(affectedRows: 1)
    }

    private func fail(_ message: String) throws -> QueryResult {
        aborted = pathAtBegin != nil
        throw DBKonnError.query(message)
    }

    private static func row(_ values: [RowValue]) -> QueryResult {
        QueryResult(columns: [], rows: [values], rowCount: 1)
    }

    private static func unquote(_ name: Substring) -> String {
        name.trimmingCharacters(in: CharacterSet(charactersIn: " \"`"))
    }

    func testConnection() async throws { _ = try await execute(sql: "SELECT 1", binds: []) }
    func listDatabases() async throws -> [String] { [] }
    func createDatabase(_ name: String) async throws {}
    func listSchemas() async throws -> [SchemaInfo] {
        _ = try await execute(sql: "SELECT schemas", binds: [])
        return server.schemas.map(SchemaInfo.init(name:))
    }
    func listTables(schema: String?) async throws -> [TableInfo] { [] }
    func describeTable(schema: String?, table: String) async throws -> TableDetails {
        throw DBKonnError.unsupported("")
    }
    func listForeignKeys(schema: String?, table: String) async throws -> [ForeignKeyInfo] { [] }
    func objectDDL(schema: String?, name: String, kind: ObjectKind) async throws -> String { "" }
    func beginTransaction() async throws { _ = try await execute(sql: "BEGIN", binds: []) }
    func commitTransaction() async throws { _ = try await execute(sql: "COMMIT", binds: []) }
    func rollbackTransaction() async throws { _ = try await execute(sql: "ROLLBACK", binds: []) }
    var isInTransaction: Bool { pathAtBegin != nil }
    nonisolated func cancelRunningQuery() async {}
    func close() async {}
}

/// Choose `schema`, as the picker does.
private func choose(_ schema: String, on db: any DatabaseConnection) async throws {
    let sql = try #require(QueryContext.contextStatement(engine: db.engine, schema: schema))
    try await db.setSessionContext(sql, schema: schema)
}

/// The schema `t` is found in.
private func read(_ db: any DatabaseConnection) async throws -> String? {
    try await db.execute(sql: "SELECT * FROM t").rows.first?.first?.textValue
}

// MARK: - Reconnecting

@Suite("Session context across reconnects")
struct SessionContextTests {
    @Test("a read lost mid-call is retried in the chosen schema", arguments: [DbEngine.postgres, .mysql])
    func midCallLoss(engine: DbEngine) async throws {
        let server = FakeServer(engine)
        let db = server.connect()
        try await choose("a", on: db)
        #expect(try await read(db) == "a")
        server.last.kill(duringNextStatement: true)
        #expect(try await read(db) == "a")
        // Restored before anything else ran on the new session.
        let first = try #require(server.statements(in: 1).first)
        #expect(first.hasPrefix("SET search_path") || first.hasPrefix("USE"))
    }

    @Test("an unsent write is retried in the chosen schema")
    func unsentWrite() async throws {
        let server = FakeServer()
        let db = server.connect()
        try await choose("a", on: db)
        server.last.kill()
        _ = try await db.execute(sql: "INSERT INTO t VALUES (1)")
        #expect(server.statements(in: 1).last == "INSERT INTO t VALUES (1)")
        #expect(server.statements(in: 1).first?.hasPrefix("SET search_path TO \"a\"") == true)
    }

    @Test("a dead socket found by the idle ping")
    func idlePing() async throws {
        let server = FakeServer()
        let db = server.connect(idle: .zero)
        try await choose("a", on: db)
        server.last.kill()
        #expect(try await read(db) == "a")
        #expect(server.sessionCount == 2)
    }

    @Test("a dead socket found by the keep-alive tick")
    func keepAlive() async throws {
        let server = FakeServer()
        let db = server.connect(idle: .zero)
        try await choose("a", on: db)
        server.last.kill()
        await db.keepAlive()
        #expect(server.sessionCount == 2)
        #expect(server.statements(in: 1).first?.hasPrefix("SET search_path TO \"a\"") == true)
        #expect(try await read(db) == "a")
    }

    @Test("nothing is replayed when nothing was set")
    func untouched() async throws {
        let server = FakeServer()
        let db = server.connect()
        server.last.kill()
        #expect(try await read(db) == "public")
        #expect(server.statements(in: 1) == ["SELECT * FROM t"])
    }

    @Test("a dropped schema fails the statement, until another is chosen", arguments: [DbEngine.postgres, .mysql])
    func failedReplay(engine: DbEngine) async throws {
        let server = FakeServer(engine)
        let db = server.connect()
        try await choose("a", on: db)
        server.drop("a")
        server.last.kill()
        for _ in 0..<2 {
            let error = await #expect(throws: DBKonnError.self) { _ = try await read(db) }
            #expect(error?.errorDescription?.contains("The statement was not run") == true)
        }
        await #expect(throws: DBKonnError.self) { _ = try await db.execute(sql: "INSERT INTO t VALUES (1)") }
        #expect(!server.statements(in: 1).contains { $0.contains(" t") && !$0.contains("current_setting") })
        #expect(await db.sessionContext?.isPending == true)
        // Browsing works, so another schema can be found and chosen.
        #expect(try await db.listSchemas().count == 2)
        try await choose("b", on: db)
        #expect(try await read(db) == "b")
    }

    @Test("a failed keep-alive replay also blocks the next statement")
    func failedKeepAliveReplay() async throws {
        let server = FakeServer()
        let db = server.connect(idle: .zero)
        try await choose("a", on: db)
        server.drop("a")
        server.last.kill()
        await db.keepAlive()
        await #expect(throws: DBKonnError.self) { _ = try await read(db) }
        server.create("a")
        #expect(try await read(db) == "a")
    }

    @Test("choosing a schema on a dead session does not depend on the old one")
    func chooseOnDeadSession() async throws {
        let server = FakeServer()
        let db = server.connect()
        try await choose("a", on: db)
        server.drop("a")
        server.last.kill()
        try await choose("b", on: db)
        #expect(try await read(db) == "b")
    }

    @Test("choosing a schema that does not exist is refused")
    func chooseMissing() async throws {
        let db = FakeServer().connect()
        await #expect(throws: DBKonnError.self) { try await choose("nope", on: db) }
        await #expect(throws: DBKonnError.self) { _ = try await read(db) }
    }

    // MARK: The person's own statements

    @Test("a typed SET search_path or USE is what gets restored")
    func typedStatement() async throws {
        for (engine, sql) in [(DbEngine.postgres, "SET search_path TO b, public"), (.mysql, "USE b")] {
            let server = FakeServer(engine)
            let db = server.connect()
            try await choose("a", on: db)
            _ = try await db.execute(sql: sql)
            #expect(await db.sessionContext?.schemas.first == "b")
            server.last.kill()
            #expect(try await read(db) == "b")
        }
    }

    @Test("a typed SET undone by ROLLBACK is not restored; a committed one is")
    func typedInTransaction() async throws {
        for (end, expected) in [("ROLLBACK", "a"), ("COMMIT", "b")] {
            let server = FakeServer()
            let db = server.connect()
            try await choose("a", on: db)
            for sql in ["BEGIN", "SET search_path TO b", end] { _ = try await db.execute(sql: sql) }
            #expect(await db.sessionContext?.schemas.first == expected)
            #expect(try await read(db) == expected)
            server.last.kill()
            #expect(try await read(db) == expected)
        }
    }

    @Test("a choice made inside a transaction outlives its rollback")
    func chosenInTransaction() async throws {
        let server = FakeServer()
        let db = server.connect()
        try await db.beginTransaction()
        try await choose("a", on: db)
        #expect(try await read(db) == "a")
        try await db.rollbackTransaction()
        #expect(try await read(db) == "a")
    }

    @Test("a lost transaction is reported, and the next statement is in the right schema")
    func lostTransaction() async throws {
        let server = FakeServer()
        let db = server.connect()
        try await choose("a", on: db)
        _ = try await db.execute(sql: "BEGIN")
        _ = try await db.execute(sql: "SET search_path TO b")
        server.last.kill()
        await #expect(throws: DBKonnError.self) { _ = try await read(db) }
        // The server rolled the SET back with the transaction.
        #expect(try await read(db) == "a")
    }

    @Test("ROLLBACK gets through while a schema cannot be selected")
    func rollbackGetsThrough() async throws {
        let db = FakeServer().connect()
        _ = try await db.execute(sql: "BEGIN")
        await #expect(throws: DBKonnError.self) { _ = try await db.execute(sql: "BAD") }
        await #expect(throws: DBKonnError.self) { try await choose("a", on: db) }
        _ = try await db.execute(sql: "ROLLBACK")
        #expect(try await read(db) == "a")
    }

    @Test func effects() {
        func effect(_ sql: String, _ engine: DbEngine = .postgres) -> SessionContext.Effect {
            SessionContext.effect(of: sql, engine: engine)
        }
        #expect(effect("-- hi\nset search_path = x") == .sets)
        #expect(effect("SET SCHEMA 'x'") == .sets)
        #expect(effect("SELECT set_config('search_path', '', false)") == .sets)
        #expect(effect("RESET ALL") == .sets)
        #expect(effect("DISCARD ALL") == .sets)
        // Probing after this would break a following SET TRANSACTION.
        #expect(effect("SET TRANSACTION ISOLATION LEVEL SERIALIZABLE") == .none)
        #expect(effect("rollback to savepoint s") == .endsTransaction)
        #expect(effect("SELECT * FROM t") == .none)
        #expect(effect("use shop", .mysql) == .sets)
        #expect(effect("USE`shop`", .mysql) == .sets)
        #expect(effect("SELECT * FROM t USE INDEX (i)", .mysql) == .none)
        #expect(effect("SELECT 1\nUSE [other]", .mssql) == .sets)
    }
}

// MARK: - The picker

@MainActor
private func session(_ engine: DbEngine, _ db: any DatabaseConnection) async -> ConnectionSession {
    // The app model is gone at once, so nothing here can reach the person's
    // saved connections, workspace or Keychain.
    let session = ConnectionSession(
        config: ConnectionConfig(
            id: "", name: "Fake", engine: engine, host: "", port: nil, username: nil, password: nil,
            database: engine == .mysql ? "public" : "db"),
        connection: db, app: AppModel { _ in throw DBKonnError.unsupported("") })
    await session.refreshSchema()
    return session
}

@MainActor
private func run(_ sql: String, in session: ConnectionSession) async throws -> [StatementOutcome] {
    let tab = QueryTab(session: session, title: "t", sql: sql)
    tab.run(.all)
    for _ in 0..<500 where tab.running { try await Task.sleep(for: .milliseconds(10)) }
    // The state sync follows the last statement.
    try await Task.sleep(for: .milliseconds(50))
    return tab.outcomes
}

@Suite("The schema picker and the connection agree")
@MainActor
struct QueryContextSessionTests {
    private func table(_ outcomes: [StatementOutcome]) -> String? {
        outcomes.last?.result?.rows.first?.first?.textValue
    }

    @Test func pickerSurvivesReconnect() async throws {
        let server = FakeServer()
        let session = await session(.postgres, server.connect())
        #expect(session.selectedSchema == "public")
        session.selectedSchema = "a"
        #expect(table(try await run("SELECT * FROM t", in: session)) == "a")
        server.last.kill()
        #expect(table(try await run("SELECT * FROM t", in: session)) == "a")
        session.selectedSchema = "public"
        #expect(table(try await run("SELECT * FROM t", in: session)) == "public")
    }

    @Test func pickerFollowsTypedStatements() async throws {
        for (engine, sql) in [(DbEngine.postgres, "SET search_path TO b"), (.mysql, "USE b")] {
            let session = await session(engine, FakeServer(engine).connect())
            session.selectedSchema = "a"
            _ = try await run(sql, in: session)
            #expect(session.selectedSchema == "b")
            #expect(table(try await run("SELECT * FROM t", in: session)) == "b")
        }
    }

    @Test func pickerFollowsARollback() async throws {
        let session = await session(.postgres, FakeServer().connect())
        session.selectedSchema = "a"
        _ = try await run("BEGIN; SET search_path TO b", in: session)
        #expect(session.selectedSchema == "b")
        await session.rollback()
        #expect(session.selectedSchema == "a")
        #expect(table(try await run("SELECT * FROM t", in: session)) == "a")
    }

    @Test func emptyPathGoesBackToThePicker() async throws {
        let session = await session(.postgres, FakeServer().connect())
        session.selectedSchema = "a"
        _ = try await run("SET search_path TO nope", in: session)
        #expect(session.selectedSchema == "a")
        #expect(table(try await run("SELECT * FROM t", in: session)) == "a")
    }

    @Test func droppedSchemaIsReportedAndAnotherCanBeChosen() async throws {
        let server = FakeServer()
        let db = server.connect()
        let session = await session(.postgres, db)
        session.selectedSchema = "a"
        _ = try await run("SELECT * FROM t", in: session)
        server.drop("a")
        server.last.kill()
        #expect(try await run("SELECT * FROM t", in: session).last?.error?.contains("was not run") == true)
        session.selectedSchema = "b"
        // Lifted by the choice itself, so grids work without a query run.
        for _ in 0..<200 where await db.sessionContext?.isPending == true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await read(db) == "b")
    }

    @Test func abortedTransactionCanStillBeRolledBack() async throws {
        let session = await session(.postgres, FakeServer().connect())
        _ = try await run("BEGIN; BAD", in: session)
        session.selectedSchema = "a"
        let outcomes = try await run("ROLLBACK; SELECT * FROM t", in: session)
        #expect(outcomes.allSatisfy { $0.error == nil })
        #expect(table(outcomes) == "a")
    }

    /// A script run right after picking a schema, before any query applied it.
    @Test func scriptsRunInThePickedSchema() async throws {
        let server = FakeServer()
        let session = await session(.postgres, server.connect())
        session.selectedSchema = "a"
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sql")
        try "INSERT INTO t VALUES (1);".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await session.runImportScript(url: url, encoding: .utf8, stopOnError: true) { _ in }
        let log = server.statements(in: 0)
        let set = try #require(log.firstIndex { $0.hasPrefix("SET search_path TO \"a\"") })
        let insert = try #require(log.firstIndex { $0.hasPrefix("INSERT") })
        #expect(set < insert)
    }

    @Test func loadMoreRefusesAnotherSchema() async throws {
        let cap = QueryLimits.rowCap
        QueryLimits.rowCap = 1
        defer { QueryLimits.rowCap = cap }
        let session = await session(.postgres, FakeServer().connect())
        session.selectedSchema = "a"
        let tab = QueryTab(session: session, title: "t", sql: "SELECT * FROM t ORDER BY 1")
        func settle() async throws {
            for _ in 0..<500 where tab.running { try await Task.sleep(for: .milliseconds(10)) }
        }
        tab.run(.all)
        try await settle()
        #expect(tab.selectedOutcome?.result?.rows.count == 1)
        tab.loadMore()
        try await settle()
        #expect(tab.selectedOutcome?.result?.rows.count == 2)
        session.selectedSchema = "b"
        tab.loadMore()
        try await settle()
        #expect(tab.selectedOutcome?.result?.rows == [[.text("a")], [.text("a")]])
    }

    @Test func anotherDatabaseStartsUntouched() async throws {
        let session = await session(.postgres, FakeServer().connect())
        session.selectedSchema = "a"
        _ = try await run("SELECT * FROM t", in: session)
        let other = FakeServer()
        session.replaceConnection(other.connect(), database: "other")
        // Same schema name, new connection: it must be sent again.
        #expect(table(try await run("SELECT * FROM t", in: session)) == "a")
        #expect(other.statements(in: 0).contains { $0.hasPrefix("SET search_path TO \"a\"") })
    }
}

// MARK: - Live servers

/// Two schemas with a same-named table, and the session killed by the server.
private func checkLive(_ config: ConnectionConfig, quote: String, kill: String, pid: String) async throws {
    let engine = config.engine
    let admin = try await DriverFactory.connectOnce(config)
    let (a, b) = ("dbkonn_ctx_a", "dbkonn_ctx_b")
    let cascade = engine == .postgres ? " CASCADE" : ""
    // The server's default holds the table too, so a lost context would show.
    let home = engine == .postgres ? "public" : try #require(config.database)
    let decoy = "\(quote)\(home)\(quote).dbkonn_ctx_t"
    func cleanUp() async {
        for schema in [a, b] { _ = try? await admin.execute(sql: "DROP SCHEMA IF EXISTS \(schema)\(cascade)") }
        _ = try? await admin.execute(sql: "DROP TABLE IF EXISTS \(decoy)")
    }
    await cleanUp()
    for (place, name) in [("\(a).dbkonn_ctx_t", a), ("\(b).dbkonn_ctx_t", b), (decoy, "default")] {
        if name != "default" { _ = try await admin.execute(sql: "CREATE SCHEMA \(name)") }
        _ = try await admin.execute(sql: "CREATE TABLE \(place) (name VARCHAR(40))")
        _ = try await admin.execute(sql: "INSERT INTO \(place) VALUES ('\(name)')")
    }

    let first = try await DriverFactory.connectOnce(config)
    let db = ResilientConnection(engine: engine, connection: first, idleCheckAfter: .seconds(45), keepAliveAfter: .zero) {
        try await DriverFactory.connectOnce(config)
    }
    func table() async throws -> String? {
        try await db.execute(sql: "SELECT name FROM dbkonn_ctx_t").rows.first?.first?.textValue
    }
    func session() async throws -> Int64 {
        try #require(try await db.execute(sql: pid).rows.first?.first?.integerValue)
    }
    func killSession() async throws {
        let id = try await session()
        _ = try await admin.execute(sql: kill.replacingOccurrences(of: "?", with: "\(id)"))
        try await Task.sleep(for: .milliseconds(300))
    }

    do {
        #expect(try await table() == "default")
        try await choose(a, on: db)
        #expect(try await table() == a)

        // Dead before the call.
        let before = try await session()
        try await killSession()
        #expect(try await table() == a)
        #expect(try await session() != before)

        // Dead during the call.
        let sleep = engine == .postgres ? "pg_sleep(1.5)::text" : "SLEEP(1.5)"
        let running = try await session()
        async let slow = db.execute(sql: "SELECT name, \(sleep) FROM dbkonn_ctx_t")
        try await Task.sleep(for: .milliseconds(400))
        _ = try await admin.execute(sql: kill.replacingOccurrences(of: "?", with: "\(running)"))
        #expect(try await slow.rows.first?.first?.textValue == a)
        #expect(try await session() != running)

        // Found by the keep-alive tick.
        try await killSession()
        await db.keepAlive()
        #expect(try await table() == a)

        // A typed statement, and a write.
        _ = try await db.execute(sql: engine == .postgres ? "SET search_path TO \(b)" : "USE \(b)")
        try await killSession()
        _ = try await db.execute(sql: "INSERT INTO dbkonn_ctx_t VALUES ('written')")
        let written = try await admin.execute(sql: "SELECT COUNT(*) FROM \(b).dbkonn_ctx_t")
        #expect(written.rows.first?.first?.integerValue == 2)

        // Choosing inside a transaction that is rolled back.
        try await db.beginTransaction()
        try await choose(a, on: db)
        try await db.rollbackTransaction()
        #expect(try await table() == a)

        // Typed inside a transaction that is rolled back (USE is not undone).
        try await db.beginTransaction()
        _ = try await db.execute(sql: engine == .postgres ? "SET search_path TO \(b)" : "USE \(b)")
        try await db.rollbackTransaction()
        #expect(try await table() == (engine == .postgres ? a : b))

        // The schema is gone when the session is replaced.
        try await choose(a, on: db)
        let doomed = try await session()
        _ = try await admin.execute(sql: "DROP SCHEMA \(a)\(cascade)")
        _ = try await admin.execute(sql: kill.replacingOccurrences(of: "?", with: "\(doomed)"))
        try await Task.sleep(for: .milliseconds(300))
        let error = await #expect(throws: DBKonnError.self) { _ = try await table() }
        #expect(error?.errorDescription?.contains("The statement was not run") == true)
        #expect(try await db.listSchemas().contains { $0.name == b })
        try await choose(b, on: db)
        #expect(try await table() == b)
    } catch {
        Issue.record(error)
    }
    await db.close()
    await cleanUp()
    await admin.close()
}

@Suite(
    "Session context on a live Postgres", .serialized,
    .enabled(if: PostgresTestConfig.config != nil, "set TEST_PG_HOST / TEST_PG_USER to enable"))
struct PostgresSessionContextTests {
    @Test func survivesATerminatedBackend() async throws {
        try await checkLive(
            PostgresTestConfig.config!, quote: "\"", kill: "SELECT pg_terminate_backend(?)",
            pid: "SELECT pg_backend_pid()")
    }
}

@Suite(
    "Session context on a live MySQL", .serialized,
    .enabled(if: MySQLTestConfig.config != nil, "set TEST_MYSQL_HOST / TEST_MYSQL_USER to enable"))
struct MySQLSessionContextTests {
    @Test func survivesAKilledSession() async throws {
        try await checkLive(MySQLTestConfig.config!, quote: "`", kill: "KILL ?", pid: "SELECT CONNECTION_ID()")
    }
}
