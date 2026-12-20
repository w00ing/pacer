import AppKit
import Foundation
import PacerCore

/// Runs an independent refresh loop per provider.
///
/// - Interval: `settings.refreshInterval` (Gemini at least 300 s), doubled in Low Power Mode.
/// - Failures back off exponentially (interval × 2^n, capped at 30 min).
/// - Every trigger (launch, timer, popover, wake, manual Refresh, settings) goes through `request`, which never starts
///   a fetch before the earliest allowed attempt: a 429 Retry-After and Gemini's 5-minute minimum hold for all
///   triggers, the failure backoff for the automatic ones. A trigger that comes too early schedules the fetch instead.
/// - `needsUserAction` halts a provider, also across launches (restored from the cache), until a manual Refresh,
///   a new OpenCode Go key, or turning the provider off and on again.
/// - A per-provider generation drops results fetched under a configuration that changed while they were in flight
///   (provider turned off, new key); the replacement fetch starts once the old one finishes.
/// - Sleep pauses all loops; wake refreshes everything that is allowed to refresh.
/// Timers are `Task.sleep` with tolerance, so nothing ticks while idle between refreshes.
@MainActor
final class Scheduler {
    /// Called after each result is merged into the model, with (new, previous). Never called for discarded results.
    var onResult: ((ProviderSnapshot, ProviderSnapshot?) -> Void)?

    private enum Trigger {
        case launch, timer, popover, wake, manual, reconfigured

        /// A manual Refresh and a configuration change start over; automatic triggers keep the failure backoff.
        var resetsBackoff: Bool { self == .manual || self == .reconfigured }
    }

    private let model: AppModel
    private let makeProvider: @MainActor (ProviderID) -> any UsageProvider
    private var providers: [ProviderID: any UsageProvider] = [:]
    private var timers: [ProviderID: Task<Void, Never>] = [:]
    /// When each pending timer is due.
    private var dueDates: [ProviderID: Date] = [:]
    private var fetches: [ProviderID: Task<Void, Never>] = [:]
    /// Bumped when a provider's configuration changes; results fetched under an older generation are discarded.
    private var generations: [ProviderID: Int] = [:]
    /// Providers whose replacement fetch starts as soon as their in-flight, now stale, fetch finishes.
    private var queued: Set<ProviderID> = []
    /// Start of the latest attempt in this run (the cache's `attemptedAt` covers earlier runs).
    private var lastAttempts: [ProviderID: Date] = [:]
    private var failures: [ProviderID: Int] = [:]
    private var halted: Set<ProviderID> = []
    private var asleep = false
    private var wakeTask: Task<Void, Never>?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    private static let maxBackoff: TimeInterval = 30 * 60
    /// agy documents no rate limit for Gemini's quota endpoint, so attempts stay at least this far apart.
    static let geminiMinimumInterval: TimeInterval = 300
    private static let popoverStaleAfter: TimeInterval = 60
    private static let wakeDelay: TimeInterval = 5

    init(
        model: AppModel,
        makeProvider: @escaping @MainActor (ProviderID) -> any UsageProvider = { id in
            Providers.make(id, environment: .live(allowInteractiveKeychain: true))
        }
    ) {
        self.model = model
        self.makeProvider = makeProvider
    }

    // MARK: Lifecycle

    /// Schedules every enabled provider. Providers whose cached data is fresh wait for their next due time;
    /// providers that needed user action stay halted; cached Retry-After deadlines are honoured.
    func start() {
        observeSystem()
        let now = Date()
        for id in model.enabledProviders {
            if let snapshot = model.snapshot(for: id) {
                if snapshot.status.needsUserAction {
                    halted.insert(id)
                    Log.scheduler.info("\(id.rawValue, privacy: .public) needed user action last time; automatic refresh stays paused")
                    continue
                }
                if snapshot.status.state == .ok {
                    let due = snapshot.attemptedAt.addingTimeInterval(baseInterval(for: id))
                    if due.timeIntervalSince(now) > 1 {
                        schedule(id, at: due, now: now)
                        continue
                    }
                }
            }
            request(id, .launch, now: now)
        }
    }

    // MARK: Triggers

    /// Manual Refresh: resumes halted providers and resets the backoff. A pending Retry-After and Gemini's minimum
    /// interval still hold; such providers refresh as soon as they are allowed to. In-flight fetches are not repeated.
    func refreshAll() {
        let now = Date()
        for id in model.enabledProviders {
            halted.remove(id)
            failures[id] = 0
            request(id, .manual, now: now)
        }
    }

