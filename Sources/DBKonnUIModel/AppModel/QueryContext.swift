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

/// Remembers which context statement each live connection last received, so
/// it runs once per change rather than before every query — and a `SET
/// search_path` the user typed themselves is not overwritten on every run.
@MainActor
enum QueryContextTracker {
    private static var applied: [ObjectIdentifier: String] = [:]

    static func needsApply(connection: any DatabaseConnection, statement: String, baseline: String?) -> Bool {
        (applied[ObjectIdentifier(connection as AnyObject)] ?? baseline) != statement
    }

    static func record(connection: any DatabaseConnection, statement: String) {
        applied[ObjectIdentifier(connection as AnyObject)] = statement
    }
}

extension ConnectionSession {
    /// Make the chosen schema the one this connection's queries resolve in.
    /// Cheap when nothing changed. Failures are ignored: the statement may be
    /// refused inside an aborted transaction, and a query should still run.
    func applyQueryContext() async {
        guard let statement = QueryContext.contextStatement(engine: engine, schema: selectedSchema) else { return }
        let connection = self.connection
        // A fresh connection starts in the default schema (MySQL: the
        // configured database), so that is what needs no statement.
        let baseline = QueryContext.contextStatement(
            engine: engine, schema: engine == .mysql ? config.database : TableQueryBuilder.defaultSchema(for: engine))
        guard QueryContextTracker.needsApply(connection: connection, statement: statement, baseline: baseline)
        else { return }
        if (try? await connection.execute(sql: statement)) != nil {
            QueryContextTracker.record(connection: connection, statement: statement)
        }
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
