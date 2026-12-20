import AppKit
import Observation
import PacerCore
import SwiftUI

/// Actions shared by the popover footer and the status item menu.
struct AppActions {
    var refresh: @MainActor () -> Void
    var openSettings: @MainActor () -> Void
    var quit: @MainActor () -> Void
}

/// Owns the NSStatusItem, renders the percent-remaining title from the model and shows the popover.
@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate {
    /// Called right before the popover opens (used to refresh stale providers).
    var onPopoverWillShow: (() -> Void)?

    private let model: AppModel
    private let actions: AppActions
    private let clock = PopoverClock()
    private let statusItem: NSStatusItem
    private var popover: NSPopover?
    private var lastContent: StatusTitle.Content?
    private var lastSummary: String?

    init(model: AppModel, actions: AppActions) {
        self.model = model
        self.actions = actions
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        statusItem.autosaveName = "PacerStatusItem"
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            // The whole title is one image sized to its content (see StatusTitle), so the variable-length item is
            // exactly as wide as the content plus the system's item spacing.
            button.title = ""
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleNone
            button.setAccessibilityLabel("Pacer")
            // No appearance observation: the image resolves its colours whenever the menu bar draws it.
        }
        observeModel()
        render()
    }

    // MARK: Title

    private func observeModel() {
        withObservationTracking {
            _ = model.snapshots
            _ = model.settings
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.render()
                self?.observeModel()
            }
        }
    }

    func render() {
        guard let button = statusItem.button else { return }
        let snapshots = model.snapshots
        let entries = StatusTitle.entries(providers: model.enabledProviders, snapshots: snapshots, settings: model.settings)
        let content = StatusTitle.content(entries, mode: model.settings.menuBarMode)
        // Touch the button only when something changed; every change redraws the menu bar copies.
        if content != lastContent {
            button.image = StatusTitle.image(content)
            lastContent = content
        }
        // The tooltip lists every enabled provider, in compact mode too.
        let summary = StatusTitle.summary(entries, snapshots: snapshots)
        if summary != lastSummary {
            button.toolTip = summary
            button.setAccessibilityValue(summary)
            lastSummary = summary
        }
    }

    // MARK: Clicks

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showMenu()
        } else {
            togglePopover()
        }
    }

    private func showMenu() {
        guard let button = statusItem.button else { return }
        popover?.performClose(nil)
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(title: "Refresh", key: "r") { [actions] in actions.refresh() })
        menu.addItem(ClosureMenuItem(title: "Settings…", key: ",") { [actions] in actions.openSettings() })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Quit Pacer", key: "q") { [actions] in actions.quit() })
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 5), in: button)
    }

    // MARK: Popover

    func togglePopover() {
        if let popover, popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover()
        }
    }

    func showPopover() {
        guard let button = statusItem.button else { return }
        if popover?.isShown == true { return }
        let popover = self.popover ?? makePopover()
        self.popover = popover
        // Fresh relative times for the first frame; the ticking timer starts once the popover is on screen.
        clock.tick()
        onPopoverWillShow?()
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func closePopover() {
        popover?.performClose(nil)
    }

    private func makePopover() -> NSPopover {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        let root = PopoverView(model: model, clock: clock, actions: actions)
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        return popover
    }

    /// The countdown ticks only while the popover is actually shown: if showing fails, no timer is left running.
    func popoverDidShow(_ notification: Notification) {
        clock.start()
    }

    func popoverDidClose(_ notification: Notification) {
        clock.stop()
        // Release the SwiftUI hierarchy while closed to keep idle memory low.
        popover?.contentViewController = nil
        popover = nil
    }

    #if DEBUG
    // MARK: Debug snapshots

    /// The status bar button, for debug snapshots.
    var button: NSStatusBarButton? { statusItem.button }

    /// Width of the status item's window (button plus the system's item spacing), in points.
    var occupiedWidth: CGFloat? { statusItem.button?.window?.frame.width }

    /// Shows arbitrary content (synthetic data for width measurements); `render()` restores the real title.
    func debugShow(_ content: StatusTitle.Content) {
        statusItem.button?.image = StatusTitle.image(content)
        lastContent = content
    }
    #endif
}

/// Drives relative time text in the popover. Ticks only while the popover is visible.
@MainActor
@Observable
final class PopoverClock {
    private(set) var now = Date()
    @ObservationIgnored private var timer: Timer?

    /// Updates `now` without starting the timer.
    func tick() {
        now = Date()
    }

    func start() {
        now = Date()
        timer?.invalidate()
        let timer = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.now = Date() }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }
}

/// NSMenuItem that runs a main-actor closure.
private final class ClosureMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(title: String, key: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        self.target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Menu actions are delivered on the main thread.
    @MainActor @objc private func run() {
        handler()
    }
}
