import SwiftUI
import AppKit
import JuancodeCore
import JuancodeDesktop

// The chain view: opening a chain puts an overview and member strip over the detail area
// — the chain's badge, an exit button, and one tab per member. A session tab is the
// selection itself, so its pane is the ordinary keep-alive session pane underneath;
// every other tab draws one of the cards below over it. The open/exit/tab API is on
// AppModel (`openChain(slug:member:)` and friends), so entry points never reach in here.

/// The strip across the top of the detail area while a chain is open.
struct ChainTabStrip: View {
    @Environment(AppModel.self) private var model
    @Environment(Shortcuts.self) private var shortcuts
    let chain: Chain
    let selected: ChainMemberRef?

    /// Whether the chain's sessions span more than one project, so a session tab has
    /// to say which one it is in.
    private var crossProject: Bool {
        let roots = Set(chain.members.compactMap { member -> String? in
            guard member.kind == .session,
                  let meta = model.sessions.first(where: { $0.id == member.ref }) else { return nil }
            return model.repoRoot(forSession: meta)
        })
        return roots.count > 1
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                model.selectChainOverview()
            } label: {
                ChainBadge(chain: chain, opens: false, size: 11)
            }
            .buttonStyle(.plain)
            .help("Show the \(chain.name) overview")
            .clickCursor()
            Button {
                model.exitChain()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Leave the chain and go back to where you were (\(shortcuts.binding(for: .toggleChain).display))")
            .clickCursor()
            Divider().frame(height: 16)
            if chain.members.isEmpty {
                Text("Nothing in this chain yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach((model.chainView?.tabs ?? []).compactMap { chain.member($0) }, id: \.memberRef) { member in
                                ChainTab(member: member, active: member.memberRef == selected,
                                         crossProject: crossProject)
                                    .id(member.memberRef)
                            }
                        }
                        .padding(.vertical, 1)
                    }
                    .onChange(of: selected) { _, tab in
                        if let tab { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(tab) } }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.appBand)
    }
}

/// How the overview draws a chain: connected cards (the default) or the grouped list.
enum ChainOverviewMode: String {
    case graph
    case web
    case list

    /// The one `@AppStorage` key both the overview and its entry points write.
    static let storageKey = "chainOverview.mode"
}