    /// The provider's configuration changed (e.g. a new or removed OpenCode Go key). An in-flight fetch used the old
    /// configuration, so its result is dropped and a new fetch starts when it finishes.
    func configurationChanged(_ id: ProviderID) {
        invalidate(id)
        guard model.enabledProviders.contains(id) else { return }
        restart(id)
    }

    /// Popover opened: refresh providers whose last attempt is older than 60 s, within the usual limits.
    func popoverWillOpen() {
        let now = Date()
        for id in model.enabledProviders where fetches[id] == nil && !halted.contains(id) {
            if let last = lastAttempt(id), now.timeIntervalSince(last) <= Self.popoverStaleAfter { continue }
            request(id, .popover, now: now)
        }
    }

    /// Settings changed. Only provider enablement and the refresh interval affect scheduling; order, thresholds,
    /// notification and menu bar settings do not (and do not resume halted providers).
    func settingsChanged(old: PacerSettings, new: PacerSettings) {
        let wasEnabled = Set(old.enabledProviders)
        let isEnabled = Set(new.enabledProviders)
        for id in wasEnabled.subtracting(isEnabled) {
            // Turned off: stop the loop and drop whatever is in flight.
            cancelTimer(id)
            invalidate(id)
            queued.remove(id)
            halted.remove(id)
            failures[id] = 0
        }
        for id in new.enabledProviders where !wasEnabled.contains(id) {
            // Turned (back) on: a fresh start, still within Retry-After and Gemini's minimum interval.
            invalidate(id)
            restart(id)
        }
        if old.refreshInterval != new.refreshInterval {
            for id in new.enabledProviders where wasEnabled.contains(id) {
                reschedule(id)
            }
        }
    }

    // MARK: Diagnostics

    /// When the provider's next timer is due, if one is pending.
    func nextAttempt(for id: ProviderID) -> Date? {
        timers[id] == nil ? nil : dueDates[id]
    }

    func isHalted(_ id: ProviderID) -> Bool {
        halted.contains(id)
    }

    // MARK: Gate

    /// Starts a fetch now if one is allowed, otherwise schedules it for the earliest allowed time.
    private func request(_ id: ProviderID, _ trigger: Trigger, now: Date = Date()) {
        guard !asleep, !halted.contains(id), fetches[id] == nil, model.enabledProviders.contains(id) else { return }
        if let earliest = earliestAttempt(id, trigger: trigger, now: now) {
            // Keep an earlier timer (it re-checks when it fires); otherwise wait for the earliest allowed time.
            if let due = nextAttempt(for: id), due <= earliest { return }
            Log.scheduler.debug("\(id.rawValue, privacy: .public) waits \(Int(earliest.timeIntervalSince(now)), privacy: .public) s before the next attempt")
            schedule(id, at: earliest, now: now)
        } else {
            fetch(id)
        }
    }

    /// The earliest time the next attempt may start, or nil if it may start now.
    private func earliestAttempt(_ id: ProviderID, trigger: Trigger, now: Date) -> Date? {
        var earliest = Date.distantPast
        // A server-sent Retry-After holds for every trigger, manual Refresh included.
        if let retryAfter = model.snapshot(for: id)?.retryAfter {
            earliest = max(earliest, retryAfter)
        }
        if let last = lastAttempt(id) {
            if id == .gemini {
                earliest = max(earliest, last.addingTimeInterval(Self.geminiMinimumInterval))
            }
            if !trigger.resetsBackoff, (failures[id] ?? 0) > 0 {
                earliest = max(earliest, last.addingTimeInterval(backoff(for: id)))
            }
        }
        // Within a second counts as now (timer tolerance, Task.sleep's clock versus Date).
        return earliest.timeIntervalSince(now) > 1 ? earliest : nil
    }

    private func lastAttempt(_ id: ProviderID) -> Date? {
        let cached = model.snapshot(for: id)?.attemptedAt
        guard let current = lastAttempts[id] else { return cached }
        return max(current, cached ?? current)
    }

    // MARK: Loop

    private func provider(for id: ProviderID) -> any UsageProvider {
        if let existing = providers[id] { return existing }
        let made = makeProvider(id)
        providers[id] = made
        return made
    }

    private func fetch(_ id: ProviderID) {
        cancelTimer(id)
        let provider = provider(for: id)
        let previous = model.snapshot(for: id)
        let generation = generations[id, default: 0]
        let started = Date()
        lastAttempts[id] = started
        model.setRefreshing(id, true)
        fetches[id] = Task { [weak self] in
            let result = await UsageService.refresh(provider, previous: previous, now: started)
            self?.finish(id, result, generation: generation)
        }
    }

