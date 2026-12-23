import DBKonnCore
import Foundation
import Observation

/// One open database connection and its workspace: schema tree and tabs.
@MainActor @Observable
public final class ConnectionSession: Identifiable {
    public nonisolated let id = UUID()
    public private(set) var config: ConnectionConfig
    @ObservationIgnored public private(set) var connection: any DatabaseConnection
    @ObservationIgnored private weak var app: AppModel?

    public private(set) var databases: [String] = []
    public private(set) var schemas: [SchemaInfo] = []
    public var selectedSchema: String? {
        didSet {
            guard oldValue != selectedSchema else { return }
            Task {
                await replaceFailedQueryContext()
                await refreshTables()
            }
        }
    }
    /// How ``selectedSchema`` relates to the connection's own setting.
    @ObservationIgnored var queryContextState = QueryContextState.untouched
    public private(set) var tables: [TableInfo] = []
    public private(set) var loadingSchema = false
    public private(set) var schemaError: String?
    public private(set) var isInTransaction = false

    public private(set) var tabs: [WorkspaceTab] = []
    public var activeTabID: UUID?

    /// Bumped on every reconnect, so work started against the old connection
    /// can tell it is stale before painting results.
    @ObservationIgnored private var generation = 0

    init(config: ConnectionConfig, connection: any DatabaseConnection, app: AppModel) {
        self.config = config
        self.connection = connection
        self.app = app
    }

    public var engine: DbEngine { config.engine }
    public var currentDatabase: String? { config.database }
    public var activeTab: WorkspaceTab? { tabs.first { $0.id == activeTabID } }

    // MARK: - Schema tree

    /// Reload databases, schemas, and the selected schema's objects.
    public func refreshSchema() async {
        let connection = self.connection
        let generation = self.generation
        loadingSchema = true
        defer { loadingSchema = false }
        do {
            let databases = try await withTimeout("list databases") { try await connection.listDatabases() }
            let schemas = try await withTimeout("list schemas") { try await connection.listSchemas() }
            // A reconnect raced us: these results describe a different database.
            guard generation == self.generation else { return }
            self.databases = databases
            self.schemas = schemas
            if selectedSchema == nil || !schemas.contains(where: { $0.name == selectedSchema }) {
                // MySQL's schemas are its databases: start in the one the
                // connection names, not whichever sorts first.
                let preferred = engine == .mysql
                    ? config.database
                    : TableQueryBuilder.defaultSchema(for: engine)
                selectedSchema = schemas.first { $0.name == preferred }?.name ?? schemas.first?.name
            }
            await refreshTables()
            schemaError = nil
        } catch {
            schemaError = error.userMessage
        }
    }

    /// The manual refresh (sidebar button, ⌘R): the schema tree, then the
    /// table in the active tab so its rows are current too.
    public func refreshAll() async {
        guard !loadingSchema else { return }
        await refreshSchema()
        if case .table(let tab)? = activeTab { await tab.reload() }
    }

    /// Reload the selected schema's objects. A `quiet` refresh (the 30s
    /// background one) leaves the sidebar alone on failure: a dropped
    /// network for a moment should not replace the table list with an error.
    public func refreshTables(quiet: Bool = false) async {
        let connection = self.connection
        let generation = self.generation
        let schema = schemaArgument
        do {
            let tables = try await withTimeout("list tables") { try await connection.listTables(schema: schema) }
            // The user switched database or schema meanwhile: these results
            // describe something no longer on screen.
            guard generation == self.generation, schema == schemaArgument else { return }
            if tables != self.tables { self.tables = tables }
            isInTransaction = await connection.isInTransaction
            if !quiet { schemaError = nil }
        } catch {
            if !quiet { schemaError = error.userMessage }
        }
    }

    /// Whether any tab is waiting on the connection. The background refresh
    /// skips its turn rather than queue behind a long query.
    var isBusy: Bool {
        loadingSchema || tabs.contains {
            switch $0 {
            case .query(let q): q.running
            case .table(let t): t.loading
            }
        }
    }