/// Actionable landing surface for a chain. The member strip remains available above
/// it; below, the chain draws as a graph of connected cards (juancode-043.8) or as a
/// compact grouped list, both with current state and direct navigation.
struct ChainOverviewView: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    @State private var query = ""
    @AppStorage(ChainOverviewMode.storageKey) private var mode: ChainOverviewMode = .graph
    @AppStorage("chainGraph.vertical") private var vertical = false
    @AppStorage("chainView.showNotes") private var showNotes = true

    /// Summed usage of the chain's sessions and its nested chains' (juancode-8oa5.12).
    private var chainUsage: SessionUsage? {
        let refs = model.chains.sessionRefs(under: chain.slug)
        return model.sessions.filter { refs.contains($0.id) }.aggregateUsage()
    }

    var body: some View {
        let rows = model.chainDetailRows(chain)
        let sections = ChainDetail.sections(rows, query: query)
        let attention = model.chainAttention(chain)
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(chain.name).font(.title2.weight(.semibold)).textSelection(.enabled)
                    HStack(spacing: 8) {
                        Label(chain.isActive ? "Active" : "Closed", systemImage: chain.isActive ? "circle.fill" : "checkmark.circle")
                            .foregroundStyle(chain.isActive ? Color.green : Color.secondary)
                        Text("\(chain.members.count) member\(chain.members.count == 1 ? "" : "s")")
                        Text("·")
                        Text(chain.isActive ? "Started \(relativeTime(chain.createdAt))" : "Closed \(chain.closedAt.map(relativeTime) ?? "")")
                        if let usage = chainUsage?.badgeLabel {
                            Text("·")
                            Text(usage)
                                .help("Tokens spent by this chain's sessions and its nested chains' sessions")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if attention.total > 0 {
                        Label("\(attention.total) need attention", systemImage: "exclamationmark.circle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                            .accessibilityLabel("\(attention.waitingInput) sessions need input, \(attention.needsDecision) pull requests need a decision")
                    } else {
                        Label("No attention needed", systemImage: "checkmark.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                Picker("View", selection: $mode) {
                    Label("Graph", systemImage: "point.3.connected.trianglepath.dotted").tag(ChainOverviewMode.graph)
                    Label("Web", systemImage: "circle.hexagongrid").tag(ChainOverviewMode.web)
                    Label("List", systemImage: "list.bullet").tag(ChainOverviewMode.list)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Show the chain as connected cards, a web of agents, or a grouped list")
                .accessibilityLabel("Chain view mode")
                if mode == .graph {
                    Picker("Direction", selection: $vertical) {
                        Image(systemName: "arrow.right").tag(false)
                        Image(systemName: "arrow.down").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .help("Lay the graph out left to right or top to bottom")
                    .accessibilityLabel("Graph direction")
                }
                Toggle(isOn: $showNotes) { Image(systemName: "sidebar.right") }
                    .toggleStyle(.button)
                    .buttonStyle(.borderless)
                    .help(showNotes ? "Hide notes" : "Show notes")
                    .accessibilityLabel("Show notes")
                    .clickCursor()
                Menu {
                    if chain.isActive {
                        Button("Close Chain") { Task { await model.closeChain(chain.slug) } }
                    } else {
                        Button("Reopen Chain") { Task { await model.reopenChain(chain.slug) } }
                    }
                    Button("Manage Members…") { model.showChainDetail(slug: chain.slug) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .help("Chain actions")
            }
            // Questions for you first (juancode-8oa5.14), then the graph, its search and next actions.
            ChainQuestionsInbox(slug: chain.slug)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search members", text: $query)
                    .textFieldStyle(.plain)
                    .accessibilityLabel("Search chain members")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.appHairline(0.08)))

            ChainHandoffsPanel(chain: chain)
            // The graph draws nested chains as nodes (juancode-i38u); the list keeps the strip.
            if mode == .list { ChainSubchainNodes(children: model.chains.children(of: chain.slug)) }

            if mode == .graph && !(chain.members.isEmpty && model.chains.children(of: chain.slug).isEmpty) {
                ChainGraphView(chain: chain, query: query)
            } else if mode == .web && !chain.members.isEmpty {
                ChainWebView(chain: chain, query: query)
            } else if sections.isEmpty {
                ContentUnavailableView(
                    chain.members.isEmpty ? "No members yet" : "No matching members",
                    systemImage: chain.members.isEmpty ? "link" : "magnifyingglass",
                    description: Text(chain.members.isEmpty ? "Add sessions, pull requests or tickets to this chain." : "Try a different search.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(sections) { section in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(section.group.title.uppercased())
                                        .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                                    Text("\(section.rows.count)").font(.caption2).foregroundStyle(.tertiary)
                                    Spacer()
                                }
                                ForEach(section.rows) { row in
                                    ChainOverviewMemberRow(row: row) {
                                        model.selectChainMember(row.id)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.bottom, 12)
                }
            }
            // Notes sit under the graph (juancode-2ilc): questions, graph, notes.
            if showNotes {
                Divider()
                ChainNotesPanel(chain: chain).frame(height: 240)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.appSurface)
    }
}

private struct ChainOverviewMemberRow: View {
    @Environment(AppModel.self) private var model
    let row: ChainDetailRow
    let open: () -> Void

    var body: some View {
        let label = ChainTabLabel(row.member, model: model)
        Button(action: open) {
            HStack(spacing: 10) {
                Image(systemName: label.icon).foregroundStyle(label.tint).frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title).font(.callout).lineLimit(1).truncationMode(.tail)
                    HStack(spacing: 5) {
                        Text(row.member.ref).lineLimit(1)
                        if let project = row.project, !project.isEmpty {
                            Text("·")
                            Text(project).lineLimit(1)
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if let status = row.status {
                    Text(status).font(.caption).lineLimit(1)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(Color.appHairline(0.1)))
                }
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 9).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.appHairline(0.04)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(label.missing ? 0.65 : 1)
        .help(label.missing ? "Missing member: \(row.title)" : "Open \(row.title)")
        .accessibilityLabel("\(row.title), \(row.group.title), \(row.status ?? "status unavailable")\(row.project.map { ", \($0)" } ?? "")")
        .accessibilityHint("Opens this member inside the chain")
    }
}

/// One member's tab: an icon for its kind, and what tells it apart from the rest of
/// the chain — a session's title (and project, in a cross-project chain), a PR's
/// number, a ticket's id.
private struct ChainTab: View {
    @Environment(AppModel.self) private var model
    let member: ChainMember
    let active: Bool
    let crossProject: Bool
    @State private var hovering = false

    var body: some View {
        let label = ChainTabLabel(member, model: model, crossProject: crossProject)
        Button {
            model.selectChainMember(member.memberRef)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: label.icon)
                    .font(.system(size: 10))
                    .foregroundStyle(label.tint)
                Text(label.title)
                    .font(.caption.weight(active ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 220, alignment: .leading)
                if let detail = label.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(active ? Color.appSelection : Color.appHairline(hovering ? 0.14 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(label.missing ? 0.55 : 1)
        .onHover { hovering = $0 }
        .help(label.help)
        .clickCursor()
    }
}

/// What a member's tab says about it.
struct ChainTabLabel {
    var icon: String
    var title: String
    var detail: String?
    var tint: Color = .secondary
    var help: String
    /// The item it names is gone (a deleted session); the tab stays until the
    /// daemon untags it.
    var missing = false

    @MainActor
    init(_ member: ChainMember, model: AppModel, crossProject: Bool = false) {
        switch member.kind {
        case .session:
            let meta = model.sessions.first { $0.id == member.ref }
            let live = model.isLive(member.ref)
            tint = live ? .green : .secondary
            if model.isOracleSession(member.ref) {
                icon = "sparkle"
                title = "Oracle"
                detail = meta?.provider.rawValue
                help = "Oracle — " + (meta?.title ?? member.ref)
            } else if let meta {
                let project = (model.repoRoot(forSession: meta) as NSString).lastPathComponent
                icon = "terminal"
                title = meta.title.isEmpty ? project : meta.title
                detail = crossProject ? project : nil
                help = "\(meta.title.isEmpty ? project : meta.title)\n\(project) · \(meta.provider.rawValue)"
            } else {
                icon = "terminal"
                title = member.title ?? "Session"
                detail = "gone"
                help = "This session no longer exists"
                missing = true
            }
        case .trackedPr:
            let pr = ChainPrRef(member.ref)
            icon = "arrow.triangle.pull"
            title = pr.number.map { "#\($0)" } ?? member.ref
            detail = pr.project
            tint = model.tracked[member.ref]?.snapshot.checks.color ?? .secondary
            help = model.tracked[member.ref]?.title ?? member.title ?? member.ref
        case .beads, .linear:
            icon = member.kind == .beads ? "circle.hexagongrid" : "ticket"
            title = member.ref
            detail = nil
            help = member.title ?? member.ref
        }
        // The loop role a dispatch gave it (juancode-8oa5.7) leads the detail.
        if let role = member.role {
            detail = [role, detail].compactMap { $0 }.joined(separator: " · ")
            help = "\(role) — \(help)"
        }
    }
}

/// A tracked PR's member ref, `<cwd>#<number>`, taken apart.
struct ChainPrRef {
    let cwd: String
    let number: Int?

    init(_ ref: String) {
        if let hash = ref.lastIndex(of: "#") {
            cwd = String(ref[..<hash])
            number = Int(ref[ref.index(after: hash)...])
        } else {
            cwd = ref
            number = nil
        }
    }

    var project: String { (cwd as NSString).lastPathComponent }
}

/// What the detail area shows for a tab that is not a session pane. Opaque, over the
/// still-mounted session container, so going back to a session tab is instant.
struct ChainMemberCard: View {
    @Environment(AppModel.self) private var model
    let member: ChainMember

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                switch member.kind {
                case .session:
                    if model.isOracleSession(member.ref) {
                        ChainOracleCard(member: member)
                    } else {
                        ChainGoneCard(member: member)
                    }
                case .trackedPr: ChainPrCard(member: member)
                case .beads, .linear: ChainTicketCard(member: member)
                }
            }
            .padding(20)
            .frame(maxWidth: 620, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.appPanel))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.appDivider))
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.appSurface)
        // The session pane under the card still holds the keyboard; typing at a card
        // must not land in a terminal you cannot see.
        .onAppear { model.hostWindow?.makeFirstResponder(nil) }
    }
}

/// One labelled line of a card.
private struct CardRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .leading)
            content
                .font(.callout)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }
}

