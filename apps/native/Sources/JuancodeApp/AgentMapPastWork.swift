import JuancodeClient
import JuancodeCore
import JuancodeServices
import JuancodeWire
import SwiftUI

/// Every finished piece of work: search it, read what it did, continue it or add to it
/// (designs/list-view-split.fig, 'Past work' frames). Beside open panes the detail covers the list.
struct AgentMapPastWork: View {
    let entries: [PastWorkEntry]
    @Binding var target: PastWorkTarget?
    /// What the owner typed under each entry, kept by the list so leaving the page loses nothing.
    @Binding var drafts: [String: String]
    let stacked: Bool
    let projects: [String]
    let panes: [String]
    let openSession: (String) -> Void
    let splitSession: (String) -> Void
    let continueWork: (PastWorkEntry) -> Void
    /// Cards the owner moved here by hand, which offer the way back.
    let moved: Set<String>
    let moveBack: (DenseMapList.Card) -> Void

    enum Kind: String, CaseIterable { case all = "All", chains = "Chains", solo = "Solo" }

    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var kind = Kind.all
    @State private var unfinished = false
    /// Card id → where the search text was found, nil while not searching.
    @State private var matches: [String: String]?
    /// Rows shown per period before 'Show more'.
    @State private var limits: [PastWork.Period?: Int] = [:]
    @State private var sent: AddToWork.Sent?
    @FocusState private var searching: Bool

    var body: some View {
        let shown = filtered
        let picked = target?.card.flatMap { id in entries.first { $0.id == id } }
        HStack(spacing: 0) {
            if stacked, let picked {
                detail(picked)
            } else {
                list(shown, selected: stacked ? nil : (picked ?? shown.first)?.id)
                if !stacked {
                    Rectangle().fill(AgentMapStyle.groundEdge).frame(width: 1)
                    Group {
                        if let entry = picked ?? shown.first { detail(entry) } else { Color.clear }
                    }.frame(width: 460)
                }
            }
        }
        .onExitCommand(perform: back)
        .task(id: query) { await search() }
        .onAppear {
            model.pastWorkFind = { searching = true }
            if target?.card == nil { searching = true }
        }
        .onDisappear { model.pastWorkFind = nil }
    }

    private func back() {
        if stacked, target?.card != nil { target = PastWorkTarget() } else { target = nil }
    }

    // MARK: List

    private var filtered: [PastWorkEntry] {
        entries.filter { entry in
            (kind == .all || (kind == .chains) == (entry.card.chain != nil))
                && (!unfinished || entry.outcome.isUnfinished)
                && (matches == nil || matches?[entry.id] != nil)
        }
    }

