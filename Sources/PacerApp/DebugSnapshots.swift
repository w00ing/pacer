#if DEBUG
import AppKit
import PacerCore
import SwiftUI

/// Debug-build test mode: `--snapshot-dir <dir>` renders the status button (light and dark menu bar) for live and
/// synthetic data, the popover and the Settings window to PNG files in-process, measures the status item width for
/// each title, then quits. It draws through the views' own drawing code, so it needs no Screen Recording permission.
@MainActor
enum DebugSnapshots {
    static func directory(from arguments: [String]) -> URL? {
        guard let index = arguments.firstIndex(of: "--snapshot-dir"), arguments.indices.contains(index + 1) else {
            return nil
        }
        return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
    }

    static func run(into directory: URL, model: AppModel, status: StatusItemController, settings: SettingsWindowController) async {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? await Task.sleep(for: .seconds(3))
        await waitForRefreshes(model)

        // (name, appearance, menu bar colour, window background colour)
        let variants: [(String, NSAppearance.Name, NSColor, NSColor)] = [
            ("light", .aqua, NSColor(white: 0.93, alpha: 1), NSColor(white: 0.925, alpha: 1)),
            ("dark", .darkAqua, NSColor(white: 0.15, alpha: 1), NSColor(white: 0.196, alpha: 1)),
        ]
        if let button = status.button {
            // Which appearance the real menu bar (and so the popover) uses right now.
            let current = button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])?.rawValue ?? "unknown"
            try? "menu bar appearance: \(current)\n".write(
                to: directory.appending(path: "appearance.txt"), atomically: true, encoding: .utf8
            )

            // Synthetic titles (fixed numbers, so widths compare across builds) and the live ones.
            let live = StatusTitle.entries(providers: model.enabledProviders, snapshots: model.snapshots, settings: model.settings)
            let synthetic: [StatusEntry] = [
                StatusEntry(provider: .claude, remaining: 14, tone: .warning),
                StatusEntry(provider: .codex, remaining: 76, tone: .normal),
                StatusEntry(provider: .gemini, remaining: 74, tone: .normal),
                StatusEntry(provider: .opencodeGo, remaining: 0, tone: .critical),
            ]
            var claudeDash = synthetic
            claudeDash[0] = StatusEntry(provider: .claude, remaining: nil, tone: .normal)
            let cases: [(String, StatusTitle.Content)] = [
                ("synthetic-full-4", StatusTitle.content(synthetic, mode: .full)),
                ("synthetic-full-claude-dash", StatusTitle.content(claudeDash, mode: .full)),
                ("synthetic-compact", StatusTitle.content(synthetic, mode: .compact)),
                ("unavailable", .unavailable),
                ("live-full", StatusTitle.content(live, mode: .full)),
                ("live-compact", StatusTitle.content(live, mode: .compact)),
            ]
            var report = "case\timage_width_pt\tbutton_frame_width_pt\tstatus_item_window_width_pt\tcontent\n"
            for (name, content) in cases {
                status.debugShow(content)
                // Let the status bar resize the variable-length item.
                try? await Task.sleep(for: .seconds(0.5))
                let imageWidth = button.image?.size.width ?? 0
                report += String(
                    format: "%@\t%.1f\t%.1f\t%.1f\t%@\n",
                    name, imageWidth, button.frame.width, status.occupiedWidth ?? 0, describe(content)
                )
                for (variant, appearance, background, _) in variants {
                    button.appearance = NSAppearance(named: appearance)
                    writeDirect(button, to: directory.appending(path: "menubar-\(name)-\(variant).png"), scale: 2, background: background, padding: 8)
                    writeDirect(button, to: directory.appending(path: "menubar-\(name)-zoom-\(variant).png"), scale: 6, background: background, padding: 2)
                }
                button.appearance = nil
            }
            status.render()
            try? await Task.sleep(for: .seconds(0.5))