private struct CardHeader: View {
    let icon: String
    let kicker: String
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(kicker, systemImage: icon)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title3.weight(.semibold))
                .textSelection(.enabled)
        }
    }
}

/// A button to a session from a card: its tab when it is in the chain, else the
/// session itself (which leaves the chain, like any other navigation).
private struct LinkedSessionButton: View {
    @Environment(AppModel.self) private var model
    let sessionId: String

    var body: some View {
        if let meta = model.sessions.first(where: { $0.id == sessionId }) {
            Button {
                let tab = ChainMemberRef(kind: .session, ref: sessionId)
                if let slug = model.chainView?.slug, model.chains[slug]?.contains(tab) == true {
                    model.selectChainMember(tab)
                } else {
                    model.selection = sessionId
                }
            } label: {
                Label(meta.title, systemImage: model.isLive(sessionId) ? "terminal.fill" : "terminal")
                    .lineLimit(1)
            }
            .buttonStyle(.link)
            .clickCursor()
        } else {
            Text("gone").foregroundStyle(.secondary)
        }
    }
}

private struct ChainPrCard: View {
    @Environment(AppModel.self) private var model
    let member: ChainMember

    var body: some View {
        let ref = ChainPrRef(member.ref)
        let tracked = model.tracked[member.ref]
        let number = ref.number.map { "#\($0)" } ?? ""
        CardHeader(icon: "arrow.triangle.pull", kicker: "Pull request \(number) · \(ref.project)",
                   title: tracked?.title ?? member.title ?? "PR \(number)")
        if let tracked {
            CardRow(label: "State") { TrackBadge(state: tracked.state) }
            CardRow(label: "Checks") {
                Label(checksLabel(tracked.snapshot.checks), systemImage: tracked.snapshot.checks.icon)
                    .foregroundStyle(tracked.snapshot.checks.color)
            }
            CardRow(label: "Branch") { Text(tracked.branch).font(.callout.monospaced()) }
            CardRow(label: "Session") { LinkedSessionButton(sessionId: tracked.sessionId) }
            if !tracked.notifications.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Needs your decision").font(.caption.weight(.semibold)).foregroundStyle(.orange)
                    ForEach(tracked.notifications) { note in
                        Text(note.message).font(.callout).textSelection(.enabled)
                    }
                }
            }
        } else {
            CardRow(label: "State") { Text("Not tracked").foregroundStyle(.secondary) }
        }
        CardRow(label: "Project") { Text((ref.cwd as NSString).abbreviatingWithTildeInPath).font(.callout.monospaced()) }
        if let url = URL(string: tracked?.url ?? member.url ?? "") {
            CardRow(label: "Link") { Link(url.absoluteString, destination: url).lineLimit(1).truncationMode(.middle) }
        }
    }

    private func checksLabel(_ checks: PrChecks) -> String {
        switch checks {
        case .passing: return "Passing"
        case .failing: return "Failing"
        case .pending: return "Running"
        case .none: return "No checks"
        }
    }
}

