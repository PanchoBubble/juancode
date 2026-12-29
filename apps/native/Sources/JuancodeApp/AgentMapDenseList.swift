import SwiftUI
import JuancodeClient
import JuancodeCore
import JuancodeServices
import JuancodeWire

/// Agents at work: one Active list in a fixed order, then Past work, over a strip of projects
/// (designs/list-view-split.fig, 'A · Lanes / Split open, wide list, project tint'). In a narrow
/// list Past work sits below Active instead of beside it. 'View more' swaps the lanes for the Past work page (AgentMapPastWork.swift).
struct AgentMapDenseList: View {
    let map: AgentMap
    let groups: [MapProjects.Group]
    let selected: String?
    /// The sessions open beside the list, left to right; two when split.
    var panes: [String] = []
    var openSession: (String) -> Void
    /// Opens a session beside the one already open.
    var splitSession: (String) -> Void = { _ in }
    /// A click on empty list space, as on the canvas map. The session panel stays open.
    var backgroundTap: () -> Void = {}
    /// A working session's latest tool.
    var action: (String) -> MapCurrentAction? = { _ in nil }
    static let watchedStorageKey = "agentMap.watchedCards"
    /// Below this Past work goes under Active instead of beside it.
    static let stackedWidth = 860.0
    /// Two columns of cards from this width, else one.
    static let twoColumnWidth = 560.0
    /// Every Active card's height, whatever it shows, so a question never shifts the rows below.
    static let cardHeight = 104.0

    @Environment(AppModel.self) private var model
    @AppStorage(Self.watchedStorageKey) private var watchedRaw = "[]"
    @AppStorage("agentMap.laneMoves") private var movesRaw = "[]"
    @State private var browser: DenseMapList.Card?
    @State private var replying: PendingReply?
    @State private var past: PastWorkTarget?
    @State private var drafts: [String: String] = [:]
    @State private var allProjects = false
    /// A session menu's Hand Off… / Kill… / Delete… awaiting the same confirmation the sidebar asks.
    @State private var handingOff: SessionMeta?
    @State private var killing: SessionMeta?
    @State private var deleting: SessionMeta?
    @State private var killingCard: KillCard?

    struct KillCard {
        var card: DenseMapList.Card
        var sessions: [String]
    }

    struct PendingReply: Identifiable {
        var item: QuestionItem
        var id: String { item.id }
    }

    /// The cards of one render, sorted into lanes, with what every card needs looked up once.
    private struct Lanes {
        /// Asking, working or active within 24h, in a fixed order; `needsYou` marks the ones that wait on the owner.
        var active: [DenseMapList.Card] = []
        var needsYou: Set<String> = []
        /// An active card's own project, and how many others its sessions work in.
        var projectOf: [String: (main: String?, others: Int)] = [:]
        var past: [PastWorkEntry] = []
        /// Past work cards the owner put there, still there.
        var moved: Set<String> = []
        var watched: Set<String> = []
        var origins: [String: String] = [:]
        var updated: [String: Int] = [:]
        var projects: [ProjectTile] = []
        var all: [DenseMapList.Card] = []
    }

    struct ProjectTile: Identifiable, Equatable {
        var id: String
        var needsYou = 0
        var working = 0
        var updatedAt = 0
        var open: Int { needsYou + working }
    }

    var body: some View {
        // Ticks so a card crosses 24h without anything else changing.
        TimelineView(.everyMinute) { _ in content(lanes()) }
    }

