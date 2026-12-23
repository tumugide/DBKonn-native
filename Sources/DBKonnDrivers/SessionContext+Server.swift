import DBKonnCore
import Foundation

/// Reading, restoring and watching a session's ``SessionContext``.
extension SessionContext {
    /// What a statement can do to the context.
    enum Effect { case none, sets, endsTransaction }

    /// Judged from the text. Too many `sets` only cost a round trip.
    static func effect(of sql: String, engine: DbEngine) -> Effect {
        let lower = StatementClassifier.stripLeadingNoise(sql).lowercased()
        let words = lower.split(maxSplits: 6, whereSeparator: { !($0.isLetter || $0 == "_") }).prefix(6)
        let leading = words.first ?? ""
        switch engine {
        case .postgres:
            if StatementClassifier.endsTransaction(sql) { return .endsTransaction }
            if lower.contains("search_path") || leading == "discard" { return .sets }
            // `SET SCHEMA 'x'` is another spelling of `SET search_path`.
            if leading == "set", words.contains("schema") { return .sets }
            if leading == "reset", words.contains("all") { return .sets }
            return .none
        case .mysql, .mssql:
            // Neither engine's `USE` is undone by a rollback. SQL Server gets
            // whole batches, so look at the start of every line.
            return lower.range(of: #"(?m)(^|;)\s*use[\s`\[]"#, options: .regularExpression) == nil ? .none : .sets
        case .sqlite:
            return .none
        }
    }

    /// Ask the server for the context in effect. `nil` when there is none to
    /// speak of (no current database).
    static func read(from connection: any DatabaseConnection) async throws -> SessionContext? {
        switch connection.engine {
        case .postgres:
            let row = try await connection.execute(sql: """
                SELECT pg_catalog.current_setting('search_path'), \
                pg_catalog.array_to_json(pg_catalog.current_schemas(false))::text
                """).rows.first
            guard let row, row.count == 2, let path = row[0].textValue, let json = row[1].textValue else { return nil }
            let schemas = try JSONDecoder().decode([String].self, from: Data(json.utf8))
            return SessionContext(
                value: path, schemas: schemas,
                sql: "SELECT pg_catalog.set_config('search_path', $1, false)", binds: [.text(path)])
        case .mysql, .mssql:
            let sql = connection.engine == .mysql ? "SELECT DATABASE()" : "SELECT DB_NAME()"
            guard let name = try await connection.execute(sql: sql).rows.first?.first?.textValue else { return nil }
            return SessionContext(
                value: name, schemas: [name], sql: "USE \(SQLQuoting.quoteIdentifier(connection.engine, name))")
        case .sqlite:
            return nil
        }
    }

    /// ``read(from:)`` right after a statement that may have changed the
    /// context. Not cancelled with that statement, whose cancel request can
    /// also arrive late and hit this read: hence the second try.
    ///
    /// Throws only when the session is gone, and never as "before sending":
    /// the statement before this read did run.
    static func readAfterStatement(from connection: any DatabaseConnection) async throws -> SessionContext? {
        try await Task {
            for _ in 0..<2 {
                do {
                    return try await read(from: connection)
                } catch let error as DBKonnError where error.isConnectionLoss {
                    throw DBKonnError.connectionLost()
                } catch {
                    // Refused, e.g. inside an aborted transaction.
                }
            }
            return nil
        }.value
    }

    /// Put the context in effect on `connection`, and check that it is:
    /// Postgres accepts a `search_path` of schemas that do not exist and
    /// then silently resolves names in the next one.
    ///
    /// - Returns: the context as the server reports it.
    func apply(to connection: any DatabaseConnection) async throws -> SessionContext {
        do {
            _ = try await connection.execute(sql: sql, binds: binds)
            guard let now = try await Self.read(from: connection) else {
                throw DBKonnError.query("the server reports none in effect")
            }
            if connection.engine == .postgres, let missing = schemas.first(where: { !now.schemas.contains($0) }) {
                throw DBKonnError.query("schema \"\(missing)\" does not exist, or this login may not use it")
            }
            return now
        } catch let error as DBKonnError where error.isConnectionLoss {
            throw error
        } catch {
            let reason = switch error {
            case DBKonnError.query(let m), DBKonnError.driver(let m): m
            default: error.localizedDescription
            }
            let what = connection.engine == .postgres ? "schema" : "database"
            throw DBKonnError.query("""
                The statement was not run, because the \(what) it should run in could not be selected: \(reason). \
                Choose another \(what), then run it again.
                """)
        }
    }
}
