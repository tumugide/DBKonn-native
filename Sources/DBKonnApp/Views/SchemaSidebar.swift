import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// Database and schema pickers plus the object tree for one session.
struct SchemaSidebar: View {
    let session: ConnectionSession
    @Environment(UIState.self) private var ui
    @Environment(\.theme) private var theme
    @ViewState private var search = ""

    private struct Group: Identifiable {
        let kind: ObjectKind
        let title: String
        let icon: String
        var id: ObjectKind { kind }
    }

    private static let groups: [Group] = [
        Group(kind: .table, title: "Tables", icon: "tablecells"),
        Group(kind: .view, title: "Views", icon: "eye"),
        Group(kind: .materializedView, title: "Materialized Views", icon: "square.stack.3d.up"),
        Group(kind: .foreignTable, title: "Foreign Tables", icon: "externaldrive.connected.to.line.below"),
        Group(kind: .function, title: "Functions", icon: "function"),
        Group(kind: .procedure, title: "Procedures", icon: "gearshape"),
        Group(kind: .trigger, title: "Triggers", icon: "bolt"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(theme.border).frame(height: 1)
            if let error = session.schemaError {
                VStack(alignment: .leading, spacing: 6) {
                    Text(error).foregroundStyle(theme.danger).textSelection(.enabled)
                    Button("Retry") { Task { await session.refreshSchema() } }
                        .buttonStyle(.borderless)
                }
                .padding(8)
            }
            List {
                ForEach(Self.groups) { group in
                    let items = filtered(group.kind)
                    if !items.isEmpty {
                        Section(group.title) {
                            ForEach(items, id: \.name) { table in
                                row(table, icon: group.icon)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .overlay {
                if session.loadingSchema && session.tables.isEmpty {
                    LoadingOverlay(dimmed: false)
                } else if !session.loadingSchema, session.schemaError == nil, !hasVisibleObjects {
                    Text(emptyMessage)
                        .foregroundStyle(theme.textMuted)
                        .multilineTextAlignment(.center)
                        .padding(16)
                }
            }
        }
        .sidePanel(theme)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle().fill(Color(hexString: session.config.color) ?? theme.accent).frame(width: 8, height: 8)
                Text(session.config.name.isEmpty ? session.config.displayDescription : session.config.name)
                    .font(theme.uiFont(12, weight: .semibold)).lineLimit(1)
                Spacer()
                Button { Task { await session.refreshAll() } } label: {
                    ZStack {
                        Image(systemName: "arrow.clockwise").opacity(session.loadingSchema ? 0 : 1)
                        if session.loadingSchema { ProgressView().controlSize(.small).tint(theme.accent) }
                    }
                    .frame(width: 16, height: 16)
                }
                .disabled(session.loadingSchema)
                .help("Refresh databases, schemas and tables (⌘R)")
                Button { ui.showingERDiagram = true } label: {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                }
                .help("ER diagram (\(AppAction.erDiagram.shortcutLabel))")
                .accessibilityLabel("ER diagram")
                Button { ui.showingSchemaDiff = true } label: { Image(systemName: "arrow.left.arrow.right.square") }
                    .help("Compare schemas (\(AppAction.compareSchemas.shortcutLabel))")
                    .accessibilityLabel("Compare schemas")
                Button { session.newQueryTab() } label: { Image(systemName: "square.and.pencil") }
                    .help("New query (⌘T)")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(theme.textPrimary)

            if session.databases.count > 1 || session.engine == .mysql {
                ThemedPicker(
                    selection: Binding(
                        get: { session.currentDatabase ?? "" },
                        set: { name in Task { await session.switchDatabase(name) } }),
                    options: (session.databases + (session.databases.contains(session.currentDatabase ?? "")
                        ? [] : [session.currentDatabase ?? ""])).map { ($0, $0.isEmpty ? "—" : $0) })
            }
            if session.engine.supportsSchemas, session.schemas.count > 1 {
                ThemedPicker(
                    selection: Binding(
                        get: { session.selectedSchema ?? "" },
                        set: { session.selectedSchema = $0 }),
                    options: session.schemas.map { ($0.name, $0.name) })
            }
            TextField("Filter objects", text: $search)
                .textFieldStyle(.roundedBorder)
        }
        .padding(8)
    }

    private var hasVisibleObjects: Bool {
        Self.groups.contains { !filtered($0.kind).isEmpty }
    }

    private var emptyMessage: String {
        if !search.isEmpty { return "Nothing matches “\(search)”" }
        if let schema = session.selectedSchema, session.engine.supportsSchemas { return "\(schema) has no tables or views yet" }
        return "No tables or views yet"
    }

    private func filtered(_ kind: ObjectKind) -> [TableInfo] {
        session.tables.filter {
            $0.kind == kind && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search))
        }
    }

    private func row(_ table: TableInfo, icon: String) -> some View {
        let isOpen: Bool = {
            if case .table(let tab)? = session.activeTab { return tab.name == table.name }
            return false
        }()
        return HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(theme.textMuted).frame(width: 14)
            Text(table.name).lineLimit(1)
            Spacer()
            if let estimate = table.rowCountEstimate, estimate > 0 {
                Text(estimate.formatted(.number.notation(.compactName)))
                    .foregroundStyle(theme.textMuted).font(theme.uiFont(10))
            }
        }
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .listRowBackground(
            RoundedRectangle(cornerRadius: theme.usesGlass ? 7 : 0, style: .continuous)
                .fill(isOpen ? theme.selection : .clear)
                .padding(.horizontal, theme.usesGlass ? 8 : 0))
        .onTapGesture { open(table) }
        .contextMenu {
            if table.kind?.isBrowsable == true {
                Button("Open") { session.openTable(table) }
            }
            if table.kind != .table || session.engine == .sqlite {
                Button("Show Definition") { showDDL(table) }
            }
            if table.kind == .table {
                Button("Structure…") {
                    session.openTable(table)
                    ui.showingStructure = true
                }
            }
            Divider()
            Button("New Query on \(table.name)") {
                let name = TableQueryBuilder.qualifiedName(
                    engine: session.engine, schema: session.schemaArgument, table: table.name)
                let limit = session.engine == .mssql ? "SELECT TOP 100 * FROM \(name)" : "SELECT * FROM \(name) LIMIT 100"
                session.newQueryTab(sql: limit)
            }
            Button("Copy Name") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(table.name, forType: .string)
            }
        }
    }