private struct ChainTicketCard: View {
    @Environment(AppModel.self) private var model
    let member: ChainMember

    var body: some View {
        if member.kind == .beads {
            let found = model.beadsIssue(id: member.ref)
            CardHeader(icon: "circle.hexagongrid", kicker: "Beads · \(member.ref)",
                       title: found?.issue.title ?? member.title ?? member.ref)
            if let found {
                CardRow(label: "Status") { Text(found.issue.status.replacingOccurrences(of: "_", with: " ")) }
                CardRow(label: "Priority") { Text("P\(found.issue.priority) · \(found.issue.issueType)") }
                CardRow(label: "Project") { Text((found.cwd as NSString).lastPathComponent) }
                Button("Open in Beads") {
                    model.beadsBoard.openProject(found.cwd)
                    model.beadsBoard.ticket = member.ref
                    model.showingBeads = true
                }
                .clickCursor()
            } else {
                CardRow(label: "Status") { Text("Not in any loaded tracker").foregroundStyle(.secondary) }
            }
        } else {
            let tracked = model.trackedIssues.values.first { $0.identifier == member.ref }
            CardHeader(icon: "ticket", kicker: "Linear · \(member.ref)",
                       title: tracked?.title ?? member.title ?? member.ref)
            if let tracked {
                if !tracked.lastStateName.isEmpty {
                    CardRow(label: "Status") { Text(tracked.lastStateName) }
                }
                CardRow(label: "Session") { LinkedSessionButton(sessionId: tracked.sessionId) }
            }
        }
        if let url = URL(string: member.url ?? ""), !(member.url ?? "").isEmpty {
            CardRow(label: "Link") { Link(url.absoluteString, destination: url).lineLimit(1).truncationMode(.middle) }
        }
    }
}

