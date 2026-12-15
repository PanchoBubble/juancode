import JuancodeCore
import SwiftUI

/// The titlebar's Hand off… (juancode-npx3.5): shown for a live agent past the
/// configured handoff line. It says what will happen before anything starts; the row
/// menu's Hand Off to Fresh Session stays.
struct HandoffTitlebarButton: View {
    @Environment(AppModel.self) private var model
    let meta: SessionMeta
    @AppStorage(contextHandoffTokensKey) private var handoffTokens = ContextPressure.defaultHandoffTokens
    @State private var confirming = false

    var body: some View {
        if meta.kind == .agent, model.isLive(meta.id), !model.handoffsInFlight.contains(meta.id),
           meta.usage?.contextPressure(handoffTokens: handoffTokens) == .handoff {
            Button("Hand off…") { confirming = true }
                .controlSize(.small)
                .help("Start a fresh session with a short note from this one")
                .clickCursor()
                .confirmationDialog("Hand off “\(meta.title)” to a fresh session?",
                                    isPresented: $confirming, titleVisibility: .visible) {
                    Button("Hand Off") { model.handOffSession(meta.id) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("\(Providers.spec(for: meta.provider).label) writes a short note first, which can take "
                         + "up to 15 minutes; you can switch sessions meanwhile. The new session starts in the "
                         + "same checkout with the note, then this one goes to sleep.")
                }
        }
    }
}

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
                    if model.showingAgentMap, model.sessionOnAgentMap(successor) != nil {
                        model.agentMap(.terminal(successor))
                    } else {
                        model.savedOutputId = nil
                        model.selection = successor
                        model.showSessionTab(.agent, for: successor)
                    }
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
