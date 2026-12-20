import Foundation
import SQLite3

struct GoCredential {
    let value: String
    var oauth = false
    var expiry: Date?

    static func read(_ environment: ProviderEnvironment) throws -> Self {
        if environment.allowInteractiveKeychain, let key = environment.readGoKey(true), !key.isEmpty { return Self(value: key) }
        let dir = environment.directory("XDG_DATA_HOME", fallback: ".local/share").appending(path: "opencode")
        if let credential = database(dir.appending(path: "opencode.db")) { return credential }
        if let legacy = fileJSON(dir.appending(path: "auth.json"))?["opencode-go"] as? Object,
           let key = legacy["key"] as? String, !key.isEmpty { return Self(value: key) }
        if !environment.allowInteractiveKeychain, environment.hasGoKey() {
            throw ProviderError.notConfigured("OpenCode Go key stored in Pacer.app. Run `pacer status` without --refresh.")
        }
        throw ProviderError.notConfigured("Add an OpenCode Go API key in Settings.")
    }

    private static func database(_ url: URL) -> Self? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        let sql = """
            SELECT integration_id, value FROM credential
            WHERE active = 1 AND integration_id IN ('opencode-go', 'opencode')
            ORDER BY integration_id = 'opencode-go' DESC
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let bytes = sqlite3_column_blob(statement, 1),
                  let value = json(Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))) else { continue }
            if let key = value["key"] as? String, !key.isEmpty { return Self(value: key) }
            if let access = value["access"] as? String, !access.isEmpty {
                return Self(value: access, oauth: true, expiry: number(value["expires"]).map { Date(timeIntervalSince1970: $0 / 1000) })
            }
        }
        return nil
    }
}

public struct OpenCodeGoProvider: UsageProvider {
    public let id = ProviderID.opencodeGo
    private let environment: ProviderEnvironment
    public init(environment: ProviderEnvironment) { self.environment = environment }

    public func fetch() async throws -> ProviderSnapshot {
        let credential = try GoCredential.read(environment)
        let expired = ProviderError.unauthorized("OpenCode sign-in expired. Run `opencode` once, or add a Go API key in Settings.")
        if let expiry = credential.expiry, expiry <= environment.now() { throw expired }
        let (data, status) = try await environment.request(URL(string: "https://opencode.ai/inference/go/v1/usage")!,
                                                           bearer: credential.value)
        switch status {
        case 401:
            if credential.oauth { throw expired }
            throw ProviderError.needsUserAction("OpenCode Go API key was rejected. Update it in Settings.")
        case 403: throw ProviderError.needsUserAction("This account has no OpenCode Go subscription.")
        default:
            let now = environment.now()
            return success(try Self.parseUsage(data, now: now), plan: "Go", at: now)
        }
    }

    public static func parseUsage(_ data: Data, now: Date) throws -> [UsageWindow] {
        let usage = json(data)?["usage"] as? Object
        let fields: [(String, String, WindowKind)] = [("rolling", "5h", .session), ("weekly", "Weekly", .weekly),
                                                       ("monthly", "Monthly", .monthly)]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return try checked(fields.compactMap { id, label, kind in
            guard let item = usage?[id] as? Object, let percent = number(item["percent"]) else { return nil }
            let reset = date(item["resetsAt"])
            let duration: TimeInterval?
            if kind == .monthly {
                duration = reset.flatMap { end in
                    calendar.date(byAdding: .month, value: -1, to: end).map { end.timeIntervalSince($0) }
                }
            } else { duration = kind == .session ? 18000 : 604800 }
            return UsageWindow(id: id, label: label, used: percent / 100, resetsAt: reset, duration: duration, kind: kind)
        })
    }
}
