import Foundation

public enum ProviderError: Error, Sendable, Equatable {
    case notConfigured(String), unauthorized(String), needsUserAction(String)
    case rateLimited(retryAfter: Date?)
    case network(String), badResponse(String)

    public var userMessage: String {
        switch self {
        case .notConfigured(let text), .unauthorized(let text), .needsUserAction(let text),
             .network(let text), .badResponse(let text): text
        case .rateLimited: "Rate limited. Try again later."
        }
    }
}

public protocol UsageProvider: Sendable {
    var id: ProviderID { get }
    func fetch() async throws -> ProviderSnapshot
}

public enum Providers {
    public static func make(_ id: ProviderID, environment: ProviderEnvironment) -> any UsageProvider {
        switch id {
        case .claude: ClaudeProvider(environment: environment)
        case .codex: CodexProvider(environment: environment)
        case .gemini: GeminiProvider(environment: environment)
        case .opencodeGo: OpenCodeGoProvider(environment: environment)
        }
    }
}

public enum UsageService {
    public static func refresh(_ provider: any UsageProvider, previous: ProviderSnapshot?, now: Date) async -> ProviderSnapshot {
        do {
            return try await provider.fetch()
        } catch {
            let failure = error as? ProviderError ?? .network("Request failed. Try again.")
            var result = ProviderSnapshot(provider: provider.id, windows: [], fetchedAt: nil,
                                          attemptedAt: now, status: .notConfigured(failure.userMessage))
            if case .notConfigured = failure { return result }
            if case .rateLimited(let retry) = failure { result.retryAfter = retry }
            var action = false
            if case .needsUserAction = failure { action = true }
            if let previous, previous.id == provider.id, !previous.windows.isEmpty {
                result.windows = previous.windows
                result.plan = previous.plan
                result.fetchedAt = previous.fetchedAt
                result.status = .stale(failure.userMessage, needsUserAction: action)
            } else {
                result.status = .error(failure.userMessage, needsUserAction: action)
            }
            return result
        }
    }

    public static func refreshAll(_ providers: [any UsageProvider], previous: [ProviderSnapshot],
                                  now: Date) async -> [ProviderSnapshot] {
        await withTaskGroup(of: (Int, ProviderSnapshot).self) { group in
            for (index, provider) in providers.enumerated() {
                let old = previous.first { $0.id == provider.id }
                group.addTask { (index, await refresh(provider, previous: old, now: now)) }
            }
            var results = [ProviderSnapshot?](repeating: nil, count: providers.count)
            for await (index, snapshot) in group { results[index] = snapshot }
            return results.compactMap { $0 }
        }
    }

    public static func exitCode(_ snapshots: [ProviderSnapshot], threshold: Double) -> Int32 {
        exitCode(snapshots, threshold: threshold, now: .now)
    }

    public static func exitCode(_ snapshots: [ProviderSnapshot], threshold: Double, now: Date) -> Int32 {
        if snapshots.contains(where: { $0.windows.contains { $0.used >= threshold && ($0.resetsAt ?? .distantFuture) > now } }) { return 2 }
        return snapshots.contains { $0.status.state == .ok || $0.status.state == .stale } ? 0 : 1
    }
}
