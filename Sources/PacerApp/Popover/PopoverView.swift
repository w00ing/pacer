import PacerCore
import SwiftUI

/// Popover content: one card per enabled provider and a footer with Refresh, Settings and Quit.
struct PopoverView: View {
    let model: AppModel
    let clock: PopoverClock
    let actions: AppActions

    var body: some View {
        VStack(spacing: 0) {
            content
                .padding(12)
            Divider()
            footer
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        }
        .frame(width: 336)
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
            Button {
                actions.refresh()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .keyboardShortcut("r")
            .disabled(model.isRefreshingAny)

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
}
