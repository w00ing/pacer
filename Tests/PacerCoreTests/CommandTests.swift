import Foundation
import Testing
@testable import PacerCore

private struct RPC: InteractiveCommandRunner {
    var reject: Bool

    func run(_ executable: URL, _ arguments: [String], environment: [String: String],
             timeout: TimeInterval) async throws -> CommandResult {
        Issue.record("Expected interactive runner")
        throw CancellationError()
    }

    func run(_ executable: URL, _ arguments: [String], environment: [String: String], timeout: TimeInterval,
             dialogue: (any CommandDialogue)?) async throws -> CommandResult {
        #expect(arguments == ["-s", "read-only", "-a", "never", "app-server"])
        #expect(timeout == 15)
        var exchange = try #require(dialogue)
        #expect(json(exchange.opening)?["method"] as? String == "initialize")
        for line in [#"{"id":1,"method":"request","result":{}}"#, #"{"id":1}"#, #"{"id":2,"result":{}}"#] {
            guard case .ignore = try exchange.receive(Data(line.utf8)) else {
                Issue.record("Non-reply advanced the exchange")
                throw CancellationError()
            }
        }
        guard case .send(let next) = try exchange.receive(Data(#"{"id":1,"result":{}}"#.utf8)) else {
            Issue.record("Missing read request")
            throw CancellationError()
        }
        let methods = next.split(separator: 10).compactMap { json(Data($0))?["method"] as? String }
        #expect(methods == ["initialized", "account/rateLimits/read"])
        let success = #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":35,"windowDurationMins":300}}}}"#
        let line = reject ? #"{"id":2,"error":{"code":1}}"# : success
        guard case .finish(let reply) = try exchange.receive(Data(line.utf8)) else {
            Issue.record("Missing result")
            throw CancellationError()
        }
        return CommandResult(exitCode: 0, stdout: reply, stderr: Data())
    }
}

@Test(arguments: [401, 403], [true, false]) func fallback(status: Int, reject: Bool) async throws {
    let box = try Sandbox(status)
    try box.executable("codex")
    try box.write(".codex/auth.json", Data("""
    {"tokens":{"access_token":"placeholder","account_id":"00000000-0000-0000-0000-000000000000"}}
    """.utf8))
    box.env.runner = RPC(reject: reject)
    let provider = CodexProvider(environment: box.env)
    if reject {
        #expect(await failure(provider) == .unauthorized("Codex token expired. Run `codex` once to refresh it."))
    } else {
        let snapshot = try await provider.fetch()
        #expect(snapshot.windows.first?.used == 0.35)
    }
    #expect(await box.http.authorized)
    #expect(await box.http.accountHeader)
}

private func shell(_ script: String, timeout: TimeInterval = 3, env: [String: String] = [:]) async throws -> CommandResult {
    try await ProcessCommandRunner().run(URL(filePath: "/bin/sh"), ["-c", script], environment: env, timeout: timeout)
}

@Test func inheritedPipe() async throws {
    let start = ContinuousClock.now
    let result = try await shell("echo hi; (sleep 2 &); exit 0")
    #expect(start.duration(to: .now) < .seconds(1))
    #expect(result.stdout == Data("hi\n".utf8))
    #expect(result.exitCode == 0)
}

@Test func closedStdin() async throws {
    let result = try await shell("if read line; then exit 1; else echo closed >&2; exit 44; fi")
    #expect(result.stderr == Data("closed\n".utf8))
    #expect(result.exitCode == 44)
}

@Test func timeoutGroup() async throws {
    let box = try Sandbox()
    let marker = box.url.appending(path: "survived")
    let script = #"trap '' TERM; (sleep 0.85; echo failed > "$MARKER") & wait"#
    await #expect(throws: ProviderError.network("Command timed out. Try again.")) {
        try await shell(script, timeout: 0.15, env: ["MARKER": marker.path])
    }
    try await Task.sleep(for: .milliseconds(350))
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}

@Test func cancelCommand() async throws {
    let task = Task { try await shell("sleep 3") }
    try await Task.sleep(for: .milliseconds(100))
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}
