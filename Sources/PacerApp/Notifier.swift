import Foundation
import PacerCore
import UserNotifications

/// Threshold, pace and reset notifications.
///
/// Each alert fires at most once per key. Keys are `provider|windowID|resetsAtEpoch|threshold` (threshold in whole
/// percent, or `pace` / `reset`). A key is persisted in UserDefaults only after the system accepted its notification,
/// so an alert that could not be shown (not authorised yet, or `add` failed) fires on a later update in the same
/// window. Keys are pruned once their reset is past.
@MainActor
final class Notifier {
    private static let firedKeysDefaultsKey = "notifier.firedKeys.v1"

    private let defaults: UserDefaults
    private let sink: any NotificationSink
    /// key → resetsAt epoch seconds (0 when the window has no reset time).
    private var fired: [String: Double]
    /// Keys whose notification is waiting for authorisation or `add`. Not fired yet, but never posted twice.
    private var pending: Set<String> = []
    /// Shared by concurrent deliveries so the permission prompt is requested once.
    private var authorization: Task<Bool, Never>?
    private var loggedNotAuthorized = false

    init(defaults: UserDefaults = PacerDefaults.shared, sink: any NotificationSink = UserNotificationSink()) {
        self.defaults = defaults
        self.sink = sink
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
                        identifier: key,
                        marks: [key: Double(epoch)],
                        title: "\(provider.displayName) \(window.label) is running out early",
                        body: body
                    ))
                }
            }
        }

        if settings.notifyReset, let previous {
            evaluateResets(snapshot, previous: previous, settings: settings, now: now)
        }
    }

    // MARK: Rules

    /// One alert per update for the highest crossed threshold, if it has not fired yet. The alert covers every
    /// threshold crossed for the first time (a jump from 70 % to 97 % crosses 80 % and 95 %); all of their keys are
    /// marked once that alert was posted. A lower threshold first crossed after a higher one already fired (because
    /// the thresholds changed) is left unmarked and unposted: the earlier, more severe alert already covered it.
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
        guard fired[highestKey] == nil else { return }
        var marks: [String: Double] = [:]
        for threshold in crossed {
            let key = Self.key(provider, window.id, epoch, Self.percentKey(threshold))
            if fired[key] == nil { marks[key] = Double(epoch) }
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
            identifier: highestKey,
            marks: marks,
            title: "\(provider.displayName) \(window.label) at \(Format.percent(window.used))",
            body: body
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
            guard fired[key] == nil else { continue }
            // Keep the key until a day after the old reset so a re-delivered snapshot cannot repeat it.
            deliver(Alert(
                identifier: key,
                marks: [key: oldReset.timeIntervalSince1970 + 86_400],
                title: "\(snapshot.provider.displayName) \(new.label) reset",
                body: "Now at \(Format.percent(new.used))."
            ))
        }
    }

    // MARK: Delivery

    private struct Alert {
        var identifier: String
        /// Keys to persist (key → prune epoch) once the notification was added.
        var marks: [String: Double]
        var title: String
        var body: String
    }

    /// Posts after authorisation; marks the alert's keys only once the system accepted it.
    private func deliver(_ alert: Alert) {
        let keys = Set(alert.marks.keys)
        guard !keys.isEmpty, pending.isDisjoint(with: keys) else { return }
        pending.formUnion(keys)
        let sink = self.sink
        Task {
            var posted = false
            if await authorized() {
                posted = await sink.add(identifier: alert.identifier, title: alert.title, body: alert.body)
            }
            pending.subtract(keys)
            guard posted else { return }
            for (key, epoch) in alert.marks {
                fired[key] = epoch
            }
            persist()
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