            // Switching the mode like the Settings picker does (model.updateSettings, no explicit render): the title
            // must follow through model observation alone. The original mode is restored afterwards.
            let originalMode = model.settings.menuBarMode
            for mode in [originalMode == .full ? MenuBarMode.compact : .full, originalMode] {
                let imageBefore = button.image
                let started = Date()
                model.updateSettings { $0.menuBarMode = mode }
                var waited = 0
                while button.image === imageBefore && waited < 200 {
                    try? await Task.sleep(for: .milliseconds(5))
                    waited += 1
                }
                let latency = Date().timeIntervalSince(started) * 1000
                try? await Task.sleep(for: .seconds(0.5))
                report += String(
                    format: "switch-to-%@\t%.1f\t%.1f\t%.1f\ttitle image replaced after %.0f ms%@\n",
                    mode.rawValue, button.image?.size.width ?? 0, button.frame.width, status.occupiedWidth ?? 0,
                    latency, button.image === imageBefore ? " (NOT replaced)" : ""
                )
            }
            try? report.write(to: directory.appending(path: "widths.tsv"), atomically: true, encoding: .utf8)
        }

        // The real popover blends primary text with vibrancy, which cacheDisplay cannot capture. Render the same
        // SwiftUI view in a plain off-screen window per appearance instead.
        let clock = PopoverClock()
        let noop = AppActions(refresh: {}, openSettings: {}, quit: {})
        for (name, appearance, _, windowBackground) in variants {
            let hosting = NSHostingView(rootView: PopoverView(model: model, clock: clock, actions: noop))
            let size = hosting.fittingSize
            let window = NSWindow(
                contentRect: NSRect(x: -20_000, y: -20_000, width: size.width, height: size.height),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.contentView = hosting
            window.orderFront(nil)
            try? await Task.sleep(for: .seconds(0.5))
            writeDirect(hosting, to: directory.appending(path: "popover-\(name).png"), scale: 2, background: windowBackground, padding: 0)
            window.orderOut(nil)
            window.contentView = nil
        }

        settings.show()
        try? await Task.sleep(for: .seconds(1.5))
        if let view = settings.contentView {
            write(view, to: directory.appending(path: "settings.png"), scale: 2, background: .windowBackgroundColor, padding: 0)
        }
        settings.close()

        Log.app.info("Debug snapshots written")
        NSApp.terminate(nil)
    }

    private static func describe(_ content: StatusTitle.Content) -> String {
        switch content {
        case .unavailable:
            "[glyph] –"
        case .entries(let entries):
            entries.map { "[\($0.provider.rawValue)] \($0.remaining.map { "\($0)%" } ?? "–")" }.joined(separator: " ")
        }
    }

    private static func waitForRefreshes(_ model: AppModel) async {
        var waited = 0
        while model.isRefreshingAny && waited < 90 {
            try? await Task.sleep(for: .milliseconds(500))
            waited += 1
        }
    }

    /// Draws `view` at `scale` × over `background` (resolved in the view's appearance) and writes a PNG.
    @discardableResult
    static func write(_ view: NSView, to url: URL, scale: CGFloat, background: NSColor?, padding: CGFloat) -> Bool {
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0,
              let viewRep = bitmap(size: bounds.size, scale: scale)
        else { return false }
        view.cacheDisplay(in: bounds, to: viewRep)

        let outerSize = NSSize(width: bounds.width + 2 * padding, height: bounds.height + 2 * padding)
        guard let output = bitmap(size: outerSize, scale: scale),
              let context = NSGraphicsContext(bitmapImageRep: output)
        else { return false }
        var fill: CGColor?
        if let background {
            // Converting the colour space resolves dynamic system colours in the current drawing appearance.
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                fill = background.usingColorSpace(.sRGB)?.cgColor
            }
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        if let fill {
            context.cgContext.setFillColor(fill)
            context.cgContext.fill(CGRect(origin: .zero, size: outerSize))
        }
        viewRep.draw(in: NSRect(x: padding, y: padding, width: bounds.width, height: bounds.height))
        NSGraphicsContext.restoreGraphicsState()

        guard let data = output.representation(using: .png, properties: [:]) else { return false }
        do {
            try data.write(to: url)
            return true
        } catch {
            Log.app.error("Writing \(url.lastPathComponent, privacy: .public) failed")
            return false
        }
    }

    /// Like `write`, but draws the view straight into a bitmap pre-filled with `background`. cacheDisplay gives
    /// non-opaque views (the status bar button, SwiftUI hosting views) an opaque white backing.
    @discardableResult
    static func writeDirect(_ view: NSView, to url: URL, scale: CGFloat, background: NSColor, padding: CGFloat) -> Bool {
        let bounds = view.bounds
        let outerSize = NSSize(width: bounds.width + 2 * padding, height: bounds.height + 2 * padding)
        guard bounds.width > 0, bounds.height > 0,
              let output = bitmap(size: outerSize, scale: scale),
              let context = NSGraphicsContext(bitmapImageRep: output)
        else { return false }
        NSGraphicsContext.saveGraphicsState()
        let cg = context.cgContext
        cg.setFillColor(background.cgColor)
        cg.fill(CGRect(origin: .zero, size: outerSize))
        cg.translateBy(x: padding, y: padding)
        if let control = view as? NSControl, let cell = control.cell {
            // Title and image only, without the button's own (opaque, off-menu-bar) background. The cell draws in
            // the view's coordinates, so match its flippedness to keep text and images upright.
            if view.isFlipped {
                cg.translateBy(x: 0, y: bounds.height)
                cg.scaleBy(x: 1, y: -1)
            }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: view.isFlipped)
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                cell.drawInterior(withFrame: bounds, in: control)
            }
        } else {
            // displayIgnoringOpacity sets up the view's own coordinate system.
            let base = NSGraphicsContext(cgContext: cg, flipped: false)
            NSGraphicsContext.current = base
            view.displayIgnoringOpacity(bounds, in: base)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let data = output.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: url)) != nil
    }

    private static func bitmap(size: NSSize, scale: CGFloat) -> NSBitmapImageRep? {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int((size.width * scale).rounded()),
            pixelsHigh: Int((size.height * scale).rounded()),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        rep?.size = size
        return rep
    }
}
#endif
