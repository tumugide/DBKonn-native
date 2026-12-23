import DBKonnCore
import Foundation

/// A key and its modifiers, described without SwiftUI so the menu bar, ⌘P and
/// the tooltips all show the same one.
public struct ActionShortcut: Hashable, Sendable {
    public struct Modifiers: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let control = Modifiers(rawValue: 1)
        public static let option = Modifiers(rawValue: 2)
        public static let shift = Modifiers(rawValue: 4)
        public static let command = Modifiers(rawValue: 8)
    }

    /// The character typed; `"\r"` is Return.
    public let key: Character
    public let modifiers: Modifiers

    public init(_ key: Character, _ modifiers: Modifiers = .command) {
        self.key = key
        self.modifiers = modifiers
    }

    /// As the menu bar writes it, e.g. "⇧⌘E".
    public var label: String {
        var out = ""
        if modifiers.contains(.control) { out += "⌃" }
        if modifiers.contains(.option) { out += "⌥" }
        if modifiers.contains(.shift) { out += "⇧" }
        if modifiers.contains(.command) { out += "⌘" }
        return out + (key == "\r" ? "↩" : key.uppercased())
    }
}

/// Everything the menu bar and ⌘P can do. Titles, shortcuts and when each one
/// applies live here; `AppActions` in the app carries them out.
///
/// The order is the order ⌘P lists them in when nothing is typed.
public enum AppAction: String, CaseIterable, Sendable {
    case newQuery, openSQLFile, runStatement, runAll, stop, explain, explainAnalyze, history
    case erDiagram, compareSchemas, importData, backup, restore, createDatabase, refresh
    case searchRows, advancedFilters, tableStructure, saveChanges, previewChanges, discardChanges
    case beginTransaction, commit, rollback
    case newConnection, closeConnection, closeTab, nextTab, previousTab
    case toggleSidebar, toggleConnections, toggleConnectionList, toggleFocusMode
    case settings, quickOpen

    /// The title when nothing about it depends on what is on screen.
    public var title: String {
        switch self {
        case .newQuery: "New Query"
        case .openSQLFile: "Open SQL File…"
        case .runStatement: "Run Statement"
        case .runAll: "Run All"
        case .stop: "Stop"
        case .explain: "Explain"
        case .explainAnalyze: "Explain Analyze…"
        case .history: "Query History…"
        case .erDiagram: "ER Diagram"
        case .compareSchemas: "Compare Schemas…"
        case .importData: "Import…"
        case .backup: "Back Up Database…"
        case .restore: "Restore Database…"
        case .createDatabase: "Create Database…"
        case .refresh: "Refresh"
        case .searchRows: "Search Rows"
        case .advancedFilters: "Advanced Filters…"
        case .tableStructure: "Table Structure…"
        case .saveChanges: "Save Changes"
        case .previewChanges: "Preview Changes…"
        case .discardChanges: "Discard Changes"
        case .beginTransaction: "Begin Transaction"
        case .commit: "Commit"
        case .rollback: "Rollback"
        case .newConnection: "New Connection…"
        case .closeConnection: "Close Connection"
        case .closeTab: "Close Tab"
        case .nextTab: "Next Tab"
        case .previousTab: "Previous Tab"
        case .toggleSidebar: "Show Sidebar"
        case .toggleConnections: "Show Connections"
        case .toggleConnectionList: "Expand Connection List"
        case .toggleFocusMode: "Focus Mode"
        case .settings: "Settings…"
        case .quickOpen: "Open Quickly…"
        }
    }

    public var shortcut: ActionShortcut? {
        switch self {
        case .newConnection: ActionShortcut("n")
        case .newQuery: ActionShortcut("t")
        case .openSQLFile: ActionShortcut("o")
        case .closeTab: ActionShortcut("w")
        case .closeConnection: ActionShortcut("w", [.command, .shift])
        case .runStatement: ActionShortcut("\r")
        case .runAll: ActionShortcut("\r", [.command, .shift])
        case .stop: ActionShortcut(".")
        // Not ⌘E: that is "Use Selection for Find" across macOS.
        case .explain: ActionShortcut("e", [.command, .shift])
        case .explainAnalyze: ActionShortcut("e", [.command, .option])
        case .quickOpen: ActionShortcut("p")
        case .history: ActionShortcut("y")
        case .refresh: ActionShortcut("r")
        case .searchRows: ActionShortcut("f")
        case .advancedFilters: ActionShortcut("f", [.command, .shift])
        case .saveChanges: ActionShortcut("s")
        case .previewChanges: ActionShortcut("s", [.command, .shift])
        case .tableStructure: ActionShortcut("i")
        case .erDiagram: ActionShortcut("d", [.command, .shift])
        // ⇧⌘C is Show Colors across macOS, so this one keeps its long form.
        case .compareSchemas: ActionShortcut("c", [.command, .option, .shift])
        case .toggleSidebar: ActionShortcut("s", [.control, .command])
        case .toggleConnections: ActionShortcut("k", [.control, .command])
        case .toggleConnectionList: ActionShortcut("l", [.control, .command])
        case .toggleFocusMode: ActionShortcut("f", [.control, .command, .shift])
        case .nextTab: ActionShortcut("]", [.command, .shift])
        case .previousTab: ActionShortcut("[", [.command, .shift])
        case .settings: ActionShortcut(",")
        case .importData, .backup, .restore, .createDatabase, .discardChanges, .beginTransaction, .commit, .rollback: nil
        }
    }

