import Foundation

public struct SnapshotCache: Sendable {
    private struct File: Codable {
        let version: Int
        let snapshots: [ProviderSnapshot]
    }

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Pacer/snapshot.json")
    }
    private let url: URL
    public init(url: URL = SnapshotCache.defaultURL) { self.url = url }

    public func load() -> [ProviderSnapshot] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(File.self, from: Data(contentsOf: url)), file.version == 1 else {
            return []
        }
        return file.snapshots
    }

    public func save(_ snapshots: [ProviderSnapshot]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(File(version: 1, snapshots: snapshots))
        let directory = url.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = directory.appending(component: UUID().uuidString)
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if rename(temp.path, url.path) != 0 {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            try? fm.removeItem(at: temp)
            throw POSIXError(code)
        }
    }
}

public enum PacerDefaults {
    public static var shared: UserDefaults {
        let domain = "com.wooyeong.pacer"
        if Bundle.main.bundleIdentifier == domain { return .standard }
        return UserDefaults(suiteName: domain) ?? .standard
    }
}

/// What the menu bar shows: every enabled provider, or only the one with the least remaining.
public enum MenuBarMode: String, Codable, Sendable, CaseIterable {
    case full, compact
}

public struct PacerSettings: Codable, Sendable, Equatable {
    public var providerOrder = ProviderID.allCases
    public var disabledProviders: Set<ProviderID> = []
    public var refreshInterval: TimeInterval = 120
    public var warningThreshold = 0.80
    public var criticalThreshold = 0.95
    public var notifyThresholds = true
    public var notifyPace = false
    public var notifyReset = false
    public var menuBarMode = MenuBarMode.full
    public static let `default` = Self()
    public var enabledProviders: [ProviderID] { providerOrder.filter { !disabledProviders.contains($0) } }

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let ids = try values.decodeIfPresent([String].self, forKey: .providerOrder) ?? []
        var seen = Set<ProviderID>()
        providerOrder = (ids.compactMap(ProviderID.init(rawValue:)) + ProviderID.allCases).filter { seen.insert($0).inserted }
        let disabled = try values.decodeIfPresent([String].self, forKey: .disabledProviders) ?? []
        disabledProviders = Set(disabled.compactMap(ProviderID.init(rawValue:)))
        refreshInterval = try values.decodeIfPresent(Double.self, forKey: .refreshInterval) ?? refreshInterval
        warningThreshold = try values.decodeIfPresent(Double.self, forKey: .warningThreshold) ?? warningThreshold
        criticalThreshold = try values.decodeIfPresent(Double.self, forKey: .criticalThreshold) ?? criticalThreshold
        notifyThresholds = try values.decodeIfPresent(Bool.self, forKey: .notifyThresholds) ?? notifyThresholds
        notifyPace = try values.decodeIfPresent(Bool.self, forKey: .notifyPace) ?? notifyPace
        notifyReset = try values.decodeIfPresent(Bool.self, forKey: .notifyReset) ?? notifyReset
        // Unknown values (e.g. from a newer version) fall back to the default instead of failing the whole decode.
        let mode = try values.decodeIfPresent(String.self, forKey: .menuBarMode)
        menuBarMode = mode.flatMap(MenuBarMode.init(rawValue:)) ?? menuBarMode
    }

    public static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: "settings.v1") else { return .default }
        return (try? JSONDecoder().decode(Self.self, from: data)) ?? .default
    }
    public func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: "settings.v1") }
    }
}

public enum Format {
    public static func reset(_ date: Date, now: Date = .now) -> String {
        date <= now ? "reset" : "resets in \(duration(date.timeIntervalSince(now)))"
    }

    public static func duration(_ interval: TimeInterval) -> String {
        let minutes = Int(interval / 60)
        let hours = minutes / 60
        if hours >= 24 { return "\(hours / 24)d" + (hours % 24 > 0 ? " \(hours % 24)h" : "") }
        if hours > 0 { return "\(hours)h" + (minutes % 60 > 0 ? " \(minutes % 60)m" : "") }
        return minutes > 0 ? "\(minutes)m" : "<1m"
    }
    public static func clock(_ date: Date, now: Date = .now) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = Calendar.current.isDate(date, inSameDayAs: now) ? "HH:mm" : "EEE HH:mm"
        return formatter.string(from: date)
    }
    public static func percent(_ used: Double) -> String { "\(Int((used * 100).rounded()))%" }
    public static func relative(_ date: Date, now: Date = .now) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes >= 1440 { return "\(minutes / 1440)d ago" }
        if minutes >= 60 { return "\(minutes / 60)h ago" }
        return minutes > 0 ? "\(minutes)m ago" : "just now"
    }
}
