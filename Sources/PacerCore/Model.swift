import Foundation

public enum ProviderID: String, Codable, CaseIterable, Sendable, Identifiable {
    case claude, codex, gemini, opencodeGo = "opencode-go"
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .gemini: "Gemini"
        case .opencodeGo: "OpenCode Go"
        }
    }
}

public enum WindowKind: String, Codable, Sendable { case session, weekly, monthly, model }

public struct UsageWindow: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var label: String
    public var used: Double {
        didSet { used = min(1, max(0, used)) }
    }
    public var resetsAt: Date?
    public var duration: TimeInterval?
    public var kind: WindowKind

    public init(id: String, label: String, used: Double, resetsAt: Date?, duration: TimeInterval?, kind: WindowKind) {
        self.id = id
        self.label = label
        self.used = min(1, max(0, used))
        self.resetsAt = resetsAt
        self.duration = duration
        self.kind = kind
    }

    public func pace(now: Date = .now) -> Pace? {
        guard let resetsAt, resetsAt > now, let duration, duration > 0 else { return nil }
        let elapsed = max(0, duration - resetsAt.timeIntervalSince(now))
        let fraction = elapsed / duration
        var projection: Date?
        if used > 0, used < 1 {
            let date = now.addingTimeInterval((1 - used) * elapsed / used)
            if date < resetsAt { projection = date }
        }
        return Pace(elapsedFraction: fraction, ratio: fraction > 0 ? used / fraction : nil,
                    projectedExhaustion: projection, warningsSuppressed: fraction < 0.05)
    }
}

public struct Pace: Sendable, Equatable {
    public var elapsedFraction: Double
    public var ratio: Double?
    public var projectedExhaustion: Date?
    public var warningsSuppressed: Bool
    public var runsOutBeforeReset: Bool { projectedExhaustion != nil && !warningsSuppressed }
}

public struct SnapshotStatus: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable { case ok, stale, error, notConfigured = "not_configured" }
    public var state: State
    public var message: String?
    public var needsUserAction: Bool
    public static let ok = Self(state: .ok, message: nil, needsUserAction: false)
    public static func stale(_ message: String, needsUserAction: Bool = false) -> Self {
        Self(state: .stale, message: message, needsUserAction: needsUserAction)
    }
    public static func error(_ message: String, needsUserAction: Bool = false) -> Self {
        Self(state: .error, message: message, needsUserAction: needsUserAction)
    }
    public static func notConfigured(_ message: String) -> Self {
        Self(state: .notConfigured, message: message, needsUserAction: false)
    }
}

public struct ProviderSnapshot: Codable, Sendable, Hashable, Identifiable {
    public var provider: ProviderID
    public var id: ProviderID { provider }
    public var plan: String?
    public var windows: [UsageWindow]
    public var fetchedAt: Date?
    public var attemptedAt: Date
    public var status: SnapshotStatus
    public var retryAfter: Date?

    public init(provider: ProviderID, plan: String? = nil, windows: [UsageWindow], fetchedAt: Date?,
                attemptedAt: Date, status: SnapshotStatus, retryAfter: Date? = nil) {
        self.provider = provider
        self.plan = plan
        self.windows = windows
        self.fetchedAt = fetchedAt
        self.attemptedAt = attemptedAt
        self.status = status
        self.retryAfter = retryAfter
    }

    public var iconRows: (session: UsageWindow?, weekly: UsageWindow?) {
        func highest(_ kind: WindowKind) -> UsageWindow? {
            windows.lazy.filter { $0.kind == kind }.max { $0.used < $1.used }
        }
        return (highest(.session), highest(.weekly))
    }
    public var maxUsed: Double { windows.map(\.used).max() ?? 0 }
}
