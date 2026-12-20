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
    /// The unrounded remaining fraction, for picking compact mode's provider (0.9 % and 0 % both show "0%").
    var exactRemaining: Double? = nil

    /// Equal when they look the same: the exact fraction is not shown, so a change in it alone needs no redraw.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.provider == rhs.provider && lhs.remaining == rhs.remaining && lhs.tone == rhs.tone
    }
}

/// Builds the menu bar title: `[logo]62% [logo]88% …` for the enabled providers in settings order (full mode), or
/// only the provider with the least remaining (compact mode).
///
/// The title is one image sized exactly to its content. As an image-only button the status item adds just the
/// system's item spacing; an attributed title would add about 5 pt of cell padding on top.
enum StatusTitle {
    static let logoHeight: CGFloat = 13
    /// Gap between a logo and its percent.
    static let logoGap: CGFloat = 2.5
    /// Gap between one provider's percent and the next provider's logo.
    static let itemGap: CGFloat = 6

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
            return StatusEntry(provider: provider, remaining: wholePercent(remaining), tone: tone, exactRemaining: remaining)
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

    // MARK: Entries → what to show

    /// What the title shows.
    enum Content: Equatable, Sendable {
        /// Logo + percent (or en dash) per entry.
        case entries([StatusEntry])
        /// Nothing to show: the app glyph and an en dash.
        case unavailable
    }

    static func content(_ entries: [StatusEntry], mode: MenuBarMode) -> Content {
        switch mode {
        case .full:
            // Providers that are not set up still show their logo with an en dash; only "no provider enabled" falls
            // back to the app glyph.
            return entries.isEmpty ? .unavailable : .entries(entries)
        case .compact:
            // The provider with the least actual remaining (compared unrounded, floored only for display); providers
            // without a number are ignored. `min(by:)` keeps the first of equal elements, so exact ties go to the
            // first in settings order.
            let numbered = entries.compactMap { entry in
                entry.remaining.map { (entry, entry.exactRemaining ?? Double($0) / 100) }
            }
            guard let lowest = numbered.min(by: { $0.1 < $1.1 }) else { return .unavailable }
            return .entries([lowest.0])
        }
    }

    // MARK: Content → image

    private enum Element {
        /// A template image, filled with the label colour.
        case symbol(NSImage)
        case text(String, StatusEntry.Tone)
        case space(CGFloat)
    }

    /// The title as one image. It draws at display time, so `labelColor` resolves in the appearance of whichever
    /// menu bar copy (one per display) is being drawn. Template images inside a status button's attributed title are
    /// not tinted, and a template button image could not carry the orange and red percent text.
    @MainActor
    static func image(_ content: Content) -> NSImage {
        let font = titleFont
        let elements = elements(for: content, font: font)
        let width = elements.reduce(0) { $0 + elementWidth($1, font: font) }
        let height = (font.ascender - font.descender).rounded(.up)
        // Baseline on a whole point so the digits stay crisp.
        let baseline = (-font.descender).rounded()
        let size = NSSize(width: (width * 2).rounded(.up) / 2, height: height)

        let image = NSImage(size: size, flipped: false) { _ in
            var x: CGFloat = 0
            for element in elements {
                switch element {
                case .symbol(let symbol):
                    // Centre the logo on the digits' cap height, on the pixel grid.
                    let y = ((baseline + (font.capHeight - symbol.size.height) / 2) * 2).rounded() / 2
                    drawTinted(symbol, in: NSRect(x: x, y: y, width: symbol.size.width, height: symbol.size.height))
                case .text(let string, let tone):
                    let text = attributed(string, tone: tone, font: font)
                    // Without .usesLineFragmentOrigin the rect's origin is the baseline origin.
                    text.draw(with: NSRect(x: x, y: baseline, width: text.size().width, height: 0), options: [])
                case .space:
                    break
                }
                x += elementWidth(element, font: font)
            }
            return true
        }
        image.cacheMode = .never
        return image
    }

    @MainActor
    private static func elements(for content: Content, font: NSFont) -> [Element] {
        switch content {
        case .unavailable:
            if let glyph = ProviderLogo.appGlyph(height: logoHeight) {
                return [.symbol(glyph), .space(logoGap), .text("\u{2013}", .normal)]
            }
            return [.text("Pacer \u{2013}", .normal)]
        case .entries(let entries):
            var elements: [Element] = []
            for (index, entry) in entries.enumerated() {
                if index > 0 {
                    elements.append(.space(itemGap))
                }
                if let logo = ProviderLogo.image(for: entry.provider, height: logoHeight) {
                    elements.append(.symbol(logo))
                } else {
                    // Fallback if the bundle lacks the logo resources.
                    elements.append(.text(String(entry.provider.displayName.prefix(1)), .normal))
                }
                elements.append(.space(logoGap))
                elements.append(.text(entry.remaining.map { "\($0)%" } ?? "\u{2013}", entry.tone))
            }
            return elements
        }
    }

    @MainActor
    private static func elementWidth(_ element: Element, font: NSFont) -> CGFloat {
        switch element {
        case .symbol(let image): image.size.width
        case .text(let string, let tone): attributed(string, tone: tone, font: font).size().width
        case .space(let width): width
        }
    }

    @MainActor
    private static func attributed(_ string: String, tone: StatusEntry.Tone, font: NSFont) -> NSAttributedString {
        let color: NSColor = switch tone {
        case .normal: .labelColor
        case .warning: .systemOrange
        case .critical: .systemRed
        }
        return NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
    }

    /// Draws a template image filled with `labelColor` (resolved in the current drawing appearance).
    @MainActor
    private static func drawTinted(_ image: NSImage, in rect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        // A transparency layer keeps the fill from touching anything already drawn under the image.
        context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
        image.draw(in: rect)
        context.setBlendMode(.sourceAtop)
        context.setFillColor(NSColor.labelColor.cgColor)
        context.fill(rect)
        context.endTransparencyLayer()
        context.restoreGState()
    }

    /// One line per enabled provider, for the tooltip and VoiceOver (in both modes).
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
