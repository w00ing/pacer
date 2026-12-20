import Foundation
import PacerCore
import UserNotifications

/// Threshold, pace and reset notifications.
///
/// Each alert fires at most once per key. Keys are `provider|windowID|resetsAtEpoch|threshold` (threshold in whole
/// percent, or `pace` / `reset`). A key is persisted in UserDefaults only after the system accepted a notification
/// covering it, so an alert that could not be shown (not authorised yet, or `add` failed) fires on a later update in
/// the same window. Keys are deduplicated individually: an alert is posted if at least one of its keys is neither
/// fired nor being posted by another alert, and it marks only those keys. Right before posting, an alert is checked
/// again and dropped if its window has reset or its provider or notification type was turned off meanwhile. Reset
/// alerts that could not be posted are retried on later updates for an hour, since the next snapshot no longer shows
/// the transition. Keys are pruned once their reset is past.
@MainActor
final class Notifier {
    private static let firedKeysDefaultsKey = "notifier.firedKeys.v1"
    /// How long an undelivered reset alert is retried.
    static let resetRetention: TimeInterval = 3_600

    private let defaults: UserDefaults
    private let sink: any NotificationSink
    /// The settings now, for the check right before posting.
    private let currentSettings: @MainActor () -> PacerSettings
    /// key → resetsAt epoch seconds (0 when the window has no reset time).
    private var fired: [String: Double]
    /// Keys whose notification is waiting for authorisation or `add`. Not fired yet, but never posted twice.
    private var pending: Set<String> = []
    /// Reset alerts detected but not posted yet, by key.
    private var undeliveredResets: [String: Alert] = [:]
    /// Shared by concurrent deliveries so the permission prompt is requested once.
    private var authorization: Task<Bool, Never>?
    private var loggedNotAuthorized = false

    init(
        defaults: UserDefaults = PacerDefaults.shared,
        sink: any NotificationSink = UserNotificationSink(),
        currentSettings: @escaping @MainActor () -> PacerSettings
    ) {
        self.defaults = defaults
        self.sink = sink
        self.currentSettings = currentSettings
        self.fired = (defaults.dictionary(forKey: Self.firedKeysDefaultsKey) as? [String: Double]) ?? [:]
    }

    /// Asks for permission at launch so the first alert is not held up by the prompt. The system shows the prompt
    /// only once; later calls return the stored decision.
    func requestAuthorization() {
        Task { _ = await authorized() }
    }

    /// Evaluates one provider update.
    func process(_ snapshot: ProviderSnapshot, previous: ProviderSnapshot?, settings: PacerSettings, now: Date = Date()) {
        if prune(now: now) { persist() }
        retryUndeliveredResets(now: now)
        // Only fresh data triggers alerts; stale values were already evaluated when they were fresh.
        guard snapshot.status.state == .ok else { return }
        let provider = snapshot.provider

        for window in snapshot.windows {
            // A window whose reset has passed is over: its values describe a cycle that already ended, and its keys
            // may already be pruned, so evaluating it again would repeat the alert.
            if let resetsAt = window.resetsAt, resetsAt <= now { continue }
            let epoch = window.resetsAt.map { Int($0.timeIntervalSince1970) } ?? 0

            if settings.notifyThresholds {
                evaluateThresholds(window, provider: provider, epoch: epoch, settings: settings, now: now)
            }

            if settings.notifyPace, let pace = window.pace(now: now), pace.runsOutBeforeReset,
               let exhaustion = pace.projectedExhaustion {
                let key = Self.key(provider, window.id, epoch, "pace")
                if fired[key] == nil {
                    var body = "At this rate you run out at \(Format.clock(exhaustion, now: now))"
                    if let resetsAt = window.resetsAt {
                        body += ", before the reset at \(Format.clock(resetsAt, now: now))."
                    } else {
                        body += "."
                    }
                    deliver(Alert(
                        kind: .pace,
                        provider: provider,
                        identifier: key,
                        marks: [key: Double(epoch)],
                        title: "\(provider.displayName) \(window.label) is running out early",
                        body: body,
                        validUntil: window.resetsAt
                    ))
                }
            }
        }

        if settings.notifyReset, let previous {
            evaluateResets(snapshot, previous: previous, settings: settings, now: now)
        }
    }

    // MARK: Rules

