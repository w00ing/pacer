import Foundation
import Testing
@testable import PacerCore

@Test func claudeFull() throws {
    let w = try ClaudeProvider.parseUsage(fixture("claude"))
    #expect(w.map(\.id) == ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet", "weekly-scoped-sample-model", "extra_usage"])
    #expect(w.map(\.used) == [0.7, 0.2, 0.12, 0.5, 0.25, 0.42])
    #expect(w.map(\.kind) == [.session, .weekly, .model, .model, .model, .monthly])
    #expect(w[0].resetsAt != nil)
    #expect(w[1].resetsAt != nil)
    #expect(w[4].resetsAt?.timeIntervalSince1970 == 1_800_000_000)
    #expect(w[5].duration == nil)
}

@Test func preciseClaudeWeekly() throws {
    let windows = try ClaudeProvider.parseUsage(fixture("claude-weekly"))
    try #require(windows.map(\.id) == ["seven_day", "weekly-scoped-fable"])
    #expect(abs(windows[0].used - 0.851) < 1e-12)
    #expect(abs(windows[1].used - 0.576) < 1e-12)
}

@Test func preciseClaudeStrings() throws {
    let data = Data("""
    {"five_hour":{"utilization_precise":"12.5","utilization":13},
     "limits":[{"kind":"weekly_all","percent_precise":"37.5","percent":38}],
     "extra_usage":{"is_enabled":true,"utilization_precise":"invalid","utilization":50}}
    """.utf8)
    let windows = try ClaudeProvider.parseUsage(data)
    #expect(windows.map(\.used) == [0.125, 0.375, 0.5])
}

@Test func claudeFallback() throws {
    let data = Data("""
    {"five_hour":null,"seven_day_opus":null,"extra_usage":{"is_enabled":false,"utilization":12},
     "limits":[null,{"kind":"weekly_all","percent":"55","resets_at":"2026-12-21T06:24:50+00:00"},
               {"kind":"session","percent":"30","resets_at":"2026-12-21T06:24:50.123Z"}]}
    """.utf8)
    let w = try ClaudeProvider.parseUsage(data)
    #expect(w.map(\.used) == [0.3, 0.55])
    #expect(w.allSatisfy { $0.resetsAt != nil })
}

@Test func claudePlan() {
    #expect(ClaudeProvider.planName(subscriptionType: "max", rateLimitTier: "default_claude_max_20x") == "Max 20x")
    #expect(ClaudeProvider.planName(subscriptionType: "pro", rateLimitTier: nil) == "Pro")
    #expect(ClaudeProvider.planName(subscriptionType: nil, rateLimitTier: nil) == nil)
}

@Test func serviceName() throws {
    let box = try Sandbox()
    #expect(ClaudeCredentialReader(environment: box.env).service == "Claude Code-credentials")
    box.env.variables["CLAUDE_CONFIG_DIR"] = "/tmp/custom"
    #expect(ClaudeCredentialReader(environment: box.env).service == "Claude Code-credentials-e1011f58")
    box.env.variables["CLAUDE_CONFIG_DIR"] = "café"
    let first = ClaudeCredentialReader(environment: box.env).service
    box.env.variables["CLAUDE_CONFIG_DIR"] = "cafe\u{301}"
    #expect(ClaudeCredentialReader(environment: box.env).service == first)
}

@Test func claudeFileAndCache() async throws {
    let box = try Sandbox()
    box.env.variables["CLAUDE_CONFIG_DIR"] = box.url.path
    try box.write(".credentials.json", syntheticAuth())
    let provider = ClaudeProvider(environment: box.env)
    let first = try await provider.fetch()
    #expect(first.plan == "Pro")
    #expect(await box.http.authorized)
    #expect(await box.http.claudeHeaders)
    try box.write(".credentials.json", Data())
    _ = try await provider.fetch()
    #expect(await box.runner.commands.isEmpty)
}

@Test func expiredClaude() async throws {
    let box = try Sandbox(code: 44)
    try box.write(".claude/.credentials.json", syntheticAuth(expiry: 1))
    #expect(await failure(ClaudeProvider(environment: box.env)) == .unauthorized("Claude token expired. Run `claude` once to refresh it."))
    #expect(await box.http.count == 0)
    #expect(await box.runner.commands.count == 2)
}

@Test func expiredFileFallsThrough() async throws {
    let box = try Sandbox()
    try box.write(".claude/.credentials.json", syntheticAuth(expiry: 1))
    let result = try await ClaudeProvider(environment: box.env).fetch()
    #expect(result.status == .ok)
    #expect(await box.runner.commands.count == 1)
}

@Test func claudeScope() async throws {
    let box = try Sandbox(403)
    #expect(await failure(ClaudeProvider(environment: box.env)) == .needsUserAction("Claude token lacks the user:profile scope. Sign in again with `claude` (setup-token tokens don't work)."))
}

private final class GuardDefaults: UserDefaults {
    override func bool(forKey key: String) -> Bool { key == "debugDisableClaudeKeychain" }
}

@Test func liveGuardWiring() async throws {
    let box = try Sandbox()
    var env = ProviderEnvironment.live(allowInteractiveKeychain: false, defaults: { GuardDefaults() })
    env.home = box.url
    env.variables = [:]
    env.http = box.http
    env.runner = box.runner
    #expect(env.disableClaudeKeychain())
    #expect(await failure(ClaudeProvider(environment: env)) == .notConfigured("Claude Keychain read disabled (debug flag)"))
    #expect(await box.runner.commands.isEmpty)
}

@Test func rejectedClaude() async throws {
    let box = try Sandbox(401)
    #expect(await failure(ClaudeProvider(environment: box.env)) == .unauthorized("Claude token expired. Run `claude` once to refresh it."))
    #expect(await box.http.count == 2)
    #expect(await box.runner.commands.count == 2)
}

@Test func rateLimitedClaude() async throws {
    for (value, expected) in [("30", now.addingTimeInterval(30)), ("Thu, 01 Jan 1970 00:00:00 GMT", Date(timeIntervalSince1970: 0))] {
        let box = try Sandbox(429, retry: value)
        #expect(await failure(ClaudeProvider(environment: box.env)) == .rateLimited(retryAfter: expected))
    }
}

@Test func missingClaude() async throws {
    let box = try Sandbox(code: 44)
    #expect(await failure(ClaudeProvider(environment: box.env)) == .notConfigured("Sign in with Claude Code (run `claude`)."))
    #expect(await box.runner.commands.map { $0.contains("-a") } == [true, false])
}

@Test func deniedClaude() async throws {
    let box = try Sandbox(code: 1)
    #expect(await failure(ClaudeProvider(environment: box.env)) == .needsUserAction("Couldn't read Claude Code credentials from the Keychain. Click Refresh to retry."))
    #expect(await box.runner.commands.count == 1)
}

@Test(arguments: [true, false]) func disabledClaude(defaults: Bool) async throws {
    let box = try Sandbox()
    box.env.disableClaudeKeychain = { defaults }
    if !defaults { box.env.variables["PACER_DISABLE_CLAUDE_KEYCHAIN"] = "1" }
    #expect(await failure(ClaudeProvider(environment: box.env)) == .notConfigured("Claude Keychain read disabled (debug flag)"))
    #expect(await box.runner.commands.isEmpty)
}
