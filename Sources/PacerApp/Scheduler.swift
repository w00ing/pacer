import AppKit
import Foundation
import PacerCore

/// Runs an independent refresh loop per provider.
///
/// One rule decides when the next attempt may start (`earliestAttempt`); the request gate, the timer after each
/// result, interval and power changes all use it, and a fetch starts only once that time has strictly passed:
/// - A server's Retry-After, when pending, replaces the interval and the failure backoff (at least 10 s after the
///   last attempt, so a Retry-After of 0 cannot loop). It is tracked per provider, independently of the snapshots
///   the model accepts, so a deadline returned by a discarded (stale) request still holds.
/// - Gemini's 5-minute minimum between attempts always holds.
/// - Otherwise timers wait for the interval (`settings.refreshInterval`, Gemini at least 300 s, doubled in Low Power
///   Mode), or for the failure backoff (interval × 2^n, capped at 30 min) after failures. Popover, wake and launch
///   keep the backoff but not the interval; a manual Refresh and a configuration change skip both.
/// A trigger that comes too early schedules the attempt for the earliest allowed time instead.
///
/// `needsUserAction` halts a provider, also across launches (restored from the cache), until a manual Refresh,
/// a new OpenCode Go key, or turning the provider off and on again. A per-provider generation drops results fetched
/// under a configuration that changed while they were in flight (provider turned off, new key); the replacement
/// fetch starts once the old one finishes. Sleep pauses all loops; wake refreshes what is allowed to refresh.
/// Timers are `Task.sleep` with tolerance (never early), so nothing ticks while idle between refreshes.
@MainActor
final class Scheduler {
    /// Called after each result is merged into the model, with (new, previous). Never called for discarded results.
    var onResult: ((ProviderSnapshot, ProviderSnapshot?) -> Void)?

    private enum Trigger {
        case launch, timer, popover, wake, manual, reconfigured

        var cadence: Cadence {
            switch self {
            case .timer: .regular
            case .launch, .popover, .wake: .keepBackoff
            case .manual, .reconfigured: .hardDeadlinesOnly
            }
        }
    }

    /// Which soft limits an attempt waits for, loosest first. Retry-After and Gemini's minimum always hold.
    private enum Cadence: Int, Comparable {
        /// Manual Refresh, configuration change.
        case hardDeadlinesOnly
        /// Also the failure backoff: popover, wake, launch with stale or failed cached data.
        case keepBackoff
        /// The interval, or the backoff after failures: timers.
        case regular

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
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
    /// Pending Retry-After deadlines. Served (removed) by the next attempt, which the gate starts only after them.
    private var retryDeadlines: [ProviderID: Date] = [:]
    /// The loosest cadence an early trigger asked for that no attempt has served yet; the next timer honours it.
    private var requestedCadence: [ProviderID: Cadence] = [:]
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
    /// Minimum gap after an attempt when a Retry-After is pending, against `Retry-After: 0` (or a past date) loops.
    static let retryAfterFloor: TimeInterval = 10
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

    /// Schedules every enabled provider. Fresh cached data waits for its next due time, providers that needed user
    /// action stay halted, cached Retry-After deadlines hold.
    func start() {
        observeSystem()
        for snapshot in model.snapshots.values {
            if let retryAfter = snapshot.retryAfter {
                retryDeadlines[snapshot.provider] = Self.latestPossible(cached: retryAfter)
            }
        }
        let now = Date()
        for id in model.enabledProviders {
            let snapshot = model.snapshot(for: id)
            if snapshot?.status.needsUserAction == true {
                halted.insert(id)
                Log.scheduler.info("\(id.rawValue, privacy: .public) needed user action last time; automatic refresh stays paused")
                continue
            }
            request(id, snapshot?.status.state == .ok ? .timer : .launch, now: now)
        }
    }

    // MARK: Triggers

