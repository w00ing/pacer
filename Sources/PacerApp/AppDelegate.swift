import AppKit
import PacerCore

/// Wires the model, scheduler, notifier, updater, status item and Settings window together.
///
/// Debug builds only (`scripts/build.sh --debug`): `--open-popover` and `--open-settings` open the popover or the
/// Settings window shortly after launch; `--snapshot-dir <dir>` renders PNGs of the menu bar title, popover and
/// Settings, then quits (see DebugSnapshots). Release builds contain none of this.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel?
    private var scheduler: Scheduler?
    private var notifier: Notifier?
    private var updater: Updater?
    private var statusController: StatusItemController?
    private var settingsController: SettingsWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.make()

        let model = AppModel()
        model.loadCache()
        let notifier = Notifier(currentSettings: { [weak model] in model?.settings ?? .default })
        let scheduler = Scheduler(model: model)
        let updater = Updater()

        scheduler.onResult = { [weak model, notifier] snapshot, previous in
            guard let model else { return }
            notifier.process(snapshot, previous: previous, settings: model.settings)
        }
        model.onSettingsChange = { [weak scheduler] old, new in
            scheduler?.settingsChanged(old: old, new: new)
        }

        let actions = AppActions(
            refresh: { [weak scheduler] in scheduler?.refreshAll() },
            openSettings: { [weak self] in self?.showSettings() },
            quit: { NSApp.terminate(nil) }
        )
        let statusController = StatusItemController(model: model, actions: actions)
        statusController.onPopoverWillShow = { [weak scheduler] in scheduler?.popoverWillOpen() }

        let settingsActions = SettingsActions(
            checkForUpdates: { [weak updater] in updater?.checkForUpdates() },
            canCheckForUpdates: { [weak updater] in updater?.canCheckForUpdates ?? false },
            openCodeGoKeyChanged: { [weak scheduler] in scheduler?.configurationChanged(.opencodeGo) }
        )
        let settingsController = SettingsWindowController(model: model, actions: settingsActions)

        self.model = model
        self.notifier = notifier
        self.scheduler = scheduler
        self.updater = updater
        self.statusController = statusController
        self.settingsController = settingsController

        scheduler.start()
        // Shows the permission prompt early; each alert still waits for authorisation before it is marked fired.
        notifier.requestAuthorization()
        #if DEBUG
        handleDebugLaunchArguments()
        #endif
    }

    /// Opening Pacer again (Finder, Spotlight) while it runs shows the popover.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusController?.showPopover()
        return false
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    private func showSettings() {
        statusController?.closePopover()
        settingsController?.show()
    }

    #if DEBUG
    private func handleDebugLaunchArguments() {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--open-popover") {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                self?.statusController?.showPopover()
            }
        }
        if arguments.contains("--open-settings") {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                self?.showSettings()
            }
        }
        if let directory = DebugSnapshots.directory(from: arguments),
           let model, let statusController, let settingsController {
            Task {
                await DebugSnapshots.run(into: directory, model: model, status: statusController, settings: settingsController)
            }
        }
    }
    #endif
}

/// A main menu is never visible for an accessory app, but its key equivalents still work while Pacer is active.
/// The Edit menu makes ⌘V work in the API key field; ⌘W closes Settings.
@MainActor
enum MainMenu {
    static func make() -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Pacer")
        appMenu.addItem(withTitle: "Quit Pacer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)

        return main
    }
}
