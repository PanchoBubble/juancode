import JuancodeCore
import SwiftUI

// The Assistant on the Agents at work map (juancode-l4im.11). Design: designs/pebbles-v2-fable.fig,
// frame 'Assistant open'. It is the existing assistant chat (`AssistantChatView`) in the map's
// right panel, with the session panel's drag handle and snap widths. Each message carries the
// scope picked here, which follows the map selection; session names in answers are chips that
// select their pebble.

enum MapAssistantScope: Hashable {
    case session(String), chain(String), whole
}

/// What the map hands the chat: the scope line sent ahead of each message and the sessions
/// whose names in an answer become chips.
struct AssistantMapHooks {
    let scopeNote: String
    let sessions: [(id: String, title: String)]
    let select: (String) -> Void
}

struct AgentMapAssistantPanel: View {
    let chips: [(scope: MapAssistantScope, title: String)]
    @Binding var scope: MapAssistantScope
    let hooks: AssistantMapHooks
    let close: () -> Void
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Assistant").font(.system(size: 12, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                    .padding(.horizontal, 11).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.1)))
                Spacer()
                Text("esc").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)) }
                    .buttonStyle(.plain).foregroundStyle(AgentMapStyle.labelDim).clickCursor().help("Close the Assistant (Esc)")
            }
            .padding(16)
            VStack(alignment: .trailing, spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text("Scope").font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                        ForEach(chips, id: \.scope) { chip($0.title, $0.scope) }
                    }
                }
                Text("scope follows your selection").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
            }
            .padding(.horizontal, 16).padding(.bottom, 10)
            Rectangle().fill(AgentMapStyle.groundEdge).frame(height: 1)
            if let id = oracle.oracleSessionId {
                AssistantChatView(sessionId: id, map: hooks)
            } else {
                VStack(spacing: 10) {
                    Text("No assistant chat yet.").font(.system(size: 13)).foregroundStyle(AgentMapStyle.labelDim)
                    Button("Start a chat") { oracle.newAssistantChat(open: false) }.controlSize(.small).clickCursor()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Text("drag the left edge to resize · esc back to map")
                .font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim).padding(.horizontal, 16).padding(.bottom, 10)
        }
        .background(AgentMapStyle.canvas)
        .overlay(alignment: .leading) { Rectangle().fill(AgentMapStyle.groundEdge).frame(width: 1) }
        // Point the chat at the last one used, without leaving the map (opening a chat selects its session).
        .onAppear { if oracle.oracleSessionId == nil { oracle.oracleSessionId = oracle.oracleSessions.first?.id } }
    }

    private func chip(_ title: String, _ s: MapAssistantScope) -> some View {
        let on = s == scope
        return Button { scope = s } label: {
            Text(title).font(.system(size: 11, weight: on ? .semibold : .regular)).lineLimit(1)
                .foregroundStyle(on ? AgentMapStyle.label : AgentMapStyle.labelDim)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(on ? Color.white.opacity(0.14) : .clear))
                .overlay(Capsule().strokeBorder(Color.white.opacity(on ? 0.2 : 0.1)))
        }
        .buttonStyle(.plain).clickCursor()
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// The selection's scopes, narrowest first: its innermost chain is the default, then
    /// the outer chains, the session alone, and the whole map.
    static func chips(selected: String?, nav: MapNavigation) -> [(scope: MapAssistantScope, title: String)] {
        let chains = selected.flatMap { nav.chains[$0] } ?? []
        var out = chains.reversed().map { name in
            (MapAssistantScope.chain(name), "\(name) · \(nav.chains.values.filter { $0.contains(name) }.count)")
        }
        if let s = selected, let title = nav.titles[s] { out.append((.session(s), title)) }
        out.append((.whole, "Whole map · \(nav.titles.count)"))
        return out
    }

    /// The line sent ahead of each message, so the assistant answers about this part of the map.
    static func note(_ scope: MapAssistantScope, nav: MapNavigation) -> String {
        func name(_ id: String) -> String { "\(nav.titles[id] ?? "untitled") (\(id.prefix(8)))" }
        switch scope {
        case let .session(id):
            return "\(AssistantChatView.mapScopePrefix) the session \(name(id))]"
        case let .chain(chain):
            let ids = nav.titles.keys.filter { nav.chains[$0]?.contains(chain) == true }.sorted()
            // shortcut: lists at most 30 members; the assistant can look the rest up by chain name.
            let more = ids.count > 30 ? ", and \(ids.count - 30) more" : ""
            return "\(AssistantChatView.mapScopePrefix) the chain “\(chain)”, \(ids.count) sessions: \(ids.prefix(30).map(name).joined(separator: ", "))\(more)]"
        case .whole:
            return "\(AssistantChatView.mapScopePrefix) the whole Agents at work map, \(nav.titles.count) sessions]"
        }
    }
}