    /// The 30s background refresh, so tables created elsewhere appear.
    func backgroundRefresh() async {
        guard !isBusy else { return }
        await refreshTables(quiet: true)
    }

    /// Rows of `name` changed outside its grid (an import): reload any open
    /// tab on it and the table list's row estimates.
    func tableChanged(schema: String?, name: String) async {
        // A tab with unsaved changes keeps its rows: reloading would throw
        // the changes away, and they are keyed to the rows on screen.
        for case .table(let tab) in tabs where tab.name == name && tab.schema == schema && !tab.hasPendingChanges {
            await tab.reload()
        }
        await refreshTables()
    }

    /// The schema to pass to the driver. MySQL folds schema into database.
    public var schemaArgument: String? {
        engine == .mysql ? (selectedSchema ?? config.database) : selectedSchema
    }

    /// Switch to another database on the same server. Tabs belong to the old
    /// database and are closed.
    public func switchDatabase(_ name: String) async {
        guard name != config.database, let app else { return }
        guard await resolveUnsavedChanges() else { return }
        do {
            cancelAll()
            let connection = try await app.reconnect(self, database: name)
            replaceConnection(connection, database: name)
            tabs.removeAll()
            activeTabID = nil
            selectedSchema = nil
            tables = []
            await refreshSchema()
            app.saveWorkspace()
        } catch {
            app.alert = "Could not switch to \(name):\n\(error.userMessage)"
        }
    }

    /// Use a connection to another database, which starts in its defaults.
    func replaceConnection(_ connection: any DatabaseConnection, database: String) {
        generation += 1
        self.connection = connection
        queryContextState = .untouched
        config.database = database
    }

    /// - Throws: `CancellationError` when the connection is marked as
    ///   production and the person declines the confirmation.
    public func createDatabase(_ name: String) async throws {
        guard await confirmChange(
            "Create database \(name)", detail: "A new database named \(name) will be created.", action: "Create")
        else { throw CancellationError() }
        let connection = self.connection
        try await connection.createDatabase(name)
        await refreshSchema()
    }

    // MARK: - Tabs

    @discardableResult
    public func openTable(_ table: TableInfo) -> TableTab {
        if case .table(let existing)? = tabs.first(where: {
            if case .table(let t) = $0 { t.name == table.name && t.schema == table.schema } else { false }
        }) {
            activeTabID = existing.id
            return existing
        }
        // A foreign key can point into another schema; honour it when given.
        let schema = table.schema.isEmpty ? schemaArgument : table.schema
        let tab = TableTab(session: self, schema: schema, name: table.name, kind: table.kind ?? .table)
        tabs.append(.table(tab))
        activeTabID = tab.id
        Task { await tab.open() }
        app?.saveWorkspace()
        return tab
    }

    @discardableResult
    public func newQueryTab(sql: String = "", title: String? = nil) -> QueryTab {
        let number = tabs.filter { if case .query = $0 { true } else { false } }.count + 1
        let tab = QueryTab(session: self, title: title ?? "Query \(number)", sql: sql)
        tabs.append(.query(tab))
        activeTabID = tab.id
        app?.saveWorkspace()
        return tab
    }

