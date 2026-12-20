import AppKit
import Observation
import Sparkle

/// Sparkle auto-update. Feed URL, public key and automatic checks come from Info.plist.
@MainActor
@Observable
final class Updater {
    /// Mirrors `SPUUpdater.canCheckForUpdates` (false while a check is running), observed via KVO so SwiftUI updates.
    private(set) var canCheckForUpdates = false

    @ObservationIgnored private let controller = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )
    @ObservationIgnored private var observation: NSKeyValueObservation?

    init() {
        canCheckForUpdates = controller.updater.canCheckForUpdates
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            // Sparkle changes the property on the main thread; the handler is not main-actor isolated, so hop.
            Task { @MainActor in
                self?.canCheckForUpdates = value
            }
        }
    }

    func checkForUpdates() {
        // An accessory app must be active for Sparkle's window to come to the front.
        NSApp.activate()
        controller.checkForUpdates(nil)
    }
}
