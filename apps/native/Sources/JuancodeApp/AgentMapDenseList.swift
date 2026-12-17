import SwiftUI
import JuancodeCore
import JuancodeServices
import JuancodeWire

/// Dense list H. The canvas and its camera remain a separate presentation.
struct AgentMapDenseList: View {
    let map: AgentMap
    let groups: [MapProjects.Group]
    let selected: String?
    var openSession: (String) -> Void
    /// A click on empty list space, as on the canvas map: tucks the open session panel.
    var backgroundTap: () -> Void = {}
    @Environment(AppModel.self) private var model
    @State private var browser: DenseMapList.Card?
    @State private var replying: QuestionItem?

    var body: some View {
        let cards = DenseMapList.cards(map)
        let sections = Dictionary(grouping: cards) { card in
            card.sessions.allSatisfy(DenseMapList.isFinished)
                && Self.latestQuestion(card, handoffs: model.assistantQuestions, prose: model.proseQuestions) == nil
        }
        GeometryReader { geometry in
            let columns = max(1, Int(max(0, geometry.size.width - 16) / 204))
            let width = max(0, (geometry.size.width - 24 - Double(columns - 1) * 8) / Double(columns))
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Agents at work").font(.system(size: 13, weight: .semibold))
                        Spacer()
                        AgentMapHistoryButton(title: "History")
                    }.padding(.bottom, 4)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: columns), alignment: .leading, spacing: 8) {
                        ForEach(sections[false] ?? []) { card in
                            cardView(card, width: width)
                        }
                        if let completed = sections[true] {
                            Section {
                                ForEach(completed) { card in
                                    cardView(card, width: width)
                                }
                            } header: {
                                Text("Completed").font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(AgentMapStyle.labelDim)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.top, 8)
                            }
                        }
                    }
                    if cards.isEmpty {
                        Text("No sessions in this view").foregroundStyle(AgentMapStyle.labelDim).padding(.vertical, 24)
                    }
                }.padding(12).padding(.top, 30)
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .topLeading)
                    // Behind the cards, so they keep their own clicks.
                    .background {
                        Button(action: backgroundTap) { Color.clear.contentShape(Rectangle()) }
                            .buttonStyle(.plain).focusable(false).accessibilityHidden(true)
                    }
            }
        }
        .font(.system(size: 11)).foregroundStyle(AgentMapStyle.label)
        .background(AgentMapStyle.canvas)
        .sheet(item: $browser) { card in
            // Resolve again while open so status and membership follow the live map.
            AgentMapSwarmBrowser(card: cards.first { $0.id == card.id } ?? settledCard(card),
                                 projects: projects, openSession: openSession)
        }
        .sheet(item: $replying) { question in
            switch question.source {
            case let .handoff(handoff): WorkspaceReplyModal(question: handoff, openSession: openSession)
            case .prose: ProseReplySheet(question: question, openSession: openSession)
            }
        }
    }

    private var projects: [String: String] {
        var projects = groups.reduce(into: [String: String]()) { $0.merge($1.sessionProjects) { a, _ in a } }
        for session in browser?.sessions ?? [] where projects[session.id] == nil {
            if let meta = model.sessions.first(where: { $0.id == session.id }),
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

    @ViewBuilder private func cardView(_ card: DenseMapList.Card, width: Double) -> some View {
        let pending = Self.latestQuestion(card, handoffs: model.assistantQuestions, prose: model.proseQuestions)
        let needs = pending != nil || card.sessions.contains { $0.status.state == .needsYou }
        let solo = card.chain == nil && card.sessions.count == 1
        if solo, let session = card.sessions.first {
            Button { openSession(session.id) } label: {
                HStack(spacing: 7) {
                    AgentMapListSessionIcon(session: session, size: 22, interactive: false, open: { openSession(session.id) })
                    Text(session.title).fontWeight(.medium).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    age([session])
                }.padding(8)
            }
            .buttonStyle(.plain).mapHintTarget(card.id) { openSession(session.id) }
            .background(cardBackground(needs), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(card.sessions.contains { $0.id == selected } ? AgentMapStyle.leadRing : AgentMapStyle.cellEdge))
        } else if card.active.isEmpty && !needs {
            Button { openCard(card) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Label(card.title, systemImage: "checkmark").font(.system(size: 12, weight: .medium)).lineLimit(1)
                    HStack(spacing: 3) {
                        Text("\(card.finished.count)/\(card.sessions.count) · Closed").lineLimit(1)
                        age(card.sessions)
                    }.font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }.buttonStyle(.plain).mapHintTarget(card.id) { openCard(card) }
                .background(cardBackground(false), in: RoundedRectangle(cornerRadius: 8)).opacity(0.65)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Button { openCard(card) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 3) {
                            Text(origin(card)).lineLimit(1)
                            Spacer(minLength: 0)
                            age(card.sessions)
                        }.font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                        Text(card.title).font(.system(size: 12, weight: .medium)).lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                    }
                }.buttonStyle(.plain).mapHintTarget(card.id) { openCard(card) }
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
                } else if let item = latestReply(card), let result = item.result {
                    Button { model.openSavedOutput(id: item.id) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Inbox · \(Providers.spec(for: result.session.provider).label)").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                            Text(OutputInbox.orPlaceholder(OutputInbox.preview(result.output))).lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                        }.padding(6).background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 5))
                    }.buttonStyle(.plain).mapHintTarget("output:\(item.id)") { model.openSavedOutput(id: item.id) }
                } else {
                    let running = card.active.filter { $0.status.state == .working || $0.status.state == .starting }.count
                    Text(running > 0 ? "\(running) running" : "\(card.active.count) active")
                        .foregroundStyle(AgentMapStyle.labelDim)
                }
                footer(card, width: width - 20)
            }
            .padding(10).background(cardBackground(needs), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(card.sessions.contains { $0.id == selected }
                ? AgentMapStyle.leadRing : needs ? AgentMapStyle.color(.needsYou).opacity(0.3) : AgentMapStyle.cellEdge))
            .opacity(card.active.isEmpty ? 0.65 : 1)
        }
    }

    private func footer(_ card: DenseMapList.Card, width: Double) -> some View {
        let progress = "\(card.finished.count)/\(card.sessions.count) done"
        let progressWidth = ((progress + " ›") as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)]).width
        let fits = DenseMapList.fits(sessionCount: card.sessions.count, width: width, progressWidth: progressWidth)
        return HStack(spacing: 3) {
            if let lead = card.sessions.first {
                AgentMapListSessionIcon(session: lead, size: 22, open: { openSession(lead.id) })
            }
            if fits {
                ForEach(Array(card.sessions.dropFirst())) { session in
                    AgentMapListSessionIcon(session: session, size: 14, open: { openSession(session.id) })
                }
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
        let source = group?.origin != nil ? "Oracle" : group?.project.map(MapProjects.name) ?? "Swarm"
        let running = card.sessions.filter { $0.status.state == .working || $0.status.state == .starting }.count
        return count > 1 ? "\(source) · \(count) projects · \(running) running" : "\(source) · Swarm · \(running) running"
    }

    private func age(_ sessions: [MapSession]) -> some View {
        let ids = Set(sessions.map(\.id))
        let updated = model.sessions.filter { ids.contains($0.id) }.map(\.updatedAt).max()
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
        if let id = card.terminalSessionId { openSession(id) }
    }
}