    /// Close a tab. A table with unsaved changes asks first; the tab closes
    /// once they are saved or discarded.
    public func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        if case .table(let table) = tabs[index], table.hasPendingChanges {
            Task {
                guard await table.resolvePendingChanges() else { return }
                removeTab(id)
            }
            return
        }
        removeTab(id)
    }

    private func removeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        if case .query(let q) = tabs[index] { q.cancel() }
        tabs.remove(at: index)
        if activeTabID == id {
            activeTabID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
        }
        app?.saveWorkspace()
    }

    public func selectTab(offset: Int) {
        guard !tabs.isEmpty else { return }
        let current = tabs.firstIndex { $0.id == activeTabID } ?? 0
        activeTabID = tabs[(current + offset + tabs.count) % tabs.count].id
    }

    func cancelAll() {
        for tab in tabs { if case .query(let q) = tab { q.cancel() } }
    }

    // MARK: - Transactions

    public func beginTransaction() async { await transaction { try await $0.beginTransaction() } }
    public func commit() async { await transaction { try await $0.commitTransaction() } }
    public func rollback() async { await transaction { try await $0.rollbackTransaction() } }

    private func transaction(_ body: @Sendable (any DatabaseConnection) async throws -> Void) async {
        do {
            try await body(connection)
        } catch {
            app?.alert = error.userMessage
        }
        await syncTransactionState()
    }

    func syncTransactionState() async {
        isInTransaction = await connection.isInTransaction
        await followSessionContext()
    }

    // MARK: - Objects

    public func ddl(for table: TableInfo) async throws -> String {
        let connection = self.connection
        let schema = schemaArgument
        guard let kind = table.kind else { throw DBKonnError.unsupported("Unknown object type \(table.tableType)") }
        return try await withTimeout("DDL") { try await connection.objectDDL(schema: schema, name: table.name, kind: kind) }
    }

    // MARK: - Workspace restore

    var snapshot: WorkspaceSnapshot.Session {
        WorkspaceSnapshot.Session(
            connectionID: config.id, database: config.database, schema: selectedSchema,
            activeTabIndex: tabs.firstIndex { $0.id == activeTabID },
            tabs: tabs.map { tab in
                switch tab {
                case .query(let q): .query(title: q.title, sql: q.sql)
                case .table(let t):
                    .table(WorkspaceSnapshot.TableState(
                        schema: t.schema, name: t.name, kind: t.kind, orderBy: t.orderBy, orderDesc: t.orderDesc,
                        pageSize: t.pageSize, filterRules: t.filterRules,
                        quickSearch: t.quickSearch.isEmpty ? nil : t.quickSearch))
                }
            })
    }

    /// Reopen the schema and tabs of a snapshot, after the first schema load.
    func restore(_ snapshot: WorkspaceSnapshot.Session) {
        if let schema = snapshot.schema, schemas.contains(where: { $0.name == schema }) {
            selectedSchema = schema
        }
        for tab in snapshot.tabs {
            switch tab {
            case .query(let title, let sql):
                newQueryTab(sql: sql, title: title)
            case .table(let state):
                let info = TableInfo(schema: state.schema ?? "", name: state.name, tableType: state.kind.rawValue)
                openTable(info).restore(state)
            }
        }
        if let index = snapshot.activeTabIndex, tabs.indices.contains(index) {
            activeTabID = tabs[index].id
        }
    }

    // MARK: - Unsaved changes

    /// Settle every table tab's unsaved changes; `false` if any is kept.
    public func resolveUnsavedChanges() async -> Bool {
        for case .table(let table) in tabs where table.hasPendingChanges {
            activeTabID = table.id
            guard await table.resolvePendingChanges() else { return false }
        }
        return true
    }

    /// `true` to go ahead. Unprotected connections never ask.
    func confirmChange(_ what: String, detail: String, action: String) async -> Bool {
        guard config.confirmWrites else { return true }
        return await app?.confirmWrite(
            title: "\(what) on \(config.name)?",
            message: detail + "\n\nThis connection is marked as production.",
            action: action) ?? false
    }

    /// Whether to go ahead with a restore; asks on a production connection.
    public func confirmRestore(_ file: String, into database: String) async -> Bool {
        await confirmChange(
            "Restore \(file)", detail: "It writes into \(database), and can replace or delete what is there.",
            action: "Restore")
    }

    func askAboutUnsavedChanges(_ message: String) async -> UnsavedChoice {
        await app?.askAboutUnsavedChanges(message) ?? .discard
    }

    func report(_ message: String) { app?.alert = message }
    func setStatus(_ message: String) { app?.status = message }
    func recordHistory(_ sql: String) { app?.recordHistory(sql, connectionID: config.id) }
}

/// A tab in a session's strip.
public enum WorkspaceTab: Identifiable {
    case table(TableTab)
    case query(QueryTab)

    public nonisolated var id: UUID {
        switch self {
        case .table(let t): t.id
        case .query(let q): q.id
        }
    }

    @MainActor public var title: String {
        switch self {
        case .table(let t): t.name
        case .query(let q): q.title
        }
    }
}
