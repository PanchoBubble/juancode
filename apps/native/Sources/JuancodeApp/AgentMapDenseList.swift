import SwiftUI
import JuancodeCore
import JuancodeServices
import JuancodeWire

/// Dense list H: the only Agents at work view (juancode-jx9m.16).
struct AgentMapDenseList: View {
    let map: AgentMap
    let groups: [MapProjects.Group]
    let selected: String?
    var openSession: (String) -> Void
    /// A click on empty list space, as on the canvas map: tucks the open session panel.
    var backgroundTap: () -> Void = {}
    static let watchedStorageKey = "agentMap.watchedCards"

    @Environment(AppModel.self) private var model
    @AppStorage("agentMap.liveOnly") private var liveOnly = false
    @AppStorage(Self.watchedStorageKey) private var watchedRaw = "[]"
    @State private var browser: DenseMapList.Card?
    @State private var replying: QuestionItem?
    /// How many day groups of Older are open; "Show <day>" opens one more (juancode-jx9m.14).
    @State private var olderDays = 2
    @State private var hoveredCardId: String?
    /// A session menu's Hand Off… / Kill… / Delete… awaiting the same confirmation the sidebar asks.
    @State private var handingOff: SessionMeta?
    @State private var killing: SessionMeta?
    @State private var deleting: SessionMeta?
    @Namespace private var cardLayout