/// An Oracle tab. Its live terminal is the Oracle dock's — the one surface an Oracle
/// is drawn on — which the tab already slid in; this card is what is left behind
/// when the dock is closed.
private struct ChainOracleCard: View {
    @Environment(AppModel.self) private var model
    let member: ChainMember

    var body: some View {
        let meta = model.sessions.first { $0.id == member.ref }
        CardHeader(icon: "sparkle", kicker: "Oracle · \(meta?.provider.rawValue ?? "")",
                   title: meta?.title ?? member.title ?? "Oracle")
        Text("This Oracle runs in the Oracle dock.")
            .font(.callout)
            .foregroundStyle(.secondary)
        Button("Show Oracle") { model.revealOracle?(member.ref) }
            .clickCursor()
    }
}

private struct ChainGoneCard: View {
    let member: ChainMember

    var body: some View {
        CardHeader(icon: "terminal", kicker: "Session", title: member.title ?? member.ref)
        Text("This session no longer exists.")
            .font(.callout)
            .foregroundStyle(.secondary)
    }
}

/// The chain's unanswered questions to you (chain_ask, juancode-8oa5.2), above the
/// graph: each with its options as buttons and a free-text answer. Answering closes the
/// question; the daemon queues the answer to the asking session.
struct ChainQuestionsInbox: View {
    @Environment(AppModel.self) private var model
    let slug: String

    var body: some View {
        let questions = model.openQuestions(in: slug)
        if !questions.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label("\(questions.count) question\(questions.count == 1 ? "" : "s") for you",
                      systemImage: "questionmark.bubble.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                // Long question text must not set the split view's minimum height.
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(questions) { ChainQuestionCard(question: $0) }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
    }
}

private struct ChainQuestionCard: View {
    @Environment(AppModel.self) private var model
    let question: ChainHandoff
    @State private var draft = ""
    @State private var sending = false
    @State private var failure: String?

    var body: some View {
        let asker = question.source.sessionId.flatMap { id in model.sessions.first { $0.id == id }?.title }
        VStack(alignment: .leading, spacing: 6) {
            Text(asker ?? "A session that no longer exists")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(question.summary)
                .font(.system(size: 12))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                ForEach(question.questionOptions, id: \.self) { option in
                    Button(option) { send(option) }
                        .disabled(sending)
                        .help("Answer \u{201C}\(option)\u{201D}")
                }
            }
            HStack(spacing: 6) {
                TextField("Answer in your own words", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { send(draft) }
                    .accessibilityLabel("Answer")
                Button("Send") { send(draft) }
                    .disabled(sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.08)))
    }