    /// Manual Refresh: resumes halted providers and resets the backoff. Retry-After and Gemini's minimum still hold;
    /// such providers refresh as soon as they are allowed to. In-flight fetches are not repeated.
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
            // Turned off: stop the loop and drop whatever is in flight. Retry-After deadlines stay.
            cancelTimer(id)
            invalidate(id)
            queued.remove(id)
            halted.remove(id)
            failures[id] = 0
            requestedCadence[id] = nil
        }
        for id in new.enabledProviders where !wasEnabled.contains(id) {
            // Turned (back) on: a fresh start, still within Retry-After and Gemini's minimum interval.
            invalidate(id)
            restart(id)
        }
        if old.refreshInterval != new.refreshInterval {
            for id in new.enabledProviders where wasEnabled.contains(id) {
                request(id, .timer)
            }
        }
    }

    // MARK: Diagnostics

    /// When the provider's next timer is due, if one is pending.
    func nextAttempt(for id: ProviderID) -> Date? {
        timers[id] == nil ? nil : dueDates[id]
    }

    /// The provider's pending Retry-After deadline, if any.
    func retryDeadline(for id: ProviderID) -> Date? {
        retryDeadlines[id]
    }

    func isHalted(_ id: ProviderID) -> Bool {
        halted.contains(id)
    }

    // MARK: Gate

    /// Starts a fetch if `earliestAttempt` has passed, otherwise (re)schedules the provider's timer for it.
    private func request(_ id: ProviderID, _ trigger: Trigger, now: Date = Date()) {
        guard !asleep, !halted.contains(id), fetches[id] == nil, model.enabledProviders.contains(id) else { return }
        let cadence = min(trigger.cadence, requestedCadence[id] ?? .regular)
        let earliest = earliestAttempt(id, cadence: cadence)
        if earliest <= now {
            fetch(id)
            return
        }
        if cadence < .regular {
            requestedCadence[id] = cadence
        }
        if dueDates[id] != earliest {
            Log.scheduler.debug("\(id.rawValue, privacy: .public) next attempt in \(Int(earliest.timeIntervalSince(now).rounded(.up)), privacy: .public) s")
        }
        schedule(id, at: earliest, now: now)
    }

    /// The one rule for when the next attempt may start. See the type's documentation.
    private func earliestAttempt(_ id: ProviderID, cadence: Cadence) -> Date {
        let last = lastAttempt(id)
        var earliest = Date.distantPast
        if id == .gemini, let last {
            earliest = last.addingTimeInterval(Self.geminiMinimumInterval)
        }
        if let retryAfter = retryDeadlines[id] {
            // The server's instruction replaces the interval and the backoff.
            var deadline = retryAfter
            if let last {
                deadline = max(deadline, last.addingTimeInterval(Self.retryAfterFloor))
            }
            return max(earliest, deadline)
        }
        guard let last else { return earliest }
        switch cadence {
        case .regular:
            return max(earliest, last.addingTimeInterval(regularDelay(for: id)))
        case .keepBackoff:
            guard (failures[id] ?? 0) > 0 else { return earliest }
            return max(earliest, last.addingTimeInterval(backoff(for: id)))
        case .hardDeadlinesOnly:
            return earliest
        }
    }

    private func lastAttempt(_ id: ProviderID) -> Date? {
        let cached = model.snapshot(for: id)?.attemptedAt
        // No attempt in this run yet: the time comes from the cache file.
        guard let current = lastAttempts[id] else { return cached.map(Self.latestPossible(cached:)) }
        return max(current, cached ?? current)
    }

    /// The cache file stores dates in whole seconds (ISO 8601, truncated), so a time read from it may be up to a
    /// second early. Hard deadlines built on such a time use the end of that second.
    private static func latestPossible(cached date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down) + 1)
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
        // The gate only gets here once any Retry-After has passed: this attempt serves it, as it serves early requests.
        retryDeadlines[id] = nil
        requestedCadence[id] = nil
        model.setRefreshing(id, true)
        fetches[id] = Task { [weak self] in
            let result = await UsageService.refresh(provider, previous: previous, now: started)
            self?.finish(id, result, generation: generation)
        }
    }

    private func finish(_ id: ProviderID, _ snapshot: ProviderSnapshot, generation: Int) {
        fetches[id] = nil
        model.setRefreshing(id, false)
        // A Retry-After binds the provider whatever happens to the rest of the result, even if it is discarded below.
        if let retryAfter = snapshot.retryAfter {
            retryDeadlines[id] = max(retryDeadlines[id] ?? retryAfter, retryAfter)
        }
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
        request(id, .timer)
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
        // The gate re-checks everything; if the clock is a hair early it reschedules for the remainder.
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

    /// Delay from one attempt to the next regular one when no Retry-After is pending.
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
            request(id, .timer)
        }
    }
}