    var body: some View {
        let sessions = model.resultSessions
        let updatedById = Dictionary(sessions.map { ($0.id, $0.updatedAt) }, uniquingKeysWith: max)
        let watchedIds = DenseMapList.decodeWatched(watchedRaw)
        let raw = DenseMapList.layout(
            map: map,
            unfilteredMap: model.agentMap,
            sessions: sessions,
            chains: model.chains,
            activities: model.activities,
            project: model.agentMapProject,
            liveOnly: liveOnly,
            selected: selected,
            watched: watchedIds,
            // Every older card; the view pages them by day.
            olderLimit: .max,
            controlDir: OraclePaths.controlDir,
            projectOf: model.repoRoot(forSession:),
            recency: model.restingRecency
        )
        let layout = Self.settled(raw, statuses: ChainStatus.all(in: model.agentMap))
        let allCards = layout.watched + layout.live + layout.older
        let sections = Dictionary(grouping: layout.live) { card in
            DenseMapList.isCompleted(
                card,
                hasPendingQuestion: Self.latestQuestion(card, handoffs: model.assistantQuestions, prose: model.proseQuestions) != nil
            )
        }
        let active = sections[false] ?? []
        let completed = sections[true] ?? []
        GeometryReader { geometry in
            let columns = max(1, Int(max(0, geometry.size.width - 16) / 204))
            let width = max(0, (geometry.size.width - 24 - Double(columns - 1) * 8) / Double(columns))
            ScrollViewReader { scroller in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !layout.watched.isEmpty {
                        HStack(spacing: 5) {
                            Image(systemName: "eye.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(WorkspaceTheme.accent)
                            Text("Watching").font(.system(size: 13, weight: .semibold))
                        }.padding(.bottom, 2)
                        rows(layout.watched.filter { !Self.isSolo($0) }, columns: columns, width: width, updatedById: updatedById, isWatched: true)
                        rows(layout.watched.filter(Self.isSolo), columns: columns, width: width, updatedById: updatedById, isWatched: true)
                    }
                    HStack {
                        Text("Agents at work").font(.system(size: 13, weight: .semibold))
                        Spacer()
                        AgentMapHistoryButton(title: "History")
                    }.padding(.top, layout.watched.isEmpty ? 0 : 8).padding(.bottom, 4)
                    // Solo cards are slim: give them their own rows so they never pair with a tall swarm card.
                    rows(active.filter { !Self.isSolo($0) }, columns: columns, width: width, updatedById: updatedById)
                    rows(active.filter(Self.isSolo), columns: columns, width: width, updatedById: updatedById)
                    if !completed.isEmpty {
                        sectionHeader("Completed")
                        rows(completed, columns: columns, width: width, updatedById: updatedById, forceCompact: true)
                    }
                    if !layout.older.isEmpty {
                        older(layout.older, updatedById: updatedById)
                    }
                    if layout.watched.isEmpty && layout.live.isEmpty && layout.older.isEmpty {
                        Text("No sessions in this view").foregroundStyle(AgentMapStyle.labelDim).padding(.vertical, 24)
                    }
                }.padding(12).padding(.top, 30)
                    // Animate only structural card/section membership changes, not live activity ticks.
                    .animation(.snappy, value: [layout.watched.map(\.id), active.map(\.id), completed.map(\.id)])
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .topLeading)
                    // Behind the cards, so they keep their own clicks.
                    .background {
                        Button(action: backgroundTap) { Color.clear.contentShape(Rectangle()) }
                            .buttonStyle(.plain).focusable(false).accessibilityHidden(true)
                    }
            }
            // A reveal (Feedback's new session, Needs you, a sidebar pick) lands on its card,
            // also when the card only appears after the request.
            .onChange(of: allCards.first { $0.contains(sessionId: selected) }?.id, initial: true) { _, id in
                if let id { withAnimation(.snappy) { scroller.scrollTo(id) } }
            }
            .onChange(of: Self.focusedCard(model.agentMapFocusScope, cards: allCards, groups: groups)) { _, id in
                if let id { withAnimation(.snappy) { scroller.scrollTo(id, anchor: .top) } }
            }
            }
        }
        .font(.system(size: 11)).foregroundStyle(AgentMapStyle.label)
        .background(AgentMapStyle.canvas)
        .onChange(of: model.agentMapProject) { _, _ in olderDays = 2 }
        .sheet(item: $browser) { card in
            // Resolve again while open so status and membership follow the live map.
            AgentMapSwarmBrowser(card: allCards.first { $0.id == card.id } ?? settledCard(card),
                                 projects: projects, selected: selected, openSession: openSession)
        }
        .sheet(item: $replying) { question in
            switch question.source {
            case let .handoff(handoff): WorkspaceReplyModal(question: handoff, openSession: openSession)
            case .prose: ProseReplySheet(question: question, openSession: openSession)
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
    }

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

    // MARK: Older, by day (design sidebar-collapsed-history-status.fig, 'Older list / A · by day, chains stacked')

    /// Older cards under day headers, newest day first, the list's recency order kept inside each day.
    static func olderDays(_ cards: [DenseMapList.Card], updated: (DenseMapList.Card) -> Int,
                          calendar: Calendar = .current) -> [(day: Int, cards: [DenseMapList.Card])] {
        var order: [Int] = []
        var byDay: [Int: [DenseMapList.Card]] = [:]
        for card in cards {
            let day = Int(calendar.startOfDay(for: Date(timeIntervalSince1970: Double(updated(card)) / 1000)).timeIntervalSince1970 * 1000)
            if byDay[day] == nil { order.append(day) }
            byDay[day, default: []].append(card)
        }
        return order.sorted(by: >).map { ($0, byDay[$0] ?? []) }
    }

    /// Today, Yesterday, a weekday within the last week, else the date.
    static func dayLabel(_ day: Int, now: Date = .now, calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: Double(day) / 1000)
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case 0: return "Today"
        case 1: return "Yesterday"
        case 2..<7: return date.formatted(.dateTime.weekday(.wide))
        default: return date.formatted(date: .abbreviated, time: .omitted)
        }
    }

    private func updated(_ card: DenseMapList.Card, updatedById: [String: Int]) -> Int {
        let sessionUpdated = card.sessions.flatMap { [$0.id] + $0.predecessors }.compactMap { updatedById[$0] }.max() ?? 0
        return max(sessionUpdated, card.updatedAt)
    }

    @ViewBuilder private func older(_ cards: [DenseMapList.Card], updatedById: [String: Int]) -> some View {
        let days = Self.olderDays(cards) { updated($0, updatedById: updatedById) }
        // A selected older card always shows: open the days up to its own.
        let selectedDay = days.firstIndex { $0.cards.contains { $0.contains(sessionId: selected) } } ?? 0
        let open = max(olderDays, selectedDay + 1)
        let chains = cards.filter { !Self.isSolo($0) }
        HStack {
            Text("Older").font(.system(size: 12, weight: .semibold)).foregroundStyle(AgentMapStyle.labelDim)
            Spacer()
            Text("\(chains.count) chain\(chains.count == 1 ? "" : "s") · \(cards.reduce(0) { $0 + $1.sessions.count }) sessions")
                .font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
        }.padding(.top, 8)
        ForEach(days.prefix(open), id: \.day) { group in
            dayHeader(Self.dayLabel(group.day))
            ForEach(group.cards) { card in
                Group {
                    if Self.isSolo(card) { olderSessionRow(card, updatedById: updatedById) } else { olderChainCard(card, updatedById: updatedById) }
                }.id(card.id)
            }
        }
        if days.count > open {
            let rest = days.dropFirst(open)
            dayHeader("Earlier · \(rest.reduce(0) { $0 + $1.cards.count })")
            let next = rest.first!
            Button("Show \(Self.dayLabel(next.day)) (\(next.cards.count)) ›") { olderDays = open + 1 }
                .buttonStyle(.plain)
                .foregroundStyle(WorkspaceTheme.accent)
                .font(.system(size: 12, weight: .semibold))
                .hintTarget { olderDays = open + 1 }
        }
    }

    private func dayHeader(_ title: String) -> some View {
        Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(1)
            .foregroundStyle(AgentMapStyle.labelDim).padding(.top, 6)
    }

    private func statusColor(_ status: ChainStatus?) -> Color {
        switch status {
        case .needsYou?, .blocked?: AgentMapStyle.color(.needsYou)
        case .done(endedEarly: true)?: AgentMapStyle.color(.exited)
        case .working?: AgentMapStyle.color(.working)
        case .done?, nil: AgentMapStyle.color(.done)
        }
    }

    /// A single closed session: a bare 28pt row, no fill or border, its project on the right.
    private func olderSessionRow(_ card: DenseMapList.Card, updatedById: [String: Int]) -> some View {
        let status = Self.status(card)
        let isSelected = card.contains(sessionId: selected)
        return Button { openCard(card) } label: {
            HStack(spacing: 7) {
                statusIcon(status).font(.system(size: 12)).foregroundStyle(statusColor(status)).frame(width: 14)
                Text(card.title).font(.system(size: 12)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Text(status == .done(endedEarly: true) ? "ended early" : origin(card)).lineLimit(1)
                    .font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                age(card, updatedById: updatedById)
            }
            .padding(.horizontal, 10).frame(height: 28).contentShape(Rectangle())
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(isSelected ? AgentMapStyle.leadRing : .clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain).mapHintTarget(card.id) { openCard(card) }
        .contextMenu { watchMenu(card) }
    }

    private static let chainFill = Color(red: 0x16 / 255, green: 0x23 / 255, blue: 0x2A / 255)
    private static let chainEdge = Color(red: 0x2C / 255, green: 0x5A / 255, blue: 0x6E / 255)
    private static let sheetFill = Color(red: 0x14 / 255, green: 0x1A / 255, blue: 0x1E / 255)
    private static let sheetEdge = Color(red: 0x1E / 255, green: 0x3A / 255, blue: 0x48 / 255)
    private static let chainInk = Color(red: 0x64 / 255, green: 0xD2 / 255, blue: 0xFF / 255)

    /// A closed chain: a tinted card with two sheets behind it, one dot per member in its final state,
    /// and "Chain · N sessions" spelled out.
    private func olderChainCard(_ card: DenseMapList.Card, updatedById: [String: Int]) -> some View {
        let statuses = card.sessions.map { ChainStatus.of($0) }
        let attention = statuses.filter(\.needsAttention).count
        let early = statuses.filter { $0 == .done(endedEarly: true) }.count
        let summary = attention > 0 ? "\(attention) need you or blocked" : early > 0 ? "\(early) ended early" : "all done"
        let detail = ["Chain · \(card.sessions.count) session\(card.sessions.count == 1 ? "" : "s")", summary, origin(card)]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let isSelected = card.contains(sessionId: selected)
        let shape = RoundedRectangle(cornerRadius: 7)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button { openCard(card) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "link").font(.system(size: 11, weight: .semibold)).foregroundStyle(Self.chainInk)
                        Text(card.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        age(card, updatedById: updatedById)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).mapHintTarget(card.id) { openCard(card) }
                Button { browser = card } label: {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AgentMapStyle.labelDim).frame(width: 16, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Browse \(card.sessions.count) sessions in \(card.title)")
                .accessibilityLabel("Browse \(card.title), \(card.sessions.count) sessions")
                .mapHintTarget("swarm-sessions:\(card.chain ?? card.sessions.first?.id ?? card.id)") { browser = card }
            }
            HStack(spacing: 5) {
                HStack(spacing: 2) {
                    ForEach(Array(zip(card.sessions, statuses).prefix(16)), id: \.0.id) { session, status in
                        Circle().fill(statusColor(status)).frame(width: 7, height: 7)
                            .help("\(session.title) · \(status.label)")
                    }
                }
                Text(detail).font(.system(size: 10)).lineLimit(1)
                    .foregroundStyle(attention > 0 ? AgentMapStyle.color(.needsYou) : AgentMapStyle.labelDim)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.chainFill, in: shape)
        .overlay(shape.stroke(isSelected ? AgentMapStyle.leadRing : Self.chainEdge, lineWidth: isSelected ? 1.5 : 1))
        .background {
            ZStack {
                shape.fill(Self.sheetFill).overlay(shape.stroke(Self.sheetEdge)).offset(x: 6, y: 6)
                shape.fill(Self.sheetFill).overlay(shape.stroke(Self.sheetEdge)).offset(x: 3, y: 3)
            }
        }
        .padding(.trailing, 6).padding(.bottom, 6)
        .contextMenu { watchMenu(card) }
    }

    @ViewBuilder private func watchMenu(_ card: DenseMapList.Card, isWatched: Bool = false) -> some View {
        if let id = card.terminalSessionId ?? card.sessions.first?.id {
            sessionMenu(id)
            Divider()
        }
        Button { toggleWatch(card) } label: {
            Label(isWatched ? "Stop watching" : "Watch", systemImage: isWatched ? "eye.slash" : "eye")
        }
    }

    /// A session's right-click actions, as the deleted map pebble had them (sidebar row menu, tucked handle).
    @ViewBuilder private func sessionMenu(_ id: String) -> some View {
        if let meta = model.sessions.first(where: { $0.id == id }) {
            Text(meta.title)
            if model.splitTarget(for: id) != nil {
                Button("Open in Split") { model.openInSplit(id) }
            }
            Button("Open Terminal") { openSession(id) }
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

    private func sectionHeader(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .semibold))
            .foregroundStyle(AgentMapStyle.labelDim)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
    }

    private var projects: [String: String] {
        var projects = groups.reduce(into: [String: String]()) { $0.merge($1.sessionProjects) { a, _ in a } }
        let allSessions = model.resultSessions
        for session in browser?.sessions ?? [] where projects[session.id] == nil {
            if let meta = allSessions.first(where: { $0.id == session.id }),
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

    private func latestReply(_ card: DenseMapList.Card) -> AttentionItem? {
        let ids = Set(card.sessions.flatMap { [$0.id] + $0.predecessors })
        return model.savedResults.filter { ids.contains($0.sessionId) && $0.result != nil }
            .max { $0.createdAt < $1.createdAt }
    }

    /// A crash the chain moved past needs nothing: a grey exited shell, as on the map (juancode-jx9m.15).
    static func settled(_ layout: DenseMapList.Layout, statuses: [String: ChainStatus]) -> DenseMapList.Layout {
        func card(_ c: DenseMapList.Card) -> DenseMapList.Card {
            var c = c
            c.sessions = c.sessions.map { s in
                guard s.status.state == .failed, statuses[s.id] == .done(endedEarly: true) else { return s }
                var s = s
                s.status = MapStatus(state: .exited, processGone: true)
                return s
            }
            return c
        }
        var out = layout
        out.watched = layout.watched.map(card)
        out.live = layout.live.map(card)
        out.older = layout.older.map(card)
        return out
    }

    /// The card's most urgent chain status (needs you, blocked, working, done, ended early).
    static func status(_ card: DenseMapList.Card) -> ChainStatus? {
        ChainStatus.rollup(card.sessions.map { ChainStatus.of($0) })
    }

    static func isSolo(_ card: DenseMapList.Card) -> Bool { card.chain == nil && card.sessions.count == 1 }

    /// Cards in a row share the tallest card's height; a short last row stretches across the width.
    private func rows(_ cards: [DenseMapList.Card], columns: Int, width: Double,
                      updatedById: [String: Int], forceCompact: Bool = false, isWatched: Bool = false) -> some View {
        ForEach(Array(stride(from: 0, to: cards.count, by: columns)), id: \.self) { start in
            HStack(alignment: .top, spacing: 8) {
                ForEach(cards[start..<min(start + columns, cards.count)]) { card in
                    // Rows are rebuilt on reorder; this lets a card slide to its new row instead of popping.
                    cardView(card, width: width, updatedById: updatedById, forceCompact: forceCompact, isWatched: isWatched)
                        .matchedGeometryEffect(id: card.id, in: cardLayout)
                        .id(card.id)
                }
            }.fixedSize(horizontal: false, vertical: true)
        }
    }

    private func toggleWatch(_ card: DenseMapList.Card) {
        let updated = DenseMapList.toggleWatched(card, in: DenseMapList.decodeWatched(watchedRaw), chains: model.chains)
        watchedRaw = DenseMapList.encodeWatched(updated)
    }

    private func watchButton(_ card: DenseMapList.Card, isWatched: Bool) -> some View {
        let hovered = hoveredCardId == card.id
        return Button { toggleWatch(card) } label: {
            Image(systemName: isWatched ? "eye.fill" : "eye")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isWatched ? WorkspaceTheme.accent : AgentMapStyle.labelDim)
                .opacity(isWatched ? 1 : (hovered ? 0.9 : 0.35))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isWatched ? "Stop watching \(card.title)" : "Watch \(card.title)")
        .accessibilityLabel(isWatched ? "Stop watching \(card.title)" : "Watch \(card.title)")
        .accessibilityIdentifier("dense-map.watch.\(card.id)")
    }

    private func cardView(_ card: DenseMapList.Card, width: Double,
                          updatedById: [String: Int], forceCompact: Bool = false, isWatched: Bool = false) -> some View {
        let pending = Self.latestQuestion(card, handoffs: model.assistantQuestions, prose: model.proseQuestions)
        let status = Self.status(card)
        let needs = !forceCompact && (pending != nil || status?.needsAttention == true)
        let isSelected = card.contains(sessionId: selected)
        let isCompleted = DenseMapList.isCompleted(card, hasPendingQuestion: needs)
        return Group {
            if Self.isSolo(card), let session = card.sessions.first {
                let dimmed = !isWatched && (forceCompact || isCompleted) && !isSelected
                HStack(spacing: 4) {
                    Button { openSession(session.id) } label: {
                        HStack(spacing: 7) {
                            AgentMapListSessionIcon(session: session, size: 22, interactive: false, open: { openSession(session.id) })
                            Text(session.title).fontWeight(.medium).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                            age(card, updatedById: updatedById)
                        }.padding(.leading, 8).padding(.vertical, 8).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).mapHintTarget(card.id) { openSession(session.id) }
                    watchButton(card, isWatched: isWatched).padding(.trailing, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(cardBackground(needs), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(isSelected ? AgentMapStyle.leadRing : AgentMapStyle.cellEdge,
                                                                 lineWidth: isSelected ? 1.5 : 1))
                .opacity(dimmed ? 0.65 : 1)
            } else if !isWatched && (forceCompact || isCompleted) {
                HStack(spacing: 4) {
                    Button { openCard(card) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Label { Text(card.title) } icon: { statusIcon(status) }
                                .font(.system(size: 12, weight: .medium)).lineLimit(1)
                            if isSelected, card.sessions.count > 1, let open = selectedMember(in: card) {
                                Text(open.title).font(.system(size: 10)).foregroundStyle(AgentMapStyle.label).lineLimit(1)
                            }
                            HStack(spacing: 3) {
                                Text("\(card.finished.count)/\(card.sessions.count) · Closed").lineLimit(1)
                                age(card, updatedById: updatedById)
                            }.font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).contentShape(Rectangle())
                    }.buttonStyle(.plain).mapHintTarget(card.id) { openCard(card) }
                    watchButton(card, isWatched: isWatched)
                    Button { browser = card } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isSelected ? WorkspaceTheme.accent : AgentMapStyle.labelDim)
                            .frame(width: 20, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Browse \(card.sessions.count) sessions in \(card.title)")
                    .accessibilityLabel("Browse \(card.title), \(card.sessions.count) sessions")
                    .mapHintTarget("swarm-sessions:\(card.chain ?? card.sessions.first?.id ?? card.id)") { browser = card }
                }
                .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(cardBackground(false), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(isSelected ? AgentMapStyle.leadRing : AgentMapStyle.cellEdge,
                                                                 lineWidth: isSelected ? 1.5 : 1))
                .opacity(isSelected ? 1 : 0.65)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 4) {
                        Button { openCard(card) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 3) {
                                    let running = card.sessions.filter(DenseMapList.isWorking).count
                                    (Text(origin(card)) + Text(running > 0 ? (origin(card).isEmpty ? "\(running)" : " · \(running)") : "").foregroundColor(AgentMapStyle.color(.working)))
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                    age(card, updatedById: updatedById)
                                }.font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                                Text(card.title).font(.system(size: 12, weight: .medium)).lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).mapHintTarget(card.id) { openCard(card) }
                        watchButton(card, isWatched: isWatched)
                    }
                    if let question = pending {
                        Button { reply(question) } label: {
                            HStack(alignment: .top, spacing: 6) {
                                Circle().fill(AgentMapStyle.color(.needsYou)).frame(width: 8, height: 8).padding(.top, 3)
                                Text(question.text).lineLimit(3).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                            }.padding(6).background(AgentMapStyle.color(.needsYou).opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
                        }.buttonStyle(.plain).foregroundStyle(AgentMapStyle.color(.needsYou))
                            .mapHintTarget("question:\(question.id)") { reply(question) }
                    } else if let terminal = card.sessions.first(where: { $0.status.state == .needsYou }) {
                        Button("Needs you · Answer in terminal") { openSession(terminal.id) }
                            .buttonStyle(.plain).foregroundStyle(AgentMapStyle.color(.needsYou))
                            .mapHintTarget("terminal-prompt:\(terminal.id)") { openSession(terminal.id) }
                    } else if let blocked = card.sessions.first(where: { ChainStatus.of($0).reason != nil }),
                              let reason = ChainStatus.of(blocked).reason {
                        HStack(alignment: .top, spacing: 4) {
                            Button { openSession(blocked.id) } label: {
                                Text("Blocked · \(reason)").lineLimit(2).multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(.plain).foregroundStyle(AgentMapStyle.color(.needsYou))
                                .help(blocked.title)
                                .mapHintTarget("blocked:\(blocked.id)") { openSession(blocked.id) }
                            // A failure with nothing to do folds into Done (juancode-jx9m.15).
                            if blocked.status.state == .failed {
                                WorkspaceIconButton(label: "Acknowledge: nothing to do", systemImage: "xmark") {
                                    model.acknowledgeFailure(blocked.id)
                                }
                            }
                        }
                    } else if let item = latestReply(card), let result = item.result {
                        // The inbox line opens the swarm's orchestrator, like the card title, not the saved transcript.
                        Button { openCard(card) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Inbox · \(Providers.spec(for: result.session.provider).label)").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                                Text(OutputInbox.orPlaceholder(OutputInbox.preview(result.output))).lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                            }.padding(6).background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 5))
                        }.buttonStyle(.plain).mapHintTarget("output:\(item.id)") { openCard(card) }
                    } else {
                        let running = card.sessions.filter(DenseMapList.isWorking).count
                        Text(running > 0 ? "\(running) running" : (card.active.isEmpty ? "Done" : "\(card.active.count) active"))
                            .foregroundStyle(AgentMapStyle.labelDim)
                    }
                    Spacer(minLength: 0)
                    footer(card, width: width - 20)
                }
                .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(cardBackground(needs), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(isSelected
                    ? AgentMapStyle.leadRing : needs ? AgentMapStyle.color(.needsYou).opacity(0.3) : AgentMapStyle.cellEdge,
                    lineWidth: isSelected ? 1.5 : 1))
            }
        }
        .onHover { hovering in
            if hovering {
                hoveredCardId = card.id
            } else if hoveredCardId == card.id {
                hoveredCardId = nil
            }
        }
        .contextMenu { watchMenu(card, isWatched: isWatched) }
    }

    /// Closed cards: Done, grey ended early, or the attention colour when something still needs acting on.
    @ViewBuilder private func statusIcon(_ status: ChainStatus?) -> some View {
        switch status {
        case .needsYou?, .blocked?:
            Image(systemName: "exclamationmark.octagon").foregroundStyle(AgentMapStyle.color(.needsYou)).help(status?.reason ?? "Needs you")
        case .done(endedEarly: true)?:
            Image(systemName: "minus.circle").foregroundStyle(AgentMapStyle.color(.exited)).help("Ended early")
        default:
            Image(systemName: "checkmark")
        }
    }

    private func selectedMember(in card: DenseMapList.Card) -> MapSession? {
        guard let selected else { return nil }
        return card.sessions.first { $0.id == selected || $0.predecessors.contains(selected) }
    }

    private func footer(_ card: DenseMapList.Card, width: Double) -> some View {
        let progress = "\(card.finished.count)/\(card.sessions.count) done"
        let progressWidth = ((progress + " ›") as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)]).width
        // Card order keeps the orchestrator first and prioritizes active children.
        let shown = card.children.prefix(DenseMapList.childSlots(width: width, progressWidth: progressWidth))
        return HStack(spacing: 3) {
            if let lead = card.sessions.first {
                AgentMapListSessionIcon(session: lead, size: 26, ringState: card.leadState, open: { openSession(lead.id) })
                    .contextMenu { sessionMenu(lead.id) }
            }
            ForEach(Array(shown)) { session in
                AgentMapListSessionIcon(session: session, size: 14, open: { openSession(session.id) })
                    .contextMenu { sessionMenu(session.id) }
            }
            Spacer(minLength: 3)
            Button { browser = card } label: {
                Text(progress + " ›").font(.system(size: 11, weight: .semibold)).lineLimit(1).fixedSize()
            }
            .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.accent)
            .accessibilityLabel("Browse \(card.title), \(progress)")
            .mapHintTarget("swarm-sessions:\(card.chain ?? card.sessions.first?.id ?? card.id)") { browser = card }
        }
    }

    private func origin(_ card: DenseMapList.Card) -> String {
        let count = Set(card.sessions.compactMap { projects[$0.id] }).count
        let group = groups.first { group in card.sessions.first.map { group.sessions.contains($0.id) } ?? false }
        let source = group?.origin != nil ? "Oracle" : group?.project.map(MapProjects.name)
        return [source, count > 1 ? "\(count) projects" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    private func age(_ card: DenseMapList.Card, updatedById: [String: Int]) -> some View {
        let sessionUpdated = card.sessions.flatMap { [$0.id] + $0.predecessors }.compactMap { updatedById[$0] }.max()
        let updated = [sessionUpdated, card.updatedAt > 0 ? card.updatedAt : nil].compactMap { $0 }.max()
        return Text(updated.map { shortAge($0) } ?? "").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim).fixedSize()
    }

    private func cardBackground(_ needs: Bool) -> Color {
        needs ? Color(red: 42 / 255, green: 32 / 255, blue: 25 / 255) : Color(red: 33 / 255, green: 31 / 255, blue: 34 / 255)
    }

    private func reply(_ question: AgentMapQuestion) {
        switch question.kind {
        case let .handoff(handoff): replying = QuestionItem(handoff)
        case let .prose(id, prose): replying = QuestionItem(sessionId: id, prose)
        }
    }

    private func openCard(_ card: DenseMapList.Card) {
        if let id = card.terminalSessionId ?? card.sessions.first?.id { openSession(id) }
    }
}

