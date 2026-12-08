import SwiftUI

// One empty state of the right panel (state F, docs/design/right-panel/): a rounded
// card with an icon, a title, a line of copy and the next step as buttons. Shared by
// the Chains, PRs and Tickets tabs (juancode-gxoe.13).

struct EmptyPanelState<Actions: View>: View {
    let icon: String
    let title: String
    let text: String
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 15)).foregroundStyle(.secondary)
            Text(title).font(.system(size: 12, weight: .semibold))
            Text(text).font(.system(size: 10.5)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) { actions }
                .buttonStyle(.bordered).controlSize(.small).font(.system(size: 11))
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12).padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08)))
        .padding(.horizontal, 10).padding(.vertical, 6)
    }
}

/// The card's link-style action ("Show all 3", "Use Linear"): tinted text, no border.
struct EmptyPanelLink: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { Text(title).font(.system(size: 11)).foregroundStyle(.tint) }
            .buttonStyle(.plain).clickCursor()
    }
}