    private func finish(_ id: ProviderID, _ snapshot: ProviderSnapshot, generation: Int) {
        fetches[id] = nil
        model.setRefreshing(id, false)
        guard generation == generations[id, default: 0], model.enabledProviders.contains(id) else {
            // Fetched under a configuration that changed meanwhile: the result (or its failure) no longer applies.
            Log.scheduler.info("\(id.rawValue, privacy: .public) result discarded: the provider changed while it was loading")
            if queued.remove(id) != nil {
                request(id, .reconfigured)
            }
            return
        }
        queued.remove(id)
        let previous = model.apply(snapshot)
        onResult?(snapshot, previous)

        if snapshot.status.state == .ok {
            failures[id] = 0
        } else {
            failures[id, default: 0] += 1
        }
        if snapshot.status.needsUserAction {
            halted.insert(id)
            cancelTimer(id)
            Log.scheduler.info("\(id.rawValue, privacy: .public) needs user action; automatic refresh paused")
            return
        }
        guard !asleep else { return }
        // Measured from the attempt's start, like the gate, launch and reschedule.
        let now = Date()
        let due = (lastAttempts[id] ?? now).addingTimeInterval(regularDelay(for: id))
        schedule(id, at: max(due, now), now: now)
    }

    /// Resumes a provider after a configuration change: clears the halt and backoff, then fetches now, as soon as
    /// it is allowed, or right after the in-flight fetch finishes.
    private func restart(_ id: ProviderID) {
        halted.remove(id)
        failures[id] = 0
        if fetches[id] != nil {
            queued.insert(id)
        } else {
            request(id, .reconfigured)
        }
    }

    private func invalidate(_ id: ProviderID) {
        generations[id, default: 0] += 1
    }

    /// Moves the next regular refresh after an interval or Low Power Mode change.
    private func reschedule(_ id: ProviderID) {
        guard !asleep, !halted.contains(id), fetches[id] == nil, model.enabledProviders.contains(id) else { return }
        let now = Date()
        guard let last = lastAttempt(id) else {
            request(id, .timer, now: now)
            return
        }
        let due = last.addingTimeInterval(regularDelay(for: id))
        if due.timeIntervalSince(now) > 1 {
            schedule(id, at: due, now: now)
        } else {
            request(id, .timer, now: now)
        }
    }

    private func schedule(_ id: ProviderID, at date: Date, now: Date) {
        cancelTimer(id)
        let seconds = max(0, date.timeIntervalSince(now))
        let tolerance = min(10, max(0.5, seconds * 0.1))
        dueDates[id] = date
        timers[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds), tolerance: .seconds(tolerance))
            guard !Task.isCancelled else { return }
            self?.timerFired(id)
        }
    }

    private func cancelTimer(_ id: ProviderID) {
        timers[id]?.cancel()
        timers[id] = nil
        dueDates[id] = nil
    }

    private func timerFired(_ id: ProviderID) {
        timers[id] = nil
        dueDates[id] = nil
        // The gate re-checks Retry-After, Gemini's minimum and the backoff.
        request(id, .timer)
    }

    // MARK: Intervals

    private func baseInterval(for id: ProviderID) -> TimeInterval {
        var interval = max(60, model.settings.refreshInterval)
        if id == .gemini {
            interval = max(Self.geminiMinimumInterval, interval)
        }
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            interval *= 2
        }
        return interval
    }

    /// The failure backoff: interval × 2^failures, capped at 30 min (or the interval, if longer).
    private func backoff(for id: ProviderID) -> TimeInterval {
        let base = baseInterval(for: id)
        let failureCount = failures[id] ?? 0
        guard failureCount > 0 else { return base }
        return min(base * pow(2, Double(min(failureCount, 10))), max(base, Self.maxBackoff))
    }

    /// Delay from one attempt to the next regular one. Retry-After is enforced by the gate when the timer fires.
    private func regularDelay(for id: ProviderID) -> TimeInterval {
        (failures[id] ?? 0) > 0 ? backoff(for: id) : baseInterval(for: id)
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
        for id in Array(timers.keys) {
            cancelTimer(id)
        }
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
        for id in model.enabledProviders {
            request(id, .wake, now: now)
        }
    }

    private func powerStateChanged() {
        for id in model.enabledProviders where timers[id] != nil {
            reschedule(id)
        }
    }
}
