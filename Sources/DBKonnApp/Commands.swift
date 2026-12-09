import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// The menu bar. Unlike the Tauri app's menus — whose `menu:*` events nothing
/// subscribed to — every item here acts directly on the model.
struct DBKonnCommands: Commands {
    let model: AppModel
    let ui: UIState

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

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Connection…") { ui.editingConnection = ConnectionConfig(engine: .postgres) }
                .keyboardShortcut("n")
            Button("New Query Tab") { session?.newQueryTab() }
                .keyboardShortcut("t")
                .disabled(session == nil)
            Button("Open SQL File…") { if let session { OpenSQLFile.run(session: session, model: model) } }
                .keyboardShortcut("o")
                .disabled(session == nil)
            Divider()
            Button("Import CSV…") {
                guard let session else { return }
                let target = tableTab.flatMap { tab in
                    tab.isEditable ? TableInfo(schema: tab.schema ?? "", name: tab.name, tableType: tab.kind.rawValue) : nil
                }
                ImportCSVAction.run(session: session, into: target, ui: ui, model: model)
            }
            .disabled(session == nil)
            Menu("Export") {
                ForEach(ExportFormat.allCases) { format in
                    Button(format.label) {
                        if let tab = session?.activeTab { ExportAction.export(format, tab: tab, model: model) }
                    }
                }
            }
            .disabled(!ExportAction.canExport(session?.activeTab))
            Divider()
            Button("Close Tab") { if let id = session?.activeTabID { session?.closeTab(id) } }
                .disabled(session?.activeTabID == nil)
        }

        // View menu. "Enter Full Screen" (⌃⌘F) is the system's own item.
        CommandGroup(replacing: .sidebar) {
            Button(ui.showingSidebar ? "Hide Sidebar" : "Show Sidebar") { ui.showingSidebar.toggle() }
                .keyboardShortcut("s", modifiers: [.control, .command])
            Button(ui.showingConnectionRail ? "Hide Connections" : "Show Connections") {
                ui.showingConnectionRail.toggle()
            }
            .keyboardShortcut("k", modifiers: [.control, .command])
            Button(ui.connectionRailExpanded ? "Collapse Connection List" : "Expand Connection List") {
                if !ui.showingConnectionRail { ui.showingConnectionRail = true }
                ui.connectionRailExpanded.toggle()
            }
            .keyboardShortcut("l", modifiers: [.control, .command])
            Button(focusMode ? "Exit Focus Mode" : "Focus Mode") {
                let show = focusMode
                ui.showingSidebar = show
                ui.showingConnectionRail = show
            }
            .keyboardShortcut("f", modifiers: [.control, .command, .shift])
            Divider()
        }

        CommandMenu("Query") {
            Button("Run Statement") { queryTab?.runAtCaret() }
                .keyboardShortcut(.return)
                .disabled(queryTab == nil || queryTab?.running == true)
            Button("Run All") { queryTab?.run(.all) }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(queryTab == nil || queryTab?.running == true)
            Button("Stop") { queryTab?.cancel() }
                .keyboardShortcut(".")
                .disabled(queryTab?.running != true)
            Divider()
            Button("Explain") { if let queryTab { ExplainAction.run(queryTab, analyze: false) } }
                .keyboardShortcut("e")
                .disabled(queryTab == nil || queryTab?.running == true || queryTab?.explaining == true
                    || queryTab?.canExplain == false)
            Button("Explain Analyze…") { if let queryTab { ExplainAction.run(queryTab, analyze: true) } }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(queryTab == nil || queryTab?.running == true || queryTab?.explaining == true
                    || queryTab.map { !ExplainRequest.supportsAnalyze($0.engine) } ?? true)
            Divider()
            Button("Open Table…") { ui.showingQuickOpen = true }
                .keyboardShortcut("p")
                .disabled(session == nil)
            Button("Query History…") { ui.showingHistory = true }
                .keyboardShortcut("y")
                .disabled(session == nil)
        }

        CommandMenu("Database") {
            Button("Refresh") {
                Task { await session?.refreshAll() }
            }
            .keyboardShortcut("r")
            .disabled(session == nil)
            Button("Search Rows") { ui.searchFocusRequest += 1 }
                .keyboardShortcut("f")
                .disabled(tableTab == nil)
            Button(ui.showingFilter ? "Hide Advanced Filters" : "Advanced Filters…") { ui.showingFilter.toggle() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(tableTab == nil)
            Button("Save Changes") { if let tableTab { SaveChangesAction.run(tableTab, model: model) } }
                .keyboardShortcut("s")
                .disabled(tableTab?.hasPendingChanges != true || tableTab?.saving == true)
            Button("Preview Changes…") { ui.showingChangesPreview = true }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(tableTab?.hasPendingChanges != true)
            Button("Discard Changes") { tableTab?.discardChanges() }
                .disabled(tableTab?.hasPendingChanges != true || tableTab?.saving == true)
            Divider()
            Button("Table Structure…") { ui.showingStructure = true }
                .keyboardShortcut("i")
                .disabled(tableTab?.isEditable != true)
            Divider()
            Button("Begin Transaction") { Task { await session?.beginTransaction() } }
                .disabled(session == nil || session?.isInTransaction == true)
            Button("Commit") { Task { await session?.commit() } }
                .disabled(session?.isInTransaction != true)
            Button("Rollback") { Task { await session?.rollback() } }
                .disabled(session?.isInTransaction != true)
            Divider()
            Button("ER Diagram") { ui.showingERDiagram = true }
                .keyboardShortcut("d", modifiers: [.command, .option, .shift])
                .disabled(session == nil)
            Button("Compare Schemas…") { ui.showingSchemaDiff = true }
                .keyboardShortcut("c", modifiers: [.command, .option, .shift])
                .disabled(session == nil)
            Divider()
            Button("Create Database…") { ui.showingCreateDatabase = true }
                .disabled(session == nil || session?.engine.supportsCreateDatabase != true)
            Button("Close Connection") { if let session { Task { await model.disconnect(session) } } }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(session == nil)
        }

        CommandMenu("Theme") {
            Picker("Theme", selection: Binding(get: { model.themeID }, set: { model.themeID = $0 })) {
                ForEach(Theme.all) { Text($0.label).tag($0.id) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }

        CommandGroup(after: .windowArrangement) {
            Button("Next Tab") { session?.selectTab(offset: 1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Tab") { session?.selectTab(offset: -1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
        }
    }
}