    private func content(_ lanes: Lanes) -> some View {
        GeometryReader { geometry in
            if past != nil {
                AgentMapPastWork(
                    entries: lanes.past, target: $past, drafts: $drafts, stacked: geometry.size.width < Self.stackedWidth,
                    projects: lanes.projects.map(\.id), panes: panes,
                    openSession: openSession, splitSession: splitSession,
                    continueWork: { past = nil; continueWork($0) },
                    moved: lanes.moved, moveBack: { move($0, past: false) })
            } else {
                page(lanes, size: geometry.size)
            }
        }
        .font(.system(size: 11)).foregroundStyle(AgentMapStyle.label)
        .background(AgentMapStyle.canvas)
        .sheet(item: $browser) { card in
            // Resolve again while open so status and membership follow the live map.
            AgentMapSwarmBrowser(card: lanes.all.first { $0.id == card.id } ?? settledCard(card),
                                 projects: projects, selected: selected, openSession: openSession)
        }
        .sheet(item: $replying) { pending in
            switch pending.item.source {
            case let .handoff(handoff):
                WorkspaceReplyModal(question: handoff, openSession: openSession)
            case .prose: ProseReplySheet(question: pending.item, openSession: openSession)
            }
        }
        .confirmationDialog("Hand off “\(handingOff?.title ?? "")” to a fresh session?",
                            isPresented: Binding(get: { handingOff != nil }, set: { if !$0 { handingOff = nil } }),
                            titleVisibility: .visible) {
            Button("Hand Off") { handingOff.map { model.handOffSession($0.id) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It writes a short note first, which can take up to 15 minutes. The new session "
                 + "starts in the same checkout with the note, then this one goes to sleep.")
        }
        .alert("Delete \"\(deleting?.title ?? "session")\"?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { meta in
            Button("Cancel", role: .cancel) {}
            if model.deleteBlockReason(forSession: meta) == nil {
                Button("Delete Session", role: .destructive) { model.delete(meta.id) }
            }
        } message: { meta in
            Text(model.deleteBlockReason(forSession: meta) ?? model.closeWarning(meta))
        }
        .alert("Kill “\(killing?.title ?? "agent")”?", isPresented: Binding(
            get: { killing != nil }, set: { if !$0 { killing = nil } }
        ), presenting: killing) { meta in
            Button("Cancel", role: .cancel) {}
            Button("Kill Agent", role: .destructive) { model.killSession(meta.id) }
        } message: { _ in
            Text("Stops the running agent. Session history and the worktree are kept.")
        }
        .alert("Kill and move “\(killingCard?.card.title ?? "")” to Past work?", isPresented: Binding(
            get: { killingCard != nil }, set: { if !$0 { killingCard = nil } }
        ), presenting: killingCard) { target in
            Button("Cancel", role: .cancel) {}
            Button("Kill and Move", role: .destructive) {
                move(target.card, past: true)
                target.sessions.forEach(model.killSession)
            }
        } message: { target in
            Text("Stops \(target.sessions.count) running agent\(target.sessions.count == 1 ? "" : "s"). "
                 + "Session history and worktrees are kept.")
        }
    }

    // MARK: Data

    private func lanes() -> Lanes {
        let sessions = model.resultSessions
        let control = OraclePaths.controlDir
        let roots = Dictionary(sessions.map { ($0.id, model.repoRoot(forSession: $0)) }, uniquingKeysWith: { a, _ in a })
        let layout = Self.settled(DenseMapList.layout(
            map: map,
            unfilteredMap: model.agentMap,
            sessions: sessions,
            chains: model.chains,
            activities: model.activities,
            project: model.agentMapProject,
            selected: selected,
            watched: DenseMapList.decodeWatched(watchedRaw),
            olderLimit: .max,
            controlDir: control,
            projectOf: { roots[$0.id] ?? $0.cwd },
            recency: model.restingRecency
        ), statuses: ChainStatus.all(in: model.agentMap))
        var out = Lanes()
        out.watched = Set(layout.watched.map(\.id))
        out.all = layout.watched + layout.live + layout.older
        let metas = model.resultSessionsById
        for card in out.all {
            let at = card.sessions.flatMap { [$0.id] + $0.predecessors }.compactMap { metas[$0]?.activityAt }.max()
            out.updated[card.id] = at ?? card.updatedAt
        }
        out.origins = Self.origins(out.all, groups: groups, projects: roots.filter { !MapProjects.isControlPath($0.value, controlDir: control) })
        // Saved results come newest first.
        let replies = Dictionary(model.savedResults.map { ($0.sessionId, $0) }, uniquingKeysWith: { a, _ in a })
        let prs = Dictionary(model.trackedList.map { ($0.sessionId, $0) }, uniquingKeysWith: { a, _ in a })
        let moves = LaneMove.decode(movesRaw)
        var movedSessions: Set<String> = []
        for card in out.all {
            let question = Self.latestQuestion(card, handoffs: model.assistantQuestions, prose: model.proseQuestions)
            let move = LaneMove.of(card, in: moves, chains: model.chains)
            let lane = WorkLane.of(
                card, needsYou: question != nil || Self.status(card)?.needsAttention == true,
                lastActivity: out.updated[card.id] ?? 0, now: nowMs(), move: move,
                // A question re-read at launch is stamped then, not when it was asked.
                askedAt: Self.latestQuestion(card, handoffs: model.assistantQuestions,
                                             prose: model.proseQuestions.filter { !$0.value.restored })?.askedAt,
                recorded: { s in
                    ([s.id] + s.predecessors).compactMap { metas[$0] }.map { $0.lastActivityAt ?? $0.createdAt }.max() ?? 0
                })
            if lane == .past, move?.past == true {
                out.moved.insert(card.id)
                movedSessions.formUnion(card.sessions.map(\.id))
            }
            switch lane {
            case .needsYou:
                out.active.append(card)
                out.needsYou.insert(card.id)
            case .active: out.active.append(card)
            case .past:
                out.past.append(PastWorkEntry(
                    card: card, facts: WorkFacts(card, metas: metas), origin: out.origins[card.id] ?? "",
                    project: card.sessions.lazy.compactMap { roots[$0.id] }.first { !MapProjects.isControlPath($0, controlDir: control) },
                    updatedAt: out.updated[card.id] ?? 0, replies: replies, prs: prs, status: Self.status(card)))
            }
        }
        out.active = DenseMapList.activeOrder(out.active, watched: out.watched) { card in
            (card.sessions.flatMap { [$0.id] + $0.predecessors }.compactMap { metas[$0]?.createdAt }
                + [card.chain.flatMap { model.chains[$0]?.createdAt }].compactMap { $0 }).min() ?? .max
        }
        for card in out.active {
            let own = card.sessions.compactMap { roots[$0.id] }.filter { !MapProjects.isControlPath($0, controlDir: control) }
            let lead = card.sessions.first?.id ?? ""
            let main = groups.first { $0.sessions.contains(lead) }?.project ?? own.first
            out.projectOf[card.id] = (main, Set(own).filter { $0 != main }.count)
        }
        out.past.sort { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }

        var tiles: [String: ProjectTile] = [:]
        for meta in sessions where meta.kind == .agent && !meta.archived {
            guard let root = roots[meta.id], !MapProjects.isControlPath(root, controlDir: control),
                  !model.isProjectHidden(root) else { continue }
            var tile = tiles[root] ?? ProjectTile(id: root)
            tile.updatedAt = max(tile.updatedAt, meta.updatedAt)
            tiles[root] = tile
        }
        for session in model.agentMap.sessions where !movedSessions.contains(session.id) {
            guard let root = roots[session.id], tiles[root] != nil else { continue }
            if session.status.state == .needsYou { tiles[root]!.needsYou += 1 }
            if DenseMapList.isWorking(session) { tiles[root]!.working += 1 }
        }
        out.projects = tiles.values.sorted {
            ($0.open > 0 ? 1 : 0, $0.updatedAt, $0.id) > ($1.open > 0 ? 1 : 0, $1.updatedAt, $1.id)
        }
        return out
    }

    // MARK: Lanes page

    private func page(_ lanes: Lanes, size: CGSize) -> some View {
        let stacked = size.width < Self.stackedWidth
        // Three at least, more when the window is tall; watched and open ones always show.
        let room = max(3, Int((size.height - 300) / 128))
        let pinned = lanes.past.filter { lanes.watched.contains($0.id) || isOpen($0.card) }
        let recent = lanes.past.filter { entry in !pinned.contains { $0.id == entry.id } }
        let pastShown = stacked ? [] : pinned + recent.prefix(max(0, room - pinned.count))
        let shown = lanes.active + pastShown.map(\.card)
        let columns = size.width - 28 >= Self.twoColumnWidth ? 2 : 1
        // What the cards leave free, three rows at least.
        let cardRows = (lanes.active.count + columns - 1) / columns
        let pastRows = min(6, max(3, Int((size.height - 150 - Double(cardRows) * (Self.cardHeight + 8)) / 50)))
        // The pinned Past work section, so the empty space above it still takes clicks.
        let pastHeight = lanes.past.isEmpty ? 0 : 56 + 50 * Double(min(pastRows, (lanes.past.count + columns - 1) / columns))
        return VStack(spacing: 0) {
            ScrollViewReader { scroller in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        projectFilter(lanes, stacked: stacked)
                        if stacked {
                            activeList(lanes, columns: columns)
                        } else {
                            HStack(alignment: .top, spacing: 14) {
                                activeList(lanes, columns: (size.width - 54) * 2 / 3 >= Self.twoColumnWidth ? 2 : 1)
                                    .frame(width: (size.width - 54) * 2 / 3)
                                pastLane(pastShown, lanes: lanes)
                            }
                            Spacer(minLength: 8)
                            projectStrip(lanes.projects, width: size.width - 40)
                        }
                    }
                    .padding(stacked ? 14 : 20)
                    // Animate only structural changes, not live activity ticks.
                    .animation(.snappy, value: shown.map(\.id))
                    .frame(maxWidth: .infinity, minHeight: size.height - (stacked ? pastHeight : 0), alignment: .topLeading)
                    // Behind the cards, so they keep their own clicks.
                    .background { tapCatcher }
                }
                .background { tapCatcher }
                // A reveal (Feedback's new session, Needs you, a sidebar pick) lands on its card,
                // also when the card only appears after the request.
                .onChange(of: shown.first { $0.contains(sessionId: selected) }?.id, initial: true) { _, id in
                    if let id { withAnimation(.snappy) { scroller.scrollTo(id) } }
                }
                .onChange(of: Self.focusedCard(model.agentMapFocusScope, cards: shown, groups: groups)) { _, id in
                    if let id { withAnimation(.snappy) { scroller.scrollTo(id, anchor: .top) } }
                }
            }
            if stacked, !lanes.past.isEmpty {
                VStack(spacing: 8) {
                    HStack {
                        laneHeader("Past work", count: lanes.past.count, color: AgentMapStyle.color(.done))
                        Spacer()
                        Button("View all ›") { past = PastWorkTarget() }
                            .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.accent).clickCursor()
                            .mapHintTarget("past-work") { past = PastWorkTarget() }
                    }
                    let watched = lanes.past.filter { lanes.watched.contains($0.id) }
                    let rest = lanes.past.filter { !lanes.watched.contains($0.id) }
                    LazyVGrid(columns: Self.grid(columns), spacing: 8) {
                        ForEach((watched + rest).prefix(pastRows * columns)) { pastRow($0, watched: lanes.watched.contains($0.id), moved: lanes.moved.contains($0.id)) }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .overlay(alignment: .top) { Rectangle().fill(AgentMapStyle.groundEdge).frame(height: 1) }
            }
        }
    }

