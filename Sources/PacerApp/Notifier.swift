import Foundation
import PacerCore
import UserNotifications

/// Threshold, pace and reset notifications.
///
/// Each alert fires at most once per key. Keys are `provider|windowID|resetsAtEpoch|threshold` (threshold in whole
/// percent, or `pace` / `reset`). Fired keys are persisted in UserDefaults and pruned once their reset is past.
@MainActor
final class Notifier {
    private static let firedKeysDefaultsKey = "notifier.firedKeys.v1"

    private let defaults: UserDefaults
    private let center: UNUserNotificationCenter
    private let delegate = NotificationDelegate()
    /// key → resetsAt epoch seconds (0 when the window has no reset time).
    private var fired: [String: Double]

    init(defaults: UserDefaults = PacerDefaults.shared) {
        self.defaults = defaults
        self.center = UNUserNotificationCenter.current()
        self.fired = (defaults.dictionary(forKey: Self.firedKeysDefaultsKey) as? [String: Double]) ?? [:]
        center.delegate = delegate
    }

    /// Asks for permission. The system shows the prompt only once; later calls return the stored decision.
    func requestAuthorization() {
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error {
                Log.notifier.error("Notification authorization failed: \(error.localizedDescription, privacy: .public)")
            } else if !granted {
                Log.notifier.info("Notifications not allowed")
            }
        }
    }

    /// Evaluates one provider update.
    func process(_ snapshot: ProviderSnapshot, previous: ProviderSnapshot?, settings: PacerSettings) {
        let now = Date()
        var changed = prune(now: now)
        defer {
            if changed { persist() }
        }
        // Only fresh data triggers alerts; stale values were already evaluated when they were fresh.
        guard snapshot.status.state == .ok else { return }
        let provider = snapshot.provider

        for window in snapshot.windows {
            let epoch = window.resetsAt.map { Int($0.timeIntervalSince1970) } ?? 0

            if settings.notifyThresholds {
                changed = evaluateThresholds(window, provider: provider, epoch: epoch, settings: settings, now: now) || changed
            }

            if settings.notifyPace, let pace = window.pace(now: now), pace.runsOutBeforeReset,
               let exhaustion = pace.projectedExhaustion {
                let key = Self.key(provider, window.id, epoch, "pace")
                if fired[key] == nil {
                    fired[key] = Double(epoch)
                    changed = true
                    var body = "At this rate you run out at \(Format.clock(exhaustion, now: now))"
                    if let resetsAt = window.resetsAt {
                        body += ", before the reset at \(Format.clock(resetsAt, now: now))."
                    } else {
                        body += "."
                    }
                    post(key: key, title: "\(provider.displayName) \(window.label) is running out early", body: body)
                }
            }
        }

        if settings.notifyReset, let previous {
            changed = evaluateResets(snapshot, previous: previous, settings: settings) || changed
        }
    }

    // MARK: Rules

    /// Notifies once for the highest crossed threshold and marks every crossed threshold as fired.
    private func evaluateThresholds(_ window: UsageWindow, provider: ProviderID, epoch: Int, settings: PacerSettings, now: Date) -> Bool {
        var changed = false
        let thresholds = Array(Set([settings.warningThreshold, settings.criticalThreshold])).sorted()
        let crossed = thresholds.filter { window.used >= $0 }

        // Windows without a reset time re-arm once usage drops below a threshold.
        if epoch == 0 {
            for threshold in thresholds where window.used < threshold {
                let key = Self.key(provider, window.id, 0, Self.percentKey(threshold))
                if fired.removeValue(forKey: key) != nil { changed = true }
            }
        }

        guard let highest = crossed.last else { return changed }
        let highestKey = Self.key(provider, window.id, epoch, Self.percentKey(highest))
        let shouldNotify = fired[highestKey] == nil
        for threshold in crossed {
            let key = Self.key(provider, window.id, epoch, Self.percentKey(threshold))
            if fired[key] == nil {
                fired[key] = Double(epoch)
                changed = true
            }
        }
        if shouldNotify {
            var body: String
            if let resetsAt = window.resetsAt, resetsAt > now {
                body = "Resets in \(Format.duration(resetsAt.timeIntervalSince(now))) (\(Format.clock(resetsAt, now: now)))."
            } else {
                body = ""
            }
            if highest >= settings.criticalThreshold {
                body = body.isEmpty ? "Almost at the limit." : "Almost at the limit. " + body
            }
            post(key: highestKey, title: "\(provider.displayName) \(window.label) at \(Format.percent(window.used))", body: body)
        }
        return changed
    }

    /// A window that had been at or above the warning threshold reset (resetsAt advanced and usage dropped).
    private func evaluateResets(_ snapshot: ProviderSnapshot, previous: ProviderSnapshot, settings: PacerSettings) -> Bool {
        var changed = false
        for old in previous.windows where old.used >= settings.warningThreshold {
            guard let oldReset = old.resetsAt,
                  let new = snapshot.windows.first(where: { $0.id == old.id }),
                  new.used < old.used
            else { continue }
            let advanced = new.resetsAt.map { $0.timeIntervalSince(oldReset) > 60 } ?? true
            guard advanced else { continue }
            let key = Self.key(snapshot.provider, old.id, Int(oldReset.timeIntervalSince1970), "reset")
            guard fired[key] == nil else { continue }
            // Keep the key until a day after the old reset so a re-delivered snapshot cannot repeat it.
            fired[key] = oldReset.timeIntervalSince1970 + 86_400
            changed = true
            post(key: key, title: "\(snapshot.provider.displayName) \(new.label) reset", body: "Now at \(Format.percent(new.used)).")
        }
        return changed
    }

    // MARK: Helpers

    private func post(key: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        if !body.isEmpty { content.body = body }
        content.sound = .default
        let request = UNNotificationRequest(identifier: key, content: content, trigger: nil)
        center.add(request) { error in
            if let error {
                Log.notifier.error("Posting a notification failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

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

/// Shows banners even while Pacer is the active app (it is whenever the popover or Settings is open).
private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate, Sendable {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
