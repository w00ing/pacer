import AppKit
import PacerCore

/// Monochrome provider logos: vector PDFs in Contents/Resources/ProviderLogos, used as template images. The menu bar
/// title fills them with the label colour itself (see StatusTitle).
@MainActor
enum ProviderLogo {
    private static var originals: [ProviderID: NSImage] = [:]

    static func resourceName(_ provider: ProviderID) -> String {
        switch provider {
        case .claude: "claude"
        case .codex: "codex"
        case .gemini: "gemini"
        case .opencodeGo: "opencode-go"
        }
    }

    /// A template copy scaled to `height` points, keeping the logo's aspect ratio. Nil if the PDF is missing.
    static func image(for provider: ProviderID, height: CGFloat) -> NSImage? {
        guard let original = original(for: provider), original.size.height > 0,
              let copy = original.copy() as? NSImage
        else { return nil }
        let aspect = original.size.width / original.size.height
        copy.size = NSSize(width: (height * aspect * 2).rounded() / 2, height: height)
        copy.isTemplate = true
        return copy
    }

    /// Pacer's own glyph for the menu bar when no provider has a number: an SF Symbol gauge as a template image,
    /// scaled to `height` points.
    static func appGlyph(height: CGFloat) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: height, weight: .regular)
        guard let symbol = NSImage(systemSymbolName: "gauge.with.dots.needle.33percent", accessibilityDescription: "Pacer")?
            .withSymbolConfiguration(configuration),
            symbol.size.height > 0
        else { return nil }
        let aspect = symbol.size.width / symbol.size.height
        symbol.size = NSSize(width: (height * aspect * 2).rounded() / 2, height: height)
        symbol.isTemplate = true
        return symbol
    }

    private static func original(for provider: ProviderID) -> NSImage? {
        if let cached = originals[provider] { return cached }
        guard let url = Bundle.main.url(
            forResource: resourceName(provider),
            withExtension: "pdf",
            subdirectory: "ProviderLogos"
        ), let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        originals[provider] = image
        return image
    }
}
