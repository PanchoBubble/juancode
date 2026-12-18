import JuancodeCore
import SwiftUI

/// In-app toasts for Needs-you questions raised while the app is frontmost
/// (juancode-jx9m.6). Fed by `AgentNotifier.post`, so they share the banners' source.
@MainActor @Observable final class NeedsYouToasts {
    struct Toast: Identifiable, Equatable {
        /// The notifier's session id (or router/approval id), so Open reuses `onSelect`.
        let id: String
        var title: String
        var subtitle: String
        var body: String
    }

    static let limit = 3
    private(set) var items: [Toast] = []
    /// Toasts under the pointer stay up past their timeout.
    var hovered: Set<String> = []
    @ObservationIgnored var lifetime: Duration = .seconds(8)
    @ObservationIgnored private var shown: [String: UUID] = [:]

    /// Newest last; a session asking again replaces its toast and restarts its timer.
    func show(_ toast: Toast) {
        items.removeAll { $0.id == toast.id }
        items.append(toast)
        if items.count > Self.limit { items.removeFirst(items.count - Self.limit) }
        let token = UUID()
        shown[toast.id] = token
        Task { [weak self] in
            while true {
                await Nap.duration(self?.lifetime ?? .zero)
                guard let self, shown[toast.id] == token else { return }
                if !hovered.contains(toast.id) { dismiss(toast.id); return }
            }
        }
    }

    func dismiss(_ id: String) {
        items.removeAll { $0.id == id }
        shown[id] = nil
        hovered.remove(id)
    }
}

/// Bottom-right stack over the window; Open lands on the item, Dismiss drops the toast only.
struct NeedsYouToastStack: View {
    let toasts: NeedsYouToasts
    let open: (String) -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(toasts.items) { toast in
                card(toast)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(16)
        .animation(.snappy, value: toasts.items)
    }

    private func card(_ toast: NeedsYouToasts.Toast) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "bell.badge.fill").foregroundStyle(.orange)
                Text(toast.title).font(.headline).lineLimit(1)
                if !toast.subtitle.isEmpty {
                    Text(toast.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            Text(toast.body).font(.callout).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Dismiss") { toasts.dismiss(toast.id) }
                Button("Open") {
                    toasts.dismiss(toast.id)
                    open(toast.id)
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(width: 320, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
        .shadow(radius: 8, y: 2)
        .onHover { inside in
            if inside { toasts.hovered.insert(toast.id) } else { toasts.hovered.remove(toast.id) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Needs you: \(toast.title)")
    }
}