struct AgentMapListSessionIcon: View {
    let session: MapSession
    var size: Double = 14
    var interactive = true
    var open: () -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        let meta = model.sessions.first { $0.id == session.id }
        let provider = Providers.spec(for: session.provider).label
        let modelName = meta?.usage?.model ?? meta?.pinnedModel
        let tooltip = "\(provider)\(modelName.map { " · " + $0 } ?? "") · \(AgentMapStyle.name(session.status.state))\n\(session.title)"
        let mark = ProviderIcon(provider: session.provider, size: size * 0.57, tint: AgentMapStyle.providerInk, help: tooltip)
                .frame(width: size, height: size)
                .background(AgentMapStyle.core, in: Circle())
                .overlay(Circle().stroke(AgentMapStyle.color(session.status.state), lineWidth: size > 14 ? 2 : 1.5))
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
    var openSession: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var filter = Filter.all
    @State private var expanded = false

    private enum Filter: String, CaseIterable { case all = "All", needsYou = "Needs you", running = "Running", finished = "Done" }

    private var shown: [MapSession] {
        card.sessions.filter { session in
            switch filter {
            case .all: expanded || !DenseMapList.isFinished(session)
            case .running: session.status.state == .working || session.status.state == .starting
            case .needsYou: session.status.state == .needsYou
            case .finished: DenseMapList.isFinished(session)
            }
        }.sorted { !DenseMapList.isFinished($0) && DenseMapList.isFinished($1) }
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
                    if filter == .all && !card.finished.isEmpty {
                        Button(expanded ? "Hide \(card.finished.count) finished sessions" : "Show \(card.finished.count) finished sessions") { expanded.toggle() }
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
        Button { dismiss(); openSession(session.id) } label: {
            HStack(spacing: 8) {
                AgentMapListSessionIcon(session: session, interactive: false, open: {})
                Text(session.title + (session.role == "orchestrator" ? " · Lead" : ""))
                    .lineLimit(2).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                Text(AgentMapStyle.name(session.status.state)).foregroundStyle(AgentMapStyle.color(session.status.state))
                if let meta = model.sessions.first(where: { $0.id == session.id }) {
                    Text(shortAge(meta.updatedAt)).foregroundStyle(AgentMapStyle.labelDim)
                }
            }.padding(8).background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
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
