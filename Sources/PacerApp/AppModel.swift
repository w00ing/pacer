import Foundation
import Observation
import PacerCore

/// Main-actor store of provider snapshots and settings. Views and the status item observe it.
@MainActor
@Observable
final class AppModel {
    private(set) var snapshots: [ProviderID: ProviderSnapshot] = [:]
    private(set) var settings: PacerSettings
    /// Providers with a fetch in flight.
    private(set) var refreshing: Set<ProviderID> = []

    /// Called after settings change with (old, new).
    @ObservationIgnored var onSettingsChange: ((PacerSettings, PacerSettings) -> Void)?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let cache: SnapshotCache

    init(defaults: UserDefaults = PacerDefaults.shared, cache: SnapshotCache = SnapshotCache()) {
        self.defaults = defaults
        self.cache = cache
        self.settings = PacerSettings.load(from: defaults)
    }

    /// Loads the last snapshots from disk so the icon and popover have data before the first fetch.
    func loadCache() {
        var loaded: [ProviderID: ProviderSnapshot] = [:]
        for snapshot in cache.load() {
            loaded[snapshot.provider] = snapshot
        }
        snapshots = loaded
    }

    func snapshot(for provider: ProviderID) -> ProviderSnapshot? {
        snapshots[provider]
    }

    /// Enabled providers in display order.
    var enabledProviders: [ProviderID] {
        settings.enabledProviders
    }

    var isRefreshingAny: Bool { !refreshing.isEmpty }

    func setRefreshing(_ provider: ProviderID, _ value: Bool) {
        if value {
            refreshing.insert(provider)
        } else {
            refreshing.remove(provider)
        }
    }

    /// Merges one provider result, saves the full set to the cache and returns the previous snapshot.
    @discardableResult
    func apply(_ snapshot: ProviderSnapshot) -> ProviderSnapshot? {
        let previous = snapshots[snapshot.provider]
        snapshots[snapshot.provider] = snapshot
        saveCache()
        return previous
    }

    /// Mutates settings, persists them and notifies the scheduler.
    func updateSettings(_ mutate: (inout PacerSettings) -> Void) {
        var next = settings
        mutate(&next)
        // Keep every provider in the order list, even if an older settings blob lacked one.
        for id in ProviderID.allCases where !next.providerOrder.contains(id) {
            next.providerOrder.append(id)
        }
        guard next != settings else { return }
        let old = settings
        settings = next
        next.save(to: defaults)
        if old.enabledProviders != next.enabledProviders {
            saveCache()
        }
        onSettingsChange?(old, next)
    }

    /// The cache holds enabled providers only, in display order, so `pacer status` matches the app.
    private func saveCache() {
        let ordered = enabledProviders.compactMap { snapshots[$0] }
        do {
            try cache.save(ordered)
        } catch {
            Log.app.error("Saving the snapshot cache failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
