import JuancodeCore
import SwiftUI

/// The source session's handoff card: in progress, refused, unknown, or the link to
/// the successor, which stays for as long as the handoff is on record.
struct HandoffStatusCard: View {
    @Environment(AppModel.self) private var model
    let meta: SessionMeta
    @State private var dismissed = false

    var body: some View {
        if !dismissed, let content {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(content.heading).font(.system(size: 10, weight: .semibold)).foregroundStyle(content.tint)
                    Spacer()
                    if content.dismissable {
                        Button { dismiss() } label: { Image(systemName: "xmark") }
                            .buttonStyle(.borderless).font(.system(size: 10))
                            .accessibilityLabel("Dismiss").clickCursor()
                    }
                }
                Text(content.title).font(.system(size: 12, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                if let detail = content.detail {
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                actions
            }
            .padding(10)
            .frame(width: 360, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(.regularMaterial))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(content.tint.opacity(0.4)))
            .padding(10)
        }
    }

    private struct Content {
        var heading: String
        var title: String
        var detail: String?
        var tint: Color
        var dismissable = true
    }

    private var agent: String { Providers.spec(for: meta.provider).label }

    private var content: Content? {
        switch model.handoffOutcomes[meta.id] {
        case .pending:
            return Content(heading: "HANDOFF IN PROGRESS",
                           title: "Waiting for \(agent) to write a note. You can switch sessions.",
                           detail: "Same checkout · The original sleeps after the new session starts.",
                           tint: .accentColor, dismissable: false)
        case .refused(let why):
            return Content(heading: "HANDOFF REFUSED", title: why,
                           detail: "Nothing was started; this session is as it was.", tint: .red)
        case .unknown(let why):
            return Content(heading: "HANDOFF OUTCOME UNKNOWN", title: why, tint: .orange)
        case .succeeded(let successor, let warnings):
            return succeeded(successor, warnings: warnings)
        case nil:
            return model.handoffSuccessor(of: meta.id).map { succeeded($0, warnings: []) }
        }
    }

    private func succeeded(_ successor: String, warnings: [String]) -> Content {
        let title = model.sessions.first { $0.id == successor }?.title ?? "a new session"
        let original = model.isLive(meta.id) ? "Original still running" : "Original asleep"
        var detail = "\(original) · Same checkout"
        if !warnings.isEmpty { detail += "\nBut " + warnings.joined(separator: "; ") + "." }
        return Content(heading: "HANDED OFF", title: "Continued in \(title)", detail: detail,
                       tint: warnings.isEmpty && !model.isLive(meta.id) ? .green : .orange)
    }

    @ViewBuilder private var actions: some View {
        switch model.handoffOutcomes[meta.id] {
        case .unknown:
            Button("Check again") { model.reconcileHandoff(meta.id) }
                .help("Look for a successor the sidecar recorded; if there is none you can hand off again")
                .clickCursor()
        case .pending, .refused:
            EmptyView()
        default:
            if let successor = model.handoffSuccessor(of: meta.id) {
                Button("Open new session ›") {
                    model.openOnAgentMap(successor)
                }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .clickCursor()
            }
        }
    }

    private func dismiss() {
        // A refusal or unknown outcome is cleared; the successor link only hides here.
        switch model.handoffOutcomes[meta.id] {
        case .refused, .unknown: model.handoffOutcomes[meta.id] = nil
        default: dismissed = true
        }
    }
}

/// The design chat's "Hand off" menu (designs/designs-panel-split.fig, 'Designs / Hand off'):
/// the successor's provider and model, from the app's own lists.
struct HandoffPicker: View {
    let current: ProviderId
    let providers: [ProviderId]
    let cancel: () -> Void
    let handOff: (HandoffChoice) -> Void
    @State private var choice: HandoffChoice

    init(current: ProviderId, providers: [ProviderId], cancel: @escaping () -> Void,
         handOff: @escaping (HandoffChoice) -> Void) {
        self.current = current
        self.providers = providers
        self.cancel = cancel
        self.handOff = handOff
        _choice = State(initialValue: HandoffChoice(provider: current))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Hand off").font(.system(size: 12, weight: .semibold))
                Spacer()
                Button(action: cancel) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).font(.system(size: 10)).accessibilityLabel("Close").clickCursor()
            }
            caption("Provider")
            chips(providers.map { ($0, Providers.spec(for: $0).label) }, picked: choice.provider) {
                if $0 != choice.provider { choice = HandoffChoice(provider: $0) }
            }
            caption("Model")
            chips([(String?.none, choice.provider == current ? "Same model" : "CLI default")]
                  + AgentModelPicker.models(for: choice.provider).map { (Optional($0), $0) },
                  picked: choice.model) { choice.model = $0 }
            Text("The new session takes over this chat and receives your next message.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer()
                WorkspaceButton(role: .quiet, action: cancel) { Text("Cancel") }
                Button("Hand off") { handOff(choice) }.buttonStyle(WorkspaceButtonStyle(role: .primary))
            }
        }
        .padding(12)
        .frame(width: 300)
        .foregroundStyle(WorkspaceTheme.text)
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
    }

    private func chips<Value: Hashable>(_ options: [(Value, String)], picked: Value,
                                        pick: @escaping (Value) -> Void) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(options, id: \.0) { value, label in
                WorkspaceButton(role: value == picked ? .selected : .quiet, action: { pick(value) }) {
                    Text(label).lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity)
                }
                .accessibilityAddTraits(value == picked ? .isSelected : [])
            }
        }
    }
}