    private func list(_ shown: [PastWorkEntry], selected: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                Button { target = nil } label: {
                    Label("Lanes", systemImage: "chevron.left").font(.system(size: 12, weight: .semibold)).foregroundStyle(WorkspaceTheme.accent)
                }.buttonStyle(.plain).clickCursor().mapHintTarget("lanes") { target = nil }
                Text("Past work").font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text("\(entries.count)").font(.system(size: 13)).foregroundStyle(AgentMapStyle.labelDim)
                Spacer()
                Text("Newest first").foregroundStyle(AgentMapStyle.labelDim)
            }
            searchField(shown.count)
            filters
            if let sent { sentLine(sent) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    let watched = shown.filter(\.watched)
                    if !watched.isEmpty { section(nil, watched, selected: selected) }
                    ForEach(PastWork.Period.allCases, id: \.self) { period in
                        let group = shown.filter { !$0.watched && PastWork.Period.of($0.createdAt) == period }
                        if !group.isEmpty { section(period, group, selected: selected) }
                    }
                    if shown.isEmpty {
                        Text(matches == nil ? "No finished work here yet" : "Nothing in past work mentions “\(query)”")
                            .foregroundStyle(AgentMapStyle.labelDim).padding(.vertical, 16)
                    }
                }.padding(.bottom, 16)
            }
        }
        .padding(.horizontal, stacked ? 14 : 20).padding(.top, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func searchField(_ count: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(AgentMapStyle.labelDim)
            TextField(stacked ? "Search past work" : "Search what was done, files, tickets, PRs or anything said", text: $query)
                .textFieldStyle(.plain).focused($searching)
            if matches != nil {
                Text("\(count) match\(count == 1 ? "" : "es")").font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim).fixedSize()
                WorkspaceIconButton(label: "Clear search", systemImage: "xmark") { query = "" }
            } else {
                Text("⌘F").font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
            }
        }
        .padding(.horizontal, 10).frame(height: 34).workspaceField(isFocused: searching)
    }

    private var filters: some View {
        let current = model.agentMapProject
        var chips = Array(projects.prefix(stacked ? 1 : 3))
        if let current, !chips.contains(current) { chips = Array(chips.dropLast()) + [current] }
        let rest = projects.filter { !chips.contains($0) }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                chip("All projects", on: current == nil) { model.agentMapProject = nil }
                ForEach(chips, id: \.self) { path in
                    chip(MapProjects.name(path), on: current == path) { model.agentMapProject = current == path ? nil : path }
                }
                if !rest.isEmpty {
                    Menu("+\(rest.count)") {
                        ForEach(rest, id: \.self) { path in Button(MapProjects.name(path)) { model.agentMapProject = path } }
                    }
                    .menuStyle(.button).buttonStyle(WorkButtonStyle()).menuIndicator(.hidden).fixedSize().help("More projects")
                }
                Divider().frame(height: 14)
                ForEach(Kind.allCases, id: \.self) { k in chip(k.rawValue, on: kind == k) { kind = k } }
                Divider().frame(height: 14)
                chip("Unfinished \(entries.count { $0.outcome.isUnfinished })", on: unfinished) { unfinished.toggle() }
                    .help("Ended early, stopped on a blocker, or its PR is still open")
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func chip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(WorkButtonStyle(kind: on ? .accent : .quiet))
            .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func sentLine(_ sent: AddToWork.Sent) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(AgentMapStyle.color(.done))
            Text(sent.text).lineLimit(1)
            Spacer(minLength: 4)
            Button("Open") { openSession(sent.session) }.buttonStyle(WorkButtonStyle(kind: .accent))
            WorkspaceIconButton(label: "Dismiss", systemImage: "xmark") { self.sent = nil }
        }.padding(.leading, 10).padding(.trailing, 4).frame(height: 34).modifier(WorkCard())
    }

    @ViewBuilder private func section(_ period: PastWork.Period?, _ group: [PastWorkEntry], selected: String?) -> some View {
        let label = period?.label ?? "Watched"
        let limit = matches != nil ? group.count : limits[period] ?? 8
        let cost = SessionUsageFormat.cost(group.compactMap(\.facts.cost).reduce(0, +))
        HStack(spacing: 6) {
            Text(label).font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(matches == nil ? "\(group.count)" : "\(group.count) match\(group.count == 1 ? "" : "es")").foregroundStyle(AgentMapStyle.labelDim)
            Spacer()
            if let cost, group.contains(where: { $0.facts.cost != nil }) {
                Text(cost).foregroundStyle(AgentMapStyle.labelDim).help("Estimated spend on this work")
            }
        }.padding(.top, 4)
        ForEach(group.prefix(limit)) { row($0, selected: $0.id == selected) }
        if group.count > limit {
            Button("Show \(min(30, group.count - limit)) more from \(label.lowercased())") { limits[period] = limit + 30 }
                .buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(WorkspaceTheme.accent).clickCursor().padding(.vertical, 4)
        }
    }

    private func row(_ entry: PastWorkEntry, selected: Bool) -> some View {
        let actions = PastWorkActions(continueWork: { continueWork(entry) },
                                      add: { target = PastWorkTarget(card: entry.id, composing: true) })
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                if let lead = entry.lead {
                    AgentMapListSessionIcon(session: lead, size: 24, interactive: false, open: {})
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(entry.card.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        if entry.card.sessions.count > 1 { LeadTag() }
                    }
                    if let found = matches?[entry.id], !found.isEmpty { snippet(found) }
                    else if let summary = entry.summary {
                        Text(summary).font(.system(size: 12)).foregroundStyle(AgentMapStyle.label.opacity(0.8)).lineLimit(1)
                    }
                    HStack(spacing: 5) {
                        PastWorkOrigin(entry: entry)
                        Text("·").foregroundStyle(AgentMapStyle.labelDim)
                        WorkFactsLine(facts: entry.facts)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .trailing, spacing: 8) {
                    HStack(spacing: 6) {
                        if !stacked { PastOutcomeLabel(outcome: entry.outcome) }
                        Text(shortAge(entry.createdAt)).foregroundStyle(AgentMapStyle.labelDim)
                    }.fixedSize()
                    if !stacked { actions }
                }
            }
            if stacked {
                HStack { PastOutcomeLabel(outcome: entry.outcome); Spacer(); actions }
            }
        }
        .padding(10).modifier(WorkCard(selected: selected))
        .contentShape(Rectangle())
        .onTapGesture { target = PastWorkTarget(card: entry.id) }
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { target = PastWorkTarget(card: entry.id) }
        .mapHintTarget("past:\(entry.id)") { target = PastWorkTarget(card: entry.id) }
        .pastWorkSplit(entry.lead?.id, split: splitSession,
                       moveBack: moved.contains(entry.id) ? { moveBack(entry.card) } : nil)
    }

    private func snippet(_ text: String) -> some View {
        parseSearchSnippet(text.replacingOccurrences(of: "\n", with: " ")).reduce(Text("")) { line, run in
            let part = Text(run.text)
            return Text("\(line)\(run.highlighted ? part.fontWeight(.semibold).foregroundStyle(WorkspaceTheme.accent) : part)")
        }.font(.system(size: 12)).foregroundStyle(AgentMapStyle.label.opacity(0.8)).lineLimit(1)
    }

    // MARK: Search

    /// Titles, tickets and final replies at once, then everything said, from the daemon's transcripts.
    private func search() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2 else { matches = nil; return }
        await Nap.ms(200)
        guard !Task.isCancelled else { return }
        var found: [String: String] = [:]
        for entry in entries {
            let names = [entry.card.title, entry.origin, entry.pr.map { "#\($0.number) \($0.title)" }] + tickets(entry)
                + entry.card.sessions.map(\.title)
            if let output = entry.reply?.result?.output, let hit = PastWork.excerpt(of: text, in: output) {
                found[entry.id] = hit
            } else if names.contains(where: { $0?.localizedCaseInsensitiveContains(text) == true }) {
                found[entry.id] = ""
            }
        }
        matches = found
        let hits = await model.searchSessionBodies(text)
        guard !Task.isCancelled else { return }
        for hit in hits {
            guard let entry = entries.first(where: { $0.card.contains(sessionId: hit.meta.id) }), found[entry.id]?.isEmpty != false else { continue }
            found[entry.id] = hit.snippet
        }
        matches = found
    }

    private func tickets(_ entry: PastWorkEntry) -> [String?] {
        let chain = entry.card.chain.flatMap { model.chains[$0] }
        return [entry.reply?.result?.ticket, chain?.epic] + (chain?.members.map(\.ticket) ?? [])
    }

    // MARK: Detail

    private func detail(_ entry: PastWorkEntry) -> some View {
        let draft = Binding<String>(get: { drafts[entry.id] ?? "" }, set: { drafts[entry.id] = $0 })
        let goBack: (() -> Void)? = stacked ? { back() } : nil
        return PastWorkDetail(
            entry: entry, tickets: Array(Set(tickets(entry).compactMap { $0 })).sorted(),
            back: goBack, panes: panes, openSession: openSession, splitSession: splitSession,
            continueWork: { continueWork(entry) }, draft: draft, composing: target?.composing == true,
            sent: { done in
                sent = done
                drafts[entry.id] = nil
                target = PastWorkTarget(card: stacked ? nil : target?.card)
            })
            .id(entry.id)
    }
}