    private func open(_ table: TableInfo) {
        if table.kind?.isBrowsable == true {
            session.openTable(table)
        } else {
            showDDL(table)
        }
    }

    private func showDDL(_ table: TableInfo) {
        Task {
            do {
                ui.ddl = (table.name, try await session.ddl(for: table))
            } catch {
                ui.ddl = (table.name, "-- \(error.userMessage)")
            }
        }
    }
}

/// The tab strip and the active tab's content.
struct WorkspaceView: View {
    let session: ConnectionSession
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            TabStrip(session: session)
            Rectangle().fill(theme.divider).frame(height: 1)
            Group {
                switch session.activeTab {
                case .table(let tab)?:
                    TableTabView(tab: tab, session: session).id(tab.id)
                case .query(let tab)?:
                    QueryTabView(tab: tab, session: session).id(tab.id)
                case nil:
                    // Nothing open: the pane matches the panels around it
                    // rather than the content colour of an open tab.
                    VStack(spacing: 10) {
                        Text("Open a table from the sidebar, or start a query.")
                            .foregroundStyle(theme.textSecondary)
                        Button("New Query (⌘T)") { session.newQueryTab() }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(theme.bgSurface)
                }
            }
            .contentCard(theme)
        }
    }
}

struct TabStrip: View {
    let session: ConnectionSession
    @Environment(UIState.self) private var ui
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 0) {
            Button { ui.showingSidebar.toggle() } label: {
                Image(systemName: "sidebar.left").frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(ui.showingSidebar ? theme.textSecondary : theme.accent)
            .help(ui.showingSidebar ? "Hide sidebar (⌃⌘S)" : "Show sidebar (⌃⌘S)")
            Rectangle().fill(theme.divider).frame(width: 1, height: 18)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 1) {
                    ForEach(session.tabs) { tab in
                        tabButton(tab)
                    }
                }
            }
            Button { session.newQueryTab() } label: {
                Image(systemName: "plus").frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .help("New query tab (⌘T)")
        }
        .frame(height: theme.usesGlass ? 36 : 30)
        .padding(.horizontal, theme.usesGlass ? 8 : 0)
        .background(theme.chrome)
    }

    private func tabButton(_ tab: WorkspaceTab) -> some View {
        let active = tab.id == session.activeTabID
        let icon: String = if case .query = tab { "terminal" } else { "tablecells" }
        return HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 10)).foregroundStyle(theme.textMuted)
            Text(tab.title).lineLimit(1)
            Button { session.closeTab(tab.id) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(theme.textMuted)
        }
        .padding(.horizontal, 10)
        .frame(height: theme.usesGlass ? 26 : 30)
        .background {
            if !theme.usesGlass {
                active ? theme.bgBase : theme.bgSurface
            } else if active {
                Glass(shape: Capsule())
            }
        }
        .overlay(alignment: .top) {
            if active, !theme.usesGlass { Rectangle().fill(theme.accent).frame(height: 2) }
        }
        .contentShape(Rectangle())
        .onTapGesture { session.activeTabID = tab.id }
        .contextMenu {
            Button("Close") { session.closeTab(tab.id) }
            Button("Close Others") {
                for other in session.tabs where other.id != tab.id { session.closeTab(other.id) }
            }
        }
    }
}
