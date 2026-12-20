// Renders the Pacer app icon PNGs into Resources/AppIcon.iconset (scripts/build.sh turns it into AppIcon.icns
// with iconutil).
// usage: swift Resources/render-app-icon.swift [output.iconset]
// Not part of any target; run it again only when the icon design changes.
import AppKit
import CoreGraphics

let outputDir = URL(fileURLWithPath: CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "Resources/AppIcon.iconset")

/// Draws the icon on a 1024 × 1024 design grid scaled to `pixels`.
func render(pixels: Int) -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    let scale = CGFloat(pixels) / 1024
    ctx.scaleBy(x: scale, y: scale)

    func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }

    // Body: macOS icon grid (824 pt rounded square centred on 1024), soft drop shadow.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: color(0x000000, 0.35))
    ctx.addPath(bodyPath)
    ctx.setFillColor(color(0x1C1F26))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    let gradient = CGGradient(
        colorsSpace: space,
        colors: [color(0x2B303A), color(0x16181D)] as CFArray,
        locations: [0, 1]
    )!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    ctx.restoreGState()

    // Mini bars: three provider columns, session on top, weekly below, each with a pace tick.
    struct Bar { var used: CGFloat; var tick: CGFloat; var orange: Bool }
    let columns: [(top: Bar, bottom: Bar)] = [
        (Bar(used: 0.42, tick: 0.55, orange: false), Bar(used: 0.28, tick: 0.40, orange: false)),
        (Bar(used: 0.86, tick: 0.50, orange: true), Bar(used: 0.58, tick: 0.62, orange: false)),
        (Bar(used: 0.18, tick: 0.30, orange: false), Bar(used: 0.70, tick: 0.78, orange: false)),
    ]
    let columnWidth: CGFloat = 208
    let columnGap: CGFloat = 42
    let barHeight: CGFloat = 96
    let rowGap: CGFloat = 84
    let originX = (1024 - (3 * columnWidth + 2 * columnGap)) / 2
    let bottomY = 512 - (2 * barHeight + rowGap) / 2
    let topY = bottomY + barHeight + rowGap

    for (index, column) in columns.enumerated() {
        let x = originX + CGFloat(index) * (columnWidth + columnGap)
        for (bar, y) in [(column.top, topY), (column.bottom, bottomY)] {
            let track = CGRect(x: x, y: y, width: columnWidth, height: barHeight)
            let trackPath = CGPath(roundedRect: track, cornerWidth: 28, cornerHeight: 28, transform: nil)
            ctx.saveGState()
            ctx.addPath(trackPath)
            ctx.setFillColor(color(0xFFFFFF, 0.16))
            ctx.fillPath()
            ctx.addPath(trackPath)
            ctx.clip()
            ctx.setFillColor(bar.orange ? color(0xFF9F0A) : color(0xF5F5F7))
            ctx.fill(CGRect(x: x, y: y, width: columnWidth * bar.used, height: barHeight))
            ctx.restoreGState()

            let tickX = x + columnWidth * bar.tick
            ctx.saveGState()
            // Cut a gap in the bar around the tick by repainting the background gradient there.
            ctx.clip(to: CGRect(x: tickX - 18, y: y, width: 36, height: barHeight))
            ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
            ctx.restoreGState()
            ctx.setFillColor(color(0xF5F5F7))
            let tick = CGRect(x: tickX - 7, y: y - 16, width: 14, height: barHeight + 32)
            ctx.addPath(CGPath(roundedRect: tick, cornerWidth: 7, cornerHeight: 7, transform: nil))
            ctx.fillPath()
        }
    }

    let image = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: image)
    return rep.representation(using: .png, properties: [:])!
}

let sizes: [(points: Int, scale: Int)] = [
    (16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2),
]
for (points, scale) in sizes {
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try render(pixels: points * scale).write(to: outputDir.appendingPathComponent(name))
}
print("wrote \(sizes.count) icons to \(outputDir.path)")
