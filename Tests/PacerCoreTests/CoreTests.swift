import Foundation
import Testing
@testable import PacerCore

private func window(_ used: Double, left: Double = 75) -> UsageWindow {
    UsageWindow(id: "session", label: "5h", used: used, resetsAt: now.addingTimeInterval(left), duration: 100, kind: .session)
}

private let snapshot = ProviderSnapshot(provider: .codex, plan: "Pro", windows: [window(0.8)],
                                        fetchedAt: now, attemptedAt: now, status: .ok)

@Test func paceProjection() throws {
    let pace = try #require(window(0.5).pace(now: now))
    #expect(pace.elapsedFraction == 0.25)
    #expect(pace.ratio == 2)
    #expect(pace.projectedExhaustion == now.addingTimeInterval(25))
    #expect(pace.runsOutBeforeReset)
    for amount in [0, 0.1, 0.25, 1, 2] {
        #expect(window(amount).pace(now: now)?.projectedExhaustion == nil)
    }
    #expect(window(2).used == 1)
    #expect(window(-1).used == 0)
}

@Test func paceSuppression() throws {
    let early = try #require(window(0.5, left: 96).pace(now: now))
    #expect(early.warningsSuppressed)
    #expect(early.projectedExhaustion != nil)
    #expect(!early.runsOutBeforeReset)
    #expect(window(0.5, left: 95).pace(now: now)?.runsOutBeforeReset == true)
    #expect(window(0.5, left: 101).pace(now: now)?.ratio == nil)
}

@Test func missingPace() {
    #expect(window(0.2, left: 0).pace(now: now) == nil)
    var w = window(0.3)
    w.duration = 0
    #expect(w.pace(now: now) == nil)
    w.duration = nil
    #expect(w.pace(now: now) == nil)
    w.duration = 10
    w.resetsAt = nil
    #expect(w.pace(now: now) == nil)
}

private struct Broken: UsageProvider {
    var id = ProviderID.codex
    var error: ProviderError
    func fetch() async throws -> ProviderSnapshot { throw error }
}

