import CryptoKit
import Foundation

struct ClaudeCredentialReader {
    struct Credential: Sendable {
        let token: String
        let expiry: Date?
        let plan: String?
    }
    let environment: ProviderEnvironment
    var service: String {
        let base = "Claude Code-credentials"
        guard let dir = environment.variables["CLAUDE_CONFIG_DIR"], !dir.isEmpty else { return base }
        let hash = SHA256.hash(data: Data(dir.precomposedStringWithCanonicalMapping.utf8))
        return base + "-" + hash.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private func parse(_ root: Object?) -> Credential? {
        guard let auth = root?["claudeAiOauth"] as? Object, let token = auth["accessToken"] as? String,
              !token.isEmpty else { return nil }
        return Credential(token: token, expiry: number(auth["expiresAt"]).map { Date(timeIntervalSince1970: $0 / 1000) },
                          plan: ClaudeProvider.planName(subscriptionType: auth["subscriptionType"] as? String,
                                                        rateLimitTier: auth["rateLimitTier"] as? String))
    }

    func read() async throws -> Credential {
        let dir = environment.directory("CLAUDE_CONFIG_DIR", fallback: ".claude")
        let file = parse(fileJSON(dir.appending(path: ".credentials.json")))
        if let file, (file.expiry ?? .distantFuture) > environment.now() { return file }
        guard environment.variables["PACER_DISABLE_CLAUDE_KEYCHAIN"] != "1", !environment.disableClaudeKeychain() else {
            throw ProviderError.notConfigured("Claude Keychain read disabled (debug flag)")
        }
        let denied = ProviderError.needsUserAction("Couldn't read Claude Code credentials from the Keychain. Click Refresh to retry.")
        for account in [["-a", NSUserName()], []] {
            let args = ["find-generic-password", "-s", service] + account + ["-w"]
            guard let result = try? await environment.runner.run(URL(filePath: "/usr/bin/security"), args,
                                                                 environment: environment.variables, timeout: 5) else { throw denied }
            if result.exitCode == 44 { continue }
            guard result.exitCode == 0, let credential = parse(json(result.stdout)) else { throw denied }
            return credential
        }
        if let file { return file }
        throw ProviderError.notConfigured("Sign in with Claude Code (run `claude`).")
    }
}

public actor ClaudeProvider: UsageProvider {
    public let id = ProviderID.claude
    private let environment: ProviderEnvironment
    private var cached: ClaudeCredentialReader.Credential?
    public init(environment: ProviderEnvironment) { self.environment = environment }

    public func fetch() async throws -> ProviderSnapshot {
        let reader = ClaudeCredentialReader(environment: environment)
        let expired = ProviderError.unauthorized("Claude token expired. Run `claude` once to refresh it.")
        for _ in 0..<2 {
            if cached == nil || (cached?.expiry ?? .distantFuture) <= environment.now() {
                cached = try await reader.read()
            }
            guard let credential = cached, (credential.expiry ?? .distantFuture) > environment.now() else {
                throw expired
            }
            let (data, status) = try await environment.request(
                URL(string: "https://api.anthropic.com/api/oauth/usage")!, bearer: credential.token,
                headers: ["anthropic-beta": "oauth-2025-04-20", "User-Agent": "claude-cli/2.1.353 (external, cli)"])
            if status == 401 { cached = nil; continue }
            if status == 403 {
                throw ProviderError.needsUserAction("Claude token lacks the user:profile scope. Sign in again with `claude` (setup-token tokens don't work).")
            }
            return success(try Self.parseUsage(data), plan: credential.plan, at: environment.now())
        }
        throw expired
    }

    public static func planName(subscriptionType: String?, rateLimitTier: String?) -> String? {
        guard let type = subscriptionType?.lowercased(), !type.isEmpty else { return nil }
        if type == "max", let tier = rateLimitTier?.split(separator: "_").last,
           tier.hasSuffix("x"), Int(tier.dropLast()) != nil { return "Max \(tier)" }
        return type.capitalized
    }

    public static func parseUsage(_ data: Data) throws -> [UsageWindow] {
        let root = json(data) ?? [:]
        let limits = (root["limits"] as? [Any] ?? []).compactMap { $0 as? Object }
        var windows: [UsageWindow] = []
        func percentage(_ value: Object) -> Double? {
            number(value["utilization_precise"]) ?? number(value["utilization"])
                ?? number(value["percent_precise"]) ?? number(value["percent"])
        }
        func append(_ value: Object?, _ id: String, _ label: String, _ kind: WindowKind) {
            guard let value, let percent = percentage(value) else { return }
            windows.append(UsageWindow(id: id, label: label, used: percent / 100, resetsAt: date(value["resets_at"]),
                                       duration: kind == .session ? 18000 : 604800, kind: kind))
        }
        append(root["five_hour"] as? Object ?? limits.first { $0["kind"] as? String == "session" }, "five_hour", "5h", .session)
        append(root["seven_day"] as? Object ?? limits.first { $0["kind"] as? String == "weekly_all" }, "seven_day", "Weekly", .weekly)
        append(root["seven_day_opus"] as? Object, "seven_day_opus", "Opus weekly", .model)
        append(root["seven_day_sonnet"] as? Object, "seven_day_sonnet", "Sonnet weekly", .model)
        for limit in limits where limit["kind"] as? String == "weekly_scoped" {
            let scope = limit["scope"] as? Object
            let model = scope?["model"] as? Object
            if let name = (model?["display_name"] ?? scope?["display_name"] ?? limit["display_name"]) as? String {
                append(limit, "weekly-scoped-\(slug(name))", "\(name) weekly", .model)
            }
        }
        if let extra = root["extra_usage"] as? Object, extra["is_enabled"] as? Bool == true {
            var used = percentage(extra).map { $0 / 100 }
            if used == nil, let units = number(extra["used_credits"]), let total = number(extra["monthly_limit"]), total > 0 {
                used = units / total
            }
            if let used {
                windows.append(UsageWindow(id: "extra_usage", label: "Extra usage", used: used,
                                           resetsAt: nil, duration: nil, kind: .monthly))
            }
        }
        return try checked(windows)
    }
}