    private var tapCatcher: some View {
        Button(action: backgroundTap) { Color.clear.contentShape(Rectangle()) }
            .buttonStyle(.plain).focusable(false).accessibilityHidden(true)
    }

    private func laneHeader(_ title: String, count: Int, color: Color) -> some View {
        HStack(spacing: 7) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(title).font(.system(size: 13, weight: .semibold))
            Text("\(count)").font(.system(size: 13).monospacedDigit()).foregroundStyle(AgentMapStyle.labelDim)
        }
        .padding(.bottom, 4).accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }

    private func emptyLane(_ text: String) -> some View {
        Text(text).foregroundStyle(AgentMapStyle.labelDim).padding(.vertical, 8)
    }

    private static func grid(_ columns: Int) -> [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 8), count: columns)
    }

    private func activeList(_ lanes: Lanes, columns: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Text("Active").font(.system(size: 13, weight: .semibold))
                Text("\(lanes.active.count)").font(.system(size: 13).monospacedDigit()).foregroundStyle(AgentMapStyle.labelDim)
                if !lanes.needsYou.isEmpty {
                    Text("· \(lanes.needsYou.count) need\(lanes.needsYou.count == 1 ? "s" : "") you").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AgentMapStyle.color(.needsYou))
                }
                Spacer(minLength: 4)
                Text("Oldest first").foregroundStyle(AgentMapStyle.labelDim)
            }
            .lineLimit(1).padding(.bottom, 4).accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: Self.grid(columns), spacing: 8) {
                ForEach(lanes.active) { activeCard($0, lanes: lanes).id($0.id) }
            }
            if lanes.active.isEmpty { emptyLane("Nothing is active") }
        }.frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func pastLane(_ entries: [PastWorkEntry], lanes: Lanes) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            laneHeader("Past work", count: lanes.past.count, color: AgentMapStyle.color(.done))
            ForEach(entries) { pastCard($0, lanes: lanes).id($0.id) }
            if entries.isEmpty { emptyLane("No finished work yet") }
            if !lanes.past.isEmpty { viewMore(lanes.past.count) }
        }.frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func viewMore(_ count: Int) -> some View {
        Button { past = PastWorkTarget() } label: {
            HStack(spacing: 8) {
                Text("View more past work").font(.system(size: 12, weight: .semibold)).foregroundStyle(WorkspaceTheme.accent)
                Text("\(count) item\(count == 1 ? "" : "s")").foregroundStyle(AgentMapStyle.labelDim)
                Spacer(minLength: 4)
                Text("Search, continue or add to any of it")
                    .foregroundStyle(AgentMapStyle.labelDim)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(WorkspaceTheme.accent)
            }
            .lineLimit(1).padding(.horizontal, 12).frame(height: 36)
            .background(WorkStyle.needsFill, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(WorkStyle.accentEdge))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickCursor().mapHintTarget("past-work") { past = PastWorkTarget() }
    }

    /// One finished piece of work; a click opens its session again.
    private func pastRow(_ entry: PastWorkEntry, watched: Bool, moved: Bool) -> some View {
        HStack(spacing: 8) {
            Button { openCard(entry.card) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.card.title).font(.system(size: 12, weight: .semibold))
                    HStack(spacing: 5) {
                        if let project = entry.project { ProjectIconArtwork(project: project) }
                        Text(entry.project.map(MapProjects.name) ?? entry.originLabel).fontWeight(.semibold)
                            .foregroundStyle(entry.project.map(AgentMapStyle.project) ?? AgentMapStyle.labelDim)
                        Text("· \(shortAge(entry.updatedAt)) · \(entry.outcome.label)").foregroundStyle(AgentMapStyle.labelDim)
                    }
                }
                .lineLimit(1).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).clickCursor().help("Open its session again")
            .mapHintTarget(entry.id) { openCard(entry.card) }
            CardPaneBadge(card: entry.card, panes: panes)
            addButton(entry, title: "+ Add")
        }
        .padding(.horizontal, 10).frame(height: 42).modifier(WorkCard(selected: isOpen(entry.card)))
        .contextMenu { cardMenu(entry.card, watched: watched, moved: moved) }
        .overlay { SecondaryClick(id: entry.card.terminalSessionId ?? entry.card.sessions.first?.id, split: splitSession) }
    }

    private func addButton(_ entry: PastWorkEntry, title: String = "+ Add to it") -> some View {
        AddToWorkButton(title: title) { past = PastWorkTarget(card: entry.id, composing: true) }
    }

    // MARK: Projects

    private func projectFilter(_ lanes: Lanes, stacked: Bool) -> some View {
        let current = model.agentMapProject
        let limit = stacked ? 2 : 4
        var chips = lanes.projects.filter { $0.open > 0 }.prefix(limit).map { $0 }
        if let current, !chips.contains(where: { $0.id == current }) {
            chips = Array(chips.prefix(limit - 1)) + [lanes.projects.first { $0.id == current } ?? ProjectTile(id: current)]
        }
        let rest = lanes.projects.filter { tile in !chips.contains { $0.id == tile.id } }
        return HStack(spacing: 7) {
            filterChip(stacked ? "All" : "All projects", count: lanes.projects.reduce(0) { $0 + $1.open }, on: current == nil) { model.agentMapProject = nil }
            ForEach(chips) { tile in
                filterChip(MapProjects.name(tile.id), count: tile.open, project: tile.id, on: current == tile.id) {
                    model.agentMapProject = current == tile.id ? nil : tile.id
                }
            }
            if !rest.isEmpty {
                Menu {
                    ForEach(rest) { tile in
                        Button(MapProjects.name(tile.id)) { model.agentMapProject = tile.id }
                    }
                } label: {
                    Text(rest.allSatisfy { $0.open == 0 } && !stacked ? "+\(rest.count) idle" : "+\(rest.count)")
                        .foregroundStyle(AgentMapStyle.labelDim).padding(.horizontal, 10).frame(height: 24)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(WorkStyle.cardEdge))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().clickCursor()
                .help("More projects")
            }
            Spacer(minLength: 0)
            if !stacked {
                ContextUse(percent: 46)
                Text("= context used in that session").foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
            }
        }
    }

    private func projectStrip(_ tiles: [ProjectTile], width: Double) -> some View {
        let columns = max(1, Int((width + 12) / 240))
        let shown = allProjects ? tiles : Array(tiles.prefix(columns))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Projects").font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text("\(tiles.count)").font(.system(size: 13)).foregroundStyle(AgentMapStyle.labelDim)
                Spacer()
                if tiles.count > columns {
                    Button(allProjects ? "Show fewer" : "All projects ›") { allProjects.toggle() }
                        .buttonStyle(.plain).font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WorkspaceTheme.accent).clickCursor()
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: columns), spacing: 12) {
                ForEach(shown) { projectCard($0) }
            }
        }
        // Tickets come from the `bd` CLI on this Mac's disk; one read per project shown.
        .task(id: shown.map(\.id)) {
            guard model.coreSelection.remoteHost == nil else { return }
            for tile in shown where model.beads(tile.id) == nil { model.loadBeads(tile.id) }
        }
    }

    private func projectCard(_ tile: ProjectTile) -> some View {
        let on = model.agentMapProject == tile.id
        let ready = model.beads(tile.id)?.issues.filter(\.ready).count ?? 0
        let prs = model.viewerPrs.rows.filter { model.folder(forRepo: $0.repo) == tile.id }.count
        let facts = [tile.open == 0 && tile.updatedAt > 0 ? "Last active \(shortAge(tile.updatedAt))" : nil,
                     ready > 0 ? "\(ready) ticket\(ready == 1 ? "" : "s") ready" : nil,
                     prs > 0 ? "\(prs) PR\(prs == 1 ? "" : "s") open" : nil].compactMap { $0 }
        return Button { model.agentMapProject = on ? nil : tile.id } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(AgentMapStyle.project(tile.id)).frame(width: 7, height: 7)
                    Text(MapProjects.name(tile.id)).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: on ? "xmark" : "chevron.right").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                }
                HStack(spacing: 8) {
                    if tile.needsYou > 0 { Text("\(tile.needsYou) needs you").foregroundStyle(AgentMapStyle.color(.needsYou)) }
                    if tile.working > 0 { Text("\(tile.working) working").foregroundStyle(AgentMapStyle.color(.working)) }
                    if tile.open == 0 { Text("Nothing open").fontWeight(.regular).foregroundStyle(AgentMapStyle.labelDim) }
                }.fontWeight(.semibold)
                Text(facts.isEmpty ? " " : facts.joined(separator: " · ")).foregroundStyle(AgentMapStyle.labelDim)
            }
            .lineLimit(1).padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(WorkCard(selected: on))
        }
        .buttonStyle(.plain).clickCursor()
        .help(on ? "Show every project" : "Show only \(MapProjects.name(tile.id))")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: Cards

    /// Icon, title and one facts line; the whole of it opens the card's lead.
    private func cardHeader(_ card: DenseMapList.Card, lanes: Lanes, facts: WorkFacts) -> some View {
        let lead = card.sessions.first
        return HStack(spacing: 9) {
            if let lead {
                AgentMapListSessionIcon(session: lead, size: 24, open: { openSession(lead.id) })
                    .contextMenu { sessionMenu(lead.id) }
            }
            Button { openCard(card) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(card.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        if card.sessions.count > 1 { LeadTag() }
                    }
                    origin(card, lanes: lanes)
                    WorkFactsLine(facts: facts)
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).mapHintTarget(card.id) { openCard(card) }
            if lanes.watched.contains(card.id) {
                WorkspaceIconButton(label: "Stop watching \(card.title)", systemImage: "eye.fill", isSelected: true) { toggleWatch(card) }
            }
            Text(shortAge(lanes.updated[card.id] ?? 0)).foregroundStyle(AgentMapStyle.labelDim).fixedSize()
            CardPaneBadge(card: card, panes: panes)
        }
    }

    private func origin(_ card: DenseMapList.Card, lanes: Lanes) -> some View {
        let past = lanes.past.first { $0.id == card.id }
        let project = past?.project ?? groups.first { $0.sessions.contains(card.sessions.first?.id ?? "") }?.project
        return HStack(spacing: 5) {
            if let project { ProjectIconArtwork(project: project) }
            Text(past?.originLabel ?? lanes.origins[card.id] ?? "").lineLimit(1)
        }.foregroundStyle(AgentMapStyle.labelDim)
    }

    /// Whose it is and where it stands, then one line: the question, or what is running.
    private func activeCard(_ card: DenseMapList.Card, lanes: Lanes) -> some View {
        let needsYou = lanes.needsYou.contains(card.id)
        let request = needsYou ? ask(card) : nil
        return VStack(alignment: .leading, spacing: 4) {
            cardTop(card, lanes: lanes, request: request).frame(height: 20)
            HStack(spacing: 8) {
                if let lead = card.sessions.first {
                    AgentMapListSessionIcon(session: lead, size: 20, open: { openSession(lead.id) })
                        .contextMenu { sessionMenu(lead.id) }
                }
                Button { openCard(card) } label: {
                    Text(card.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(card.title).mapHintTarget(card.id) { openCard(card) }
                if lanes.watched.contains(card.id) {
                    WorkspaceIconButton(label: "Stop watching \(card.title)", systemImage: "eye.fill", isSelected: true) { toggleWatch(card) }
                }
                CardPaneBadge(card: card, panes: panes)
            }.frame(height: 20)
            Group {
                if let request { askLine(request) } else { runningLine(card) }
            }.frame(maxWidth: .infinity, alignment: .leading).frame(height: 20)
            cardFooter(card)
        }
        .padding(.horizontal, 10).frame(height: Self.cardHeight)
        .modifier(WorkCard(selected: needsYou || isOpen(card)))
        .contextMenu { cardMenu(card, watched: lanes.watched.contains(card.id), active: true) }
        .overlay { SecondaryClick(id: card.terminalSessionId ?? card.sessions.first?.id, split: splitSession) }
    }

    private func cardTop(_ card: DenseMapList.Card, lanes: Lanes, request: Request?) -> some View {
        let project = lanes.projectOf[card.id]
        let others = project?.others ?? 0
        let working = card.sessions.first.map(DenseMapList.isWorking) == true
        return HStack(spacing: 6) {
            if let project = project?.main { ProjectIconArtwork(project: project) }
            Text(project?.main.map(MapProjects.name) ?? "Assistant").fontWeight(.semibold)
                .foregroundStyle(project?.main.map(AgentMapStyle.project) ?? AgentMapStyle.labelDim)
            if others > 0 { Text("+\(others) project\(others == 1 ? "" : "s")").foregroundStyle(AgentMapStyle.labelDim) }
            Spacer(minLength: 4)
            Group {
                if let request {
                    Button("Needs you", action: request.action)
                        .buttonStyle(WorkButtonStyle(kind: .primary, height: 20))
                        .help(request.help)
                } else {
                    HStack(spacing: 5) {
                        Circle().strokeBorder(working ? AgentMapStyle.color(.working) : AgentMapStyle.label.opacity(0.75), lineWidth: working ? 3.5 : 1.5)
                            .frame(width: 7, height: 7)
                        Text(card.standing).foregroundStyle(AgentMapStyle.label.opacity(0.75))
                    }
                }
            }.fixedSize()
        }.lineLimit(1)
    }

    private struct Request {
        let text: String
        let help: String
        let hint: String
        var blocked: MapSession? = nil
        let action: () -> Void
    }

    private func ask(_ card: DenseMapList.Card) -> Request? {
        if let question = Self.latestQuestion(card, handoffs: model.assistantQuestions, prose: model.proseQuestions) {
            let text = OutputInbox.preview(question.text)
            return Request(text: text, help: text, hint: "question:\(question.id)") { reply(question) }
        }
        if let terminal = card.sessions.first(where: { $0.status.state == .needsYou }) {
            return Request(text: "Asking in its terminal", help: terminal.title, hint: "terminal-prompt:\(terminal.id)") {
                openSession(terminal.id)
            }
        }
        guard let blocked = card.sessions.first(where: { ChainStatus.of($0).reason != nil }),
              let reason = ChainStatus.of(blocked).reason else { return nil }
        return Request(text: "Blocked · \(reason)", help: "\(blocked.title): \(reason)", hint: "blocked:\(blocked.id)",
                       blocked: blocked) { openSession(blocked.id) }
    }

    private func askLine(_ request: Request) -> some View {
        HStack(spacing: 8) {
            Button(action: request.action) {
                Text(request.text).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(AgentMapStyle.color(.needsYou)).help(request.help)
            .mapHintTarget(request.hint, action: request.action)
            if let blocked = request.blocked {
                Button("Open", action: request.action).buttonStyle(WorkButtonStyle(kind: .primary, height: 20)).fixedSize()
                if blocked.status.state == .failed {
                    WorkspaceIconButton(label: "Acknowledge: nothing to do", systemImage: "xmark") {
                        model.acknowledgeFailure(blocked.id)
                    }
                }
            }
        }
    }

    /// The running child sessions by name; a session on its own says what it is doing.
    private func runningLine(_ card: DenseMapList.Card) -> some View {
        let metas = model.resultSessionsById
        let running = card.runningChildren { metas[$0.id]?.createdAt ?? .max }
        let own = card.sessions.first.flatMap(activity)
        return Text(running.isEmpty ? own ?? " " : running.map(\.title).joined(separator: ", "))
            .lineLimit(1).foregroundStyle(AgentMapStyle.labelDim)
            .help(running.map(\.title).joined(separator: "\n"))
    }

    /// "1 running · 32 done  All ›", then what it cost and how full the lead's context is.
    private func cardFooter(_ card: DenseMapList.Card) -> some View {
        let facts = WorkFacts(card, metas: model.resultSessionsById)
        let children = card.children
        let running = children.count(where: DenseMapList.isWorking), done = children.count(where: DenseMapList.isFinished)
        let waiting = children.count - running - done
        let counts = [running > 0 ? "\(running) running" : nil, waiting > 0 ? "\(waiting) waiting" : nil, done > 0 ? "\(done) done" : nil]
        return HStack(spacing: 6) {
            if !children.isEmpty {
                Button { browser = card } label: {
                    HStack(spacing: 6) {
                        Text(counts.compactMap { $0 }.joined(separator: " · ")).foregroundStyle(AgentMapStyle.labelDim)
                        Text("All ›").fontWeight(.semibold).foregroundStyle(WorkspaceTheme.accent).fixedSize()
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).clickCursor().help("Browse every session in \(card.title)")
                .mapHintTarget("swarm-sessions:\(card.chain ?? card.id)") { browser = card }
            }
            Spacer(minLength: 4)
            if let cost = SessionUsageFormat.cost(facts.cost) {
                Text(cost).foregroundStyle(AgentMapStyle.labelDim).fixedSize().help("Estimated spend, every session")
            }
            if let percent = facts.contextPercent { ContextUse(percent: percent) }
        }
        .lineLimit(1).frame(height: 14)
    }

    private func pastCard(_ entry: PastWorkEntry, lanes: Lanes) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            cardHeader(entry.card, lanes: lanes, facts: entry.facts)
            if let summary = entry.summary {
                Text(summary).font(.system(size: 12)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(AgentMapStyle.label.opacity(0.85))
            }
            HStack(spacing: 6) {
                PastOutcomeLabel(outcome: entry.outcome)
                Spacer(minLength: 4)
                addButton(entry)
            }
        }
        .padding(11).modifier(WorkCard(selected: isOpen(entry.card)))
        .contextMenu { cardMenu(entry.card, watched: lanes.watched.contains(entry.id), moved: lanes.moved.contains(entry.id)) }
        .overlay { SecondaryClick(id: entry.card.terminalSessionId ?? entry.card.sessions.first?.id, split: splitSession) }
    }

    /// "Edit SidebarChainRow.swift" while a call runs, nil when the session is not working.
    private func activity(_ session: MapSession) -> String? {
        guard DenseMapList.isWorking(session) else { return nil }
        guard let action = action(session.id) else { return nil }
        return action.running ? [action.tool, action.target].compactMap { $0 }.joined(separator: " ") : "Thinking"
    }

    private func isOpen(_ card: DenseMapList.Card) -> Bool {
        card.contains(sessionId: selected) || panes.contains { card.contains(sessionId: $0) }
    }

    // MARK: Actions

    @ViewBuilder private func cardMenu(_ card: DenseMapList.Card, watched: Bool,
                                       active: Bool = false, moved: Bool = false) -> some View {
        if let id = card.terminalSessionId ?? card.sessions.first?.id {
            sessionMenu(id)
            Divider()
        }
        Button { toggleWatch(card) } label: {
            Label(watched ? "Stop watching" : "Watch", systemImage: watched ? "eye.slash" : "eye")
        }
        if active {
            if !card.sessions.contains(where: DenseMapList.isWorking) {
                Button("Move to Past work") { move(card, past: true) }
            }
            let live = card.sessions.flatMap { [$0.id] + $0.predecessors }.filter(model.isLive)
            if !live.isEmpty {
                Button("Kill and Move to Past Work…", role: .destructive) {
                    killingCard = KillCard(card: card, sessions: live)
                }
            }
        } else if moved {
            Button("Move back to Active") { move(card, past: false) }
        }
    }

    private func move(_ card: DenseMapList.Card, past: Bool) {
        movesRaw = LaneMove.recording(card, past: past, at: nowMs(), in: LaneMove.decode(movesRaw), chains: model.chains)
    }

    /// A session's right-click actions, as the deleted map pebble had them (sidebar row menu, tucked handle).
    @ViewBuilder private func sessionMenu(_ id: String) -> some View {
        Button("Open in Split") { splitSession(id) }
        Button("Open Terminal") { openSession(id) }
        if let meta = model.sessions.first(where: { $0.id == id }) {
            if TerminalBackend.shared.useGhostty, model.liveSession(id) != nil,
               !model.sessionPopOuts.poppedOut.contains(id) {
                Button("Pop Out") {
                    let title = meta.title
                    model.sessionPopOuts.popOut(id) { SessionPopOuts.window(for: id, title: title, model: model) }
                }
            }
            if model.isLive(id) {
                if model.activities[id] == .busy {
                    Button("Stop Turn") { model.liveSession(id)?.write(AssistantChatView.stopKeystroke) }
                }
                if meta.kind == .agent {
                    Button("Hand Off…") { handingOff = meta }.disabled(model.handoffsInFlight.contains(id))
                }
                Button("Kill Agent…", role: .destructive) { killing = meta }
            }
            Button("Delete Session…", role: .destructive) { deleting = meta }
        }
    }

    private func toggleWatch(_ card: DenseMapList.Card) {
        watchedRaw = DenseMapList.encodeWatched(
            DenseMapList.toggleWatched(card, in: DenseMapList.decodeWatched(watchedRaw), chains: model.chains))
    }

    private func reply(_ question: AgentMapQuestion) {
        switch question.kind {
        case let .handoff(handoff): replying = PendingReply(item: QuestionItem(handoff))
        case let .prose(id, prose): replying = PendingReply(item: QuestionItem(sessionId: id, prose))
        }
    }

    private func openCard(_ card: DenseMapList.Card) {
        if let id = card.terminalSessionId ?? card.sessions.first?.id { openSession(id) }
    }

    /// Picks the lead's own conversation up again, in its terminal.
    private func continueWork(_ entry: PastWorkEntry) {
        LocalAnalytics.track("map.pastWork.continue")
        openCard(entry.card)
    }

    // MARK: Pure helpers

    /// The first card a sidebar chain or project focus names.
    static func focusedCard(_ scope: MapFocusScope?, cards: [DenseMapList.Card], groups: [MapProjects.Group]) -> String? {
        switch scope {
        case let .chains(slugs)?: return cards.first { $0.chain.map(slugs.contains) == true }?.id
        case let .project(root)?:
            let ids = groups.filter { $0.project == root }.reduce(into: Set<String>()) { $0.formUnion($1.sessions) }
            return cards.first { $0.sessions.contains { ids.contains($0.id) } }?.id
        default: return nil
        }
    }

    private var projects: [String: String] {
        var projects = groups.reduce(into: [String: String]()) { $0.merge($1.sessionProjects) { a, _ in a } }
        for session in browser?.sessions ?? [] where projects[session.id] == nil {
            if let meta = model.resultSessionsById[session.id],
               !MapProjects.isControlPath(meta.cwd, controlDir: OraclePaths.controlDir) {
                projects[session.id] = model.repoRoot(forSession: meta)
            }
        }
        return projects
    }

    /// A swarm can leave the live list while its browser is open; read its settled pebbles.
    private func settledCard(_ card: DenseMapList.Card) -> DenseMapList.Card {
        var settled = card
        let sessions = map.sessions + map.hidden
        settled.sessions = card.sessions.map { old in
            if let current = sessions.first(where: { $0.id == old.id || $0.predecessors.contains(old.id) }) { return current }
            var missing = old
            missing.status = MapStatus.of(nil, activity: nil, openQuestion: false)
            return missing
        }
        return settled
    }

    static func latestQuestion(_ card: DenseMapList.Card, handoffs: [ChainHandoff],
                               prose: [String: AppModel.ProseQuestion]) -> AgentMapQuestion? {
        card.sessions.flatMap {
            AgentMapQuestion.resolve(for: $0, handoffs: handoffs, proseQuestions: prose)
        }.max { ($0.askedAt, $0.id) < ($1.askedAt, $1.id) }
    }

    /// A crash the chain moved past needs nothing: a grey exited shell, as on the map (juancode-jx9m.15).
    /// Older cards are settled chains, so nothing in them is Blocked (juancode-jx9m.17).
    static func settled(_ layout: DenseMapList.Layout, statuses: [String: ChainStatus]) -> DenseMapList.Layout {
        func card(_ c: DenseMapList.Card, older: Bool = false) -> DenseMapList.Card {
            var c = c
            c.sessions = c.sessions.map { s in
                let status = older ? ChainStatus.of(s, settled: true) : statuses[s.id] ?? ChainStatus.of(s)
                guard [.failed, .stalled].contains(s.status.state), status == .done(endedEarly: true) else { return s }
                var s = s
                s.status = MapStatus(state: .exited, processGone: true)
                return s
            }
            return c
        }
        var out = layout
        out.watched = layout.watched.map { card($0) }
        out.live = layout.live.map { card($0) }
        out.older = layout.older.map { card($0, older: true) }
        return out
    }

    /// The card's most urgent chain status (needs you, blocked, working, done, ended early).
    static func status(_ card: DenseMapList.Card) -> ChainStatus? {
        ChainStatus.rollup(card.sessions.map { ChainStatus.of($0) })
    }

    /// Each card's origin label ("Oracle" or its project, plus "N projects" when it spans several), by card id.
    static func origins(_ cards: [DenseMapList.Card], groups: [MapProjects.Group], projects: [String: String]) -> [String: String] {
        // The first group naming a session wins, as a scan of `groups` would.
        var groupOf: [String: MapProjects.Group] = [:]
        for group in groups { for id in group.sessions where groupOf[id] == nil { groupOf[id] = group } }
        return Dictionary(cards.map { card in
            let count = Set(card.sessions.compactMap { projects[$0.id] }).count
            let group = card.sessions.first.flatMap { groupOf[$0.id] }
            let source = group?.origin != nil ? "Oracle" : group?.project.map(MapProjects.name)
            return (card.id, [source, count > 1 ? "\(count) projects" : nil].compactMap { $0 }.joined(separator: " · "))
        }) { a, _ in a }
    }
}

struct AgentMapListSessionIcon: View {
    let session: MapSession
    var size: Double = 14
    var interactive = true
    var open: () -> Void
    @State private var hovering = false
    @Environment(AppModel.self) private var model

    static func tooltip(_ session: MapSession, meta: SessionMeta?) -> String {
        let provider = Providers.spec(for: session.provider).label
        let modelName = meta?.usage?.model ?? meta?.pinnedModel
        return "\(provider)\(modelName.map { " · " + $0 } ?? "") · \(AgentMapStyle.name(session.status.state))\n\(session.title)"
    }

    var body: some View {
        let tooltip = Self.tooltip(session, meta: model.resultSessionsById[session.id])
        let mark = ProviderIcon(provider: session.provider, size: size * 0.57, tint: AgentMapStyle.providerInk, help: tooltip)
                .frame(width: size, height: size)
                .background(AgentMapStyle.core, in: Circle())
                .overlay(Circle().fill(.white.opacity(hovering ? 0.25 : 0)).allowsHitTesting(false))
                .overlay(Circle().stroke(AgentMapStyle.color(session.status.state), lineWidth: size > 14 ? 2 : 1.5))
                .contentShape(Circle())
                .onHover { hovering = $0 }
                .onDisappear { hovering = false }
                .onChange(of: session.id) { hovering = false }
        if interactive {
            Button(action: open) { mark }
                .buttonStyle(.plain).help(tooltip)
                .accessibilityLabel(tooltip).mapHintTarget("session:\(session.id)", action: open)
        } else {
            mark.help(tooltip)
        }
    }
}

@MainActor private func filterChip(_ title: String, count: Int, project: String? = nil, on: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        HStack(spacing: 5) {
            Text(title).font(.system(size: 12, weight: on || project != nil ? .semibold : .regular)).lineLimit(1)
                .foregroundStyle(project.map(AgentMapStyle.project) ?? AgentMapStyle.label)
            if count > 0 { Text("\(count)").monospacedDigit().foregroundStyle(AgentMapStyle.labelDim) }
        }
        .padding(.horizontal, 9).frame(height: 26)
        .background(on ? WorkStyle.selectedFill : WorkStyle.cardFill, in: RoundedRectangle(cornerRadius: 13, style: .circular))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .circular).strokeBorder(on ? WorkStyle.accentEdge : WorkStyle.cardEdge))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain).clickCursor().accessibilityAddTraits(on ? .isSelected : [])
}

