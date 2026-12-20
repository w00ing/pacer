import Foundation
import SQLite3
import Testing
@testable import PacerCore

@Test func weeklyOnlyCodex() throws {
    let usage = try CodexProvider.parseUsage(fixture("codex"))
    #expect(usage.plan == "Pro")
    #expect(usage.windows == [UsageWindow(id: "weekly", label: "Weekly", used: 0.21,
                                          resetsAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 604800, kind: .weekly)])
}

@Test func additionalCodex() throws {
    let limits = """
    {"primary_window":{"used_percent":43,"limit_window_seconds":18000},
     "secondary_window":{"used_percent":14,"limit_window_seconds":604800}}
    """
    let data = Data("""
    {"rate_limit":\(limits),"additional_rate_limits":[{"limit_name":"Test Model","rate_limit":\(limits)}]}
    """.utf8)
    let w = try CodexProvider.parseUsage(data).windows
    #expect(w.map(\.id) == ["session", "weekly", "extra-test-model-session", "extra-test-model-weekly"])
    #expect(w.map(\.label) == ["5h", "Weekly", "Test Model 5h", "Test Model weekly"])
    #expect(w.map(\.kind) == [.session, .weekly, .model, .model])
}

@Test func codexURL() {
    let config = """
      chatgpt_base_url = "https://example.com/custom/" # proxy
    [other]
    chatgpt_base_url = "https://example.com/ignore"
    """
    #expect(CodexProvider.usageURL(config).absoluteString == "https://example.com/custom/wham/usage")
    #expect(CodexProvider.usageURL("[other]\n" + config).absoluteString == "https://chatgpt.com/backend-api/wham/usage")
    #expect(CodexProvider.usageURL(config.replacingOccurrences(of: "https:", with: "http:")) == CodexProvider.usageURL(""))
}

@Test func codexWindowVariants() throws {
    let data = Data("""
    {"rate_limit":{"primary_window":{"used_percent":12,"limit_window_seconds":10800},
                   "secondary_window":{"used_percent":34,"limit_window_seconds":18000}},
     "additional_rate_limits":[{"limit_name":"One","rate_limit":{"primary_window":{"used_percent":13,"limit_window_seconds":86400}}}]}
    """.utf8)
    let w = try CodexProvider.parseUsage(data).windows
    #expect(w.map(\.id) == ["session", "session-2", "extra-one-window-86400"])
    #expect(w.map(\.label) == ["3h", "5h", "One 1d"])
}

@Test func codexRPC() throws {
    let data = Data("""
    {"result":{"rateLimits":{"primary":{"usedPercent":22,"windowDurationMins":300,"resetsAt":1800000000},
                             "secondary":{"usedPercent":97,"windowDurationMins":10080}}}}
    """.utf8)
    let w = try CodexProvider.parseRPCRateLimits(data)
    #expect(w.map(\.duration) == [18000, 604800])
    #expect(w.map(\.used) == [0.22, 0.97])
    #expect(w.first?.resetsAt?.timeIntervalSince1970 == 1_800_000_000)
}

