import AppKit
import SwiftUI

/// Hosts SettingsView in a plain NSWindow. The window and its view tree are released when closed.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let actions: SettingsActions
    private var window: NSWindow?

    init(model: AppModel, actions: SettingsActions) {
        self.model = model
        self.actions = actions
    }

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        // Accessory apps must activate explicitly for the window to come to the front.
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    #if DEBUG
    /// The window's content view while open, for debug snapshots.
    var contentView: NSView? { window?.contentView }
    #endif

    func close() {
        window?.performClose(nil)
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: SettingsView(model: model, actions: actions))
        hosting.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: hosting)
        window.title = "Pacer Settings"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }

    func windowWillClose(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.window = nil
        }
    }
}
