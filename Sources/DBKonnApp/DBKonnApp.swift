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
                .environment(model)
                .environment(ui)
                .environment(\.theme, Theme.named(model.themeID))
                .preferredColorScheme(Theme.named(model.themeID).isDark ? .dark : .light)
                .task {
                    delegate.model = model
                    await model.loadConnections()
                    await model.restoreWorkspace()
                    model.startBackgroundRefresh()
                }
        }
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            DBKonnCommands(model: model, ui: ui)
            #if canImport(Sparkle)
            UpdaterCommands(updater: updater)
            #endif
        }
    }
}

/// Window-level presentation state that is not part of the data model.
@MainActor @Observable
final class UIState {
    /// The connection being edited in the sheet; `nil` when closed.
    var editingConnection: ConnectionConfig?
    var ddl: (title: String, text: String)?
    var showingStructure = false
    var showingFilter = false
    var showingHistory = false
    var showingCreateDatabase = false
    var importingCSV: CSVImportRequest?

    /// Panel visibility, kept across launches. Full screen itself is the
    /// window's own (⌃⌘F, the green button); these hide panels in or out of it.
    var showingConnectionRail = UIState.flag(Keys.rail) {
        didSet { UserDefaults.standard.set(showingConnectionRail, forKey: Keys.rail) }
    }
    var showingSidebar = UIState.flag(Keys.sidebar) {
        didSet { UserDefaults.standard.set(showingSidebar, forKey: Keys.sidebar) }
    }

    private enum Keys {
        static let rail = "showConnectionRail"
        static let sidebar = "showSchemaSidebar"
    }

    private static func flag(_ key: String) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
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
            await model.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