    /// One alert per update for the highest crossed threshold, if it has not fired and is not being posted. The
    /// alert covers every threshold crossed for the first time (a jump from 70 % to 97 % crosses 80 % and 95 %),
    /// except keys another alert is already posting (an 82 % warning still waiting for authorisation keeps its key;
    /// the 97 % critical alert is posted anyway and marks only 95). A lower threshold first crossed after a higher one
    /// already fired (because the thresholds changed) is left unmarked and unposted: the earlier, more severe alert
    /// already covered it.
    private func evaluateThresholds(_ window: UsageWindow, provider: ProviderID, epoch: Int, settings: PacerSettings, now: Date) {
        let thresholds = Array(Set([settings.warningThreshold, settings.criticalThreshold])).sorted()

        // Windows without a reset time re-arm once usage drops below a threshold.
        if epoch == 0 {
            var changed = false
            for threshold in thresholds where window.used < threshold {
                let key = Self.key(provider, window.id, 0, Self.percentKey(threshold))
                if fired.removeValue(forKey: key) != nil { changed = true }
            }
            if changed { persist() }
        }

        let crossed = thresholds.filter { window.used >= $0 }
        guard let highest = crossed.last else { return }
        let highestKey = Self.key(provider, window.id, epoch, Self.percentKey(highest))
        guard fired[highestKey] == nil, !pending.contains(highestKey) else { return }
        var marks: [String: Double] = [:]
        for threshold in crossed {
            marks[Self.key(provider, window.id, epoch, Self.percentKey(threshold))] = Double(epoch)
        }

        var body: String
        if let resetsAt = window.resetsAt, resetsAt > now {
            body = "Resets in \(Format.duration(resetsAt.timeIntervalSince(now))) (\(Format.clock(resetsAt, now: now)))."
        } else {
            body = ""
        }
        if highest >= settings.criticalThreshold {
            body = body.isEmpty ? "Almost at the limit." : "Almost at the limit. " + body
        }
        deliver(Alert(
            kind: .threshold,
            provider: provider,
            identifier: highestKey,
            marks: marks,
            title: "\(provider.displayName) \(window.label) at \(Format.percent(window.used))",
            body: body,
            validUntil: window.resetsAt
        ))
    }

    /// A window that had been at or above the warning threshold reset: usage dropped and either its reset time moved
    /// forward, or the new data has no reset time and the old one has passed.
    private func evaluateResets(_ snapshot: ProviderSnapshot, previous: ProviderSnapshot, settings: PacerSettings, now: Date) {
        for old in previous.windows where old.used >= settings.warningThreshold {
            guard let oldReset = old.resetsAt,
                  let new = snapshot.windows.first(where: { $0.id == old.id }),
                  new.used < old.used
            else { continue }
            let didReset: Bool
            if let newReset = new.resetsAt {
                didReset = newReset.timeIntervalSince(oldReset) > 60
            } else {
                // A missing reset time alone is no evidence of a reset (e.g. a partial response).
                didReset = oldReset <= now
            }
            guard didReset else { continue }
            let key = Self.key(snapshot.provider, old.id, Int(oldReset.timeIntervalSince1970), "reset")
            guard fired[key] == nil, undeliveredResets[key] == nil else { continue }
            // Keep the key until a day after the old reset so a re-delivered snapshot cannot repeat it.
            deliverReset(Alert(
                kind: .reset,
                provider: snapshot.provider,
                identifier: key,
                marks: [key: oldReset.timeIntervalSince1970 + 86_400],
                title: "\(snapshot.provider.displayName) \(new.label) reset",
                body: "Now at \(Format.percent(new.used)).",
                validUntil: now.addingTimeInterval(Self.resetRetention)
            ))
        }
    }

    // MARK: Delivery

    private struct Alert {
        enum Kind {
            case threshold, pace, reset
        }

        var kind: Kind
        var provider: ProviderID
        var identifier: String
        /// Keys to persist (key → prune epoch) once the notification was added.
        var marks: [String: Double]
        var title: String
        var body: String
        /// After this the alert is pointless: the window's reset (thresholds, pace) or the retry limit (resets).
        var validUntil: Date?
    }

    private enum Outcome {
        case posted
        /// Not authorised, or `add` failed. Its keys stay unmarked.
        case undelivered
        /// No longer valid when its turn came.
        case dropped
    }

