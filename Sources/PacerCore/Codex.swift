import Foundation

public struct CodexProvider: UsageProvider {
    public let id = ProviderID.codex
    private let environment: ProviderEnvironment
    public init(environment: ProviderEnvironment) { self.environment = environment }

    static let serverArguments = ["-s", "read-only", "-a", "never", "app-server"]
    static let initialize = #"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"pacer","version":"\#(PacerInfo.version)"}}}"# + "\n"
    static let readLimits = #"{"method":"initialized"}"# + "\n" + #"{"id":2,"method":"account/rateLimits/read","params":{}}"# + "\n"

    struct Exchange: CommandDialogue {
        let opening = Data(CodexProvider.initialize.utf8)
        private var expected = 1

        mutating func receive(_ line: Data) throws -> LineAction {
            guard let reply = json(line), reply["method"] == nil, reply["id"] as? Int == expected,
                  reply["result"] != nil || reply["error"] != nil else { return .ignore }
            if reply["error"] != nil { throw ProviderError.badResponse("Codex app-server request failed.") }
            if expected == 1 {
                expected = 2
                return .send(Data(CodexProvider.readLimits.utf8))
            }
            return .finish(line)
        }
    }

    static func usageURL(_ config: String) -> URL {
        for line in config.components(separatedBy: .newlines) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("[") { break }
            let parts = text.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "chatgpt_base_url" else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            guard let quote = value.first, quote == "\"" || quote == "'",
                  let end = value.dropFirst().firstIndex(of: quote),
                  let base = URL(string: String(value[value.index(after: value.startIndex)..<end])),
                  base.host != nil, base.scheme?.lowercased() == "https" else { break }
            return base.appending(path: "wham/usage")
        }
        return URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    }

    public func fetch() async throws -> ProviderSnapshot {
        let home = environment.directory("CODEX_HOME", fallback: ".codex")
        guard let tokens = fileJSON(home.appending(path: "auth.json"))?["tokens"] as? Object,
              let access = tokens["access_token"] as? String, !access.isEmpty,
              let account = tokens["account_id"] as? String, !account.isEmpty else {
            throw ProviderError.notConfigured("Sign in with `codex login`.")
        }
        let config = (try? String(contentsOf: home.appending(path: "config.toml"), encoding: .utf8)) ?? ""
        let (data, status) = try await environment.request(Self.usageURL(config), bearer: access,
                                                           headers: ["ChatGPT-Account-Id": account])
        if status == 200 {
            let usage = try Self.parseUsage(data)
            return success(usage.windows, plan: usage.plan, at: environment.now())
        }
        guard let exe = environment.locate("codex"),
              let runner = environment.runner as? any InteractiveCommandRunner,
              let result = try? await runner.run(exe, Self.serverArguments, environment: environment.variables,
                                                 timeout: 15, dialogue: Exchange()),
              result.exitCode == 0, let windows = try? Self.parseRPCRateLimits(result.stdout) else {
            throw ProviderError.unauthorized("Codex token expired. Run `codex` once to refresh it.")
        }
        return success(windows, plan: nil, at: environment.now())
    }

    private static func windows(_ limit: Object?, name: String? = nil) -> [UsageWindow] {
        ["primary_window", "secondary_window", "primary", "secondary"].compactMap { key in
            guard let item = limit?[key] as? Object,
                  let percent = number(item["used_percent"] ?? item["usedPercent"]),
                  let duration = number(item["limit_window_seconds"]) ?? number(item["windowDurationMins"]).map({ $0 * 60 }),
                  duration >= 1, duration < Double(Int.max) else { return nil }
            let weekly = duration >= 518400
            let kind: WindowKind = weekly ? .weekly : duration <= 21600 ? .session : .model
            let suffix = kind == .model ? "window-\(Int(duration))" : kind.rawValue
            let id = (name.map { "extra-\(slug($0))-" } ?? "") + suffix
            let label = (name.map { $0 + " " } ?? "") + (weekly ? (name == nil ? "Weekly" : "weekly") : Format.duration(duration))
            return UsageWindow(id: id, label: label, used: percent / 100, resetsAt: date(item["reset_at"] ?? item["resetsAt"]),
                               duration: duration, kind: name == nil ? kind : .model)
        }
    }

    public static func parseUsage(_ data: Data) throws -> (plan: String?, windows: [UsageWindow]) {
        let root = json(data) ?? [:]
        var result = windows(root["rate_limit"] as? Object)
        for extra in root["additional_rate_limits"] as? [Object] ?? [] {
            if let name = (extra["limit_name"] ?? extra["metered_feature"]) as? String {
                result += windows(extra["rate_limit"] as? Object, name: name)
            }
        }
        return ((root["plan_type"] as? String)?.capitalized, try checked(result))
    }

    public static func parseRPCRateLimits(_ data: Data) throws -> [UsageWindow] {
        let reply = json(data)
        let result = reply?["result"] as? Object ?? reply
        return try checked(windows(result?["rateLimits"] as? Object))
    }
}