    /// The draft is kept until the core confirms: a refused answer stays typed, with the
    /// reason beside it. A confirmed one closes the question and the card goes away.
    private func send(_ answer: String) {
        guard !sending else { return }
        sending = true
        failure = nil
        Task {
            defer { sending = false }
            do {
                try await model.answerQuestion(question, answer)
                draft = ""
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

/// The chain's handoffs other than questions (juancode-043.3): the open ones as next
/// actions, most urgent first, each with its owner, issue, summary and evidence and a
/// click through to the owner; the closed ones folded away as history.
struct ChainHandoffsPanel: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    @State private var showHistory = false

    var body: some View {
        let all = model.chainHandoffs.handoffs(in: chain.slug).filter { !$0.isQuestion }
        let open = all.filter(\.isOpen)
            .map { ($0, standing($0)) }
            .sorted { $0.1 < $1.1 }
        let closed = all.filter { !$0.isOpen }.reversed()
        if !all.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if !open.isEmpty {
                    Text("NEXT ACTIONS").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(open, id: \.0.id) { handoff, standing in
                                row(handoff, standing: standing)
                            }
                        }
                    }
                    .frame(maxHeight: 180)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if !closed.isEmpty {
                    DisclosureGroup("History · \(closed.count) closed", isExpanded: $showHistory) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(closed)) { row($0, standing: nil) }
                        }
                    }
                    .font(.caption)
                }
            }
        }
    }

    private func standing(_ h: ChainHandoff) -> ChainHandoffStanding {
        let id = h.target.sessionId
        return h.standing(owner: id.flatMap { id in model.sessions.first { $0.id == id } },
                          activity: id.flatMap(model.activity))
    }

    private func name(_ owner: ChainHandoffOwner) -> String {
        guard let id = owner.sessionId else { return "You" }
        return model.sessions.first { $0.id == id }?.title ?? "A removed session"
    }

    private func tint(_ s: ChainHandoffStanding?) -> Color {
        switch s {
        case .needsYou?, .stalled?: return .orange
        case .working?: return .blue
        case .unknown?, .onHold?, .gone?, nil: return .secondary
        }
    }

    /// Open the handoff's owner: its member tab, or the session itself outside the chain.
    private func openOwner(_ h: ChainHandoff) {
        guard let id = h.target.sessionId else { return }
        let ref = ChainMemberRef(kind: .session, ref: id)
        if chain.contains(ref) {
            model.selectChainMember(ref)
        } else if model.sessions.contains(where: { $0.id == id }) {
            model.selection = id
        }
    }

    private func row(_ h: ChainHandoff, standing: ChainHandoffStanding?) -> some View {
        let opens = h.target.sessionId.map { id in model.sessions.contains { $0.id == id } } ?? false
        return Button { openOwner(h) } label: {
            HStack(alignment: .top, spacing: 8) {
                Text(standing?.title ?? "Closed")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint(standing))
                    .frame(width: 70, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text("\(name(h.source)) → \(name(h.target))").lineLimit(1)
                        if h.state == .acknowledged { Text("· acknowledged") }
                        if let issue = h.beadsIssue { Text("· \(issue)") }
                        Text("· \(relativeTime(h.updatedAt))")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    Text(h.summary).font(.callout).lineLimit(2).truncationMode(.tail)
                    if let reason = h.closureReason, !reason.isEmpty {
                        Text("Closed: \(reason)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if let evidence = h.evidenceRef {
                        Text("Evidence: \(evidence)").font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).textSelection(.enabled)
                    }
                }
                Spacer(minLength: 4)
                if opens { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.appHairline(0.04)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!opens)
        .help(opens ? "Open \(name(h.target))" : h.summary)
        .accessibilityLabel("\(standing?.title ?? "Closed") handoff from \(name(h.source)) to \(name(h.target)): \(h.summary)")
    }
}
