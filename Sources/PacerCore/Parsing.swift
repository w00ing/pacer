import Foundation

typealias Object = [String: Any]

func json(_ data: Data) -> Object? {
    (try? JSONSerialization.jsonObject(with: data)) as? Object
}

func fileJSON(_ url: URL) -> Object? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return json(data)
}

func number(_ value: Any?) -> Double? {
    let n: Double?
    if let s = value as? String { n = Double(s.trimmingCharacters(in: CharacterSet(charactersIn: "% "))) }
    else if let v = value as? NSNumber, CFGetTypeID(v) != CFBooleanGetTypeID() { n = v.doubleValue }
    else { return nil }
    return n?.isFinite == true ? n : nil
}

func date(_ value: Any?) -> Date? {
    if let epoch = number(value) { return Date(timeIntervalSince1970: epoch) }
    guard let s = value as? String else { return nil }
    return (try? Date(s, strategy: .iso8601)) ?? (try? Date(s, strategy: .iso8601.time(includingFractionalSeconds: true)))
}

func slug(_ name: String) -> String {
    name.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: "-")
}

func checked(_ windows: [UsageWindow]) throws -> [UsageWindow] {
    guard !windows.isEmpty else { throw ProviderError.badResponse("Could not read usage limits. Try again later.") }
    var seen = Set<String>()
    return windows.map { window in
        var result = window
        var suffix = 2
        while !seen.insert(result.id).inserted {
            result.id = "\(window.id)-\(suffix)"
            suffix += 1
        }
        return result
    }
}
