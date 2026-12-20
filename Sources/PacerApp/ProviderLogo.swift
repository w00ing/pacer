import AppKit
import PacerCore

/// Monochrome provider logos: vector PDFs in Contents/Resources/ProviderLogos, used as template images.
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

    /// Logo for the menu bar title. Template images inside a status button's attributed title are drawn untinted
    /// (black even on a dark menu bar), so this image fills the logo shape with `labelColor` resolved at draw time:
    /// each display's menu bar copy is drawn in that display's appearance.
    static func menuBarImage(for provider: ProviderID, height: CGFloat) -> NSImage? {
        guard let template = image(for: provider, height: height) else { return nil }
        let image = NSImage(size: template.size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            // A transparency layer keeps the tint from touching anything already drawn under the logo.
            context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
            template.draw(in: rect)
            context.setBlendMode(.sourceAtop)
            context.setFillColor(NSColor.labelColor.cgColor)
            context.fill(rect)
            context.endTransparencyLayer()
            return true
        }
        image.cacheMode = .never
        return image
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
