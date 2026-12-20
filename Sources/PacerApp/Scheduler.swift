import AppKit
import Foundation
import PacerCore

/// Runs an independent refresh loop per provider.
///
/// - Interval: `settings.refreshInterval` (Gemini at least 300 s), doubled in Low Power Mode.
/// - Failures back off exponentially (interval × 2^n, capped at 30 min); a 429 `retryAfter` wins.
/// - `needsUserAction` halts a provider until a manual refresh or a settings change.
/// - Sleep pauses all loops; wake refreshes everything.
/// Timers are `Task.sleep` with tolerance, so nothing ticks while idle between refreshes.
@MainActor
final class Scheduler {
    /// Called after each result is merged into the model, with (new, previous).
    var onResult: ((ProviderSnapshot, ProviderSnapshot?) -> Void)?

    private let model: AppModel
    private let environment: ProviderEnvironment
    private var providers: [ProviderID: any UsageProvider] = [:]
    private var timers: [ProviderID: Task<Void, Never>] = [:]
    private var fetches: [ProviderID: Task<Void, Never>] = [:]
    private var failures: [ProviderID: Int] = [:]
    private var halted: Set<ProviderID> = []
    private var asleep = false
    private var wakeTask: Task<Void, Never>?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    private static let maxBackoff: TimeInterval = 30 * 60
    private static let popoverStaleAfter: TimeInterval = 60
    private static let wakeDelay: TimeInterval = 5

    init(model: AppModel, environment: ProviderEnvironment = .live(allowInteractiveKeychain: true)) {
        self.model = model
        self.environment = environment
    }

    // MARK: Lifecycle

    /// Schedules every enabled provider. Providers whose cached data is fresh wait for their next due time.
    func start() {
        observeSystem()
        let now = Date()
        for id in model.enabledProviders {
            if let snapshot = model.snapshot(for: id), snapshot.status.state == .ok {
                let due = snapshot.attemptedAt.addingTimeInterval(baseInterval(for: id))
                let wait = max(due.timeIntervalSince(now), retryWait(snapshot, now: now) ?? 0)
                if wait > 1 {
                    schedule(id, after: wait)
                    continue
                }
            }
            fetch(id)
        }
    }

    // MARK: Triggers

    /// Manual refresh: resumes halted providers and resets backoff. A pending 429 `retryAfter` is still honoured.
    func refreshAll() {
        let now = Date()
        for id in model.enabledProviders {
            halted.remove(id)
            failures[id] = 0
            if let snapshot = model.snapshot(for: id), retryWait(snapshot, now: now) != nil {
                continue
            }
            fetch(id)
        }
    }

    /// Manual refresh of one provider (e.g. after the OpenCode Go key changed).
    func refresh(_ id: ProviderID) {
        guard model.enabledProviders.contains(id) else { return }
        halted.remove(id)
        failures[id] = 0
        fetch(id)
    }

    /// Popover opened: refresh providers whose last attempt is older than 60 s.
    func popoverWillOpen() {
        let now = Date()
        for id in model.enabledProviders where !halted.contains(id) && fetches[id] == nil {
            guard let snapshot = model.snapshot(for: id) else {
                fetch(id)
                continue
            }
            if retryWait(snapshot, now: now) != nil { continue }
            if now.timeIntervalSince(snapshot.attemptedAt) > Self.popoverStaleAfter {
                fetch(id)
            }
        }
    }

    /// Settings changed: halted providers resume, new providers fetch now, the rest are rescheduled.
    func settingsChanged(old: PacerSettings, new: PacerSettings) {
        let enabled = Set(new.enabledProviders)
        for id in ProviderID.allCases where !enabled.contains(id) {
            timers[id]?.cancel()
            timers[id] = nil
            halted.remove(id)
            failures[id] = 0
        }
        let wasHalted = halted
        halted.removeAll()
        let wasEnabled = Set(old.enabledProviders)
        for id in new.enabledProviders where fetches[id] == nil {
            if !wasEnabled.contains(id) || wasHalted.contains(id) || model.snapshot(for: id) == nil {
                fetch(id)
            } else {
                reschedule(id)
            }
        }
    }

    // MARK: Loop

    private func provider(for id: ProviderID) -> any UsageProvider {
        if let existing = providers[id] { return existing }
        let made = Providers.make(id, environment: environment)
        providers[id] = made
        return made
    }

