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
/// - **The schema or database names resolve in is carried over.** A new
///   session starts in the server's default, where a same-named table may
///   live, so the ``SessionContext`` is restored before the session is used.
///   When it cannot be, statements fail instead of running somewhere else.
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

    // The session context. `nil` until something sets one: the server's
    // default, which a new session has anyway.

    /// What a new session must be put in. A change inside a Postgres
    /// transaction counts once it is committed; one made through
    /// ``setSessionContext(_:schema:)`` counts at once.
    private var context: SessionContext?
    /// What the current session was last seen to be in.
    private var liveContext: SessionContext?
    /// ``context`` is not in effect; see ``restoreContext(on:)``.
    private var contextPending = false
    /// ``context`` came from ``setSessionContext(_:schema:)``.
    private var contextChosen = false
    /// The context changed, or was chosen, in the open Postgres transaction.
    private var changedInTransaction = false
    private var chosenInTransaction = false

    /// Silence after which the next call pings first.
    public static let idleCheckAfter: Duration = .seconds(45)
    /// How long a ping may take before the socket is declared dead.
    public static let pingTimeout: Duration = .seconds(8)
    /// How long a new session may take to restore the context.
    static let restoreTimeout: Duration = .seconds(15)

    /// Silence after which a keep-alive tick pings.
    static let keepAliveAfter: Duration = .seconds(25)
    private let idleCheckAfter: Duration
    private let keepAliveAfter: Duration

    public init(engine: DbEngine, connection: any DatabaseConnection, open: @escaping Opener) {
        self.init(
            engine: engine, connection: connection, idleCheckAfter: Self.idleCheckAfter,
            keepAliveAfter: Self.keepAliveAfter, open: open)
    }

    /// With other quiet spells, for tests.
    init(
        engine: DbEngine, connection: any DatabaseConnection, idleCheckAfter: Duration, keepAliveAfter: Duration,
        open: @escaping Opener
    ) {
        self.idleCheckAfter = idleCheckAfter
        self.keepAliveAfter = keepAliveAfter
        self.engine = engine
        self.open = open
        current = connection
        cancelTarget = NIOLockedValueBox(connection)
    }

    // MARK: - The retry loop

    private enum Retry { case always, ifUnsent }

    /// - Parameter resolvesNames: whether `body` depends on the session
    ///   context, and so must not run while that is not in effect.
    private func run<T: Sendable>(
        _ retry: Retry, resolvesNames: Bool = false,
        _ body: @Sendable (any DatabaseConnection) async throws -> T
    ) async throws -> T {
        guard !closed else { throw DBKonnError.connection("The connection is closed") }
        try await checkIfIdle()
        let connection = current
        let started = generation
        do {
            if resolvesNames { try await restoreContext(on: connection) }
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
            let replacement = current
            if resolvesNames { try await restoreContext(on: replacement) }
            let value = try await body(replacement)
            lastActivity = .now
            knownInTransaction = await replacement.isInTransaction
            return value
        }
    }

    /// After a quiet spell, prove the socket is alive before trusting it
    /// with a statement. Skipped inside a transaction: reconnecting there
    /// would lose it, and the failure path reports that properly.
    private func checkIfIdle() async throws {
        guard !knownInTransaction, ContinuousClock.now - lastActivity > idleCheckAfter else { return }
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
        let task = Task { try await self.openReplacement() }
        reconnecting = task
        defer { reconnecting = nil }
        try await task.value
    }

    /// Open a session and put it in the wanted context, then use it.
    private func openReplacement() async throws {
        let fresh = try await open()
        let wanted = context
        var restored: SessionContext?
        if let wanted {
            do {
                restored = try await Deadline.run(
                    Self.restoreTimeout, onTimeout: DBKonnError.connectionLost("timed out selecting the schema")
                ) { try await wanted.apply(to: fresh) }
            } catch let error as DBKonnError where !error.isConnectionLoss {
                // The server is fine but refuses the context (the schema was
                // dropped). Use the session, so the sidebar works and another
                // schema can be chosen; statements fail until then.
                restored = nil
            } catch {
                Task.detached { await fresh.close() }
                throw error
            }
        }
        guard !closed else {
            Task.detached { await fresh.close() }
            throw DBKonnError.connection("The connection is closed")
        }
        install(fresh)
        liveContext = restored
        // Another context may have been chosen while this one was applied.
        contextPending = context != nil && (restored == nil || context != wanted)
    }

    private func install(_ connection: any DatabaseConnection) {
        let old = current
        current = connection
        cancelTarget.withLockedValue { $0 = connection }
        generation += 1
        knownInTransaction = false
        changedInTransaction = false
        chosenInTransaction = false
        lastActivity = .now
        // The old session is dead or dying; closing it may wait on a socket
        // that never answers, so do not make the caller wait too.
        Task.detached { await old.close() }
    }

    /// A keep-alive tick: ping if idle, reconnect if dead. Never throws;
    /// the next real call reports a server that stays unreachable.
    public func keepAlive() async {
        guard !closed, !knownInTransaction, ContinuousClock.now - lastActivity > keepAliveAfter else { return }
        let started = generation
        if await ping(current) {
            lastActivity = .now
        } else {
            try? await reconnect(after: started)
        }
    }

    // MARK: - Session context

    /// Put the pending context in effect, or throw: nothing that resolves
    /// names may run without it.
    private func restoreContext(on connection: any DatabaseConnection) async throws {
        while contextPending, let wanted = context {
            let now: SessionContext
            do {
                now = try await wanted.apply(to: connection)
            } catch let error as DBKonnError where error.isConnectionLoss {
                // The statement this was for has not been sent.
                throw DBKonnError.connectionLostBeforeSending
            }
            // Chosen anew, or the session replaced, meanwhile: look again.
            guard context == wanted, connection === current else {
                if connection !== current { throw DBKonnError.connectionLostBeforeSending }
                continue
            }
            context?.value = now.value
            liveContext = now
            contextPending = false
            if engine == .postgres, knownInTransaction {
                changedInTransaction = true
                chosenInTransaction = contextChosen
            }
        }
    }

    public func setSessionContext(_ sql: String, schema: String) async throws {
        // Wanted from here on, so a reconnect on the way restores this one
        // and not the context being left (whose schema may be gone).
        context = SessionContext(value: schema, schemas: [schema], sql: sql)
        contextChosen = true
        contextPending = true
        try await run(.always, resolvesNames: true) { _ in }
    }

    public var sessionContext: SessionContext? {
        guard contextPending, var wanted = context else { return liveContext }
        wanted.isPending = true
        return wanted
    }

    /// Run a statement that may change the context, and follow the change:
    /// a person's own `SET search_path` or `USE` must survive a reconnect too.
    private func execute(
        _ sql: String, following body: @escaping @Sendable (any DatabaseConnection) async throws -> QueryResult
    ) async throws -> QueryResult {
        let retry: Retry = Self.isReadOnly(sql) ? .always : .ifUnsent
        let effect = SessionContext.effect(of: sql, engine: engine)
        let ends = effect == .endsTransaction
        guard effect == .sets || (ends && changedInTransaction) else {
            return try await run(retry, resolvesNames: !ends, body)
        }
        let (result, seen, connection) = try await run(retry, resolvesNames: !ends) { connection in
            let result: Result<QueryResult, any Error>
            do {
                result = .success(try await body(connection))
            } catch let error as DBKonnError where error.isConnectionLoss {
                throw error
            } catch {
                // A SQL Server batch can fail after its `USE` took effect.
                result = .failure(error)
            }
            return (result, try await SessionContext.readAfterStatement(from: connection), connection)
        }
        if let seen { follow(seen, on: connection, transactionEnded: ends) }
        return try result.get()
    }

    private func follow(_ seen: SessionContext, on connection: any DatabaseConnection, transactionEnded: Bool) {
        let before = liveContext
        liveContext = seen
        let inTransaction = engine == .postgres && knownInTransaction
        defer {
            if inTransaction {
                changedInTransaction = true
            } else {
                changedInTransaction = false
                chosenInTransaction = false
            }
        }
        // A context chosen meanwhile, or still waiting to be put back, wins.
        guard !contextPending else { return }
        if transactionEnded, chosenInTransaction, seen.value != before?.value, seen.value != context?.value {
            // The rollback took the chosen context with it. The choice was
            // not part of the person's transaction: put it back.
            contextPending = true
            return
        }
        // Until the transaction commits, a lost session means a rollback.
        guard !inTransaction else { return }
        if seen.value != context?.value {
            context = seen
            contextChosen = false
        }
        // The session was replaced while the statement's result was on its
        // way: the new one does not have this context.
        contextPending = connection !== current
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
        try await run(.always, resolvesNames: schema == nil) { try await $0.listTables(schema: schema) }
    }

    public func describeTable(schema: String?, table: String) async throws -> TableDetails {
        try await run(.always, resolvesNames: schema == nil) {
            try await $0.describeTable(schema: schema, table: table)
        }
    }

    public func listForeignKeys(schema: String?, table: String) async throws -> [ForeignKeyInfo] {
        try await run(.always, resolvesNames: schema == nil) {
            try await $0.listForeignKeys(schema: schema, table: table)
        }
    }

    public func schemaStructure(
        schema: String?, tables: [String], progress: @escaping @Sendable (Int, Int) async -> Void
    ) async throws -> [TableStructure] {
        try await run(.always, resolvesNames: schema == nil) {
            try await $0.schemaStructure(schema: schema, tables: tables, progress: progress)
        }
    }

    public func execute(sql: String, binds: [RowValue]) async throws -> QueryResult {
        try await execute(sql) { try await $0.execute(sql: sql, binds: binds) }
    }

    public func execute(sql: String, binds: [RowValue], maxRows: Int?) async throws -> QueryResult {
        try await execute(sql) { try await $0.execute(sql: sql, binds: binds, maxRows: maxRows) }
    }

    public func objectDDL(schema: String?, name: String, kind: ObjectKind) async throws -> String {
        try await run(.always, resolvesNames: schema == nil) {
            try await $0.objectDDL(schema: schema, name: name, kind: kind)
        }
    }

    public func beginTransaction() async throws {
        try await run(.ifUnsent) { try await $0.beginTransaction() }
    }

    public func commitTransaction() async throws {
        _ = try await execute("COMMIT") {
            try await $0.commitTransaction()
            return QueryResult(executionTimeMs: 0)
        }
    }

    public func rollbackTransaction() async throws {
        _ = try await execute("ROLLBACK") {
            try await $0.rollbackTransaction()
            return QueryResult(executionTimeMs: 0)
        }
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