struct AgentMapSwarmBrowser: View {
    let card: DenseMapList.Card
    let projects: [String: String]
    var selected: String? = nil
    var openSession: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var filter = Filter.all

    enum Filter: String, CaseIterable { case all = "All", needsYou = "Needs you", running = "Running", finished = "Done" }

    /// Finished and its process gone: a turn ending alone never moves a row.
    private static func hasEnded(_ session: MapSession) -> Bool {
        DenseMapList.isFinished(session) && session.status.processGone
    }

    static func visibleSessions(in card: DenseMapList.Card, filter: Filter) -> [MapSession] {
        switch filter {
        case .all: card.sessions.filter { !hasEnded($0) } + card.sessions.filter(hasEnded)
        case .running: card.sessions.filter(DenseMapList.isWorking)
        case .needsYou: card.sessions.filter { $0.status.state == .needsYou }
        case .finished: card.finished
        }
    }

    var body: some View {
        let shown = Self.visibleSessions(in: card, filter: filter)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(card.title).font(.system(size: 16, weight: .semibold)).lineLimit(2)
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Close swarm sessions").keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 6) {
                ForEach(Filter.allCases, id: \.self) { choice in
                    filterChip(choice.rawValue, count: Self.visibleSessions(in: card, filter: choice).count,
                               on: choice == filter) { filter = choice }
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    section("Active", shown.filter { !Self.hasEnded($0) })
                    section("Done", shown.filter(Self.hasEnded))
                    if shown.isEmpty { Text("No sessions match this filter").foregroundStyle(AgentMapStyle.labelDim) }
                }
            }
        }
        .padding(16).frame(width: 600, height: 640)
        .font(.system(size: 11)).foregroundStyle(AgentMapStyle.label).background(WorkspaceTheme.panel)
    }

    @ViewBuilder private func section(_ title: String, _ sessions: [MapSession]) -> some View {
        if !sessions.isEmpty {
            Text("\(title) \(sessions.count)").foregroundStyle(AgentMapStyle.labelDim)
                .padding(.top, 6).accessibilityAddTraits(.isHeader)
            ForEach(sessions) { row($0) }
        }
    }

    private func row(_ session: MapSession) -> some View {
        let isSelected = selected.map { session.id == $0 || session.predecessors.contains($0) } ?? false
        let active = !DenseMapList.isFinished(session)
        let state = session.status.state
        return Button { dismiss(); openSession(session.id) } label: {
            HStack(spacing: 8) {
                if active { Circle().fill(AgentMapStyle.color(state)).frame(width: 8, height: 8) }
                Text(session.title).font(.system(size: 13, weight: active ? .semibold : .regular))
                if session.role == "orchestrator" { Text("Lead").foregroundStyle(AgentMapStyle.labelDim) }
                if let project = projects[session.id] {
                    Text(MapProjects.name(project)).foregroundStyle(AgentMapStyle.project(project))
                }
                Spacer(minLength: 4)
                if state == .needsYou {
                    Text("Needs you").fontWeight(.semibold).foregroundStyle(AgentMapStyle.ink)
                        .padding(.horizontal, 8).frame(height: 20).background(WorkspaceTheme.accent, in: RoundedRectangle(cornerRadius: 6))
                } else {
                    if active { Text(AgentMapStyle.name(state)) }
                    if let meta = model.resultSessionsById[session.id] {
                        Text(shortAge(meta.activityAt)).foregroundStyle(AgentMapStyle.labelDim)
                    }
                }
            }
            .lineLimit(1).padding(.horizontal, 8).frame(height: 36).contentShape(Rectangle())
            .background(.white.opacity(isSelected || state == .needsYou ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain).mapHintTarget("session:\(session.id)") { dismiss(); openSession(session.id) }
    }
}
