import AppKit
import PacerCore

/// One provider in the menu bar title: logo, then whole percent remaining.
struct StatusEntry: Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case normal
        case warning
        case critical
    }

    var provider: ProviderID
    /// Whole percent remaining (0...100); nil shows an en dash (stale, error, not configured, or no window).
    var remaining: Int?
    var tone: Tone
}

/// Builds the menu bar title: `[logo] 62%  [logo] 88% …` for the enabled providers, in settings order.
enum StatusTitle {
    static let logoHeight: CGFloat = 13
    /// Gap between a logo and its percent, and between two providers.
    static let logoGap: CGFloat = 4
    static let itemGap: CGFloat = 8

    // MARK: Model → entries

    static func entries(providers: [ProviderID], snapshots: [ProviderID: ProviderSnapshot], settings: PacerSettings) -> [StatusEntry] {
        providers.map { provider in
            guard let snapshot = snapshots[provider], snapshot.status.state == .ok,
                  let remaining = minimumRemaining(snapshot)
            else {
                return StatusEntry(provider: provider, remaining: nil, tone: .normal)
            }
            let tone: StatusEntry.Tone
            if remaining < 1 - settings.criticalThreshold {
                tone = .critical
            } else if remaining < 1 - settings.warningThreshold {
                tone = .warning
            } else {
                tone = .normal
            }
            return StatusEntry(provider: provider, remaining: wholePercent(remaining), tone: tone)
        }
    }

    /// Lowest remaining fraction over session, weekly and monthly windows (model-specific windows are ignored).
    static func minimumRemaining(_ snapshot: ProviderSnapshot) -> Double? {
        snapshot.windows
            .filter { $0.kind != .model }
            .map { 1 - min(max($0.used, 0), 1) }
            .min()
    }

    /// Floor of the remaining percent, so any usage at all shows below 100 %. Clamped to 0...100.
    static func wholePercent(_ remaining: Double) -> Int {
        let usedPercent = (1 - remaining) * 100
        // The epsilon absorbs binary noise such as 24.000000000000004 % used.
        let usedWhole = Int((usedPercent - 1e-9).rounded(.up))
        return min(100, max(0, 100 - usedWhole))
    }

    // MARK: Entries → attributed title

    /// True when there is nothing meaningful to show (no enabled provider, or none is set up).
    static func isEmpty(_ entries: [StatusEntry], snapshots: [ProviderID: ProviderSnapshot]) -> Bool {
        entries.allSatisfy { snapshots[$0.provider]?.status.state == .notConfigured }
    }

    @MainActor
    static func attributedTitle(_ entries: [StatusEntry], snapshots: [ProviderID: ProviderSnapshot]) -> NSAttributedString {
        let font = titleFont
        if isEmpty(entries, snapshots: snapshots) {
            return NSAttributedString(string: "Pacer", attributes: [.font: font])
        }
        let result = NSMutableAttributedString()
        for (index, entry) in entries.enumerated() {
            if let logo = ProviderLogo.menuBarImage(for: entry.provider, height: logoHeight) {
                let attachment = NSTextAttachment()
                attachment.image = logo
                // Centre the logo on the digits' cap height.
                let y = ((font.capHeight - logoHeight) / 2).rounded()
                attachment.bounds = CGRect(x: 0, y: y, width: logo.size.width, height: logoHeight)
                let logoString = NSMutableAttributedString(attachment: attachment)
                logoString.addAttribute(.font, value: font, range: NSRange(location: 0, length: logoString.length))
                result.append(logoString)
                // Kerning on the attachment character itself is ignored; space the digits with a kerned hair space.
                result.append(NSAttributedString(string: "\u{200A}", attributes: [.font: font, .kern: logoGap - 1]))
            } else {
                // Fallback if the bundle lacks the logo resources.
                result.append(NSAttributedString(
                    string: String(entry.provider.displayName.prefix(1)) + "\u{2009}",
                    attributes: [.font: font]
                ))
            }

            // No foreground colour unless low, so the text follows the menu bar appearance.
            var attributes: [NSAttributedString.Key: Any] = [.font: font]
            switch entry.tone {
            case .normal: break
            case .warning: attributes[.foregroundColor] = NSColor.systemOrange
            case .critical: attributes[.foregroundColor] = NSColor.systemRed
            }
            let text = NSMutableAttributedString(string: entry.remaining.map { "\($0)%" } ?? "\u{2013}", attributes: attributes)
            if index < entries.count - 1 {
                text.addAttribute(.kern, value: itemGap, range: NSRange(location: text.length - 1, length: 1))
            }
            result.append(text)
        }
        return result
    }

    /// One line per enabled provider, for the tooltip and VoiceOver.
    static func summary(_ entries: [StatusEntry], snapshots: [ProviderID: ProviderSnapshot]) -> String {
        guard !entries.isEmpty else { return "Pacer: no providers enabled" }
        return entries.map { entry in
            let name = entry.provider.displayName
            if let remaining = entry.remaining {
                return "\(name): \(remaining)% left"
            }
            let message = snapshots[entry.provider]?.status.message ?? "no data yet"
            return "\(name): \(message)"
        }.joined(separator: "\n")
    }

    @MainActor
    private static var titleFont: NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
    }
}
