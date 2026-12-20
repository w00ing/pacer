import AppKit
import PacerCore
import SwiftUI

/// Popover content: one card per enabled provider and a footer with Refresh, Settings and Quit.
struct PopoverView: View {
    let model: AppModel
    let clock: PopoverClock
    let actions: AppActions

    /// Natural height of the provider stack, measured.
    @State private var contentHeight: CGFloat = 0
    /// Above this the stack scrolls, so the footer always stays on screen.
    private let maxContentHeight = Self.maxContentHeight()

    var body: some View {
        VStack(spacing: 0) {
            providerStack
            Divider()
            footer
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        }
        .frame(width: 336)
    }

    /// Sized to its content while that fits; scrolls when there are more windows than the screen can show.
    @ViewBuilder
    private var providerStack: some View {
        let measured = content
            .padding(12)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        if contentHeight > maxContentHeight {
            ScrollView(.vertical) {
                measured
            }
            .frame(height: maxContentHeight)
        } else {
            measured
        }
    }

    @ViewBuilder
    private var content: some View {
        let providers = model.enabledProviders
        if providers.isEmpty {
            Text("No providers are enabled. Turn some on in Settings.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(spacing: 8) {
                ForEach(providers) { id in
                    ProviderCard(
                        provider: id,
                        snapshot: model.snapshot(for: id),
                        isRefreshing: model.refreshing.contains(id),
                        settings: model.settings,
                        now: clock.now
                    )
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            // Always enabled: one slow provider must not block refreshing the others. The scheduler skips providers
            // that are already loading or not allowed to refresh yet.
            Button {
                actions.refresh()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .keyboardShortcut("r")

            Spacer()

            Button("Settings…") {
                actions.openSettings()
            }
            .keyboardShortcut(",")

            Button("Quit") {
                actions.quit()
            }
            .keyboardShortcut("q")
        }
        .buttonStyle(.borderless)
        .controlSize(.regular)
    }

    /// The screen's visible height minus room for the menu bar gap, the popover arrow and the footer.
    @MainActor
    private static func maxContentHeight() -> CGFloat {
        let visible = NSScreen.main?.visibleFrame.height ?? 800
        return max(240, visible - 140)
    }
}