@Test func serviceMapping() async {
    let later = now.addingTimeInterval(20)
    for error: ProviderError in [.network("offline"), .needsUserAction("denied"), .rateLimited(retryAfter: later),
                                 .unauthorized("expired"), .badResponse("invalid")] {
        let p = Broken(error: error)
        let action = error == .needsUserAction("denied")
        let stale = await UsageService.refresh(p, previous: snapshot, now: later)
        #expect(stale.status == .stale(error.userMessage, needsUserAction: action))
        #expect(stale.fetchedAt == now)
        #expect(stale.attemptedAt == later)
        #expect(stale.windows == snapshot.windows)
        if case .rateLimited = error { #expect(stale.retryAfter == later) }
        let empty = await UsageService.refresh(p, previous: nil, now: later)
        #expect(empty.status == .error(error.userMessage, needsUserAction: action))
        #expect(empty.fetchedAt == nil)
    }
}

@Test func parallelOrder() async {
    let providers = [Broken(id: .gemini, error: .network("offline")), Broken(error: .notConfigured("missing"))]
    let result = await UsageService.refreshAll(providers, previous: [snapshot], now: now)
    #expect(result.map(\.id) == [.gemini, .codex])
    #expect(result.last?.status == .notConfigured("missing"))
    #expect(result.last?.windows.isEmpty == true)
}

@Test func cliExit() {
    #expect(UsageService.exitCode([], threshold: 0.8) == 1)
    #expect(UsageService.exitCode([snapshot], threshold: 0.8, now: now) == 2)
    #expect(UsageService.exitCode([snapshot], threshold: 0.8, now: now.addingTimeInterval(75)) == 0)
    #expect(UsageService.exitCode([snapshot], threshold: 0.8, now: now.addingTimeInterval(76)) == 0)
    #expect(UsageService.exitCode([snapshot], threshold: 0.81) == 0)
    var empty = snapshot
    empty.windows = []
    empty.status = .notConfigured("missing")
    var error = empty
    error.status = .error("offline")
    #expect(UsageService.exitCode([empty, error], threshold: 0) == 1)
    var stale = snapshot
    stale.status = .stale("offline")
    #expect(UsageService.exitCode([empty, stale], threshold: 1) == 0)
}

@Test func cache() throws {
    let box = try Sandbox()
    let file = box.url.appending(path: "cache/snapshot.json")
    let cache = SnapshotCache(url: file)
    #expect(cache.load().isEmpty)
    try cache.save([])
    try cache.save([snapshot])
    #expect(cache.load() == [snapshot])
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
    try Data("invalid".utf8).write(to: file)
    #expect(cache.load().isEmpty)
}

private final class MemoryDefaults: UserDefaults {
    private var values = [String: Data]()
    override func data(forKey key: String) -> Data? { values[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value as? Data }
}

@Test func settings() {
    let defaults = MemoryDefaults()
    var s = PacerSettings.load(from: defaults)
    #expect(s == .default)
    s.providerOrder.reverse()
    s.disabledProviders.insert(.gemini)
    s.notifyPace = true
    s.save(to: defaults)
    #expect(PacerSettings.load(from: defaults) == s)
    #expect(s.enabledProviders == [.opencodeGo, .codex, .claude])
}

@Test func partialSettings() throws {
    let data = Data("""
    {"providerOrder":["gemini","future","gemini","claude"],"disabledProviders":["codex","old"],
     "notifyPace":true,"refreshInterval":60,"criticalThreshold":null}
    """.utf8)
    let settings = try JSONDecoder().decode(PacerSettings.self, from: data)
    #expect(settings.providerOrder == [.gemini, .claude, .codex, .opencodeGo])
    #expect(settings.disabledProviders == [.codex])
    #expect(settings.notifyPace)
    #expect(settings.refreshInterval == 60)
    #expect(settings.criticalThreshold == 0.95)
    #expect(settings.notifyThresholds)
}

@Test func menuBarModeSetting() throws {
    // Default, and a missing key (settings saved by an older version) decode to .full.
    #expect(PacerSettings.default.menuBarMode == .full)
    let old = try JSONDecoder().decode(PacerSettings.self, from: Data(#"{"notifyPace":true}"#.utf8))
    #expect(old.menuBarMode == .full)
    #expect(old.notifyPace)

    // Round trip through UserDefaults storage.
    let defaults = MemoryDefaults()
    var s = PacerSettings.default
    s.menuBarMode = .compact
    s.save(to: defaults)
    #expect(PacerSettings.load(from: defaults).menuBarMode == .compact)
    #expect(PacerSettings.load(from: defaults) == s)

    // An unknown value falls back to .full without discarding the other fields.
    let future = try JSONDecoder().decode(PacerSettings.self, from: Data(#"{"menuBarMode":"tiny","refreshInterval":300}"#.utf8))
    #expect(future.menuBarMode == .full)
    #expect(future.refreshInterval == 300)
    #expect(MenuBarMode.allCases == [.full, .compact])
}

@Test func formatting() throws {
    #expect(Format.reset(now, now: now) == "reset")
    #expect(Format.reset(now.addingTimeInterval(-1), now: now) == "reset")
    #expect(Format.reset(now.addingTimeInterval(120), now: now) == "resets in 2m")
    #expect(Format.duration(7980) == "2h 13m")
    #expect(Format.duration(273600) == "3d 4h")
    #expect(Format.duration(720) == "12m")
    #expect(Format.duration(5) == "<1m")
    #expect(Format.percent(0.418) == "42%")
    #expect(Format.relative(now, now: now) == "just now")
    #expect(Format.relative(now, now: now.addingTimeInterval(120)) == "2m ago")
    #expect(Format.relative(now, now: now.addingTimeInterval(10800)) == "3h ago")
    let date = try #require(Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 17, minute: 40)))
    #expect(Format.clock(date, now: date) == "17:40")
    #expect(Format.clock(date, now: date.addingTimeInterval(-86400)) == "Mon 17:40")
}
