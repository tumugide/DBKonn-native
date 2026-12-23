import AppKit
import DBKonnUIModel

/// Asks before changing data on a production connection.
///
/// AppKit's alert, not SwiftUI's `.alert`: that one waits until every sheet on
/// its window has closed, so a question asked by a sheet (import, restore,
/// create database) would never appear, and the sheet would wait forever.
@MainActor
enum WriteConfirmation {
    static func present(_ prompt: WritePrompt, on window: NSWindow?, answer: @escaping @MainActor (Bool) -> Void) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = prompt.title
        alert.informativeText = prompt.message
        let go = alert.addButton(withTitle: prompt.action)
        go.hasDestructiveAction = true
        go.keyEquivalent = ""  // Return must not change production.
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        guard var top = window else { return answer(alert.runModal() == .alertFirstButtonReturn) }
        while let sheet = top.attachedSheet { top = sheet }
        alert.beginSheetModal(for: top) { response in
            MainActor.assumeIsolated { answer(response == .alertFirstButtonReturn) }
        }
    }
}
