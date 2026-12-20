import AppKit
import Sparkle

/// Sparkle auto-update. Feed URL, public key and automatic checks come from Info.plist.
@MainActor
final class Updater {
    private let controller = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )

    var canCheckForUpdates: Bool {
        controller.updater.canCheckForUpdates
    }

    func checkForUpdates() {
        // An accessory app must be active for Sparkle's window to come to the front.
        NSApp.activate()
        controller.checkForUpdates(nil)
    }
}