@Test func missingCodex() async throws {
    let box = try Sandbox()
    try box.write(".codex/auth.json", Data(#"{"tokens":null}"#.utf8))
    #expect(await failure(CodexProvider(environment: box.env)) == .notConfigured("Sign in with `codex login`."))
    #expect(await box.http.count == 0)
}

@Test func gemini() throws {
    let w = try GeminiProvider.parseUsage(fixture("gemini"))
    #expect(w.map(\.label) == ["Gemini weekly", "Gemini 5h", "Claude/GPT weekly", "Claude/GPT 5h"])
    #expect(w.map(\.used) == [0.26, 0.5, 0, 0])
    #expect(w[0].resetsAt != nil)
    #expect(w[2].resetsAt == nil)
    #expect(w.map(\.duration) == [604800, 18000, 604800, 18000])
}

@Test func geminiFailure() async throws {
    for input in ["invalid", #"{"status":"ERROR"}"#] {
        #expect(throws: ProviderError.self) { try GeminiProvider.parseUsage(Data(input.utf8)) }
    }
    let box = try Sandbox(code: 1)
    try box.executable("agy")
    #expect(await failure(GeminiProvider(environment: box.env)) == .badResponse("Not signed in"))
    #expect(await box.runner.commands == [["usage", "--json"]])
    #expect(await box.runner.autoUpdateDisabled)
    for text in ["Bearer placeholder", "token: placeholder", String(repeating: "x", count: 55)] {
        let redacted = !GeminiProvider.diagnostic(Data(text.utf8)).contains(text)
        #expect(redacted)
    }
}

@Test func missingGemini() async throws {
    let box = try Sandbox()
    box.env.findExecutable = { _, _ in nil }
    #expect(await failure(GeminiProvider(environment: box.env)) == .notConfigured("Install the Antigravity CLI (agy) and sign in."))
    #expect(await box.runner.commands.isEmpty)
}

@Test func goWindows() throws {
    let w = try OpenCodeGoProvider.parseUsage(fixture("go"), now: now)
    #expect(w.map(\.id) == ["rolling", "weekly", "monthly"])
    #expect(w.map(\.used) == [0.38, 1, 0.81])
    #expect(w.map(\.duration) == [18000, 604800, 2592000])
    #expect(w.allSatisfy { $0.resetsAt != nil })
}

private func createDB(_ box: Sandbox) throws {
    let folder = box.url.appending(path: "opencode")
    box.env.variables["XDG_DATA_HOME"] = box.url.path
    try box.write("opencode/auth.json", Data(#"{"opencode-go":{"key":"legacy"}}"#.utf8))
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    try #require(sqlite3_open(folder.appending(path: "opencode.db").path, &db) == SQLITE_OK)
    let sql = """
    CREATE TABLE credential (integration_id TEXT, active INTEGER, value TEXT);
    INSERT INTO credential VALUES ('opencode',1,'{"access":"general","expires":1800000000000}');
    INSERT INTO credential VALUES ('opencode-go',0,'{"key":"inactive"}');
    INSERT INTO credential VALUES ('opencode-go',1,'{"key":"specific"}');
    """
    try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
}

private func deactivate(_ box: Sandbox, _ id: String) throws {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    try #require(sqlite3_open(box.url.appending(path: "opencode/opencode.db").path, &db) == SQLITE_OK)
    let sql = "UPDATE credential SET active = 0 WHERE integration_id = '\(id)'"
    try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
}

@Test func goCredentialPriority() throws {
    let box = try Sandbox()
    try createDB(box)
    func matches(_ source: String) throws -> Bool { try GoCredential.read(box.env).value == source }
    box.env.readGoKey = { _ in "own" }
    box.env.allowInteractiveKeychain = true
    #expect(try matches("own"))
    box.env.allowInteractiveKeychain = false
    #expect(try matches("specific"))
    try deactivate(box, "opencode-go")
    #expect(try matches("general"))
    try deactivate(box, "opencode")
    #expect(try matches("legacy"))
}

@Test func goSavedOnly() async throws {
    let box = try Sandbox()
    box.env.hasGoKey = { true }
    box.env.readGoKey = { _ in Issue.record("Unexpected secret read"); return nil }
    #expect(await failure(OpenCodeGoProvider(environment: box.env)) == .notConfigured("OpenCode Go key stored in Pacer.app. Run `pacer status` without --refresh."))
    #expect(await box.http.count == 0)
}

@Test func goSuccess() async throws {
    let box = try Sandbox()
    try createDB(box)
    let result = try await OpenCodeGoProvider(environment: box.env).fetch()
    #expect(result.plan == "Go")
    #expect(result.windows.count == 3)
    #expect(await box.http.authorized)
}

@Test func goExpired() async throws {
    let box = try Sandbox()
    try createDB(box)
    try deactivate(box, "opencode-go")
    box.env.now = { Date(timeIntervalSince1970: 1_800_000_001) }
    #expect(await failure(OpenCodeGoProvider(environment: box.env)) == .unauthorized("OpenCode sign-in expired. Run `opencode` once, or add a Go API key in Settings."))
    #expect(await box.http.count == 0)
}

@Test func goRejected() async throws {
    let box = try Sandbox(401)
    try createDB(box)
    #expect(await failure(OpenCodeGoProvider(environment: box.env)) == .needsUserAction("OpenCode Go API key was rejected. Update it in Settings."))
    try deactivate(box, "opencode-go")
    #expect(await failure(OpenCodeGoProvider(environment: box.env)) == .unauthorized("OpenCode sign-in expired. Run `opencode` once, or add a Go API key in Settings."))
    box.env.http = HTTP(403)
    #expect(await failure(OpenCodeGoProvider(environment: box.env)) == .needsUserAction("This account has no OpenCode Go subscription."))
}
