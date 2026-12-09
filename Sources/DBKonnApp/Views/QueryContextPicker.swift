import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// The database and schema a query tab runs against, shown in its toolbar
/// and changeable there.
///
/// - MySQL: the schema *is* the database; one menu, applied with `USE` on the
///   next run, so no tabs are closed.
/// - Postgres: a database menu (reconnects; editors are kept) and a schema
///   menu (the `search_path` of the next run).
/// - SQL Server: both menus. Unqualified names resolve against the login's
///   default schema, so the schema choice scopes browsing and completion.
/// - SQLite: nothing to pick.
struct QueryContextPicker: View {
    let session: ConnectionSession
    @Environment(\.theme) private var theme

    var body: some View {
        if session.engine != .sqlite {
            HStack(spacing: 8) {
                if QueryContext.offersDatabases(session.engine) { databaseMenu }
                if QueryContext.offersSchemas(session.engine) { schemaMenu }
            }
            .accessibilityElement(children: .contain)
        }
    }

    private var databaseMenu: some View {
        ThemedMenu {
            if session.databases.isEmpty { Text("No databases") }
            ForEach(session.databases, id: \.self) { name in
                Button {
                    Task { await session.switchDatabasePreservingQueries(name) }
                } label: {
                    if name == session.currentDatabase {
                        Label(name, systemImage: "checkmark")
                    } else {
                        Text(name)
                    }
                }
            }
        } label: {
            Image(systemName: "cylinder").foregroundStyle(theme.textMuted)
            Text(session.currentDatabase ?? "database").lineLimit(1).frame(maxWidth: 150, alignment: .leading)
        }
        .help("Database: \(session.currentDatabase ?? "none"). Switching reconnects and keeps your queries open.")
        .accessibilityLabel("Database \(session.currentDatabase ?? "none")")
    }

    private var schemaMenu: some View {
        let isMySQL = session.engine == .mysql
        let current = session.selectedSchema ?? session.currentDatabase
        return ThemedMenu {
            if session.schemas.isEmpty { Text(isMySQL ? "No databases" : "No schemas") }
            ForEach(session.schemas, id: \.name) { schema in
                Button {
                    session.selectedSchema = schema.name
                } label: {
                    if schema.name == current {
                        Label(schema.name, systemImage: "checkmark")
                    } else {
                        Text(schema.name)
                    }
                }
            }
        } label: {
            Image(systemName: isMySQL ? "cylinder" : "folder").foregroundStyle(theme.textMuted)
            Text(current ?? (isMySQL ? "database" : "schema")).lineLimit(1).frame(maxWidth: 150, alignment: .leading)
        }
        .help(schemaHelp(current))
        .accessibilityLabel("\(isMySQL ? "Database" : "Schema") \(current ?? "none")")
    }

    private func schemaHelp(_ current: String?) -> String {
        switch session.engine {
        case .mysql: "Database: \(current ?? "none"). Queries run against it; the sidebar follows."
        case .postgres: "Schema: \(current ?? "none"). Queries resolve table names here (search_path), and the sidebar follows."
        default:
            "Schema: \(current ?? "none"). Scopes the sidebar and completion. SQL Server resolves unqualified names in your login's default schema, so qualify other schemas."
        }
    }
}
