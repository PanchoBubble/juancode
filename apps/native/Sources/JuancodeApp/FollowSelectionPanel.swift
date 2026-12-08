import SwiftUI
import JuancodeCore
import JuancodeDesktop

// Follow selection (state E, docs/design/right-panel/, juancode-gxoe.12): with the
// crosshair on, the panel shows what the sidebar's selected session belongs to,
// stacked: its row, then Chain (role, progress, the chat that dispatched it, the
// siblings), Ticket, Pull request and Last note. A section with nothing is left out.

struct FollowSelectionPanel: View {
    @Environment(AppModel.self) private var model
    let meta: SessionMeta
    @State private var lastNote: ChainNote?
    @State private var epicTickets: [BeadsIssue]?

    private var chain: Chain? { model.chain(forSession: meta.id) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                SessionRowHost(meta: meta, external: false, selected: true,
                               titleHighlight: nil, showChainTag: false, bodySnippet: nil,
                               hoverMenu: { AnyView(EmptyView()) })
                    .padding(.vertical, 6)
                if let chain {
                    chainCard(chain)
                    ticketCard(chain)
                }
                prCard
                noteCard
            }
            .padding(10)
        }
        .task(id: chain?.id) {
            lastNote = nil
            while !Task.isCancelled, let id = chain?.id {
                lastNote = ChainNotes.read(chainId: id).last { !$0.isSummary }
                await Nap.duration(.seconds(5))
            }
        }
        .task(id: "\(chain?.id ?? "")\u{0}\(chain?.epic ?? "")") {
            epicTickets = nil
            while !Task.isCancelled, let chain, let epic = chain.epic, let cwd = model.beadsCwd(for: chain) {
                let kids = await getEpicTickets(cwd, epic: epic)
                guard !Task.isCancelled else { return }
                epicTickets = kids
                await Nap.duration(.seconds(30))
            }
        }
    }

    // MARK: Chain

    private func chainCard(_ chain: Chain) -> some View {
        let row = chainPanelRow(chain, live: model.rightPanelLive)
        let role = chain.members.first { $0.kind == .session && $0.ref == meta.id }?.role
        let chat = dispatchingChat(chain)
        let siblings = chain.members
            .filter { $0.kind == .session && $0.ref != meta.id && $0.ref != chat?.id }
            .compactMap(session)
        return card("Chain") {
            HStack(spacing: 6) {
                ChainBadge(chain: chain, size: 10, role: role)
                if let epic = chain.epic {
                    Text(epic).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Text("\(row.progress.done)/\(row.progress.total)")
                    .font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                    .help(row.progress.caption)
            }
            ChainProgressBar(progress: row.progress).frame(height: 4)
            if let chat {
                HStack(spacing: 6) {
                    ProviderIcon(provider: chat.provider, size: 11)
                    Text(chat.title.isEmpty ? "Assistant chat" : chat.title)
                        .font(.system(size: 11)).lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Open chat") { model.revealSession(chat.id) }
                        .buttonStyle(.plain).font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ChainBadge.color(for: chain.slug))
                        .clickCursor()
                        .help("Open the assistant chat that dispatched this chain")
                }
                .padding(.vertical, 2)
            }
            ForEach(siblings, id: \.id) { s in
                SessionRowHost(meta: s, external: false, selected: false,
                               titleHighlight: nil, showChainTag: false, bodySnippet: nil,
                               hoverMenu: { AnyView(EmptyView()) })
                    .padding(.vertical, 4)
            }
        }
    }

    /// The chain's orchestrator, else its assistant session, else whoever dispatched
    /// this session.
    private func dispatchingChat(_ chain: Chain) -> SessionMeta? {
        let sessions = chain.members.filter { $0.kind == .session }
        let ref = sessions.first { $0.role == "orchestrator" }?.ref
            ?? sessions.first { model.isOracleSession($0.ref) }?.ref
            ?? meta.parentSessionId
        return ref == meta.id ? nil : ref.flatMap(session)
    }

    // MARK: Ticket

    @ViewBuilder
    private func ticketCard(_ chain: Chain) -> some View {
        if let member = ticket(in: chain) {
            let epic = chain.epic ?? ""
            let sections = epicTickets.map { EpicTickets.sections(epic: epic, children: $0) } ?? []
            let found = sections.lazy.flatMap { s in s.1.map { (s.0, $0) } }.first { $0.1.issue.id == member.ref }
            card("Ticket") {
                HStack(spacing: 6) {
                    Image(systemName: icon(found?.0, done: member.done == true))
                        .font(.system(size: 11)).foregroundStyle(found?.0 == .inProgress ? .green : .secondary)
                    Text(short(member.ref, epic)).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                    Text(found?.1.issue.title ?? member.title ?? member.ref).font(.system(size: 11)).lineLimit(1)
                    Spacer(minLength: 4)
                    if let unblocks = found?.1.unblocks, !unblocks.isEmpty {
                        Text("unblocks " + unblocks.map { short($0, epic) }.joined(separator: " "))
                            .font(.system(size: 10)).foregroundStyle(.orange).lineLimit(1)
                    }
                }
                .help(member.ref)
            }
        }
    }

    /// The chain's beads member this session works: one whose id its title or checkout
    /// names. shortcut: else the latest open one for a worker session; exact needs the
    /// dispatch's ticket on the member.
    private func ticket(in chain: Chain) -> ChainMember? {
        let beads = chain.members.filter { $0.kind == .beads }
        let haystack = (meta.title + " " + meta.cwd).lowercased()
        if let named = beads.first(where: { haystack.contains($0.ref.lowercased()) }) { return named }
        let role = chain.members.first { $0.kind == .session && $0.ref == meta.id }?.role
        guard role != "orchestrator", role != "planner" else { return nil }
        return beads.filter { $0.done != true }.max { $0.addedAt < $1.addedAt }
    }

    private func icon(_ section: EpicSection?, done: Bool) -> String {
        switch section {
        case .inProgress: "circle.dotted.circle"
        case .blocked: "pause.circle"
        case .done: "checkmark.circle"
        case .ready: "circle"
        case nil: done ? "checkmark.circle" : "circle"
        }
    }

    /// "juancode-gxoe.3" → ".3" under epic juancode-gxoe.
    private func short(_ id: String, _ epic: String) -> String {
        !epic.isEmpty && id.hasPrefix(epic) ? String(id.dropFirst(epic.count)) : id
    }

    // MARK: Pull request

    @ViewBuilder
    private var prCard: some View {
        if let tracked = model.trackedPr(forSession: meta.id) {
            let viewer = model.viewerPrs.rows.first { $0.pr.url == tracked.url }
            card("Pull request") {
                Button { open(tracked, viewer) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.pull").font(.system(size: 10)).foregroundStyle(.green)
                        Text(verbatim: "#\(tracked.number) \(tracked.title)").font(.system(size: 12)).lineLimit(1)
                        Spacer(minLength: 4)
                        if let viewer {
                            PrFacts(row: viewer, tracked: tracked)
                        } else {
                            Image(systemName: tracked.snapshot.checks.icon)
                                .font(.system(size: 10)).foregroundStyle(tracked.snapshot.checks.color)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickCursor()
                .help(tracked.url)
                if let pr = viewer?.pr {
                    Text(prCaption(pr)).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }

    /// "CI 6/9 running · review requested · 0 threads".
    private func prCaption(_ pr: PullRequest) -> String {
        let ci: String = switch pr.checks {
        case .passing: "passing"
        case .failing: "failing"
        case .pending: "running"
        case .none: "none"
        }
        let review: String = switch pr.reviewDecisionKind {
        case .approved: "approved"
        case .changesRequested: "changes requested"
        case .reviewRequired, .none: "review requested"
        }
        let threads = "\(pr.unresolvedComments) thread\(pr.unresolvedComments == 1 ? "" : "s")"
        return (pr.checkCount > 0 ? "CI \(pr.passedCount)/\(pr.checkCount) \(ci)" : "No CI") + " · \(review) · \(threads)"
    }

    /// The PR detail, as the PRs tab opens it; the browser when it isn't in the queue.
    private func open(_ tracked: TrackedPr, _ viewer: ViewerPr?) {
        if let viewer {
            model.github.select(cwd: tracked.cwd, pr: viewer.pr)
            model.openGitHub(scope: tracked.cwd)
        } else if let url = URL(string: tracked.url) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Last note

    @ViewBuilder
    private var noteCard: some View {
        if let note = lastNote {
            card("Last note") {
                Text(author(note) + " · "
                     + Date(timeIntervalSince1970: Double(note.at) / 1000).formatted(date: .omitted, time: .shortened)
                     + " · " + note.text)
                    .font(.system(size: 11))
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func author(_ note: ChainNote) -> String {
        if note.byYou { return "you" }
        return chain?.members.first { $0.kind == .session && $0.ref == note.author }?.role
            ?? note.authorName ?? session(note.author)?.title ?? "agent"
    }

    // MARK: Pieces

    private func session(_ member: ChainMember) -> SessionMeta? { session(member.ref) }
    private func session(_ id: String) -> SessionMeta? { model.sessions.first { $0.id == id } }

    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 9, weight: .semibold))
                .textCase(.uppercase).tracking(0.5)
                .foregroundStyle(.secondary)
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.04)))
    }
}