private struct PastWorkOrigin: View {
    let entry: PastWorkEntry
    var body: some View {
        HStack(spacing: 5) {
            if let project = entry.project { ProjectIconArtwork(project: project) }
            Text(entry.originLabel).lineLimit(1)
        }.foregroundStyle(AgentMapStyle.labelDim)
    }
}

/// What one finished piece of work did, what it left open, its sessions, and the way back into it.
private struct PastWorkDetail: View {
    let entry: PastWorkEntry
    let tickets: [String]
    let back: (() -> Void)?
    let panes: [String]
    let openSession: (String) -> Void
    let splitSession: (String) -> Void
    let continueWork: () -> Void
    @Binding var draft: String
    let composing: Bool
    let sent: (AddToWork.Sent) -> Void

    @Environment(AppModel.self) private var model
    @State private var fresh: Bool?
    @State private var sending = false
    @State private var failure: String?
    @FocusState private var focused: Bool

    private var full: Bool { (entry.facts.contextPercent ?? 0) >= PastWork.fullContextPercent }
    private var startsFresh: Bool { fresh ?? full }
    private var subject: String { entry.facts.sessions > 1 ? "lead" : "session" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let back {
                Button(action: back) { Label("Past work", systemImage: "chevron.left") }
                    .buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(WorkspaceTheme.accent).clickCursor()
            }
            header
            ScrollView { story.frame(maxWidth: .infinity, alignment: .leading) }
            composer
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: composing, initial: true) { _, on in if on { focused = true } }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if let lead = entry.lead {
                    AgentMapListSessionIcon(session: lead, size: 28, open: { openSession(lead.id) })
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.card.title).font(.system(size: 16, weight: .semibold)).lineLimit(2).textSelection(.enabled)
                    HStack(spacing: 5) {
                        PastWorkOrigin(entry: entry)
                        Text("·").foregroundStyle(AgentMapStyle.labelDim)
                        WorkFactsLine(facts: entry.facts)
                    }
                }
                Spacer(minLength: 4)
                CardPaneBadge(card: entry.card, panes: panes)
            }
            HStack(spacing: 6) {
                PastOutcomeLabel(outcome: entry.outcome)
                Text("· \(finished)").foregroundStyle(AgentMapStyle.labelDim)
            }
        }
        .pastWorkSplit(entry.lead?.id, split: splitSession)
    }

    private var finished: String {
        let date = Date(timeIntervalSince1970: Double(entry.updatedAt) / 1000)
        let when = Calendar.current.isDateInToday(date) ? "\(shortAge(entry.updatedAt)) ago"
            : date.formatted(date: .abbreviated, time: .shortened)
        return "last active \(when == "now ago" ? "just now" : when)"
    }

    private var story: some View {
        let report = entry.report
        return VStack(alignment: .leading, spacing: 18) {
            if let report, !report.did.isEmpty { bullets("WHAT IT DID", report.did, color: AgentMapStyle.label.opacity(0.85)) }
            if let report, !report.leftOpen.isEmpty { bullets("LEFT OPEN", report.leftOpen, color: WorkspaceTheme.focus) }
            if report == nil {
                Text("It left no final reply. Continue reopens its conversation.").foregroundStyle(AgentMapStyle.labelDim)
            }
            VStack(alignment: .leading, spacing: 9) {
                title("SESSIONS")
                ForEach(entry.card.sessions) { sessionRow($0) }
            }
            links(report)
        }
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.system(size: 10, weight: .semibold)).foregroundStyle(AgentMapStyle.labelDim).accessibilityAddTraits(.isHeader)
    }

    private func bullets(_ heading: String, _ lines: [String], color: Color) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            title(heading)
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text("•")
                    Text(line).lineLimit(4).textSelection(.enabled)
                }.font(.system(size: 12)).foregroundStyle(color)
            }
        }
    }

    private func sessionRow(_ session: MapSession) -> some View {
        let meta = model.resultSessionsById[session.id]
        let isLead = session.id == entry.lead?.id && entry.facts.sessions > 1
        return Button { openSession(session.id) } label: {
            HStack(spacing: 8) {
                AgentMapListSessionIcon(session: session, size: 18, interactive: false, open: {})
                if let role = isLead ? "lead" : session.role {
                    Text(role.uppercased()).font(.system(size: 9, weight: .semibold)).foregroundStyle(AgentMapStyle.labelDim).fixedSize()
                }
                Text(session.title).font(.system(size: 12)).lineLimit(1)
                Spacer(minLength: 6)
                if let cost = SessionUsageFormat.cost(meta?.usage?.costUsd) { Text(cost).fontWeight(.semibold).fixedSize() }
                if let percent = meta?.usage?.contextPercent { ContextUse(percent: percent) }
                Text(shortAge(meta?.updatedAt ?? 0)).foregroundStyle(AgentMapStyle.labelDim).fixedSize()
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickCursor().help("Open \(session.title)")
        .mapHintTarget("session:\(session.id)") { openSession(session.id) }
        .pastWorkSplit(session.id, split: splitSession)
    }

    @ViewBuilder private func links(_ report: WorkReport?) -> some View {
        HStack(spacing: 6) {
            if let reply = entry.reply { Button("Read full reply") { model.openSavedOutput(id: reply.id) } }
            if let commit = report?.commit {
                Button("Commit \(commit.prefix(8))") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(commit, forType: .string)
                }.help("Copy the commit")
            }
            if case let .prOpen(number, url) = entry.outcome, let link = URL(string: url) {
                Button("PR #\(number)") { NSWorkspace.shared.open(link) }
            }
            if let project = entry.project {
                ForEach(tickets.prefix(2), id: \.self) { ticket in
                    Button(ticket) { model.openBeads(project: project); model.beadsBoard.ticket = ticket }.help("Open the ticket")
                }
            }
            if let slug = entry.card.chain { Button("Notes") { model.notesModal = NotesModalTarget(chainSlug: slug) } }
        }.buttonStyle(WorkButtonStyle()).lineLimit(1)
    }

    // MARK: Add to it

    private var composer: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Add to it").font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Text(startsFresh ? "Goes to this chain" : "Goes to the \(subject), with everything it knows")
                    .foregroundStyle(AgentMapStyle.labelDim)
            }
            TextField("What should it do next?", text: $draft, axis: .vertical)
                .lineLimit(2...6).textFieldStyle(.plain).focused($focused).padding(10)
                .workspaceField(isFocused: focused).multilineSubmit(send).disabled(sending)
            if full || focused || !draft.isEmpty {
                choice(true, entry.card.chain == nil ? "New session, in a chain with this one" : "New session in this chain",
                       "Starts from a handoff note." + (full && fresh == nil ? " Picked because the \(subject) is \(entry.facts.contextPercent ?? 0)% full." : ""))
                choice(false, "The same \(subject)\(entry.facts.sessions > 1 ? " session" : "")",
                       "Keeps the full conversation\(full ? ", may compact soon" : "").")
            }
            if let failure { Text(failure).foregroundStyle(WorkspaceTheme.error).textSelection(.enabled) }
            HStack {
                Button(action: continueWork) { Label("Continue where it stopped", systemImage: "arrow.counterclockwise") }
                    .buttonStyle(WorkButtonStyle(kind: .accent))
                Spacer()
                Button(sending ? "Sending…" : "Send", action: send)
                    .buttonStyle(WorkButtonStyle(kind: canSend ? .primary : .quiet)).disabled(!canSend)
            }
        }
        .padding(12).background(WorkStyle.cardFill, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(WorkStyle.accentEdge))
    }

    private func choice(_ value: Bool, _ name: String, _ detail: String) -> some View {
        let on = startsFresh == value
        return Button { fresh = value } label: {
            HStack(spacing: 9) {
                Image(systemName: on ? "largecircle.fill.circle" : "circle").foregroundStyle(on ? WorkspaceTheme.accent : AgentMapStyle.labelDim)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.system(size: 12, weight: on ? .semibold : .regular))
                    Text(detail).foregroundStyle(AgentMapStyle.labelDim)
                }
                Spacer(minLength: 0)
            }
            .padding(8).background(on ? WorkStyle.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? WorkStyle.accentEdge : WorkStyle.cardEdge))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(sending).accessibilityAddTraits(on ? .isSelected : [])
    }

    private var canSend: Bool { !sending && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func send() {
        guard canSend else { return }
        sending = true
        failure = nil
        Task {
            defer { sending = false }
            switch await AddToWork.send(draft.trimmingCharacters(in: .whitespacesAndNewlines), to: entry, fresh: startsFresh, model: model) {
            case let .success(done): sent(done)
            case let .failure(error): failure = error.message
            }
        }
    }
}

