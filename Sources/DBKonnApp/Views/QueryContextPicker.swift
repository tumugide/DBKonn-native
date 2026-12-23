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
/// - SQL Server: both menus, but the schema menu only scopes browsing and
///   completion (it is labelled so): the server has no session-level default
///   schema, so unqualified names keep resolving in the login's own.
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
        let browsingOnly = QueryContext.schemaEffect(session.engine) == .browsingOnly
        return ThemedMenu {
            if browsingOnly {
                Text("Scopes the sidebar and completion. Queries still resolve names in your login's default schema.")
            }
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
            if browsingOnly {
                Text("browse").font(theme.uiFont(9)).foregroundStyle(theme.textMuted)
            }
        }
        .help(QueryContext.schemaHelp(engine: session.engine, current: current))
        .accessibilityLabel("\(isMySQL ? "Database" : "Schema") \(current ?? "none")")
    }
}
