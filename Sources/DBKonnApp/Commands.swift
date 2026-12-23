import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// The menu bar. Unlike the Tauri app's menus — whose `menu:*` events nothing
/// subscribed to — every item here acts directly on the model, through the `AppActions` ⌘P
/// uses too.
struct DBKonnCommands: Commands {
    let model: AppModel
    let ui: UIState

    private var actions: AppActions { AppActions(model: model, ui: ui) }

    /// A menu item for `action`, dimmed while it doesn't apply.
    private func item(_ action: AppAction) -> some View {
        Button(actions.title(action)) { actions.perform(action) }
            // ⌘W is a key monitor in `AppDelegate`: the system's own Close
            // item owns the key when no tab is open.
            .keyboardShortcut(action == .closeTab ? nil : action.shortcut.map { KeyboardShortcut($0) })
            .disabled(!actions.isAvailable(action))
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            item(.newConnection)
            item(.newQuery)
            item(.openSQLFile)
            Divider()
            item(.importData)
            Menu("Export") {
                ForEach(ExportFormat.allCases) { format in
                    Button(format.label) {
                        if let tab = model.activeSession?.activeTab { ExportAction.export(format, tab: tab, model: model) }
                    }
                }
            }
            .disabled(!ExportAction.canExport(model.activeSession?.activeTab))
            Divider()
            item(.closeTab)
        }

        // View menu. "Enter Full Screen" (⌃⌘F) is the system's own item.
        CommandGroup(replacing: .sidebar) {
            item(.toggleSidebar)
            item(.toggleConnections)
            item(.toggleConnectionList)
            item(.toggleFocusMode)
            Divider()
        }

        CommandMenu("Query") {
            item(.runStatement)
            item(.runAll)
            item(.stop)
            Divider()
            item(.explain)
            item(.explainAnalyze)
            Divider()
            item(.quickOpen)
            item(.history)
        }

        CommandMenu("Database") {
            item(.refresh)
            item(.searchRows)
            item(.advancedFilters)
            item(.saveChanges)
            item(.previewChanges)
            item(.discardChanges)
            Divider()
            item(.tableStructure)
            Divider()
            item(.beginTransaction)
            item(.commit)
            item(.rollback)
            Divider()
            item(.erDiagram)
            item(.compareSchemas)
            Divider()
            item(.backup)
            item(.restore)
            Divider()
            item(.createDatabase)
            item(.closeConnection)
        }

        CommandMenu("Theme") {
            Picker("Theme", selection: Binding(get: { model.themeID }, set: { model.themeID = $0 })) {
                ForEach(Theme.all) { Text($0.label).tag($0.id) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }

        CommandGroup(after: .windowArrangement) {
            item(.nextTab)
            item(.previousTab)
        }
    }
}