    /// The shortcut as text, for tooltips; empty when there is none.
    public var shortcutLabel: String { shortcut?.label ?? "" }

    /// Other lowercased words people look for it by.
    public var keywords: [String] {
        switch self {
        case .newQuery: ["sql editor", "new tab"]
        case .explain, .explainAnalyze: ["query plan", "execution plan", "plan"]
        case .history: ["recent queries"]
        case .erDiagram: ["erd", "entity relationship", "relationships", "foreign keys"]
        case .compareSchemas: ["schema diff", "diff"]
        case .importData: ["csv", "json", "tsv", "load data"]
        case .backup: ["dump", "export database", "pg_dump", "mysqldump"]
        case .restore: ["dump", "load backup", "pg_restore"]
        case .createDatabase: ["new database", "add database"]
        case .refresh: ["reload"]
        case .searchRows: ["find", "filter"]
        case .tableStructure: ["columns", "indexes", "alter table"]
        case .discardChanges: ["revert", "undo changes"]
        case .newConnection: ["add connection", "connect"]
        case .closeConnection: ["disconnect"]
        case .toggleFocusMode: ["hide panels"]
        case .settings: ["preferences", "query timeout", "timeout", "row cap", "row limit", "limits"]
        default: []
        }
    }

    /// The SF Symbol beside it in ⌘P.
    public var symbol: String {
        switch self {
        case .newQuery: "square.and.pencil"
        case .openSQLFile: "doc.text"
        case .runStatement: "play.fill"
        case .runAll: "forward.fill"
        case .stop: "stop.fill"
        case .explain, .explainAnalyze: "list.bullet.indent"
        case .history: "clock"
        case .erDiagram: "point.3.connected.trianglepath.dotted"
        case .compareSchemas: "arrow.left.arrow.right.square"
        case .importData: "square.and.arrow.down"
        case .backup: "externaldrive.badge.plus"
        case .restore: "externaldrive.badge.timemachine"
        case .createDatabase: "cylinder"
        case .refresh: "arrow.clockwise"
        case .searchRows: "magnifyingglass"
        case .advancedFilters: "line.3.horizontal.decrease"
        case .tableStructure: "list.bullet.rectangle"
        case .saveChanges, .commit: "checkmark"
        case .previewChanges: "doc.plaintext"
        case .discardChanges, .rollback: "arrow.uturn.backward"
        case .beginTransaction: "lock.open"
        case .newConnection: "plus"
        case .closeConnection, .closeTab: "xmark"
        case .nextTab: "arrow.right"
        case .previousTab: "arrow.left"
        case .toggleSidebar, .toggleConnections, .toggleConnectionList: "sidebar.left"
        case .toggleFocusMode: "arrow.up.left.and.arrow.down.right"
        case .settings: "gearshape"
        case .quickOpen: "magnifyingglass"
        }
    }

    /// Whether it can be used right now. Menus disable it otherwise, and ⌘P
    /// leaves it out.
    public func isAvailable(in context: ActionContext) -> Bool {
        switch self {
        case .newConnection, .settings, .quickOpen,
            .toggleSidebar, .toggleConnections, .toggleConnectionList, .toggleFocusMode:
            true
        case .newQuery, .openSQLFile, .importData, .backup, .restore, .history, .refresh, .erDiagram, .compareSchemas, .closeConnection:
            context.engine != nil
        case .createDatabase:
            context.engine?.supportsCreateDatabase == true
        case .closeTab:
            context.tabCount > 0
        case .nextTab, .previousTab:
            context.tabCount > 1
        case .runStatement, .runAll:
            context.tab == .query && !context.running
        case .stop:
            context.tab == .query && context.running
        case .explain:
            context.tab == .query && !context.running && !context.explaining
                && context.engine.map(ExplainRequest.supportsExplain) == true
        case .explainAnalyze:
            context.tab == .query && !context.running && !context.explaining
                && context.engine.map(ExplainRequest.supportsAnalyze) == true
        case .searchRows, .advancedFilters:
            context.tab == .table
        case .tableStructure:
            context.tab == .table && context.editable
        case .saveChanges, .discardChanges:
            context.tab == .table && context.pendingChanges && !context.saving
        case .previewChanges:
            context.tab == .table && context.pendingChanges
        case .beginTransaction:
            context.engine != nil && !context.inTransaction
        case .commit, .rollback:
            context.engine != nil && context.inTransaction
        }
    }
}

/// What is open right now, as far as actions care.
public struct ActionContext: Sendable, Equatable {
    public enum Tab: Sendable { case query, table }

    /// Nil when no connection is open.
    public var engine: DbEngine?
    public var tab: Tab?
    public var tabCount = 0
    public var running = false
    public var explaining = false
    public var editable = false
    public var pendingChanges = false
    public var saving = false
    public var inTransaction = false

    public init(engine: DbEngine? = nil, tab: Tab? = nil) {
        self.engine = engine
        self.tab = tab
        tabCount = tab == nil ? 0 : 1
    }

    @MainActor
    public init(session: ConnectionSession?) {
        guard let session else { return }
        engine = session.engine
        tabCount = session.tabs.count
        inTransaction = session.isInTransaction
        switch session.activeTab {
        case .query(let query)?:
            tab = .query
            running = query.running
            explaining = query.explaining
        case .table(let table)?:
            tab = .table
            editable = table.isEditable
            pendingChanges = table.hasPendingChanges
            saving = table.saving
        case nil: break
        }
    }
}
