import JuancodeCore
import JuancodeWire
import SwiftUI

// Compatibility adapter for map scopes; Oracle conversations share the workspace destination.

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
    /// The right panel's tab strip (juancode-l4im.41).
    let tabs: AgentMapPanelTabs
    /// The map as built, its top-level groups and navigation, for the work card and scope.
    let map: AgentMap
    let groups: [MapProjects.Group]
    let nav: MapNavigation
    /// The map's own question drafts, so answering here or on the pebble resolves both.
    @Binding var questions: AgentMapQuestionStore
    let openTerminal: (String) -> Void

    /// Fable v3 warm work states, kept apart from the Assistant's purple chrome.
    static let working = AgentMapStyle.color(.working)
    static let needsYou = AgentMapStyle.color(.needsYou)

    var body: some View {
        VStack(spacing: 0) {
            tabs
            WorkspaceOracleView(openSession: openTerminal, mapHooks: hooks, showsInbox: false)
        }
    }

    /// Working (#E8C254) and Needs you (#F0965E) counts; nothing when both are zero.
    @ViewBuilder static func dots(working: Int, needsYou: Int) -> some View {
        HStack(spacing: 5) {
            if working > 0 { dot(working, Self.working, "working") }
            if needsYou > 0 { dot(needsYou, Self.needsYou, "need you") }
        }
    }

    private static func dot(_ n: Int, _ color: Color, _ what: String) -> some View {
        HStack(spacing: 2) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(n)").font(.system(size: 10, weight: .semibold).monospacedDigit()).foregroundStyle(color)
        }
        .help("\(n) \(what)")
    }

    // MARK: Scope

    /// The pebbles a scope covers.
    static func sessions(in scope: MapAssistantScope, nav: MapNavigation) -> Set<String> {
        switch scope {
        case let .session(id): [id]
        case let .chain(name): Set(nav.titles.keys.filter { nav.chains[$0]?.contains(name) == true })
        case .whole: Set(nav.titles.keys)
        }
    }

    /// The scope's main repo and how many top-level chains it touches.
    static func scopeSummary(_ ids: Set<String>, groups: [MapProjects.Group]) -> (repo: String?, chains: Int) {
        let touched = groups.filter { !ids.isDisjoint(with: $0.sessions) }
        var counts: [String: Int] = [:]
        for g in touched { counts.merge(g.projectCounts, uniquingKeysWith: +) }
        let repo = counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
        return (repo, touched.filter(\.isChain).count)
    }

    /// Pebbles in `ids` with an open question to answer in place, in map order.
    static func askers(in ids: Set<String>, map: AgentMap, handoffs: [ChainHandoff],
                       prose: [String: AppModel.ProseQuestion]) -> [MapSession] {
        map.sessions.filter { s in
            ids.contains(s.id) && !AgentMapQuestion.resolve(for: s, handoffs: handoffs, proseQuestions: prose).isEmpty
        }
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
