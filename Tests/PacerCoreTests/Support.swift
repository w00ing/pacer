import Foundation
import Testing
@testable import PacerCore

let now = Date(timeIntervalSince1970: 1_790_000_000)

func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")))
}

actor HTTP: HTTPClient {
    let status: Int
    let retry: String
    var count = 0
    var authorized = false
    var claudeHeaders = false
    var accountHeader = false
    init(_ status: Int = 200, retry: String = "") {
        self.status = status
        self.retry = retry
    }
    func get(_ url: URL, headers: [String: String]) throws -> (Data, HTTPURLResponse) {
        count += 1
        authorized = headers["Authorization"]?.hasPrefix("Bearer ") == true
        claudeHeaders = headers["anthropic-beta"] == "oauth-2025-04-20" &&
            headers["User-Agent"] == "claude-cli/2.1.353 (external, cli)"
        accountHeader = headers["ChatGPT-Account-Id"] == "00000000-0000-0000-0000-000000000000"
        let body = status == 200 ? try fixture(url.host == "opencode.ai" ? "go" : "claude") : Data()
        return (body, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": retry])!)
    }
}

func syntheticAuth(expiry: Int = 1_800_000_000_000) -> Data {
    Data(#"{"claudeAiOauth":{"accessToken":"placeholder","subscriptionType":"pro","expiresAt":\#(expiry)}}"#.utf8)
}

actor Runner: CommandRunner {
    let code: Int32
    var commands: [[String]] = []
    var autoUpdateDisabled = false
    init(_ code: Int32 = 0) { self.code = code }
    func run(_ executable: URL, _ arguments: [String], environment: [String: String], timeout: TimeInterval) -> CommandResult {
        commands.append(arguments)
        autoUpdateDisabled = environment["AGY_CLI_DISABLE_AUTO_UPDATE"] == "true"
        return CommandResult(exitCode: code, stdout: syntheticAuth(), stderr: Data("  Not signed in\nDetails".utf8))
    }
}

final class Sandbox {
    let url = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    let http: HTTP
    let runner: Runner
    var env: ProviderEnvironment

    init(_ status: Int = 200, retry: String = "", code: Int32 = 0) throws {
        http = HTTP(status, retry: retry)
        runner = Runner(code)
        env = ProviderEnvironment(home: url, variables: ["HOME": url.path, "PATH": url.path], http: http,
                                  runner: runner, now: { now }, allowInteractiveKeychain: false)
        env.disableClaudeKeychain = { false }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    func write(_ path: String, _ data: Data) throws {
        let file = url.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }
    func executable(_ name: String) throws {
        try write(name, Data())
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.appending(path: name).path)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

func failure(_ provider: any UsageProvider) async -> ProviderError? {
    do { _ = try await provider.fetch(); return nil }
    catch { return error as? ProviderError }
}