    private func fetch(_ id: ProviderID) {
        guard fetches[id] == nil, !asleep else { return }
        timers[id]?.cancel()
        timers[id] = nil
        let provider = provider(for: id)
        let previous = model.snapshot(for: id)
        model.setRefreshing(id, true)
        fetches[id] = Task { [weak self] in
            let result = await UsageService.refresh(provider, previous: previous, now: Date())
            self?.finish(id, result)
        }
    }

    private func finish(_ id: ProviderID, _ snapshot: ProviderSnapshot) {
        fetches[id] = nil
        model.setRefreshing(id, false)
        let previous = model.apply(snapshot)
        onResult?(snapshot, previous)

        if snapshot.status.state == .ok {
            failures[id] = 0
        } else {
            failures[id, default: 0] += 1
        }
        if snapshot.status.needsUserAction {
            halted.insert(id)
            timers[id]?.cancel()
            timers[id] = nil
            Log.scheduler.info("\(id.rawValue, privacy: .public) needs user action; automatic refresh paused")
            return
        }
        guard !asleep, model.enabledProviders.contains(id) else { return }
        schedule(id, after: nextDelay(for: id, snapshot: snapshot, now: Date()))
    }

    private func reschedule(_ id: ProviderID) {
        guard !asleep, !halted.contains(id), fetches[id] == nil else { return }
        guard let snapshot = model.snapshot(for: id) else {
            fetch(id)
            return
        }
        let now = Date()
        let due = snapshot.attemptedAt.addingTimeInterval(nextDelay(for: id, snapshot: snapshot, now: snapshot.attemptedAt))
        let wait = max(due.timeIntervalSince(now), retryWait(snapshot, now: now) ?? 0)
        if wait <= 1 {
            fetch(id)
        } else {
            schedule(id, after: wait)
        }
    }

    private func schedule(_ id: ProviderID, after delay: TimeInterval) {
        timers[id]?.cancel()
        let seconds = max(0, delay)
        let tolerance = min(10, max(0.5, seconds * 0.1))
        timers[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds), tolerance: .seconds(tolerance))
            guard !Task.isCancelled else { return }
            self?.timerFired(id)
        }
    }

    private func timerFired(_ id: ProviderID) {
        timers[id] = nil
        guard !asleep, !halted.contains(id), model.enabledProviders.contains(id) else { return }
        fetch(id)
    }

    // MARK: Intervals

    private func baseInterval(for id: ProviderID) -> TimeInterval {
        var interval = max(60, model.settings.refreshInterval)
        if id == .gemini {
            interval = max(300, interval)
        }
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            interval *= 2
        }
        return interval
    }

    private func nextDelay(for id: ProviderID, snapshot: ProviderSnapshot, now: Date) -> TimeInterval {
        if let wait = retryWait(snapshot, now: now) {
            return wait
        }
        let base = baseInterval(for: id)
        let failureCount = failures[id] ?? 0
        guard failureCount > 0 else { return base }
        let backoff = base * pow(2, Double(min(failureCount, 10)))
        return min(backoff, max(base, Self.maxBackoff))
    }

    /// Seconds until a 429 `retryAfter`, or nil if none is pending.
    private func retryWait(_ snapshot: ProviderSnapshot, now: Date) -> TimeInterval? {
        guard let retryAfter = snapshot.retryAfter, retryAfter > now else { return nil }
        return retryAfter.timeIntervalSince(now) + 1
    }

    // MARK: System events

    private func observeSystem() {
        guard observers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        let willSleep = workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemWillSleep() }
        }
        let didWake = workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemDidWake() }
        }
        let power = NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.powerStateChanged() }
        }
        observers = [(workspace, willSleep), (workspace, didWake), (NotificationCenter.default, power)]
    }

    private func systemWillSleep() {
        asleep = true
        wakeTask?.cancel()
        wakeTask = nil
        for task in timers.values { task.cancel() }
        timers.removeAll()
    }

    private func systemDidWake() {
        asleep = false
        wakeTask?.cancel()
        // Give the network a moment to come back before refreshing everything.
        wakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.wakeDelay))
            guard !Task.isCancelled else { return }
            self?.refreshAfterWake()
        }
    }

    private func refreshAfterWake() {
        wakeTask = nil
        let now = Date()
        for id in model.enabledProviders where !halted.contains(id) {
            if let snapshot = model.snapshot(for: id), let wait = retryWait(snapshot, now: now) {
                schedule(id, after: wait)
            } else {
                fetch(id)
            }
        }
    }

    private func powerStateChanged() {
        for id in model.enabledProviders where timers[id] != nil {
            reschedule(id)
        }
    }
}
