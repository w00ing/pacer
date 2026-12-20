import Foundation

public struct GeminiProvider: UsageProvider {
    public let id = ProviderID.gemini
    private let environment: ProviderEnvironment
    public init(environment: ProviderEnvironment) { self.environment = environment }

    public func fetch() async throws -> ProviderSnapshot {
        guard let executable = environment.locate("agy") else {
            throw ProviderError.notConfigured("Install the Antigravity CLI (agy) and sign in.")
        }
        var variables = environment.variables
        variables["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        let result: CommandResult
        do {
            result = try await environment.runner.run(executable, ["usage", "--json"], environment: variables, timeout: 90)
        } catch {
            throw ProviderError.badResponse("Could not run `agy usage`. Check your Antigravity installation.")
        }
        guard result.exitCode == 0, let windows = try? Self.parseUsage(result.stdout) else {
            throw ProviderError.badResponse(Self.diagnostic(result.stderr))
        }
        return success(windows, plan: nil, at: environment.now())
    }

    static func diagnostic(_ data: Data) -> String {
        let fallback = "Could not read Antigravity usage. Run `agy usage` to check your sign-in."
        guard let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first,
              line.range(of: #"(?i)token|bearer|authorization|key|secret|password|[a-z0-9_./+=-]{24,}"#,
                         options: .regularExpression) == nil else { return fallback }
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? fallback : String(text.prefix(200))
    }

    public static func parseUsage(_ data: Data) throws -> [UsageWindow] {
        let root = json(data)
        guard root?["status"] as? String == "SUCCESS", let command = root?["command"] as? Object,
              let output = command["data"] as? Object, let groups = output["groups"] as? [Object] else {
            throw ProviderError.badResponse("Invalid Antigravity usage response.")
        }
        var windows: [UsageWindow] = []
        for group in groups {
            for bucket in group["buckets"] as? [Object] ?? [] {
                guard let id = bucket["id"] as? String, let window = bucket["window"] as? String,
                      window == "5h" || window == "weekly", let remaining = number(bucket["remaining_fraction"]) else { continue }
                let prefix = id.hasPrefix("3p-") ? "Claude/GPT" : "Gemini"
                windows.append(UsageWindow(id: id, label: "\(prefix) \(window)", used: 1 - remaining,
                                           resetsAt: date(bucket["reset_time"]), duration: window == "5h" ? 18000 : 604800,
                                           kind: window == "5h" ? .session : .weekly))
            }
        }
        return try checked(windows)
    }
}
