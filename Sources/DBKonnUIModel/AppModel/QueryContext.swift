import DBKonnCore
import Foundation

/// Which database and schema a query tab runs against.
///
/// MySQL's schema is its database (`USE`); Postgres' is the `search_path`;
/// SQL Server has no per-connection default schema to set (see
/// ``schemaEffect(_:)``), and SQLite has no schemas. Switching a *database* reconnects (see
/// ``ConnectionSession/switchDatabasePreservingQueries(_:)``).
public enum QueryContext {
    /// The statement that makes `schema` the one unqualified names resolve in,
    /// or `nil` where the engine has no such statement.
    public static func contextStatement(engine: DbEngine, schema: String?) -> String? {
        guard let schema, !schema.isEmpty else { return nil }
        switch engine {
        case .postgres:
            let quoted = SQLQuoting.quoteIdentifier(.postgres, schema)
            // Keep `public` reachable: extensions install their functions there.
            return schema == "public" ? "SET search_path TO \(quoted)" : "SET search_path TO \(quoted), \"public\""
        case .mysql:
            return "USE \(SQLQuoting.quoteIdentifier(.mysql, schema))"
        case .mssql, .sqlite:
            return nil
        }
    }

    /// What choosing a schema in the picker does to a query.
    public enum SchemaEffect: Sendable, Equatable {
        /// The next run resolves unqualified names there (`search_path`, `USE`).
        case resolvesNames
        /// Only the sidebar and completion follow. The server offers no
        /// per-session default schema (SQL Server's belongs to the login's
        /// database user), so unqualified names keep resolving as before.
        case browsingOnly
        case none
    }

    public static func schemaEffect(_ engine: DbEngine) -> SchemaEffect {
        switch engine {
        case .postgres, .mysql: .resolvesNames
        case .mssql: .browsingOnly
        case .sqlite: .none
        }
    }

    /// Tooltip for the schema menu; says exactly what the choice does.
    public static func schemaHelp(engine: DbEngine, current: String?) -> String {
        let name = current ?? "none"
        switch engine {
        case .mysql: return "Database: \(name). Queries run against it; the sidebar follows."
        case .postgres:
            return "Schema: \(name). Queries resolve table names here (search_path), and the sidebar follows."
        case .mssql:
            return """
                Browsing schema: \(name). Scopes the sidebar and completion only. SQL Server has no per-session \
                default schema: unqualified names resolve in your login's default schema (usually dbo), so write \
                \(name == "none" ? "schema" : name).table to reach other schemas.
                """
        case .sqlite: return ""
        }
    }

    /// Whether the picker offers a database list (a server-level switch).
    public static func offersDatabases(_ engine: DbEngine) -> Bool {
        engine == .postgres || engine == .mssql
    }

    /// Whether the picker offers a schema list.
    public static func offersSchemas(_ engine: DbEngine) -> Bool { engine != .sqlite }
}

/// What a session knows about the schema its connection resolves names in.
/// The connection itself keeps the setting across reconnects and rollbacks.
enum QueryContextState: Equatable {
    /// Nothing was set: the server's default for a new session.
    case untouched
    /// The picker and the connection agree on this schema.
    case settled(String)
    /// The connection is somewhere the picker cannot show, or refused the
    /// picker's schema: set it again before the next query.
    case unsettled
}

extension ConnectionSession {
    /// A fresh connection starts in the default schema (MySQL: the
    /// configured database), so that is what needs no statement.
    private var baselineSchema: String? {
        engine == .mysql ? config.database : TableQueryBuilder.defaultSchema(for: engine)
    }

    /// Make the chosen schema the one this connection's queries resolve in.
    /// Sent once per change, so a `SET search_path` the person typed is not
    /// overwritten on every run.
    ///
    /// - Throws: when the schema cannot be selected. A query must not run
    ///   then: it could reach a same-named table in another schema.
    func applyQueryContext() async throws {
        guard let schema = selectedSchema,
            let statement = QueryContext.contextStatement(engine: engine, schema: schema)
        else { return }
        switch queryContextState {
        case .untouched where schema == baselineSchema: return
        case .settled(schema): return
        default: break
        }
        let connection = self.connection
        do {
            try await connection.setSessionContext(statement, schema: schema)
            if connection === self.connection { queryContextState = .settled(schema) }
        } catch {
            if connection === self.connection { queryContextState = .unsettled }
            throw error
        }
    }

    /// Let the picker follow a `SET search_path` or `USE` the person ran (or
    /// a rollback of one), so it never names a schema not in effect.
    func followSessionContext() async {
        let connection = self.connection
        guard QueryContext.schemaEffect(engine) == .resolvesNames,
            let context = await connection.sessionContext, connection === self.connection
        else { return }
        let settled: String?
        switch queryContextState {
        case .untouched: settled = baselineSchema
        case .settled(let schema): settled = schema
        case .unsettled: return
        }
        // Another schema was picked meanwhile; the next query applies it.
        guard selectedSchema == settled else { return }
        guard let current = context.schemas.first else {
            // An empty path (a pg_dump script leaves one) or schemas that do
            // not exist: nothing to show, so go back to the picker's.
            queryContextState = .unsettled
            return
        }
        // MySQL may report the name in another case than it lists it in.
        let name = schemas.first { $0.name == current }?.name
            ?? (engine == .mysql ? schemas.first { $0.name.caseInsensitiveCompare(current) == .orderedSame }?.name : nil)
            ?? current
        queryContextState = .settled(name)
        if selectedSchema != name { selectedSchema = name }
    }

    /// While a schema could not be restored, the connection refuses every
    /// statement, the grids' included. A new choice in the picker lifts that
    /// at once instead of at the next query.
    func replaceFailedQueryContext() async {
        guard await connection.sessionContext?.isPending == true else { return }
        // Still refused: the next statement reports it.
        try? await applyQueryContext()
    }

    /// Switch database without losing the editors: ``switchDatabase(_:)``
    /// closes every tab, so the query tabs' text is reopened afterwards.
    public func switchDatabasePreservingQueries(_ name: String) async {
        let queries: [(title: String, sql: String, wasActive: Bool)] = tabs.compactMap {
            if case .query(let tab) = $0 { return (tab.title, tab.sql, tab.id == activeTabID) }
            return nil
        }
        await switchDatabase(name)
        // The switch failed or was declined: nothing was closed.
        guard currentDatabase == name, tabs.isEmpty else { return }
        var active: QueryTab?
        for query in queries {
            let tab = newQueryTab(sql: query.sql, title: query.title)
            if query.wasActive { active = tab }
        }
        if let active { activeTabID = active.id }
    }
}
