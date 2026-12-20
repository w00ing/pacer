import PacerCore
import SwiftUI

/// One provider: name, plan, last update, a row per window and a status line for stale/error/not configured.
struct ProviderCard: View {
    let provider: ProviderID
    let snapshot: ProviderSnapshot?
    let isRefreshing: Bool
    let settings: PacerSettings
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if let snapshot {
                if !snapshot.windows.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(snapshot.windows) { window in
                            WindowRow(
                                window: window,
                                settings: settings,
                                now: now,
                                dimmed: snapshot.status.state != .ok
                            )
                        }
                    }
                }
                statusLine(snapshot.status)
            } else {
                Text(isRefreshing ? "Loading…" : "No data yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            HStack(alignment: .center, spacing: 5) {
                if let logo = ProviderLogo.image(for: provider, height: 14) {
                    Image(nsImage: logo)
                        .renderingMode(.template)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Text(provider.displayName)
                    .font(.system(.body, weight: .semibold))
            }
            if let plan = visiblePlan {
                Text(plan)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if isRefreshing {
                ProgressView()
                    .controlSize(.mini)
            }
            Text(updatedText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    /// The plan name, unless the provider's name already says it ("OpenCode Go" on the Go plan).
    private var visiblePlan: String? {
        guard let plan = snapshot?.plan?.trimmingCharacters(in: .whitespaces), !plan.isEmpty else { return nil }
        let nameWords = provider.displayName.lowercased().split(separator: " ")
        let planWords = plan.lowercased().split(separator: " ")
        return nameWords.suffix(planWords.count).elementsEqual(planWords) ? nil : plan
    }

    private var updatedText: String {
        guard let fetchedAt = snapshot?.fetchedAt else { return "" }
        let relative = Format.relative(fetchedAt, now: now)
        return relative == "just now" ? "updated just now" : "updated \(relative)"
    }

    @ViewBuilder
    private func statusLine(_ status: SnapshotStatus) -> some View {
        switch status.state {
        case .ok:
            EmptyView()
        case .stale:
            StatusMessage(
                text: status.message ?? "Showing the last known values.",
                symbol: "exclamationmark.triangle.fill",
                tint: .orange
            )
        case .error:
            StatusMessage(
                text: status.message ?? "Couldn't load usage.",
                symbol: "xmark.octagon.fill",
                tint: .red
            )
        case .notConfigured:
            StatusMessage(
                text: status.message ?? "Not set up.",
                symbol: "info.circle",
                tint: .secondary
            )
        }
    }
}

/// One-line cause + fix. Backticks in core messages render as code.
private struct StatusMessage: View {
    let text: String
    let symbol: String
    let tint: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .font(.caption)
            Text(attributed)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var attributed: AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
