import PacerCore
import SwiftUI

/// label / bar with pace tick / percent, then "resets in …" and "runs out at … at this rate".
struct WindowRow: View {
    let window: UsageWindow
    let settings: PacerSettings
    let now: Date
    let dimmed: Bool

    /// Fits the longest core label ("Claude/GPT weekly") at callout size. With the 336 pt popover this leaves the
    /// captions under the bar room for "runs out at Thu 04:13 at this rate" on one line.
    private static let labelWidth: CGFloat = 118
    private static let percentWidth: CGFloat = 38
    private static let spacing: CGFloat = 8

    var body: some View {
        let pace = window.pace(now: now)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Self.spacing) {
                Text(window.label)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: Self.labelWidth, alignment: .leading)
                UsageBar(used: window.used, tick: pace?.elapsedFraction, tint: tint(pace))
                    .frame(height: 10)
                Text(Format.percent(window.used))
                    .font(.callout)
                    .monospacedDigit()
                    .frame(width: Self.percentWidth, alignment: .trailing)
            }
            captions(pace)
                .padding(.leading, Self.labelWidth + Self.spacing)
        }
        .opacity(dimmed ? 0.55 : 1)
        .help(helpText)
    }

    @ViewBuilder
    private func captions(_ pace: Pace?) -> some View {
        let reset = resetText
        let runsOut = runsOutText(pace)
        if reset != nil || runsOut != nil {
            VStack(alignment: .leading, spacing: 1) {
                if let reset {
                    Text(reset)
                        .foregroundStyle(.secondary)
                }
                if let runsOut {
                    Text(runsOut)
                        .foregroundStyle(.orange)
                }
            }
            .font(.caption)
            .monospacedDigit()
        }
    }

    private var resetText: String? {
        guard let resetsAt = window.resetsAt else { return nil }
        return Format.reset(resetsAt, now: now)
    }

    private func runsOutText(_ pace: Pace?) -> String? {
        guard let pace, pace.runsOutBeforeReset, let exhaustion = pace.projectedExhaustion else { return nil }
        return "runs out at \(Format.clock(exhaustion, now: now)) at this rate"
    }

    private var helpText: String {
        guard let resetsAt = window.resetsAt else { return window.label }
        return "\(window.label): resets \(Format.clock(resetsAt, now: now))"
    }

    private func tint(_ pace: Pace?) -> Color {
        if window.used >= settings.criticalThreshold { return .red }
        if window.used >= settings.warningThreshold { return .orange }
        if let pace, pace.runsOutBeforeReset, (pace.ratio ?? 0) >= 1.5 { return .orange }
        return .accentColor
    }
}

/// Horizontal usage bar with a tick at the elapsed fraction of the window ("where you should be by now").
struct UsageBar: View {
    let used: Double
    let tick: Double?
    let tint: Color

    var body: some View {
        Canvas { context, size in
            let barHeight: CGFloat = 6
            let barY = (size.height - barHeight) / 2
            let track = CGRect(x: 0, y: barY, width: size.width, height: barHeight)
            let trackPath = Path(roundedRect: track, cornerRadius: barHeight / 2, style: .continuous)
            context.fill(trackPath, with: .color(.primary.opacity(0.12)))

            let fraction = min(max(used, 0), 1)
            if fraction > 0 {
                var clipped = context
                clipped.clip(to: trackPath)
                let width = max(fraction * size.width, 2)
                clipped.fill(Path(CGRect(x: 0, y: barY, width: width, height: barHeight)), with: .color(tint))
            }

            if let tick {
                let x = min(max(tick * size.width, 1), size.width - 1)
                let tickRect = CGRect(x: x - 0.75, y: 0, width: 1.5, height: size.height)
                context.fill(Path(roundedRect: tickRect, cornerRadius: 0.75), with: .color(.primary.opacity(0.85)))
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Usage")
        .accessibilityValue(Format.percent(used))
    }
}
