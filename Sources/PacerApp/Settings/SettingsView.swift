import AppKit
import Combine
import PacerCore
import SwiftUI
import UserNotifications

/// Actions the Settings window needs from the app.
struct SettingsActions {
    var checkForUpdates: @MainActor () -> Void
    /// Reads an observable property, so the view updates when it changes.
    var canCheckForUpdates: @MainActor () -> Bool
    /// The OpenCode Go key was saved or removed.
    var openCodeGoKeyChanged: @MainActor () -> Void
}

struct SettingsView: View {
    let model: AppModel
    let actions: SettingsActions

    @State private var keyDraft = ""
    @State private var hasSavedKey = false
    @State private var keyMessage: String?
    @State private var launchAtLogin = false
    @State private var launchMessage: String?
    @State private var cliState: CLIInstaller.State = .notInstalled
    @State private var cliMessage: String?
    /// Destination of an existing `pacer` link the user is asked to replace.
    @State private var linkToReplace: String?
    @State private var notificationsDenied = false

    private static let intervals: [TimeInterval] = [60, 120, 300, 600, 900]
    private static let approvalMessage = "Approve Pacer in System Settings › General › Login Items."

    var body: some View {
        Form {
            menuBarSection
            providersSection
            refreshSection
            alertsSection
            openCodeSection
            generalSection
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 640)
        .onAppear(perform: reloadState)
        // Login items and notification permission change in System Settings; pick that up on return.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            reloadState()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            reloadState()
        }
    }

    // MARK: Menu bar

    private var menuBarSection: some View {
        Section {
            Picker("Menu bar", selection: menuBarModeBinding) {
                Text("Full").tag(MenuBarMode.full)
                Text("Compact").tag(MenuBarMode.compact)
            }
            .pickerStyle(.segmented)
        } footer: {
            Text(model.settings.menuBarMode == .full
                ? "Shows every enabled provider."
                : "Shows only the provider with the least left. The tooltip lists all.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var menuBarModeBinding: Binding<MenuBarMode> {
        Binding {
            model.settings.menuBarMode
        } set: { mode in
            model.updateSettings { $0.menuBarMode = mode }
        }
    }

    // MARK: Providers

    private var providersSection: some View {
        Section {
            let order = model.settings.providerOrder
            ForEach(Array(order.enumerated()), id: \.element) { index, id in
                HStack(spacing: 8) {
                    Toggle("", isOn: enabledBinding(id))
                        .labelsHidden()
                        .toggleStyle(.checkbox)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(id.displayName)
                        if let hint = providerHint(id) {
                            Text(hint)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer()
                    Button {
                        move(id, by: -1)
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .disabled(index == 0)
                    .accessibilityLabel("Move \(id.displayName) up")
                    Button {
                        move(id, by: 1)
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .disabled(index == order.count - 1)
                    .accessibilityLabel("Move \(id.displayName) down")
                }
                .buttonStyle(.borderless)
            }
        } header: {
            Text("Providers")
        } footer: {
            Text("Order applies to the menu bar and popover. Unchecked providers are hidden.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func providerHint(_ id: ProviderID) -> String? {
        guard let snapshot = model.snapshot(for: id) else { return nil }
        switch snapshot.status.state {
        case .ok:
            guard let fetchedAt = snapshot.fetchedAt else { return nil }
            return "Updated \(Format.relative(fetchedAt))"
        case .stale, .error, .notConfigured:
            return snapshot.status.message
        }
    }

    private func enabledBinding(_ id: ProviderID) -> Binding<Bool> {
        Binding {
            !model.settings.disabledProviders.contains(id)
        } set: { enabled in
            model.updateSettings { settings in
                if enabled {
                    settings.disabledProviders.remove(id)
                } else {
                    settings.disabledProviders.insert(id)
                }
            }
        }
    }

    private func move(_ id: ProviderID, by offset: Int) {
        model.updateSettings { settings in
            guard let index = settings.providerOrder.firstIndex(of: id) else { return }
            let target = index + offset
            guard settings.providerOrder.indices.contains(target) else { return }
            settings.providerOrder.swapAt(index, target)
        }
    }

    // MARK: Refresh

    private var refreshSection: some View {
        Section {
            Picker("Refresh every", selection: intervalBinding) {
                ForEach(intervalOptions, id: \.self) { interval in
                    Text(Self.intervalLabel(interval)).tag(interval)
                }
            }
        } header: {
            Text("Refresh")
        } footer: {
            Text("Gemini refreshes at most every 5 minutes. Intervals double in Low Power Mode.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var intervalOptions: [TimeInterval] {
        let current = model.settings.refreshInterval
        return Self.intervals.contains(current) ? Self.intervals : (Self.intervals + [current]).sorted()
    }

    private var intervalBinding: Binding<TimeInterval> {
        Binding {
            model.settings.refreshInterval
        } set: { interval in
            model.updateSettings { $0.refreshInterval = interval }
        }
    }

    private static func intervalLabel(_ interval: TimeInterval) -> String {
        let minutes = Int((interval / 60).rounded())
        return minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }

    // MARK: Alerts

    private var alertsSection: some View {
        Section {
            Stepper(value: warningBinding, in: 0.5...0.95, step: 0.05) {
                LabeledContent("Warning at", value: Format.percent(model.settings.warningThreshold))
            }
            Stepper(value: criticalBinding, in: 0.55...1.0, step: 0.05) {
                LabeledContent("Critical at", value: Format.percent(model.settings.criticalThreshold))
            }
            Toggle("Notify when a limit crosses a threshold", isOn: settingBinding(\.notifyThresholds))
            Toggle("Warn when the pace runs out before the reset", isOn: settingBinding(\.notifyPace))
            Toggle("Notify when a limit resets", isOn: settingBinding(\.notifyReset))
            if notificationsDenied {
                HStack {
                    Text("Notifications are turned off for Pacer.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Open System Settings") {
                        Self.openNotificationSettings()
                    }
                }
            }
        } header: {
            Text("Alerts")
        } footer: {
            Text("Bars turn orange at the warning level or when you are burning 1.5× faster than the window allows, and red at the critical level.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var warningBinding: Binding<Double> {
        Binding {
            model.settings.warningThreshold
        } set: { value in
            let warning = Self.roundPercent(value)
            model.updateSettings { settings in
                settings.warningThreshold = warning
                if settings.criticalThreshold <= warning {
                    settings.criticalThreshold = min(1, Self.roundPercent(warning + 0.05))
                }
            }
        }
    }

    private var criticalBinding: Binding<Double> {
        Binding {
            model.settings.criticalThreshold
        } set: { value in
            let critical = Self.roundPercent(value)
            model.updateSettings { settings in
                settings.criticalThreshold = critical
                if settings.warningThreshold >= critical {
                    settings.warningThreshold = max(0.5, Self.roundPercent(critical - 0.05))
                }
            }
        }
    }

    private func settingBinding(_ keyPath: WritableKeyPath<PacerSettings, Bool>) -> Binding<Bool> {
        Binding {
            model.settings[keyPath: keyPath]
        } set: { value in
            model.updateSettings { $0[keyPath: keyPath] = value }
        }
    }

    private static func roundPercent(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }

    private nonisolated static func notificationsDenied() async -> Bool {
        await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                continuation.resume(returning: settings.authorizationStatus == .denied)
            }
        }
    }

    private static func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? "com.wooyeong.pacer"
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: OpenCode Go

    private var openCodeSection: some View {
        Section {
            SecureField(
                "API key",
                text: $keyDraft,
                prompt: Text(hasSavedKey ? "Saved in your Keychain" : "Paste a Go API key")
            )
            .onSubmit(saveKey)
            HStack {
                Button("Save", action: saveKey)
                    .disabled(trimmedKey.isEmpty)
                Button("Remove", role: .destructive, action: removeKey)
                    .disabled(!hasSavedKey)
                Spacer()
                if let keyMessage {
                    Text(keyMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("OpenCode Go")
        } footer: {
            Text("Optional. Without a key, Pacer uses your OpenCode sign-in. The key is stored only in your Keychain.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var trimmedKey: String {
        keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func saveKey() {
        let key = trimmedKey
        guard !key.isEmpty else { return }
        do {
            try PacerKeychain.saveOpenCodeGoKey(key)
            keyDraft = ""
            hasSavedKey = true
            keyMessage = "Saved."
            actions.openCodeGoKeyChanged()
        } catch {
            keyMessage = "Couldn't save the key to the Keychain."
        }
    }

    private func removeKey() {
        do {
            try PacerKeychain.deleteOpenCodeGoKey()
            hasSavedKey = false
            keyMessage = "Removed."
            actions.openCodeGoKeyChanged()
        } catch {
            keyMessage = "Couldn't remove the key from the Keychain."
        }
    }

    // MARK: General

    private var generalSection: some View {
        Section {
            Toggle("Launch at login", isOn: launchBinding)
            if let launchMessage {
                HStack {
                    Text(launchMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if LaunchAtLogin.requiresApproval {
                        Button("Open Login Items") {
                            LaunchAtLogin.openSystemSettings()
                        }
                    }
                }
            }

            LabeledContent {
                Button(cliButtonTitle) {
                    installCLI()
                }
                .disabled(cliState == .blockedByFile)
                .confirmationDialog(
                    "Replace the existing link?",
                    isPresented: Binding { linkToReplace != nil } set: { if !$0 { linkToReplace = nil } },
                    presenting: linkToReplace
                ) { destination in
                    Button("Replace") {
                        installCLI(replacing: destination)
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { destination in
                    Text("\(CLIInstaller.displayPath) points to \(destination). Point it to this copy of Pacer instead?")
                }
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Command line tool")
                    Text(cliMessage ?? cliStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            LabeledContent {
                Button("Check for Updates…") {
                    actions.checkForUpdates()
                }
                .disabled(!actions.canCheckForUpdates())
            } label: {
                Text("Updates")
            }

            LabeledContent("Version", value: Self.versionString)
        } header: {
            Text("General")
        }
    }

    private var launchBinding: Binding<Bool> {
        Binding {
            launchAtLogin
        } set: { enabled in
            do {
                try LaunchAtLogin.setEnabled(enabled)
                launchMessage = nil
            } catch {
                launchMessage = "Couldn't change the login item: \(error.localizedDescription)"
            }
            launchAtLogin = LaunchAtLogin.isEnabled
            if LaunchAtLogin.requiresApproval {
                launchMessage = Self.approvalMessage
            }
        }
    }

    private var cliButtonTitle: String {
        switch cliState {
        case .installed: "Reinstall"
        case .linkedElsewhere: "Replace…"
        case .notInstalled, .blockedByFile: "Install"
        }
    }

    private var cliStatusText: String {
        switch cliState {
        case .notInstalled:
            "Links \(CLIInstaller.displayPath) to the pacer tool inside this app."
        case .installed:
            "Installed at \(CLIInstaller.displayPath)."
        case .linkedElsewhere(let destination):
            "\(CLIInstaller.displayPath) points to \(destination)."
        case .blockedByFile:
            "\(CLIInstaller.displayPath) exists and is not a symlink. Remove it to install."
        }
    }

    /// Installs the CLI link. A link to somewhere else is replaced only after the user confirmed that destination;
    /// CLIInstaller checks again right before removing it.
    private func installCLI(replacing confirmed: String? = nil) {
        let current = CLIInstaller.state()
        if confirmed == nil, case .linkedElsewhere(let destination) = current {
            cliState = current
            linkToReplace = destination
            return
        }
        do {
            try CLIInstaller.install(replacing: confirmed)
            cliState = CLIInstaller.state()
            cliMessage = "Installed at \(CLIInstaller.displayPath). Make sure ~/.local/bin is on your PATH."
        } catch {
            cliState = CLIInstaller.state()
            cliMessage = error.localizedDescription
        }
    }

    private static var versionString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? PacerInfo.version
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(version) (\($0))" } ?? version
    }

    // MARK: State

    /// Re-reads state that can change outside Pacer and drops messages that no longer describe it.
    private func reloadState() {
        // Attributes-only check: never reads the secret.
        let savedKey = PacerKeychain.hasOpenCodeGoKey()
        if savedKey != hasSavedKey { keyMessage = nil }
        hasSavedKey = savedKey

        launchAtLogin = LaunchAtLogin.isEnabled
        launchMessage = LaunchAtLogin.requiresApproval ? Self.approvalMessage : nil

        let cli = CLIInstaller.state()
        if cli != cliState { cliMessage = nil }
        cliState = cli

        Task {
            notificationsDenied = await Self.notificationsDenied()
        }
    }
}
