import JuancodeCore
import JuancodeWire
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
    /// The panel's sub-tabs (juancode-tsoj.8): the chat, the work it started, the brief, the owner's tasks.
    enum Tab: Hashable { case chat, work, brief, tasks }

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
    @Environment(OracleModel.self) private var oracle
    @Environment(AppModel.self) private var model
    @State private var tab = Tab.chat

    /// Fable v3 warm work states, kept apart from the Assistant's purple chrome.
    static let working = AgentMapStyle.color(.working)
    static let needsYou = AgentMapStyle.color(.needsYou)

    var body: some View {
        let chat = oracle.oracleSessionId
        let work = chat.map { AssistantWorkRollup.build(chat: $0, map: map, groups: groups) } ?? AssistantWorkRollup()
        let scoped = Self.sessions(in: scope, nav: nav).union(work.rows.flatMap { $0.sessions.map(\.id) })
        let askers = Self.askers(in: scoped, map: map, handoffs: model.assistantQuestions, prose: model.proseQuestions)
        VStack(alignment: .leading, spacing: 0) {
            tabs
            header(work)
            Rectangle().fill(AgentMapStyle.groundEdge).frame(height: 1)
            switch tab {
            case .chat:
                scopeStrip
                if !work.isEmpty || !askers.isEmpty {
                    ContainedScroll(maxHeight: 260) {
                        VStack(alignment: .leading, spacing: 8) {
                            if let chat, !work.isEmpty { workCard(work, chat: chat, compact: true) }
                            questionCards(askers)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                quickChips(work)
                if let chat {
                    AssistantChatView(sessionId: chat, map: hooks)
                } else {
                    VStack(spacing: 10) {
                        Text("No assistant chat yet.").font(.system(size: 13)).foregroundStyle(AgentMapStyle.labelDim)
                        Button("Start a chat") { oracle.newAssistantChat(open: false) }.controlSize(.small).clickCursor()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .work:
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let chat, !work.isEmpty {
                            workCard(work, chat: chat, compact: false)
                        } else {
                            Text("This chat has not started any work yet.")
                                .font(.system(size: 12)).foregroundStyle(AgentMapStyle.labelDim)
                        }
                        questionCards(askers)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            case .brief:
                BriefChatView(assistant: oracle.assistant)
            case .tasks:
                ScrollView {
                    BriefTaskList(assistant: oracle.assistant) { item in
                        oracle.handedDraft = BriefTaskList.agentPrompt(item)
                        tab = .chat
                    }
                    .padding(12)
                }
            }
            Text("drag the left edge to resize · esc back to map")
                .font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim).padding(.horizontal, 16).padding(.vertical, 8)
        }
        .background(AgentMapStyle.canvas)
        .overlay(alignment: .leading) { Rectangle().fill(AgentMapStyle.groundEdge).frame(width: 1) }
        // Point the chat at the last one used, without leaving the map (opening a chat selects its session).
        .onAppear { if oracle.oracleSessionId == nil { oracle.oracleSessionId = oracle.oracleSessions.first?.id } }
        // A chat picked here or in the sidebar opens on its conversation.
        .onChange(of: oracle.oracleSessionId) { _, _ in tab = .chat }
    }

    // MARK: Header

    private func header(_ work: AssistantWorkRollup) -> some View {
        let chats = oracle.orderedChats
        let current = chats.first { $0.id == oracle.oracleSessionId }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(chats, id: \.id) { c in
                        Button(c.title.isEmpty ? "New chat" : c.title) { oracle.openAssistantChat(c.id) }
                    }
                } label: {
                    Text(current.map { $0.title.isEmpty ? "New chat" : $0.title } ?? "Assistant")
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Switch assistant chat")
                Spacer(minLength: 4)
                Button { oracle.newAssistantChat(open: false) } label: {
                    Text("+ Chat").font(.system(size: 11, weight: .medium)).foregroundStyle(AgentMapStyle.label)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Color.purple.opacity(0.28)))
                }
                .buttonStyle(.plain).clickCursor()
                .help("Start a new assistant chat")
            }
            HStack(spacing: 4) {
                subTab("Chat", .chat)
                subTab(work.isEmpty ? "Work" : "Work \(work.rows.count)", .work)
                subTab("Daily brief", .brief)
                subTab("My tasks", .tasks)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func subTab(_ title: String, _ t: Tab) -> some View {
        let on = t == tab
        return Button { tab = t } label: {
            Text(title).font(.system(size: 11, weight: on ? .semibold : .regular)).lineLimit(1)
                .foregroundStyle(on ? AgentMapStyle.label : AgentMapStyle.labelDim)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(on ? Color.white.opacity(0.12) : .clear))
        }
        .buttonStyle(.plain).clickCursor()
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var scopeStrip: some View {
        let summary = Self.scopeSummary(Self.sessions(in: scope, nav: nav), groups: groups)
        return VStack(alignment: .leading, spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Text("Scope").font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                    ForEach(chips, id: \.scope) { chip($0.title, $0.scope) }
                }
            }
            HStack(spacing: 5) {
                if let repo = summary.repo {
                    Circle().fill(AgentMapStyle.project(repo)).frame(width: 6, height: 6)
                    Text(MapProjects.name(repo)).foregroundStyle(AgentMapStyle.label.opacity(0.8))
                    Text("·")
                }
                Text("\(summary.chains) chain\(summary.chains == 1 ? "" : "s") in scope")
                Spacer(minLength: 4)
                Text("scope follows your selection")
            }
            .font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    // MARK: Work from this chat

    private func workCard(_ work: AssistantWorkRollup, chat: String, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Work from this chat").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                Text("\(work.rows.count)").font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(AgentMapStyle.labelDim)
                Self.dots(working: work.working, needsYou: work.needsYou)
                Spacer(minLength: 4)
                Button("Trace all ↗") { model.agentMapFocusScope = .origin(chat) }
                    .buttonStyle(.plain).font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(AgentMapStyle.label).clickCursor()
                    .help("Spotlight everything this chat started on the map")
                addTaskMenu(work, label: "+ Add task")
            }
            if !compact, !work.repos.isEmpty {
                Text(work.subline).font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
            }
            ForEach(work.rows) { row in workRow(row) }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.08)))
    }

    private func workRow(_ row: AssistantWorkRollup.Row) -> some View {
        HStack(spacing: 6) {
            Canvas { ctx, sz in
                for (i, s) in row.sessions.prefix(4).enumerated() {
                    PebbleArt.draw(&ctx, status: s.status, provider: s.provider,
                                   at: CGPoint(x: 6 + Double(i) * 11, y: sz.height / 2), diameter: 10)
                }
            }
            .frame(width: 46, height: 14)
            Button { focus(row) } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.title).font(.system(size: 11.5)).foregroundStyle(AgentMapStyle.label).lineLimit(1)
                    Text(([row.projects.first.map(MapProjects.name)].compactMap { $0 }
                          + ["\(row.sessions.count) session\(row.sessions.count == 1 ? "" : "s")"]).joined(separator: " · "))
                        .font(.system(size: 9.5)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).clickCursor()
            .help(row.chain == nil ? "Select it on the map" : "Focus this chain on the map")
            Self.dots(working: row.working, needsYou: row.needsYou)
            Button { locate(row) } label: {
                Image(systemName: "scope").font(.system(size: 10, weight: .semibold)).foregroundStyle(AgentMapStyle.labelDim)
            }
            .buttonStyle(.plain).clickCursor()
            .help("Locate on the map")
            .accessibilityLabel("Locate \(row.title)")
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

    private func focus(_ row: AssistantWorkRollup.Row) {
        if let slug = row.chain { model.agentMapSidebarRequest = .chain(slug) } else { locate(row) }
    }

    /// Selects the row's first pebble that needs the owner, else its first one.
    private func locate(_ row: AssistantWorkRollup.Row) {
        guard let s = row.sessions.first(where: { $0.status.state == .needsYou }) ?? row.sessions.first else { return }
        hooks.select(s.id)
    }

    @ViewBuilder private func addTaskMenu(_ work: AssistantWorkRollup, label: String) -> some View {
        let chains = work.rows.compactMap { r in r.chain.map { ($0, r.title) } }
        if chains.count == 1, let only = chains.first {
            Button(label) { model.openMapComposer(.addTask(chain: only.0, selected: nil)) }
                .buttonStyle(.plain).font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(AgentMapStyle.label).clickCursor()
                .help("Add a task to \(only.1)")
        } else {
            Menu(label) {
                ForEach(chains, id: \.0) { c in
                    Button(c.1) { model.openMapComposer(.addTask(chain: c.0, selected: nil)) }
                }
                if chains.isEmpty {
                    Button("New work in \(work.repos.first.map(MapProjects.name) ?? "a project")…") {
                        model.openMapComposer(.new(project: model.composerProject(preferring: [work.repos.first])))
                    }
                }
            }
            .menuStyle(.borderlessButton).fixedSize().font(.system(size: 10.5, weight: .medium))
        }
    }

    // MARK: Needs you, inline

    @ViewBuilder private func questionCards(_ askers: [MapSession]) -> some View {
        // shortcut: shows the first three askers; the rest wait on the map and the Needs you list.
        ForEach(askers.prefix(3)) { s in
            AgentMapQuestionCard(session: s, chain: nav.chains[s.id]?.last, maxWidth: 360, maxHeight: 320,
                                 store: $questions, openTerminal: { openTerminal(s.id) })
                .id(s.id)
        }
        if askers.count > 3 {
            Button("\(askers.count - 3) more need you") { hooks.select(askers[3].id) }
                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Self.needsYou).clickCursor()
        }
    }

    // MARK: Quick actions

    private func quickChips(_ work: AssistantWorkRollup) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                pill("What needs me?") {
                    oracle.handedDraft = "What needs me right now? List the open questions and blocked work in this scope."
                }
                pill("Brief me") {
                    oracle.handedDraft = "Brief me on this scope: what finished, what is running, and what is stuck."
                }
                addTaskMenu(work, label: "+ Add task to a chain…")
                    .padding(.horizontal, 9).padding(.vertical, 3)
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14)))
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 6)
    }

    /// A prompt chip: it fills the composer and waits for Send, like the empty chat's starters.
    private func pill(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 10.5)).foregroundStyle(AgentMapStyle.label)
                .padding(.horizontal, 9).padding(.vertical, 3)
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14)))
        }
        .buttonStyle(.plain).clickCursor()
        .help("Puts the prompt in the message box; nothing is sent until you send it")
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
