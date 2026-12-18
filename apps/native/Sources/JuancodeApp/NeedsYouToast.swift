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
/// A toast whose session has an open `chain_ask` also carries its options as buttons.
struct NeedsYouToastStack: View {
    let toasts: NeedsYouToasts
    let open: (String) -> Void
    /// The open `chain_ask` a toast's session is waiting on, if any.
    let question: (String) -> ChainHandoff?
    let answer: (ChainHandoff, String) async throws -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(toasts.items) { toast in
                NeedsYouToastCard(toasts: toasts, toast: toast, question: question(toast.id), open: open, answer: answer)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(16)
        .animation(.snappy, value: toasts.items)
    }
}

private struct NeedsYouToastCard: View {
    let toasts: NeedsYouToasts
    let toast: NeedsYouToasts.Toast
    let question: ChainHandoff?
    let open: (String) -> Void
    let answer: (ChainHandoff, String) async throws -> Void

    @State private var sending = false
    @State private var error: String?

    var body: some View {
        let item = question.map(QuestionItem.init)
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
            if let question, let item, !item.options.isEmpty {
                VStack(spacing: 4) {
                    ForEach(item.options.indices, id: \.self) { i in
                        Button { send(question, item.options[i]) } label: {
                            HStack(spacing: 5) {
                                Text(item.options[i]).lineLimit(2).multilineTextAlignment(.leading)
                                if i == item.recommended { Text("RECOMMENDED").font(.system(size: 8.5, weight: .bold)).foregroundStyle(.orange) }
                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityLabel("Answer: \(item.options[i])")
                    }
                }
                .disabled(sending)
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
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

    /// Same path as the map card: the daemon closes the question once, however many surfaces answer.
    private func send(_ question: ChainHandoff, _ option: String) {
        sending = true
        error = nil
        Task {
            do {
                try await answer(question, option)
                toasts.dismiss(toast.id)
            } catch {
                self.error = error.localizedDescription
                sending = false
            }
        }
    }
}
