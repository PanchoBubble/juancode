import SwiftUI
import UniformTypeIdentifiers
import JuancodeClient
import JuancodeCore
import JuancodeServices
import JuancodeWire

/// Active and Past work share one scroll view. View all opens AgentMapPastWork.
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
    static let wideWidth = 860.0
    var activeCountChanged: (Int) -> Void = { _ in }

    private struct Columns {
        let width: CGFloat
        var wide: Bool { width >= 1020 }
        var stacked: Bool { width < 650 }
        var status: CGFloat { stacked ? 48 : 60 }
        var project: CGFloat { wide ? 174 : 36 }
        var children: CGFloat { wide ? 150 : 134 }
        var context: CGFloat { wide ? 150 : 76 }
        var updated: CGFloat { wide ? 92 : 58 }
    }
    @State private var showingPast = false
    @State private var showingProjects = false
    @State private var expanded: Set<String> = []
    @AppStorage("agentMap.activeOrder") private var orderRaw = "[]"
    @State private var byUpdated = false
    @State private var dragging: String?
    @State private var landing: String?
    @FocusState private var focusedMove: String?
    @AccessibilityFocusState private var accessibleMove: String?
    @State private var editingRun: String?

    @Environment(AppModel.self) private var model
    @AppStorage(Self.watchedStorageKey) private var watchedRaw = "[]"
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
        var active: [DenseMapList.Card] = []
        var updated: [String: Int] = [:]
        var unread: Set<String> = []
        var questions: [String: AgentMapQuestion] = [:]
        /// An active card's own project, and how many others its sessions work in.
        var projectOf: [String: (main: String?, others: Int)] = [:]
        var past: [PastWorkEntry] = []
        /// Past work cards the owner put there, still there.
        var moved: Set<String> = []
        var watched: Set<String> = []
        var projects: [ProjectTile] = []
        var pastProjects: [String] = []
        var all: [DenseMapList.Card] = []
    }

    struct ProjectTile: Identifiable, Equatable {
        var id: String
        var needsYou = 0
        var working = 0
        var updatedAt = 0
        var open = 0
    }

    var body: some View {
        // Ticks so a card crosses 24h without anything else changing.
        TimelineView(.everyMinute) { _ in content(lanes()) }
    }

    private func content(_ lanes: Lanes) -> some View {
        GeometryReader { geometry in
            if past != nil {
                AgentMapPastWork(
                    entries: lanes.past, target: $past, drafts: $drafts, stacked: geometry.size.width < Self.wideWidth,
                    projects: lanes.pastProjects, panes: panes,
                    openSession: openSession, splitSession: splitSession,
                    continueWork: { past = nil; continueWork($0) },
                    moved: lanes.moved, moveBack: { move($0, past: false) })
            } else {
                page(lanes, size: geometry.size)
            }
        }
        .onChange(of: model.agentMapCommand) { _, command in
            if command == .showActive { past = nil }
        }
        .onChange(of: lanes.active.count, initial: true) { _, count in activeCountChanged(count) }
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
            case .terminal: EmptyView() // never listed here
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

    private func lanes(unfiltered: Bool = false) -> Lanes {
        let moves = model.laneMoves
        let sessions = LaneMove.showing(model.resultSessions, keptBy: moves)
        let control = OraclePaths.controlDir
        let roots = Dictionary(sessions.map { ($0.id, model.repoRoot(forSession: $0)) }, uniquingKeysWith: { a, _ in a })
        let layout = Self.settled(DenseMapList.layout(
            map: unfiltered ? model.agentMap : map,
            unfilteredMap: model.agentMap,
            sessions: sessions,
            chains: model.chains,
            activities: model.activities,
            project: unfiltered ? nil : model.agentMapProject,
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
        func startedAt(_ card: DenseMapList.Card) -> Int? {
            (card.sessions.flatMap { [$0.id] + $0.predecessors }.compactMap { metas[$0]?.createdAt }
                + [card.chain.flatMap { model.chains[$0]?.createdAt }].compactMap { $0 }).min()
        }
        let nonControlRoots = roots.filter { !MapProjects.isControlPath($0.value, controlDir: control) }
        let needPastDetails = past != nil || showingPast
        let origins = needPastDetails ? Self.origins(out.all, groups: groups, projects: nonControlRoots) : [:]
        // Saved results come newest first.
        let replies = needPastDetails
            ? Dictionary(model.savedResults.map { ($0.sessionId, $0) }, uniquingKeysWith: { a, _ in a }) : [:]
        let prs = needPastDetails
            ? Dictionary(model.trackedList.map { ($0.sessionId, $0) }, uniquingKeysWith: { a, _ in a }) : [:]
        let handoffs = model.assistantQuestions
        let prose = model.proseQuestions
        let handoffsBySession = Dictionary(grouping: handoffs) { $0.source.sessionId ?? "" }
        func questionFor(_ card: DenseMapList.Card, proseMap: [String: AppModel.ProseQuestion]) -> AgentMapQuestion? {
            var matched: [ChainHandoff] = []
            var hasProse = false
            for s in card.sessions {
                if let list = handoffsBySession[s.id] { matched.append(contentsOf: list) }
                if !hasProse && proseMap[s.id] != nil { hasProse = true }
                for pred in s.predecessors {
                    if let list = handoffsBySession[pred] { matched.append(contentsOf: list) }
                    if !hasProse && proseMap[pred] != nil { hasProse = true }
                }
            }
            guard !matched.isEmpty || hasProse else { return nil }
            return Self.latestQuestion(card, handoffs: matched, prose: proseMap)
        }
        var moveByCardId: [String: (Int, LaneMove)] = [:]
        var moveBySession: [String: (Int, LaneMove)] = [:]
        var moveByRootChain: [String: (Int, LaneMove)] = [:]
        for (index, entry) in moves.enumerated() {
            moveByCardId[entry.card] = (index, entry)
            if entry.card.hasPrefix("session:") {
                moveBySession[String(entry.card.dropFirst("session:".count))] = (index, entry)
            } else if entry.card.hasPrefix("swarm:") {
                let slug = String(entry.card.dropFirst("swarm:".count))
                var cur = model.chains[slug], seen: Set<String> = [slug]
                while let parent = cur?.parent, let next = model.chains[parent], seen.insert(next.slug).inserted { cur = next }
                if let root = cur?.slug { moveByRootChain[root] = (index, entry) }
            }
        }
        func moveFor(_ card: DenseMapList.Card) -> LaneMove? {
            guard !moves.isEmpty else { return nil }
            var best = moveByCardId[card.id]
            if let chain = card.chain, let hit = moveByRootChain[chain], best == nil || hit.0 > best!.0 { best = hit }
            if !moveBySession.isEmpty {
                for s in card.sessions {
                    if let hit = moveBySession[s.id], best == nil || hit.0 > best!.0 { best = hit }
                    for pred in s.predecessors {
                        if let hit = moveBySession[pred], best == nil || hit.0 > best!.0 { best = hit }
                    }
                }
            }
            return best?.1
        }
        var movedSessions: Set<String> = []
        let now = nowMs()
        for card in out.all {
            let activity = card.sessions.flatMap { [$0.id] + $0.predecessors }.compactMap { metas[$0]?.activityAt }.max() ?? card.updatedAt
            let question = questionFor(card, proseMap: prose)
            let move = moveFor(card)
            let cardStatus = Self.status(card)
            // Only the lead: it is what opening the card shows.
            let lead = (card.terminalSessionId ?? card.sessions.first?.id).flatMap { metas[$0] }
            let unseen = lead.flatMap { m in m.lastActivityAt.map { model.openedSessions.isUnseen(m.id, lastActivity: $0) } } ?? false
            // A question re-read at launch is stamped then, not when it was asked.
            var askedAt: Int?
            if move?.past == true, let question {
                switch question.kind {
                case .handoff: askedAt = question.askedAt
                case let .prose(_, pq) where !pq.restored: askedAt = question.askedAt
                case .prose: askedAt = questionFor(card, proseMap: prose.filter { !$0.value.restored })?.askedAt
                }
            }
            let lane = WorkLane.of(
                card, needsYou: question != nil || cardStatus?.needsAttention == true,
                lastActivity: max(activity, lead.map { model.openedSessions.restsFrom($0.id) } ?? 0),
                now: now, unseen: unseen, move: move,
                askedAt: askedAt,
                recorded: { s in
                    ([s.id] + s.predecessors).compactMap { metas[$0] }.map { $0.lastActivityAt ?? $0.createdAt }.max() ?? 0
                })
            if lane == .past, move?.past == true {
                out.moved.insert(card.id)
                movedSessions.formUnion(card.sessions.map(\.id))
            }
            switch lane {
            case .needsYou, .active:
                out.active.append(card)
                if let question { out.questions[card.id] = question }
                if unseen { out.unread.insert(card.id) }
                out.updated[card.id] = activity
            case .past:
                out.past.append(PastWorkEntry(
                    card: card, facts: WorkFacts(card, metas: metas), origin: origins[card.id] ?? "",
                    project: needPastDetails ? card.sessions.lazy.compactMap { nonControlRoots[$0.id] }.first : nil,
                    createdAt: startedAt(card) ?? 0, watched: out.watched.contains(card.id),
                    updatedAt: activity, replies: replies, prs: prs, status: cardStatus))
            }
        }
        if !unfiltered, let total = model.agentMapTotal {
            let live = model.mapStore.liveSessionIds
            out.active = out.active.filter { card in
                card.sessions.contains { live.contains($0.id) && (total == .open || model.activity($0.id) == .busy) }
            }
        }
        out.active = DenseMapList.activeOrder(
            out.active, watched: out.watched, order: DenseMapList.decodeWatched(orderRaw),
            chains: model.chains) { startedAt($0) ?? 0 }
        if byUpdated {
            let updated = out.updated
            out.active.sort { updated[$0.id, default: 0] > updated[$1.id, default: 0] }
        }
        for card in out.active {
            let own = card.sessions.compactMap { nonControlRoots[$0.id] }
            let lead = card.sessions.first?.id ?? ""
            let main = groups.first { $0.sessions.contains(lead) }?.project ?? own.first
            out.projectOf[card.id] = (main, Set(own).filter { $0 != main }.count)
        }
        out.past.sort(by: PastWorkEntry.newestFirst)

        var tiles: [String: ProjectTile] = [:]
        for meta in sessions where meta.kind == .agent && !meta.archived {
            guard let root = nonControlRoots[meta.id], !model.isProjectHidden(root) else { continue }
            var tile = tiles[root] ?? ProjectTile(id: root)
            tile.updatedAt = max(tile.updatedAt, meta.updatedAt)
            tiles[root] = tile
        }
        for session in model.agentMap.sessions where !movedSessions.contains(session.id) {
            guard let root = roots[session.id], tiles[root] != nil else { continue }
            if DenseMapList.isWorking(session) { tiles[root]!.working += 1 }
        }
        let needs = WorkspaceNeedsYou(
            pending: handoffs.filter { $0.target == .human },
            requests: MapAttention.requests(model.agentMap),
            prose: prose,
            replies: .shared
        )
        for id in needs.questions.compactMap(\.sessionId) + needs.sessions.map(\.id) {
            if let root = roots[id], tiles[root] != nil { tiles[root]!.needsYou += 1 }
        }
        out.projects = Self.openProjects(tiles, rail: model.collapsedRailLayout())
        if past != nil {
            out.pastProjects = tiles.values.sorted {
                ($0.needsYou + $0.working > 0 ? 1 : 0, $0.updatedAt, $0.id)
                    > ($1.needsYou + $1.working > 0 ? 1 : 0, $1.updatedAt, $1.id)
            }.map(\.id)
        }
        return out
    }

    // A quiet live session counts as open. A stale request on a closed session doesn't.
    static func openProjects(_ tiles: [String: ProjectTile], rail: CollapsedRail.Layout) -> [ProjectTile] {
        rail.tiles.map { project in
            var tile = tiles[project.project] ?? ProjectTile(id: project.project)
            tile.open = project.open
            return tile
        }.sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
    }

    // MARK: Lanes page

    private func page(_ lanes: Lanes, size: CGSize) -> some View {
        let compact = size.width < Self.wideWidth
        let padding = compact ? 14.0 : 24.0
        let focus = Self.focusedCard(model.agentMapFocusScope, cards: lanes.active + lanes.past.map(\.card), groups: groups)
        // Include reveals beyond the preview without promoting them above newer work.
        let preview = lanes.past.enumerated().compactMap { index, entry in
            index < 3 || entry.watched || entry.id == focus || isOpen(entry.card) ? entry : nil
        }
        let shown = lanes.active + preview.map(\.card)
        let width = size.width - 2 * padding
        let layout = Columns(width: width)
        let footerOpen = showingPast || (showingProjects && !lanes.projects.isEmpty)
        let footer = VStack(alignment: .leading, spacing: 0) {
            disclosure("Past work", count: lanes.past.count, detail: "Browse or add to a session", open: $showingPast)
                .mapHintTarget("show-past-work", enabled: !showingPast && !lanes.past.isEmpty) { showingPast = true }
                .padding(.top, 8)
            if showingPast { pastList(preview, lanes: lanes, layout: layout) }
            if !lanes.projects.isEmpty {
                let names = lanes.projects.prefix(3).map { MapProjects.name($0.id) }
                let more = lanes.projects.count - names.count
                disclosure("Projects", count: lanes.projects.count,
                           detail: (names + (more > 0 ? ["\(more) more"] : [])).joined(separator: "     ·     "),
                           open: $showingProjects)
                if showingProjects { projectStrip(lanes.projects, width: width) }
            }
        }
        return VStack(alignment: .leading, spacing: 0) {
            activeHeader(lanes, layout: layout)
            ScrollViewReader { scroller in
                GeometryReader { viewport in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(lanes.active) { card in
                                activeRow(card, lanes: lanes, layout: layout).id(card.id)
                            }
                            if lanes.active.isEmpty { emptyLane("Nothing is active") }
                            if footerOpen { footer.id("lane-footer") }
                        }
                        .frame(maxWidth: .infinity, minHeight: viewport.size.height, alignment: .topLeading)
                        .background { tapCatcher }
                    }
                }
                .onChange(of: expanded) { before, after in
                    if let id = after.subtracting(before).first { scroller.scrollTo(id) }
                }
                .onChange(of: footerOpen) { _, open in
                    if open { scroller.scrollTo("lane-footer", anchor: .top) }
                }
                .onChange(of: shown.first { $0.contains(sessionId: selected) }?.id, initial: true) { _, id in
                    if let id {
                        if preview.contains(where: { $0.id == id }) { showingPast = true }
                        withAnimation(.snappy) { scroller.scrollTo(id) }
                    }
                }
                .onChange(of: focus) { _, id in
                    if let id {
                        if preview.contains(where: { $0.id == id }) { showingPast = true }
                        withAnimation(.snappy) { scroller.scrollTo(id, anchor: .top) }
                    }
                }
            }
            if !footerOpen { footer.overlay(alignment: .top) { separator } }
        }
        .padding(.horizontal, padding).padding(.top, 20).padding(.bottom, 4)
        .background { tapCatcher }
    }

    private var tapCatcher: some View {
        Button(action: backgroundTap) { Color.clear.contentShape(Rectangle()) }
            .buttonStyle(.plain).focusable(false).accessibilityHidden(true)
    }

    private func disclosure(_ title: String, count: Int, detail: String, open: Binding<Bool>) -> some View {
        Button { open.wrappedValue.toggle() } label: {
            HStack(spacing: 12) {
                Image(systemName: open.wrappedValue ? "chevron.down" : "chevron.right").frame(width: 18)
                HStack(spacing: 16) {
                    Text(title)
                    Text("\(count)")
                }.frame(width: 162, alignment: .leading)
                Text(detail).font(.system(size: 13)).foregroundStyle(WorkStyle.muted)
            }
            .font(.system(size: 16, weight: .semibold)).lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 40).contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickCursor().accessibilityValue(open.wrappedValue ? "Expanded" : "Collapsed")
    }

    private func emptyLane(_ text: String) -> some View {
        Text(text).foregroundStyle(AgentMapStyle.labelDim).padding(.vertical, 8)
    }

    private func activeHeader(_ lanes: Lanes, layout: Columns) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                HStack(spacing: 14) {
                    Text("Active")
                    Text("\(lanes.active.count)")
                }
                .fixedSize().accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                Text(layout.stacked ? "Last 24h + unopened" : "Last 24h, plus anything you haven’t opened")
                    .font(.system(size: 13)).foregroundStyle(WorkStyle.muted).padding(.leading, layout.stacked ? 0 : 26).lineLimit(1)
                Spacer(minLength: 0)
                Button { byUpdated.toggle() } label: {
                    Label("Last updated", systemImage: "arrow.down").font(.system(size: 14, weight: .semibold))
                }
                .buttonStyle(WorkButtonStyle(kind: byUpdated ? .accent : .quiet, height: 32))
                .fixedSize()
                .accessibilityAddTraits(byUpdated ? .isSelected : [])
                .help(byUpdated ? "Restore manual order" : "Sort newest activity first")
            }
            .font(.system(size: 20, weight: .semibold))
            .padding(.bottom, 10)
            if !layout.stacked {
                HStack(spacing: 0) {
                    if layout.wide { Text("Project").frame(width: layout.project, alignment: .leading) }
                    Text("Session and latest activity").frame(maxWidth: .infinity, alignment: .leading)
                    Text(layout.wide ? "Child sessions" : "Children").padding(.leading, 6).frame(width: layout.children, alignment: .leading)
                    Text("Context").frame(width: layout.context, alignment: .leading)
                    Text("Updated").frame(width: layout.updated, alignment: .leading)
                }
                .padding(.trailing, WorkspaceTheme.Metrics.iconTarget)
                .padding(.leading, layout.status).font(.system(size: 13, weight: .medium)).foregroundStyle(WorkStyle.muted)
                .frame(height: 38).overlay(alignment: .bottom) { separator }
            }
        }
    }

    private var separator: some View { WorkStyle.cardEdge.frame(height: 1) }

    private func pastList(_ entries: [PastWorkEntry], lanes: Lanes, layout: Columns) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Spacer()
                if !entries.isEmpty {
                    Button("View all ›") { past = PastWorkTarget() }
                        .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.accent).clickCursor()
                        .mapHintTarget("past-work") { past = PastWorkTarget() }
                }
            }
            VStack(spacing: 0) {
                ForEach(entries) { entry in
                    pastRow(entry, moved: lanes.moved.contains(entry.id), layout: layout).id(entry.id)
                }
            }
            if entries.isEmpty { emptyLane("No finished work yet") }
        }
    }

    /// One finished piece of work; a click opens its session again.
    private func pastRow(_ entry: PastWorkEntry, moved: Bool, layout: Columns) -> some View {
        let open = isOpen(entry.card)
        let project = entry.project.map(MapProjects.name) ?? entry.originLabel
        let addWidth: CGFloat = 52
        let ageWidth = layout.updated + WorkspaceTheme.Metrics.iconTarget - addWidth
        return HStack(spacing: 0) {
            Button { openCard(entry.card) } label: {
                HStack(spacing: 0) {
                    PastOutcomeMark(outcome: entry.outcome).frame(width: layout.status)
                    HStack(spacing: 8) {
                        if let path = entry.project { ProjectIconArtwork(project: path, size: 24) }
                        else { Image(systemName: "asterisk").frame(width: 24) }
                        if layout.wide { Text(project) }
                    }
                    .font(.system(size: 13, weight: .medium)).padding(.trailing, 12)
                    .frame(width: layout.project, alignment: .leading)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(entry.card.title).font(.system(size: 16, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                            CardPaneBadge(card: entry.card, panes: panes)
                        }
                        if !layout.wide {
                            Text(project).font(.system(size: 13, weight: .medium))
                        }
                        if layout.stacked { Text(entry.outcome.label) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
                    if !layout.stacked {
                        Text(entry.outcome.label).frame(width: layout.children, alignment: .leading)
                    }
                    Text(shortAge(entry.createdAt)).font(.system(size: layout.stacked ? 12 : 14))
                        .foregroundStyle(WorkStyle.muted)
                        .minimumScaleFactor(0.8).frame(width: ageWidth, alignment: .leading)
                }
                .font(.system(size: 14)).foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
                .frame(height: layout.stacked ? 72 : 66).contentShape(Rectangle())
            }
            .buttonStyle(.plain).clickCursor().help("Open its session again")
            .accessibilityAddTraits(open ? .isSelected : [])
            .mapHintTarget(entry.id) { openCard(entry.card) }
            AddToWorkButton(title: "+ Add") { past = PastWorkTarget(card: entry.id, composing: true) }
                .frame(width: addWidth, alignment: .trailing)
        }
        .background(open ? WorkStyle.openRow : Color.clear)
        .overlay(alignment: .leading) { if open { WorkspaceTheme.accent.frame(width: 3) } }
        .overlay(alignment: .bottom) { separator }
        .contextMenu { cardMenu(entry.card, watched: entry.watched, moved: moved) }
        .overlay { SecondaryClick(id: entry.card.terminalSessionId ?? entry.card.sessions.first?.id, split: splitSession) }
    }

    // MARK: Projects

    private func projectStrip(_ tiles: [ProjectTile], width: Double) -> some View {
        let columns = max(1, Int((width + 12) / 240))
        let shown = allProjects ? tiles : Array(tiles.prefix(columns))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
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
        let facts = [ready > 0 ? "\(ready) ticket\(ready == 1 ? "" : "s") ready" : nil,
                     prs > 0 ? "\(prs) PR\(prs == 1 ? "" : "s") open" : nil].compactMap { $0 }
        return Button { model.agentMapProject = on ? nil : tile.id } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    ProjectIconArtwork(project: tile.id)
                    Text(MapProjects.name(tile.id)).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: on ? "xmark" : "chevron.right").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                }
                HStack(spacing: 8) {
                    if tile.needsYou > 0 { Text("\(tile.needsYou) needs you").foregroundStyle(AgentMapStyle.color(.needsYou)) }
                    if tile.working > 0 { Text("\(tile.working) working").foregroundStyle(AgentMapStyle.color(.working)) }
                    if tile.working == 0 && tile.needsYou == 0 { Text("\(tile.open) open").fontWeight(.regular).foregroundStyle(AgentMapStyle.labelDim) }
                }.fontWeight(.semibold)
                Text(facts.isEmpty ? " " : facts.joined(separator: " · ")).foregroundStyle(AgentMapStyle.labelDim).padding(.trailing, 44)
            }
            .lineLimit(1).padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(WorkCard(selected: on))
        }
        .buttonStyle(.plain).clickCursor()
        .help(on ? "Show every project" : "Show only \(MapProjects.name(tile.id))")
        .accessibilityAddTraits(on ? .isSelected : [])
        .overlay(alignment: .bottomTrailing) {
            Button("Run") {
                if model.runCommands(forProject: tile.id).main == nil { editingRun = tile.id }
                else { model.runProject(tile.id) }
            }
            .buttonStyle(WorkButtonStyle()).padding(6)
            .popover(isPresented: Binding(get: { editingRun == tile.id }, set: { if !$0 { editingRun = nil } })) {
                RunCommandEditor(project: tile.id) { editingRun = nil }
            }
        }
    }

    // MARK: Active rows

    private func reorder(_ source: String, onto target: String, in shown: Lanes) {
        let full = model.agentMapProject == nil && model.agentMapTotal == nil ? shown : lanes(unfiltered: true)
        let order = DenseMapList.movingActive(
            source, onto: target, active: full.active, visible: Set(shown.active.map(\.id)),
            watched: full.watched, order: DenseMapList.decodeWatched(orderRaw), chains: model.chains)
        orderRaw = DenseMapList.encodeWatched(order)
    }

    @ViewBuilder private func moveActions(_ card: DenseMapList.Card, in lanes: Lanes) -> some View {
        if !byUpdated, let index = lanes.active.firstIndex(where: { $0.id == card.id }) {
            let watched = lanes.watched.contains(card.id)
            let above = lanes.active[..<index].last { lanes.watched.contains($0.id) == watched }
            let below = lanes.active[(index + 1)...].first { lanes.watched.contains($0.id) == watched }
            Button("Move up") { if let above { reorder(card.id, onto: above.id, in: lanes) } }.disabled(above == nil)
            Button("Move down") { if let below { reorder(card.id, onto: below.id, in: lanes) } }.disabled(below == nil)
        }
    }

    /// Triggers on tap instead of tracking the mouse-down: a plain Button keeps it, so a
    /// row made of buttons never starts its `.onDrag` (oracle-b5i).
    private struct DraggableRowButtonStyle: PrimitiveButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.onTapGesture { configuration.trigger() }
        }
    }

    private struct RowDrop: DropDelegate {
        // A UTType, not the bare string: onDrop never matches an undeclared identifier (oracle-b5i).
        static let type = UTType(exportedAs: "com.juancode.active-row")
        let id: String
        @Binding var dragging: String?
        @Binding var landing: String?
        let watched: Set<String>
        let move: @MainActor (String) -> Void

        func validateDrop(info: DropInfo) -> Bool {
            dragging != nil && dragging != id && info.hasItemsConforming(to: [Self.type])
        }

        /// Watched and unwatched rows are separate groups. The drop stays valid across them
        /// so the row under the pointer can say no, instead of silently ignoring it.
        private var allowed: Bool { dragging.map { watched.contains($0) == watched.contains(id) } ?? false }

        func dropEntered(info: DropInfo) { landing = id }
        func dropExited(info: DropInfo) { if landing == id { landing = nil } }
        func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: allowed ? .move : .forbidden) }

        func performDrop(info: DropInfo) -> Bool {
            defer { landing = nil; dragging = nil }
            guard validateDrop(info: info), allowed, let dragging else { return false }
            move(dragging)
            return true
        }
    }

    /// Isolates row hover state and per-row live action reads so scrolling rows past the pointer
    /// or receiving a tool-call update on one working agent never re-evaluates `lanes()` or sibling rows.
    private struct ActiveRowHover<Content: View>: View {
        @State private var hovering = false
        @ViewBuilder let content: (_ hovering: Bool, _ onHover: @escaping (Bool) -> Void) -> Content

        var body: some View {
            content(hovering) { hovering = $0 }
                .onDisappear { hovering = false }
        }
    }

    @ViewBuilder private func activeRow(_ card: DenseMapList.Card, lanes: Lanes, layout: Columns) -> some View {
        if let session = card.sessions.first {
            ActiveRowHover { hovering, setHover in
                let question = lanes.questions[card.id]
                if let row = WorkRow.of(card.sessions, question: question.map { OutputInbox.preview($0.text) }, action: action) {
                    let lead = card.terminalSessionId ?? session.id
                    let project = lanes.projectOf[card.id]
                    let watched = lanes.watched.contains(card.id)
                    let open = isOpen(card)
                    let showing = expanded.contains(card.id)
                    let working = card.sessions.contains(where: DenseMapList.isWorking)
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            Button { openSession(lead) } label: {
                                WorkProviderIcon(provider: session.provider, status: row.status)
                            }
                            .buttonStyle(DraggableRowButtonStyle()).help(row.status.label)
                            .accessibilityHint(AgentMapListSessionIcon.tooltip(session, meta: model.resultSessionsById[lead]))
                            .mapHintTarget("session:\(lead)") { openSession(lead) }
                            .frame(width: layout.status)
                            HStack(spacing: 8) {
                                if let path = project?.main { ProjectIconArtwork(project: path, size: 24) }
                                else { Image(systemName: "asterisk").foregroundStyle(AgentMapStyle.color(.working)).frame(width: 24) }
                                if layout.wide {
                                    Text(project?.main.map(MapProjects.name) ?? "Assistant")
                                    if let others = project?.others, others > 0 { Text("+\(others)").fixedSize() }
                                }
                            }
                            .font(.system(size: 13, weight: .medium)).padding(.trailing, 12)
                            .frame(width: layout.project, alignment: .leading).allowsHitTesting(false)
                            sessionTitle(card, row: row, question: question, lanes: lanes, layout: layout, hovering: hovering)
                            if !layout.stacked {
                                Group {
                                    if !card.children.isEmpty { childChip(card, hovering: hovering) }
                                    else { Color.clear.allowsHitTesting(false) }
                                }.frame(width: layout.children, alignment: .leading)
                            }
                            let age = Text(shortAge(lanes.updated[card.id] ?? card.updatedAt)).foregroundStyle(WorkStyle.muted)
                            let context = Group {
                                if let percent = model.resultSessionsById[lead]?.usage?.contextPercent {
                                    WorkContextRing(percent: percent, size: layout.stacked ? 16 : 20, showsPercent: !layout.stacked)
                                } else { Text("—") }
                            }
                            if layout.stacked {
                                VStack(spacing: 6) { age.font(.system(size: 12)); context }
                                    .frame(width: 46).allowsHitTesting(false)
                            } else {
                                context.frame(width: layout.context, alignment: .leading).allowsHitTesting(false)
                                age.frame(width: layout.updated, alignment: .leading).allowsHitTesting(false)
                            }
                            Button {
                                if working {
                                    if let target = killTarget(card) { killingCard = target }
                                } else {
                                    move(card, past: true)
                                }
                            } label: {
                                Image(systemName: "archivebox")
                                    .opacity(hovering || focusedMove == card.id || accessibleMove == card.id ? 1 : 0)
                                    .frame(width: WorkspaceTheme.Metrics.iconTarget, height: WorkspaceTheme.Metrics.iconTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(working && killTarget(card) == nil)
                            .focused($focusedMove, equals: card.id)
                            .accessibilityFocused($accessibleMove, equals: card.id)
                            .help("Move to Past work")
                            .accessibilityLabel("Move to Past work")
                        }
                        .font(.system(size: 14)).foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
                        .frame(height: layout.stacked ? 72 : 66)
                        .background {
                            Button { openSession(lead) } label: { Color.clear.contentShape(Rectangle()) }
                                .buttonStyle(DraggableRowButtonStyle()).focusable(false).accessibilityHidden(true)
                        }
                        .overlay(alignment: .leading) {
                            if hovering && !byUpdated {
                                VStack(spacing: 3) {
                                    ForEach(0..<3) { _ in
                                        HStack(spacing: 3) { Circle(); Circle() }.frame(width: 7, height: 2)
                                    }
                                }
                                .foregroundStyle(WorkStyle.muted).frame(width: 12)
                                .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                        .onHover(perform: setHover)
                        .contextMenu {
                            if !working {
                                Button("Move to Past work") { move(card, past: true) }
                            }
                            if let target = killTarget(card) {
                                Button("Kill and Move to Past Work…", role: .destructive) { killingCard = target }
                            }
                            moveActions(card, in: lanes)
                            Divider()
                            cardMenu(card, watched: watched, active: true)
                        }
                        .overlay { SecondaryClick(id: lead, split: splitSession) }
                        .onDrag {
                            dragging = byUpdated ? nil : card.id
                            landing = nil
                            // Keep the lead available to pane drops. Only top-level rows vend the private type.
                            let provider = NSItemProvider(object: lead as NSString)
                            guard !byUpdated else { return provider }
                            provider.registerDataRepresentation(forTypeIdentifier: RowDrop.type.identifier, visibility: .ownProcess) { done in
                                done(Data(), nil)
                                return nil
                            }
                            return provider
                        }
                        if showing && !card.children.isEmpty {
                            ScrollView(.horizontal) {
                                LazyHStack(spacing: 10) {
                                    ForEach(card.children) { child in
                                        childCard(child, chain: card.chain)
                                    }
                                }.frame(height: 70).padding(.vertical, 8)
                            }
                            .frame(height: 96).padding(.horizontal, 12)
                        }
                    }
                    .background(open ? WorkStyle.openRow : Color.white.opacity(hovering ? 0.045 : showing ? 0.025 : 0),
                                in: RoundedRectangle(cornerRadius: 6))
                    .overlay(alignment: .leading) { if open { WorkspaceTheme.accent.frame(width: 3) } }
                    .overlay(alignment: .bottom) { separator }
                    .overlay {
                        if landing == card.id, let from = lanes.active.firstIndex(where: { $0.id == dragging }),
                           let to = lanes.active.firstIndex(where: { $0.id == card.id }) {
                            if let dragging, lanes.watched.contains(dragging) != lanes.watched.contains(card.id) {
                                Label("Watched rows stay in their own group", systemImage: "nosign")
                                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                                    .padding(.horizontal, 10).padding(.vertical, 5).background(.red, in: Capsule())
                                    .allowsHitTesting(false)
                            } else {
                                WorkspaceTheme.accent.frame(height: 2)
                                    .frame(maxHeight: .infinity, alignment: from < to ? .bottom : .top)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                    .onDrop(of: [RowDrop.type], delegate: RowDrop(
                        id: card.id, dragging: $dragging, landing: $landing, watched: lanes.watched,
                        move: { reorder($0, onto: card.id, in: lanes) }))
                }
            }
        }
    }

    private func sessionTitle(_ card: DenseMapList.Card, row: WorkRow, question: AgentMapQuestion?,
                              lanes: Lanes, layout: Columns, hovering: Bool) -> some View {
        let request = question != nil || row.status.needsAttention
        let hint = question.map { "question:\($0.id)" } ?? (row.status == .needsYou ? "terminal-prompt:" : "blocked:") + row.sessionId
        let respond = {
            if let question { reply(question) } else { openSession(row.sessionId) }
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button { openCard(card) } label: {
                    Text(card.title).font(.system(size: 16, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(DraggableRowButtonStyle()).help(card.title).mapHintTarget(card.id) { openCard(card) }
                .accessibilityAddTraits(isOpen(card) ? .isSelected : [])
                .accessibilityActions { moveActions(card, in: lanes) }
                if lanes.watched.contains(card.id) {
                    WorkspaceIconButton(label: "Stop watching \(card.title)", systemImage: "eye.fill") { toggleWatch(card) }
                }
                CardPaneBadge(card: card, panes: panes)
            }
            HStack {
                Button(action: request ? respond : { openCard(card) }) {
                    if lanes.unread.contains(card.id) {
                        HStack(spacing: 5) {
                            Circle().frame(width: 7, height: 7)
                            Text("Unread").font(.system(size: 13, weight: .semibold))
                        }.foregroundStyle(Color(red: 0.4, green: 0.75, blue: 1)).fixedSize()
                    }
                    Text(row.line).font(.system(size: 15))
                        .foregroundStyle(request ? WorkspaceTheme.accent : WorkspaceTheme.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(DraggableRowButtonStyle()).help(row.line).mapHintTarget(hint, enabled: request, action: respond)
                if row.status.reason != nil, card.sessions.first(where: { $0.id == row.sessionId })?.status.state == .failed {
                    WorkspaceIconButton(label: "Acknowledge: nothing to do", systemImage: "xmark") {
                        model.acknowledgeFailure(row.sessionId)
                    }
                }
                if layout.stacked && !card.children.isEmpty { childChip(card, hovering: hovering) }
            }
        }.padding(.trailing, layout.stacked ? 0 : 16)
    }

    private func childChip(_ card: DenseMapList.Card, hovering: Bool) -> some View {
        let showing = expanded.contains(card.id)
        let children = card.children
        let working = children.count(where: DenseMapList.isWorking)
        let count = working > 0 ? "\(children.count) · \(working) working"
            : children.allSatisfy(DenseMapList.isFinished) ? "\(children.count) ended" : "\(children.count)"
        func toggle() {
            if showing { expanded.remove(card.id) } else { expanded.insert(card.id) }
        }
        return Button(action: toggle) {
            HStack(spacing: 7) {
                ForEach(children.prefix(3)) { child in
                    WorkProviderIcon(provider: child.provider, status: ChainStatus.of(child), size: 18)
                }
                if children.count > 3 { Text("+\(children.count - 3)") }
                Image(systemName: showing ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .bold))
            }
            .font(.system(size: 13, weight: .medium)).padding(.horizontal, 8).frame(height: 32).fixedSize()
            .background(.white.opacity(hovering || showing ? 0.11 : 0.06), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain).clickCursor().accessibilityLabel("Child sessions, \(count)")
        .accessibilityValue(showing ? "Expanded" : "Collapsed")
        .mapHintTarget("swarm-sessions:\(card.chain ?? card.id)", action: toggle)
    }

    private func childCard(_ child: MapSession, chain: String?) -> some View {
        let status = ChainStatus.of(child)
        let meta = model.resultSessionsById[child.id]
        let ticket = chain.flatMap { model.chains[$0]?.members.first { $0.ref == child.id }?.ticket }
        let tooltip = AgentMapListSessionIcon.tooltip(child, meta: meta)
        return Button { openSession(child.id) } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    ProviderIcon(provider: child.provider, size: 18, tint: child.provider.brandColor)
                    Text(child.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                }
                HStack(spacing: 5) {
                    WorkStatusIcon(status: status)
                    Text(status.label)
                    if let meta { Text("· \(shortAge(meta.activityAt))") }
                    Spacer(minLength: 0)
                    if let percent = meta?.usage?.contextPercent { WorkContextRing(percent: percent, size: 16) }
                }
                .foregroundStyle(status == .working ? AgentMapStyle.color(.working) : WorkStyle.muted)
            }
            .lineLimit(1).font(.system(size: 13))
            .padding(.horizontal, 10).frame(width: 200, height: 70)
            .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain).clickCursor().help((ticket ?? child.role).map { tooltip + "\n" + $0 } ?? tooltip)
        .mapHintTarget("session:\(child.id)") { openSession(child.id) }
        .contextMenu { sessionMenu(child.id) }.draggable(child.id)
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
            if !card.children.isEmpty { Button("Browse all sessions") { browser = card } }
        } else if moved {
            Button("Move back to Active") { move(card, past: false) }
        }
    }

    private func killTarget(_ card: DenseMapList.Card) -> KillCard? {
        let live = card.sessions.flatMap { [$0.id] + $0.predecessors }.filter(model.isLive)
        return live.isEmpty ? nil : KillCard(card: card, sessions: live)
    }

    private func move(_ card: DenseMapList.Card, past: Bool) { model.moveCard(card, past: past) }

    /// A session's right-click actions, as the deleted map pebble had them (sidebar row menu, tucked handle).
    @ViewBuilder private func sessionMenu(_ id: String) -> some View {
        Button("Open in Split") { splitSession(id) }
        Button("Open Terminal") { openSession(id) }
        if let meta = model.sessions.first(where: { $0.id == id }) {
            if model.liveSession(id) != nil,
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
                guard [.failed, .stalled].contains(s.status.state), !status.needsAttention else { return s }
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

    /// The card's row status (`WorkRow`).
    static func status(_ card: DenseMapList.Card) -> ChainStatus? {
        WorkRow.status(of: card.sessions)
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

extension AppModel {
    /// A top-level row's status and latest-activity line, with its open question filled in.
    func sessionRow(_ card: DenseMapList.Card, action: (String) -> MapCurrentAction? = { _ in nil }) -> WorkRow? {
        let question = AgentMapDenseList.latestQuestion(card, handoffs: assistantQuestions, prose: proseQuestions)
        return WorkRow.of(card.sessions, question: question.map { OutputInbox.preview($0.text) }, action: action)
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

@MainActor private func filterChip(_ title: String, count: Int, on: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        HStack(spacing: 5) {
            Text(title).font(.system(size: 12, weight: on ? .semibold : .regular)).lineLimit(1)
                .foregroundStyle(AgentMapStyle.label)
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
                    if active { Text(ChainStatus.of(session).label) }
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
