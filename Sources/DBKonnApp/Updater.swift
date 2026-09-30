#if canImport(Sparkle)
import Sparkle
import SwiftUI

/// In-app updates through Sparkle. Only the Xcode-built app links Sparkle (see
/// `project.yml`); under `swift build` this file compiles to nothing.
///
/// The feed and the EdDSA public key come from the bundle's Info.plist. Sparkle
/// asks on the second launch whether to check automatically; "Check for
/// Updates…" works either way.
@MainActor @Observable
final class AppUpdater {
    private(set) var canCheckForUpdates = false
    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var observation: NSKeyValueObservation?

    init() {
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        // False while a check or an install is already under way.
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            let canCheck = updater.canCheckForUpdates
            MainActor.assumeIsolated { self?.canCheckForUpdates = canCheck }
        }
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }
}

struct UpdaterCommands: Commands {
    let updater: AppUpdater

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { updater.checkForUpdates() }
                .disabled(!updater.canCheckForUpdates)
        }
    }
}
#endif
