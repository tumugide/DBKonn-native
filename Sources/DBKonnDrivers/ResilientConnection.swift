import DBKonnCore
import Foundation
import NIOConcurrencyHelpers

/// A network connection that survives the server dropping it.
///
/// Servers close idle sessions (`wait_timeout`, a proxy's idle limit, a NAT
/// table expiring), and a Mac that slept wakes up with half-open sockets.
/// DataGrip and TablePlus hide this: the next action reconnects. This wrapper
/// does the same around any driver:
///
/// - **Before a call, after a quiet spell,** it pings with a short deadline,
///   so a dead socket is found in seconds instead of when TCP gives up.
/// - **When a call fails because the session is gone,** it reconnects once.
///   The call is retried when that is certainly safe: metadata reads, reads,
///   and anything the driver reports it never sent. A write that may have
///   reached the server is not replayed; the person is told to run it again.
/// - **An open transaction is never papered over.** The server rolled it back
///   when the session died, so that is reported, not silently continued in a
///   new session.
public actor ResilientConnection: DatabaseConnection, KeepAlive {
    public nonisolated let engine: DbEngine
    public typealias Opener = @Sendable () async throws -> any DatabaseConnection

    private let open: Opener
    private var current: any DatabaseConnection
    /// The connection to cancel on, readable without the actor (which is
    /// busy running the statement being cancelled).
    private nonisolated let cancelTarget: NIOLockedValueBox<any DatabaseConnection>
    private var generation = 0
    private var reconnecting: Task<Void, any Error>?
    private var lastActivity = ContinuousClock.now
    private var knownInTransaction = false
    private var closed = false

    /// Silence after which the next call pings first.
    public static let idleCheckAfter: Duration = .seconds(45)
    /// How long a ping may take before the socket is declared dead.
    public static let pingTimeout: Duration = .seconds(8)

    public init(engine: DbEngine, connection: any DatabaseConnection, open: @escaping Opener) {
        self.engine = engine
        self.open = open
        current = connection
        cancelTarget = NIOLockedValueBox(connection)
    }

    // MARK: - The retry loop

    private enum Retry { case always, ifUnsent }

    private func run<T: Sendable>(
        _ retry: Retry, _ body: @Sendable (any DatabaseConnection) async throws -> T
    ) async throws -> T {
        guard !closed else { throw DBKonnError.connection("The connection is closed") }
        try await checkIfIdle()
        let connection = current
        let started = generation
        do {
            let value = try await body(connection)
            lastActivity = .now
            knownInTransaction = await connection.isInTransaction
            return value
        } catch let error as DBKonnError where error.isConnectionLoss && !closed {
            let lostTransaction = knownInTransaction
            try await reconnect(after: started)
            if lostTransaction {
                throw DBKonnError.connection("""
                    The connection to the server was lost, and the server rolled back the open transaction. \
                    DBKonn reconnected; start the transaction again.
                    """)
            }
            guard retry == .always || error == .connectionLostBeforeSending else {
                throw DBKonnError.connection("""
                    The connection to the server was lost while the statement was running, so it may or may \
                    not have been applied. DBKonn reconnected; check, then run it again.
                    """)
            }
            let value = try await body(current)
            lastActivity = .now
            knownInTransaction = await current.isInTransaction
            return value
        }
    }

    /// After a quiet spell, prove the socket is alive before trusting it
    /// with a statement. Skipped inside a transaction: reconnecting there
    /// would lose it, and the failure path reports that properly.
    private func checkIfIdle() async throws {
        guard !knownInTransaction, ContinuousClock.now - lastActivity > Self.idleCheckAfter else { return }
        let started = generation
        if !(await ping(current)) { try await reconnect(after: started) }
        lastActivity = .now
    }

    private func ping(_ connection: any DatabaseConnection) async -> Bool {
        do {
            try await Deadline.run(Self.pingTimeout, onTimeout: DBKonnError.connectionLost("ping timed out")) {
                try await connection.testConnection()
            }
            return true
        } catch {
            return false
        }
    }

    /// Replace the connection, once per loss: concurrent callers that saw
    /// the same dead connection share one reconnect.
    private func reconnect(after started: Int) async throws {
        if started != generation { return }
        if let reconnecting { return try await reconnecting.value }
        let open = self.open
        let task = Task { try await self.install(open()) }
        reconnecting = task
        defer { reconnecting = nil }
        try await task.value
    }

    private func install(_ connection: any DatabaseConnection) async {
        let old = current
        current = connection
        cancelTarget.withLockedValue { $0 = connection }
        generation += 1
        knownInTransaction = false
        lastActivity = .now
        // The old session is dead or dying; closing it may wait on a socket
        // that never answers, so do not make the caller wait too.
        Task.detached { await old.close() }
    }

    /// A keep-alive tick: ping if idle, reconnect if dead. Never throws;
    /// the next real call reports a server that stays unreachable.
    public func keepAlive() async {
        guard !closed, !knownInTransaction, ContinuousClock.now - lastActivity > .seconds(25) else { return }
        let started = generation
        if await ping(current) {
            lastActivity = .now
        } else {
            try? await reconnect(after: started)
        }
    }

    // MARK: - DatabaseConnection

    public func testConnection() async throws {
        try await run(.always) { try await $0.testConnection() }
    }

    public func listDatabases() async throws -> [String] {
        try await run(.always) { try await $0.listDatabases() }
    }

    public func createDatabase(_ name: String) async throws {
        try await run(.ifUnsent) { try await $0.createDatabase(name) }
    }

    public func listSchemas() async throws -> [SchemaInfo] {
        try await run(.always) { try await $0.listSchemas() }
    }

    public func listTables(schema: String?) async throws -> [TableInfo] {
        try await run(.always) { try await $0.listTables(schema: schema) }
    }

    public func describeTable(schema: String?, table: String) async throws -> TableDetails {
        try await run(.always) { try await $0.describeTable(schema: schema, table: table) }
    }

    public func listForeignKeys(schema: String?, table: String) async throws -> [ForeignKeyInfo] {
        try await run(.always) { try await $0.listForeignKeys(schema: schema, table: table) }
    }

    public func schemaStructure(
        schema: String?, tables: [String], progress: @escaping @Sendable (Int, Int) async -> Void
    ) async throws -> [TableStructure] {
        try await run(.always) { try await $0.schemaStructure(schema: schema, tables: tables, progress: progress) }
    }

    public func execute(sql: String, binds: [RowValue]) async throws -> QueryResult {
        try await run(Self.isReadOnly(sql) ? .always : .ifUnsent) {
            try await $0.execute(sql: sql, binds: binds)
        }
    }

    public func execute(sql: String, binds: [RowValue], maxRows: Int?) async throws -> QueryResult {
        try await run(Self.isReadOnly(sql) ? .always : .ifUnsent) {
            try await $0.execute(sql: sql, binds: binds, maxRows: maxRows)
        }
    }

    public func objectDDL(schema: String?, name: String, kind: ObjectKind) async throws -> String {
        try await run(.always) { try await $0.objectDDL(schema: schema, name: name, kind: kind) }
    }

    public func beginTransaction() async throws {
        try await run(.ifUnsent) { try await $0.beginTransaction() }
    }

    public func commitTransaction() async throws {
        try await run(.ifUnsent) { try await $0.commitTransaction() }
    }

    public func rollbackTransaction() async throws {
        try await run(.ifUnsent) { try await $0.rollbackTransaction() }
    }

    /// As of the last call. Every call refreshes it from the driver, which
    /// follows the server's own transaction state (an editor `BEGIN` too).
    public var isInTransaction: Bool { knownInTransaction }

    public nonisolated func cancelRunningQuery() async {
        await cancelTarget.withLockedValue { $0 }.cancelRunningQuery()
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        reconnecting?.cancel()
        await current.close()
    }

    /// Statements that only read, so replaying one on a new session is
    /// harmless. Deliberately narrow: `CALL`/`EXEC` and anything that is not
    /// clearly a query are treated as writes.
    static func isReadOnly(_ sql: String) -> Bool {
        let lower = StatementClassifier.stripLeadingNoise(sql).lowercased()
        let leading = lower.prefix { $0.isLetter }
        guard ["select", "show", "explain", "describe", "desc", "pragma", "values", "table"].contains(String(leading))
        else { return false }
        // `SELECT … INTO` creates a table on Postgres and SQL Server; a
        // locking read only makes sense inside a transaction anyway.
        return !lower.contains(" into ") && !lower.contains("for update")
    }
}