struct AgentMapListSessionIcon: View {
    let session: MapSession
    var size: Double = 14
    var interactive = true
    /// The ring's state when it stands for more than this session (a swarm lead shows its card's state).
    var ringState: MapState?
    var open: () -> Void
    @State private var hovering = false
    @Environment(AppModel.self) private var model

    static func tooltip(_ session: MapSession, metadata: [SessionMeta]) -> String {
        let meta = metadata.first { $0.id == session.id }
        let provider = Providers.spec(for: session.provider).label
        let modelName = meta?.usage?.model ?? meta?.pinnedModel
        return "\(provider)\(modelName.map { " · " + $0 } ?? "") · \(AgentMapStyle.name(session.status.state))\n\(session.title)"
    }

    var body: some View {
        let tooltip = Self.tooltip(session, metadata: model.resultSessions)
        let mark = ProviderIcon(provider: session.provider, size: size * 0.57, tint: AgentMapStyle.providerInk, help: tooltip)
                .frame(width: size, height: size)
                .background(AgentMapStyle.core, in: Circle())
                .overlay(Circle().fill(.white.opacity(hovering ? 0.25 : 0)).allowsHitTesting(false))
                .overlay(Circle().stroke(AgentMapStyle.color(ringState ?? session.status.state), lineWidth: size > 14 ? 2 : 1.5))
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

struct AgentMapSwarmBrowser: View {
    let card: DenseMapList.Card
    let projects: [String: String]
    var selected: String? = nil
    var openSession: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var filter = Filter.all
    @State private var expanded = false

    enum Filter: String, CaseIterable { case all = "All", needsYou = "Needs you", running = "Running", finished = "Done" }

    static func collapsibleFinished(in card: DenseMapList.Card) -> [MapSession] {
        card.sessions.filter { DenseMapList.isFinished($0) && $0.status.processGone }
    }

    static func visibleSessions(in card: DenseMapList.Card, filter: Filter, expanded: Bool) -> [MapSession] {
        let showAll = expanded || DenseMapList.isCompleted(card)
        func sortRank(_ session: MapSession) -> Int {
            if !DenseMapList.isFinished(session) { return 0 }
            return session.status.processGone ? 2 : 1
        }
        return card.sessions.filter { session in
            switch filter {
            case .all: showAll || !DenseMapList.isFinished(session) || !session.status.processGone
            case .running: session.status.state == .working || session.status.state == .starting
            case .needsYou: session.status.state == .needsYou
            case .finished: DenseMapList.isFinished(session)
            }
        }.sorted { sortRank($0) < sortRank($1) }
    }

    private var shown: [MapSession] {
        Self.visibleSessions(in: card, filter: filter, expanded: expanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(card.title).font(.system(size: 16, weight: .semibold)).lineLimit(2)
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("Close swarm sessions")
            }
            Text("\(Set(card.sessions.compactMap { projects[$0.id] }).count) projects · \(card.sessions.count) sessions")
                .foregroundStyle(AgentMapStyle.labelDim)
            Picker("Status", selection: $filter) {
                ForEach(Filter.allCases, id: \.self) { Text("\($0.rawValue) \(count($0))").tag($0) }
            }.pickerStyle(.segmented)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    let byProject = Dictionary(grouping: shown) { projects[$0.id] ?? "" }
                    ForEach(byProject.keys.sorted(), id: \.self) { project in
                        HStack {
                            Text(project.isEmpty ? "Oracle / other" : MapProjects.name(project)).fontWeight(.semibold)
                            Spacer()
                            let members = card.sessions.filter { (projects[$0.id] ?? "") == project }
                            let done = members.filter { DenseMapList.isFinished($0) }.count
                            Text("\(members.count - done) active · \(done) done").foregroundStyle(AgentMapStyle.labelDim).font(.system(size: 10))
                        }.padding(.top, 4)
                        ForEach(byProject[project] ?? []) { session in row(session) }
                    }
                    if shown.isEmpty { Text("No sessions match this filter").foregroundStyle(AgentMapStyle.labelDim).padding(.vertical, 16) }
                    let collapsible = Self.collapsibleFinished(in: card)
                    if filter == .all && !DenseMapList.isCompleted(card) && !collapsible.isEmpty {
                        Button(expanded ? "Hide \(collapsible.count) finished sessions" : "Show \(collapsible.count) finished sessions") { expanded.toggle() }
                            .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.accent).padding(.vertical, 5)
                    }
                }
            }
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(16).frame(width: 432, height: 560)
        .font(.system(size: 11)).foregroundStyle(AgentMapStyle.label).background(WorkspaceTheme.panel)
    }

    private func row(_ session: MapSession) -> some View {
        let isSelected = selected != nil && (session.id == selected || session.predecessors.contains(selected!))
        return Button { dismiss(); openSession(session.id) } label: {
            HStack(spacing: 8) {
                AgentMapListSessionIcon(session: session, interactive: false, open: {})
                Text(session.title + (session.role == "orchestrator" ? " · Lead" : ""))
                    .lineLimit(2).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                Text(AgentMapStyle.name(session.status.state)).foregroundStyle(AgentMapStyle.color(session.status.state))
                if let meta = model.sessions.first(where: { $0.id == session.id }) {
                    Text(shortAge(meta.updatedAt)).foregroundStyle(AgentMapStyle.labelDim)
                }
            }.padding(8).background(.white.opacity(isSelected ? 0.09 : 0.04), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(isSelected ? AgentMapStyle.leadRing : .clear, lineWidth: 1.5))
        }.buttonStyle(.plain).mapHintTarget("session:\(session.id)") { dismiss(); openSession(session.id) }
    }

    private func count(_ filter: Filter) -> Int {
        switch filter {
        case .all: card.sessions.count
        case .running: card.sessions.filter { $0.status.state == .working || $0.status.state == .starting }.count
        case .needsYou: card.sessions.filter { $0.status.state == .needsYou }.count
        case .finished: card.finished.count
        }
    }
}
