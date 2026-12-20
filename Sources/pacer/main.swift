import Foundation
import PacerCore

private let help = """
Usage: pacer status [--json] [--refresh] [--threshold <0-1>]
       pacer --version
       pacer help
"""

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

private func table(_ snapshots: [ProviderSnapshot], now: Date) {
    for snapshot in snapshots {
        var heading = snapshot.provider.displayName
        if let plan = snapshot.plan { heading += "  \(plan)" }
        if let date = snapshot.fetchedAt { heading += "  · updated \(Format.relative(date, now: now))" }
        print(heading)
        if let message = snapshot.status.message { print("  \(message)") }
        for window in snapshot.windows {
            let count = min(10, max(0, Int((10 * window.used).rounded())))
            let bar = String(repeating: "█", count: count) + String(repeating: "░", count: 10 - count)
            let name = window.label.padding(toLength: max(18, window.label.count), withPad: " ", startingAt: 0)
            var row = "  \(name)  \(bar)  \(Format.percent(window.used))"
            if let date = window.resetsAt { row += "  \(Format.reset(date, now: now))" }
            if let pace = window.pace(now: now), pace.runsOutBeforeReset, let date = pace.projectedExhaustion {
                row += "  runs out \(Format.clock(date, now: now))"
            }
            print(row)
        }
    }
}

private func report(_ snapshots: [ProviderSnapshot], now: Date) throws -> String {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let iso = ISO8601DateFormatter()
    let rows = try snapshots.map { snapshot in
        var row = try JSONSerialization.jsonObject(with: encoder.encode(snapshot)) as! [String: Any]
        var windows = row["windows"] as! [[String: Any]]
        for (i, window) in snapshot.windows.enumerated() {
            guard let pace = window.pace(now: now) else {
                windows[i]["pace"] = NSNull()
                continue
            }
            let fields: [String: Any] = [
                "elapsedFraction": pace.elapsedFraction, "ratio": pace.ratio as Any,
                "projectedExhaustion": pace.projectedExhaustion.map(iso.string) as Any,
                "runsOutBeforeReset": pace.runsOutBeforeReset
            ]
            windows[i]["pace"] = fields
        }
        row["windows"] = windows
        return row
    }
    let object: [String: Any] = ["version": 1, "generatedAt": iso.string(from: now), "snapshots": rows]
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

var args = CommandLine.arguments.dropFirst()
switch args.popFirst() {
case "--version": print(PacerInfo.version); exit(0)
case "help", "-h", "--help", nil: print(help); exit(0)
case "status": break
default: fail(help)
}
let settings = PacerSettings.load(from: PacerDefaults.shared)
var threshold = settings.warningThreshold
var json = false
var refresh = false
while let arg = args.popFirst() {
    switch arg {
    case "--refresh": refresh = true
    case "--json": json = true
    case "--threshold":
        guard let value = args.popFirst().flatMap(Double.init), (0...1).contains(value) else { fail(help) }
        threshold = value
    default: fail(help)
    }
}
let snapshots: [ProviderSnapshot]
if refresh {
    let environment = ProviderEnvironment.live(allowInteractiveKeychain: false)
    let providers = settings.enabledProviders.map { Providers.make($0, environment: environment) }
    snapshots = await UsageService.refreshAll(providers, previous: [], now: .now)
} else {
    snapshots = SnapshotCache().load()
    if snapshots.isEmpty { fail("No cached data. Start Pacer.app or run `pacer status --refresh`.") }
}
let now = Date.now
if json {
    do { print(try report(snapshots, now: now)) }
    catch { fail("Could not encode usage data.") }
} else {
    table(snapshots, now: now)
}
exit(UsageService.exitCode(snapshots, threshold: threshold, now: now))