/// Puts a request on finished work: into its own conversation, or a fresh session beside it.
@MainActor enum AddToWork {
    struct Sent: Equatable { var session: String; var text: String }
    struct Failure: Error { var message: String }

    static func send(_ text: String, to entry: PastWorkEntry, fresh: Bool, model: AppModel) async -> Result<Sent, Failure> {
        guard let lead = entry.lead, let meta = model.resultSessionsById[lead.id] else {
            return .failure(Failure(message: "Its session is gone, so there is nothing to add to."))
        }
        LocalAnalytics.track(fresh ? "map.pastWork.addFresh" : "map.pastWork.addSame")
        return fresh ? await startFresh(text, entry: entry, lead: meta, model: model)
            : await queue(text, entry: entry, lead: meta, model: model)
    }

    private static func queue(_ text: String, entry: PastWorkEntry, lead: SessionMeta, model: AppModel) async -> Result<Sent, Failure> {
        // A session kept only as a saved result has no row to queue on until it is reopened.
        if model.core.session(lead.id) == nil {
            guard model.openMapSession(lead.id, savedOutput: false) else {
                return .failure(Failure(message: "This session cannot be reopened. Start a new session instead."))
            }
            for _ in 0..<150 where model.isActivating(lead.id) { await Nap.ms(200) }
        }
        guard await model.queuePrompt(sessionId: lead.id, text: text) else {
            return .failure(Failure(message: model.errorMessage ?? "Nothing was sent. Your text is still here."))
        }
        return .success(Sent(session: lead.id, text: model.isLive(lead.id) ? "Added to “\(entry.card.title)”"
            : "Saved for “\(entry.card.title)”: it goes in when the session reopens"))
    }

