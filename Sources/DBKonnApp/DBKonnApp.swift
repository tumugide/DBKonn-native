import AppKit
import DBKonnCore
import DBKonnDrivers
import DBKonnUIModel
import SwiftUI

@main
struct DBKonnApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ViewState private var model = AppModel(connector: DriverFactory.connector(hostKeyApprover: HostKeyPrompt.ask))
    @ViewState private var ui = UIState()
    #if canImport(Sparkle)
    @ViewState private var updater = AppUpdater()
    #endif

    var body: some Scene {
        WindowGroup("DBKonn") {
            MainView()
                .background(MainWindowReader { delegate.mainWindow = $0; ui.mainWindow = $0 })
                .environment(model)
                .environment(ui)
                .environment(\.theme, Theme.named(model.themeID))
                .toolbarBackground(Theme.named(model.themeID).usesGlass ? .hidden : .automatic, for: .windowToolbar)
                // Not `preferredColorScheme`: going back to nil there does not
                // reliably return a window to the system's appearance.
                .onChange(of: model.themeID, initial: true) {
                    NSApp.appearance = Theme.named(model.themeID).appearance
                }
                .task {
                    delegate.model = model
                    await model.loadConnections()
                    await model.restoreWorkspace()
                    model.startBackgroundRefresh()
                    // A Mac that slept wakes to sockets the servers have long
                    // dropped. Check every session now, before the first click
                    // hangs on one.
                    let wakes = NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification)
                    for await _ in wakes {
                        await model.keepSessionsAlive()
                    }
                }
        }
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            DBKonnCommands(model: model, ui: ui)
            #if canImport(Sparkle)
            UpdaterCommands(updater: updater)
            #endif
        }

        Settings {
            SettingsView()
                .tint(Theme.named(model.themeID).accent)
        }
    }
}

/// Reports the window it is placed in.
private struct MainWindowReader: NSViewRepresentable {
    let found: @MainActor (NSWindow) -> Void

    final class Probe: NSView {
        var found: (@MainActor (NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { found?(window) }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.found = found
        return probe
    }

    func updateNSView(_ probe: Probe, context: Context) {}
}

/// Window-level presentation state that is not part of the data model.
@MainActor @Observable
final class UIState {
    /// The window with the tabs.
    @ObservationIgnored weak var mainWindow: NSWindow?
    /// The connection being edited in the sheet; `nil` when closed.
    var editingConnection: ConnectionConfig?
    var ddl: (title: String, text: String)?
    var showingStructure = false
    /// The advanced rule builder under the search row.
    var showingFilter = false
    /// The active table's unsaved changes as SQL.
    var showingChangesPreview = false
    /// Bumped by ⌘F; the table's search field takes focus when it changes.
    var searchFocusRequest = 0
    var showingHistory = false
    var showingQuickOpen = false
    /// Chosen in ⌘P, run once its sheet is gone: SwiftUI can drop a sheet
    /// that is asked for while another is still closing.
    @ObservationIgnored var actionAfterQuickOpen: AppAction?
    var showingSchemaDiff = false
    var showingERDiagram = false
    var showingCreateDatabase = false
    var importing: ImportRequest?
    var backupMode: BackupMode?

    /// Panel visibility, kept across launches. Full screen itself is the
    /// window's own (⌃⌘F, the green button); these hide panels in or out of it.
    var showingConnectionRail = UIState.flag(Keys.rail) {
        didSet { UserDefaults.standard.set(showingConnectionRail, forKey: Keys.rail) }
    }
    /// The connection list shows names and hosts, not just avatars.
    var connectionRailExpanded = UIState.flag(Keys.railExpanded, default: false) {
        didSet { UserDefaults.standard.set(connectionRailExpanded, forKey: Keys.railExpanded) }
    }
    var showingSidebar = UIState.flag(Keys.sidebar) {
        didSet { UserDefaults.standard.set(showingSidebar, forKey: Keys.sidebar) }
    }

    private enum Keys {
        static let rail = "showConnectionRail"
        static let sidebar = "showSchemaSidebar"
        static let railExpanded = "connectionRailExpanded"
    }

    private static func flag(_ key: String, default fallback: Bool = true) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }
}

/// Asks whether to trust an SSH server key DBKonn has not seen before.
enum HostKeyPrompt {
    @Sendable static func ask(_ challenge: HostKeyChallenge) async -> Bool {
        await MainActor.run {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Trust the SSH server \(challenge.host)?"
            let port = challenge.port == 22 ? "" : " (port \(challenge.port))"
            alert.informativeText = """
                DBKonn has not connected to \(challenge.host)\(port) before. Its \(challenge.keyType) key \
                fingerprint is:

                \(challenge.fingerprint)

                Check that this matches the server's key before trusting it, for example with \
                `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the server. DBKonn remembers \
                the key and warns you if it ever changes.
                """
            alert.addButton(withTitle: "Trust and Connect")
            alert.addButton(withTitle: "Cancel")
            return alert.runModal() == .alertFirstButtonReturn
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor var model: AppModel?
    /// The window with the tabs, as opposed to Settings or About.
    @MainActor weak var mainWindow: NSWindow?
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Launched as a bare executable (`swift run`) the process would
        // otherwise stay a background app with no Dock icon or focus.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        // ⌘W closes the active tab while one is open, like TablePlus; with no
        // tabs it falls through and closes the window.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "w"
            else { return event }
            let closedTab = MainActor.assumeIsolated { () -> Bool in
                // In Settings and other windows ⌘W closes that window.
                guard let window = NSApp.keyWindow, let main = self?.mainWindow,
                      window === main || window.sheetParent === main
                else { return false }
                guard let session = self?.model?.activeSession, let tab = session.activeTabID else { return false }
                session.closeTab(tab)
                return true
            }
            return closedTab ? nil : event
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = MainActor.assumeIsolated({ self.model }) else { return .terminateNow }
        Task { @MainActor in
            guard await model.resolveUnsavedChanges() else {
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            await model.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
