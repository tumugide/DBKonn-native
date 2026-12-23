import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// Carries out an `AppAction`. The menu bar and ⌘P both go through here, so
/// an action does the same thing wherever it is chosen.
@MainActor
struct AppActions {
    let model: AppModel
    let ui: UIState
    /// Opens the Settings window. The menu bar has its own system item for it.
    var openSettings: () -> Void = {}

    private var session: ConnectionSession? { model.activeSession }
    private var queryTab: QueryTab? {
        if case .query(let tab)? = session?.activeTab { return tab }
        return nil
    }
    private var tableTab: TableTab? {
        if case .table(let tab)? = session?.activeTab { return tab }
        return nil
    }
    /// Both side panels hidden, leaving the tabs the whole window.
    private var focusMode: Bool { !ui.showingSidebar && !ui.showingConnectionRail }

    func isAvailable(_ action: AppAction) -> Bool {
        action.isAvailable(in: ActionContext(session: session))
    }

    /// The title as things stand: "Hide Sidebar" while it is showing.
    func title(_ action: AppAction) -> String {
        switch action {
        case .runStatement where (queryTab?.selection.length ?? 0) > 0: "Run Selection"
        case .advancedFilters where ui.showingFilter: "Hide Advanced Filters"
        case .toggleSidebar where ui.showingSidebar: "Hide Sidebar"
        case .toggleConnections where ui.showingConnectionRail: "Hide Connections"
        case .toggleConnectionList where ui.connectionRailExpanded: "Collapse Connection List"
        case .toggleFocusMode where focusMode: "Exit Focus Mode"
        default: action.title
        }
    }

    /// What ⌘P offers: everything that applies now, except opening itself.
    var quickActions: [QuickAction] {
        let context = ActionContext(session: session)
        return AppAction.allCases
            .filter { $0 != .quickOpen && $0.isAvailable(in: context) }
            .map { QuickAction($0, title: title($0)) }
    }

    func perform(_ action: AppAction) {
        guard isAvailable(action) else { return }
        switch action {
        case .newConnection: ui.editingConnection = ConnectionConfig(engine: .postgres)
        case .newQuery: session?.newQueryTab()
        case .openSQLFile:
            if let session { OpenSQLFile.run(session: session, model: model) }
        case .importData:
            guard let session else { return }
            let target = tableTab.flatMap { tab in
                tab.isEditable ? TableInfo(schema: tab.schema ?? "", name: tab.name, tableType: tab.kind.rawValue) : nil
            }
            ImportAction.run(session: session, into: target, ui: ui, model: model)
        case .closeTab:
            if let id = session?.activeTabID { session?.closeTab(id) }
        case .nextTab: session?.selectTab(offset: 1)
        case .previousTab: session?.selectTab(offset: -1)

        case .toggleSidebar: ui.showingSidebar.toggle()
        case .toggleConnections: ui.showingConnectionRail.toggle()
        case .toggleConnectionList:
            if !ui.showingConnectionRail { ui.showingConnectionRail = true }
            ui.connectionRailExpanded.toggle()
        case .toggleFocusMode:
            let show = focusMode
            ui.showingSidebar = show
            ui.showingConnectionRail = show

        case .runStatement: queryTab?.runAtCaret()
        case .runAll: queryTab?.run(.all)
        case .stop: queryTab?.cancel()
        case .explain:
            if let queryTab { ExplainAction.run(queryTab, analyze: false) }
        case .explainAnalyze:
            if let queryTab { ExplainAction.run(queryTab, analyze: true) }
        case .quickOpen: ui.showingQuickOpen = true
        case .history: ui.showingHistory = true

        case .refresh:
            Task { await session?.refreshAll() }
        case .searchRows: ui.searchFocusRequest += 1
        case .advancedFilters: ui.showingFilter.toggle()
        case .saveChanges:
            if let tableTab { SaveChangesAction.run(tableTab, model: model) }
        case .previewChanges: ui.showingChangesPreview = true
        case .discardChanges: tableTab?.discardChanges()
        case .tableStructure: ui.showingStructure = true
        case .beginTransaction: Task { await session?.beginTransaction() }
        case .commit: Task { await session?.commit() }
        case .rollback: Task { await session?.rollback() }
        case .erDiagram: ui.showingERDiagram = true
        case .compareSchemas: ui.showingSchemaDiff = true
        case .backup: ui.backupMode = .backup
        case .restore: ui.backupMode = .restore
        case .createDatabase: ui.showingCreateDatabase = true
        case .closeConnection:
            if let session { Task { await model.disconnect(session) } }
        case .settings: openSettings()
        }
    }
}

extension KeyboardShortcut {
    init(_ shortcut: ActionShortcut) {
        var modifiers: EventModifiers = []
        if shortcut.modifiers.contains(.control) { modifiers.insert(.control) }
        if shortcut.modifiers.contains(.option) { modifiers.insert(.option) }
        if shortcut.modifiers.contains(.shift) { modifiers.insert(.shift) }
        if shortcut.modifiers.contains(.command) { modifiers.insert(.command) }
        self.init(KeyEquivalent(shortcut.key), modifiers: modifiers)
    }
}