    private static func startFresh(_ text: String, entry: PastWorkEntry, lead: SessionMeta, model: AppModel) async -> Result<Sent, Failure> {
        var chain = entry.card.chain
        if let slug = chain, model.chains[slug]?.isActive == false {
            guard await model.reopenChain(slug) else { return .failure(Failure(message: model.errorMessage ?? "Could not reopen the chain.")) }
        } else if chain == nil {
            guard let slug = await model.startChain(fromSession: lead) else {
                return .failure(Failure(message: model.errorMessage ?? "Could not start a chain."))
            }
            chain = slug
        }
        let root = model.repoRoot(forSession: lead)
        let name = chain.flatMap { model.chains[$0]?.name } ?? entry.card.title
        let prompt = chainPromptBlock(name: name, parent: nil, brief: nil) + "\n\n"
            + PastWork.handoffPrompt(title: entry.card.title, sessionId: lead.id, checkout: lead.effectiveCwd,
                                     reply: entry.reply?.result?.output, request: text)
        // The old worktree may be another session's by now, so isolated work gets its own again.
        guard let session = await model.create(
            provider: lead.provider, cwd: root, skipPermissions: lead.skipPermissions,
            isolateWorktree: lead.worktreePath != nil || model.worktreeDefault(forProject: root),
            initialInput: prompt, model: lead.pinnedModel, fromSessionId: lead.id, chain: chain) else {
            return .failure(Failure(message: model.errorMessage ?? "The new session did not start. Your text is still here."))
        }
        return .success(Sent(session: session.id, text: "New session started for “\(entry.card.title)”"))
    }
}