    /// Posts after authorisation and a last validity check; marks the keys it covers only once the system accepted it.
    private func deliver(_ alert: Alert, completion: ((Outcome) -> Void)? = nil) {
        // Per key: a key that fired, or that another alert is posting, is not this alert's to mark.
        let keys = Set(alert.marks.keys.filter { fired[$0] == nil && !pending.contains($0) })
        guard !keys.isEmpty else { return }
        pending.formUnion(keys)
        let sink = self.sink
        Task {
            var outcome = Outcome.undelivered
            if await authorized() {
                if isValid(alert, now: Date()) {
                    if await sink.add(identifier: alert.identifier, title: alert.title, body: alert.body) {
                        outcome = .posted
                    }
                } else {
                    outcome = .dropped
                }
            }
            pending.subtract(keys)
            if outcome == .posted {
                for key in keys {
                    fired[key] = alert.marks[key]
                }
                persist()
            }
            completion?(outcome)
        }
    }

    /// Whether the alert still applies: its window has not reset, and its provider and notification type are on.
    private func isValid(_ alert: Alert, now: Date) -> Bool {
        if let validUntil = alert.validUntil, validUntil <= now { return false }
        let settings = currentSettings()
        guard settings.enabledProviders.contains(alert.provider) else { return false }
        switch alert.kind {
        case .threshold: return settings.notifyThresholds
        case .pace: return settings.notifyPace
        case .reset: return settings.notifyReset
        }
    }

    /// Reset alerts stay queued until posted or no longer valid.
    private func deliverReset(_ alert: Alert) {
        undeliveredResets[alert.identifier] = alert
        deliver(alert) { [weak self] outcome in
            switch outcome {
            case .posted, .dropped:
                self?.undeliveredResets[alert.identifier] = nil
            case .undelivered:
                break
            }
        }
    }

    private func retryUndeliveredResets(now: Date) {
        for (key, alert) in undeliveredResets {
            if fired[key] != nil || !isValid(alert, now: now) {
                undeliveredResets[key] = nil
            } else if !pending.contains(key) {
                deliverReset(alert)
            }
        }
    }

    private func authorized() async -> Bool {
        let task: Task<Bool, Never>
        if let authorization {
            task = authorization
        } else {
            let sink = self.sink
            task = Task { await sink.authorize() }
            authorization = task
        }
        let granted = await task.value
        // Ask again next time: the user can allow notifications in System Settings at any point.
        if authorization == task { authorization = nil }
        if !granted, !loggedNotAuthorized {
            loggedNotAuthorized = true
            Log.notifier.info("Notifications not allowed; alerts stay pending until they are")
        } else if granted {
            loggedNotAuthorized = false
        }
        return granted
    }

    // MARK: Helpers

    /// Drops keys whose reset is in the past. Returns true if anything was removed.
    private func prune(now: Date) -> Bool {
        let cutoff = now.timeIntervalSince1970 - 60
        let before = fired.count
        fired = fired.filter { _, epoch in epoch == 0 || epoch > cutoff }
        return fired.count != before
    }

    private func persist() {
        defaults.set(fired, forKey: Self.firedKeysDefaultsKey)
    }

    private static func key(_ provider: ProviderID, _ windowID: String, _ epoch: Int, _ suffix: String) -> String {
        "\(provider.rawValue)|\(windowID)|\(epoch)|\(suffix)"
    }

    private static func percentKey(_ threshold: Double) -> String {
        String(Int((threshold * 100).rounded()))
    }
}


/// Where notifications go. The app uses `UserNotificationSink`; a test harness can substitute its own.
protocol NotificationSink: Sendable {
    /// True if alerts may be shown, asking the user first if they have not decided yet.
    func authorize() async -> Bool
    /// Adds a notification. True once the system accepted it.
    func add(identifier: String, title: String, body: String) async -> Bool
}

/// UNUserNotificationCenter delivery. Also installs the delegate that shows banners while Pacer is active.
final class UserNotificationSink: NotificationSink {
    private let delegate = NotificationDelegate()

    init() {
        UNUserNotificationCenter.current().delegate = delegate
    }

    func authorize() async -> Bool {
        let center = UNUserNotificationCenter.current()
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            do {
                return try await center.requestAuthorization(options: [.alert, .sound])
            } catch {
                Log.notifier.error("Notification authorization failed: \(error.localizedDescription, privacy: .public)")
                return false
            }
        case .denied:
            return false
        @unknown default:
            return false
        }
    }

    func add(identifier: String, title: String, body: String) async -> Bool {
        let content = UNMutableNotificationContent()
        content.title = title
        if !body.isEmpty { content.body = body }
        content.sound = .default
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
            return true
        } catch {
            Log.notifier.error("Posting a notification failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}

/// Shows banners even while Pacer is the active app (it is whenever the popover or Settings is open).
private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate, Sendable {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
