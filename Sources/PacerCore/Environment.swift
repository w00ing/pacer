import Foundation

public protocol HTTPClient: Sendable {
    func get(_ url: URL, headers: [String: String]) async throws -> (Data, HTTPURLResponse)
}

private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let allowed = request.url?.scheme == "https" && request.url?.host == task.originalRequest?.url?.host
        completionHandler(allowed ? request : nil)
    }
}

public struct URLSessionHTTPClient: HTTPClient {
    private let session: URLSession
    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 20
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        session = URLSession(configuration: config)
    }
    public func get(_ url: URL, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.allHTTPHeaderFields = headers
        let (data, response) = try await session.data(for: request, delegate: RedirectPolicy())
        guard let http = response as? HTTPURLResponse else { throw ProviderError.badResponse("Invalid HTTP response.") }
        return (data, http)
    }
}

public struct ProviderEnvironment: Sendable {
    public var home: URL
    public var variables: [String: String]
    public var http: any HTTPClient
    public var runner: any CommandRunner
    public var now: @Sendable () -> Date
    public var allowInteractiveKeychain: Bool
    var readGoKey: @Sendable (Bool) -> String? = { _ in nil }
    var hasGoKey: @Sendable () -> Bool = { false }
    var disableClaudeKeychain: @Sendable () -> Bool = { PacerDefaults.shared.bool(forKey: "debugDisableClaudeKeychain") }
    var findExecutable: @Sendable (String, [String: String]) -> URL? = ExecutableLocator.find

    public init(home: URL, variables: [String: String], http: any HTTPClient, runner: any CommandRunner,
                now: @escaping @Sendable () -> Date, allowInteractiveKeychain: Bool) {
        self.home = home
        self.variables = variables
        self.http = http
        self.runner = runner
        self.now = now
        self.allowInteractiveKeychain = allowInteractiveKeychain
    }
    public static func live(allowInteractiveKeychain: Bool) -> Self {
        live(allowInteractiveKeychain: allowInteractiveKeychain, defaults: { PacerDefaults.shared })
    }

    static func live(allowInteractiveKeychain: Bool, defaults: @escaping @Sendable () -> UserDefaults) -> Self {
        var env = Self(home: FileManager.default.homeDirectoryForCurrentUser, variables: ProcessInfo.processInfo.environment,
                       http: URLSessionHTTPClient(), runner: ProcessCommandRunner(), now: { .now },
                       allowInteractiveKeychain: allowInteractiveKeychain)
        env.readGoKey = PacerKeychain.readOpenCodeGoKey
        env.hasGoKey = PacerKeychain.hasOpenCodeGoKey
        env.disableClaudeKeychain = { defaults().bool(forKey: "debugDisableClaudeKeychain") }
        return env
    }

    func directory(_ variable: String, fallback: String) -> URL {
        if let path = variables[variable], !path.isEmpty { return URL(filePath: path) }
        return home.appending(path: fallback)
    }

    func locate(_ name: String) -> URL? {
        var vars = variables
        vars["HOME"] = home.path
        return findExecutable(name, vars)
    }

    func request(_ url: URL, bearer: String, headers: [String: String] = [:]) async throws -> (Data, Int) {
        var fields = ["Authorization": "Bearer \(bearer)", "Accept": "application/json",
                      "User-Agent": "pacer/\(PacerInfo.version)"]
        fields.merge(headers) { _, new in new }
        let response: HTTPURLResponse
        let body: Data
        do { (body, response) = try await http.get(url, headers: fields) }
        catch { throw ProviderError.network("Network request failed. Check your connection and retry.") }
        switch response.statusCode {
        case 200, 401, 403: return (body, response.statusCode)
        case 429:
            let value = response.value(forHTTPHeaderField: "Retry-After") ?? ""
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            let date = Int(value).map { now().addingTimeInterval(Double($0)) } ?? format.date(from: value)
            throw ProviderError.rateLimited(retryAfter: date)
        default: throw ProviderError.badResponse("Unexpected HTTP \(response.statusCode). Try again later.")
        }
    }
}

extension UsageProvider {
    func success(_ windows: [UsageWindow], plan: String?, at date: Date) -> ProviderSnapshot {
        ProviderSnapshot(provider: id, plan: plan, windows: windows, fetchedAt: date, attemptedAt: date, status: .ok)
    }
}
