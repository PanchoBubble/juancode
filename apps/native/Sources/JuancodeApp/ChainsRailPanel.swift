import SwiftUI
import JuancodeCore
import JuancodeDesktop

// The right panel's Chains tab (state A, docs/design/right-panel/): one card per chain,
// ordered by the attention model (`chainsPanel`): what needs you, then the running
// chains collapsed to one line, then "N inactive chains · Show". A click opens the
// chain view; close and reopen sit on hover and in the context menu. The writes go
// through AppModel's chain passthroughs and the list follows the daemon's broadcast,
// so a close shows up here when the book says so, never optimistically.

struct ChainsRailPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @AppStorage("chains.rail.showInactive") private var showInactive = false
    /// The chain drilled into (state B). The list stays mounted under it, so back
    /// finds it scrolled where it was.
    @State private var openSlug: String?

    var body: some View {
        let detail = openSlug.flatMap { model.chains[$0] }
        ZStack {
            list
                .opacity(detail == nil ? 1 : 0)
                .allowsHitTesting(detail == nil)
                .accessibilityHidden(detail != nil)
            if let detail {
                ChainPanelDetail(chain: detail) { openSlug = nil }
            }
        }
    }

    private var list: some View {
        let panel = model.chainsPanelNow
        return VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if !model.supportsChains {
                        note("This core doesn't keep chains.")
                    } else if noneRunning(panel) {
                        EmptyPanelState(icon: "link", title: "No chains running",
                                        text: "Ask an assistant chat to dispatch work, or start a chain from a goal or an epic.") {
                            Button("Start chain…", systemImage: "plus") { model.startLoop() }
                                .help("Start an orchestrator on a new goal or an existing epic; it gets its own chain")
                            Button("New chat", systemImage: "bubble.left") { oracle.newAssistantChat() }
                        }
                    }
                    if !panel.needsYou.isEmpty {
                        header("Needs you", panel.needsYou.count)
                        ForEach(panel.needsYou) { ChainRailRow(row: $0, expanded: true) { openSlug = $0 } }
                    }
                    if !panel.running.isEmpty {
                        header("Running", panel.running.count)
                        ForEach(panel.running) { ChainRailRow(row: $0) { openSlug = $0 } }
                    }
                    if !panel.inactive.isEmpty {
                        inactiveToggle(count: panel.inactive.count)
                        if showInactive {
                            ForEach(panel.inactive) { ChainRailRow(row: $0) { openSlug = $0 } }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            if model.supportsChains && !noneRunning(panel) {
                HStack {
                    Button("Start chain…", systemImage: "plus") { model.startLoop() }
                        .buttonStyle(.bordered).controlSize(.small).font(.system(size: 11))
                        .help("Start an orchestrator on a new goal or an existing epic; it gets its own chain")
                        .clickCursor()
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
    }

    private func noneRunning(_ panel: ChainsPanel) -> Bool { panel.needsYou.isEmpty && panel.running.isEmpty }

    private func header(_ title: String, _ count: Int) -> some View {
        Text("\(title) · \(count)")
            .font(.system(size: 9, weight: .semibold))
            .textCase(.uppercase).tracking(0.5)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 3)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func inactiveToggle(count: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "archivebox").font(.system(size: 10))
            Text(count == 1 ? "1 inactive chain" : "\(count) inactive chains")
            Spacer(minLength: 0)
            Button(showInactive ? "Hide" : "Show") {
                withAnimation(.snappy(duration: 0.2)) { showInactive.toggle() }
            }
            .buttonStyle(.borderless)
            .help(showInactive ? "Hide closed chains" : "Show closed chains, to reopen one")
            .clickCursor()
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 3)
    }
}

/// One chain. Expanded (it needs you): tag and name, epic chip, progress bar with its
/// caption, and the Plan › Build › Test strip. Otherwise one line with a mini bar and
/// n/m. Open on click, close or reopen on hover and from the context menu; also a drop
/// target for tagging items into it.
private struct ChainRailRow: View {
    @Environment(AppModel.self) private var model
    let row: ChainPanelRow
    var expanded = false
    /// A click on the title drills into the chain in place.
    var drill: (String) -> Void = { _ in }
    @State private var hovering = false
    @State private var targeted = false

    private var chain: Chain { row.chain }

    var body: some View {
        let open = model.chainView?.slug == chain.slug
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                // The row is the click target; the badge only labels it.
                ChainBadge(chain: chain, opens: false, size: 10)
                    .onTapGesture { drill(chain.slug) }
                    .help("Open \(chain.name) here")
                Spacer(minLength: 0)
                if expanded {
                    let asks = row.questions.count + row.failingPrs.count
                    Text("\(asks)")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(Circle().fill(Color.orange))
                        .help(askHelp)
                } else {
                    ChainProgressBar(progress: row.progress).frame(width: 40, height: 3)
                    Text("\(row.progress.done)/\(row.progress.total)")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                // Always laid out, only shown on hover: inserting it grew the row and
                // shifted every row under it.
                stateButton
                    .opacity(hovering ? 1 : 0)
                    .allowsHitTesting(hovering)
            }
            if expanded {
                ChainProgressBar(progress: row.progress).frame(height: 4)
                HStack(spacing: 6) {
                    Text(row.progress.caption)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let epic = chain.epic { epicChip(epic) }
                }
                if row.plan.total + row.build.total + row.test.total > 0 { stages }
                if let question = row.questions.first {
                    ChainRailQuestion(question: question, more: row.questions.count - 1)
                }
                ChainRailSessions(chain: chain)
                ChainRailFooter(chain: chain)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, expanded ? 8 : 5)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(open ? Color.appSelection : Color.appHairline(hovering || expanded ? 0.1 : 0)))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .strokeBorder(Color.accentColor, lineWidth: 1.5)
            .opacity(targeted ? 1 : 0))
        .opacity(chain.isActive ? 1 : 0.6)
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onTapGesture { model.openChain(slug: chain.slug) }
        .onHover { hovering = $0 }
        .clickCursor()
        .help(chain.isActive ? "Open chain \(chain.name)" : "Open chain \(chain.name) (closed)")
        .contextMenu {
            Button("Open Chain") { model.openChain(slug: chain.slug) }
            Button("Show Details…") { model.showChainDetail(slug: chain.slug) }
            if chain.isActive {
                Button("Close Chain") { close() }
            } else {
                Button("Reopen Chain") { reopen() }
            }
        }
        .dropDestination(for: String.self) { items, _ in
            targeted = false
            return ChainDrop.accept(items, into: chain, model: model)
        } isTargeted: { targeted = $0 && chain.isActive }
    }

    private var askHelp: String {
        var parts: [String] = []
        if !row.questions.isEmpty { parts.append(row.questions.count == 1 ? "1 open question" : "\(row.questions.count) open questions") }
        if !row.failingPrs.isEmpty { parts.append(row.failingPrs.count == 1 ? "1 PR failing CI" : "\(row.failingPrs.count) PRs failing CI") }
        return parts.joined(separator: " · ")
    }

    /// The epic's short id ("i2hv" for "juancode-i2hv"); the full id in the tooltip.
    private func epicChip(_ epic: String) -> some View {
        Text(epic.split(separator: "-").last.map(String.init) ?? epic)
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill(Color.appHairline(0.12)))
            .help("Epic \(epic)")
    }

    private var stages: some View {
        HStack(spacing: 4) {
            stage("Plan", "checklist", row.plan)
            Image(systemName: "chevron.right").font(.system(size: 7)).foregroundStyle(.tertiary)
            stage("Build", "hammer", row.build)
            Image(systemName: "chevron.right").font(.system(size: 7)).foregroundStyle(.tertiary)
            stage("Test", "flask", row.test)
        }
    }

    private func stage(_ title: String, _ icon: String, _ s: RoleStage) -> some View {
        let finished = s.total > 0 && s.done == s.total
        return HStack(spacing: 3) {
            Image(systemName: finished ? "checkmark" : icon).font(.system(size: 9))
            Text(title)
            if s.total > 0 && !finished { Text("\(s.total)").foregroundStyle(.secondary) }
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(finished ? Color.green : s.total > 0 ? Color.primary : Color.secondary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 4).fill(Color.appHairline(0.08)))
        .help(s.total == 0 ? "No \(title.lowercased()) sessions" : "\(s.done) of \(s.total) done")
    }

    private var stateButton: some View {
        Button {
            chain.isActive ? close() : reopen()
        } label: {
            Image(systemName: chain.isActive ? "xmark" : "arrow.uturn.backward")
                .font(.system(size: 9, weight: .semibold))
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(chain.isActive ? "Close chain — it keeps its members and can be reopened"
                             : "Reopen chain")
        .clickCursor()
    }

    private func close() {
        // Closing the chain on screen leaves its view, like any other way out of it.
        if model.chainView?.slug == chain.slug { model.exitChain() }
        Task { await model.closeChain(chain.slug) }
    }

    private func reopen() {
        Task { await model.reopenChain(chain.slug) }
    }
}

/// The chain's oldest open `chain_ask`, inline: who asks, the question, its numbered
/// options as buttons, and Open (the Questions window, for a free-form reply). An
/// answer closes the handoff through the core and posts no chain note (owner default 6);
/// the card leaves Needs you when the core's broadcast says the question is closed.
private struct ChainRailQuestion: View {
    @Environment(AppModel.self) private var model
    let question: ChainHandoff
    /// Further open questions in this chain, answered through Open.
    let more: Int
    @State private var sending = false
    @State private var failure: String?

    var body: some View {
        let asker = model.sessions.first { $0.id == question.source.sessionId }
        let options = question.questionOptions
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Circle().fill(Color.blue).frame(width: 6, height: 6)
                Text("\(askerName(asker)) asks").font(.system(size: 11, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 0)
                Text(relativeTime(question.createdAt)).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Text(question.questionText)
                .font(.system(size: 11))
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .help(question.questionText)
            // Stacks when the answers don't fit the panel's width on one line.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) { buttons(options) }
                VStack(alignment: .leading, spacing: 5) { buttons(options) }
            }
            .controlSize(.small).font(.system(size: 11))
            .disabled(sending)
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10)).foregroundStyle(.red).lineLimit(2)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.blue.opacity(0.1)))
        // The card opens the chain on click; a click in here must not.
        .onTapGesture {}
    }

    @ViewBuilder
    private func buttons(_ options: [String]) -> some View {
        ForEach(Array(options.enumerated()), id: \.offset) { index, option in
            answerButton(option, primary: index == 0)
        }
        Button("Open", systemImage: "arrow.up.forward.square") {
            model.questionsWindow.show(.chain(question.chainSlug), model: model)
        }
        .buttonStyle(.bordered)
        .help(more > 0 ? "Answer in the Questions window (\(more) more open)" : "Answer in the Questions window")
        .clickCursor()
    }

    private func askerName(_ asker: SessionMeta?) -> String {
        let role = model.chains[question.chainSlug]?.members
            .first { $0.kind == .session && $0.ref == question.source.sessionId }?.role
        return role.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? asker?.title ?? "A session"
    }

    @ViewBuilder
    private func answerButton(_ option: String, primary: Bool) -> some View {
        let button = Button(option) { answer(option) }
            .help("Reply \"\(option)\"")
            .clickCursor()
        if primary { button.buttonStyle(.borderedProminent) } else { button.buttonStyle(.bordered) }
    }

    private func answer(_ option: String) {
        guard !sending else { return }
        sending = true
        failure = nil
        Task {
            defer { sending = false }
            do { try await model.answerQuestion(question, option) } catch { failure = error.localizedDescription }
        }
    }
}

/// The chain's sessions as the sidebar's one-line rows (`SessionRowHost`), nested under
/// the orchestrator with tree guides in the chain colour. Without an orchestrator they
/// sit flat, in the order they joined.
struct ChainRailSessions: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    /// Children ordered planner, implementer, tester (the opened chain's "by role").
    var byRole = false

    var body: some View {
        let byId = Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let members = chain.members.filter { $0.kind == .session && byId[$0.ref] != nil }
        let root = members.first { $0.role == "orchestrator" }
        let order = ["planner", "implementer", "tester"]
        let rank = { (m: ChainMember) in order.firstIndex(of: m.role ?? "") ?? order.count }
        let unsorted = members.filter { $0 != root }
        // Stable: same-role sessions keep the order they joined.
        let children = byRole ? unsorted.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element) : unsorted
        if !members.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                if let root, let meta = byId[root.ref] { row(meta, role: root.role, nested: false) }
                ForEach(Array(children.enumerated()), id: \.element.ref) { index, member in
                    if let meta = byId[member.ref] {
                        row(meta, role: member.role, nested: root != nil,
                            last: index == children.count - 1)
                    }
                }
            }
            .onTapGesture {}
        }
    }

    private func row(_ meta: SessionMeta, role: String?, nested: Bool, last: Bool = false) -> some View {
        SessionRowHost(meta: meta, external: false,
                       selected: model.selection == meta.id,
                       titleHighlight: nil, bodySnippet: nil,
                       hoverMenu: { AnyView(Button("Show in Sidebar") {
                           model.selectSidebarSession(meta.id)
                           model.focusTerminal()
                       }) })
            // Its own hover pill (× and menu) sits under this pair, which covers it.
            .panelRowLinks(session: meta.id, chain: chain)
            .contentShape(Rectangle())
            .onTapGesture { model.openFromPanel(session: meta.id) }
            .padding(.vertical, 6)
            .help(role.map { "\(meta.title) · \($0)" } ?? meta.title)
            .padding(.leading, nested ? 14 : 0)
            .overlay(alignment: .topLeading) {
                if nested {
                    // ├ for a middle child, └ for the last, in the chain's colour.
                    let guide = ChainBadge.color(for: chain.slug)
                    ZStack(alignment: .topLeading) {
                        Rectangle().fill(guide).frame(width: 1, height: last ? SessionRow.height / 2 : SessionRow.height)
                        Rectangle().fill(guide).frame(width: 6, height: 1).offset(y: SessionRow.height / 2)
                    }
                    .padding(.leading, 6)
                }
            }
    }
}

/// The card's last line: its PR with the CI icon, ticket counts "n/m · k blocked", and
/// the time of the last chain note. Tickets come from the chain's epic when it has one
/// (bd, re-read every 30 s), else from its tagged beads members; notes from the
/// sidecar's file, re-read on the same beat.
private struct ChainRailFooter: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    @State private var epicTickets: [BeadsIssue]?
    @State private var lastNote: ChainNote?

    var body: some View {
        let pr = chain.members.lazy.filter { $0.kind == .trackedPr }.compactMap { model.tracked[$0.ref] }.first
        let tickets = ticketCounts
        HStack(spacing: 8) {
            if let pr {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.pull").foregroundStyle(.secondary)
                    Text("#\(pr.number)")
                    Image(systemName: pr.snapshot.checks.icon).foregroundStyle(pr.snapshot.checks.color)
                }
                .onTapGesture { model.openGitHubForTrackedPr(pr) }
                .help("Open \(pr.title)")
            }
            if let tickets {
                HStack(spacing: 3) {
                    Image(systemName: "checklist").foregroundStyle(.secondary)
                    Text("\(tickets.done)/\(tickets.total)")
                    if tickets.blocked > 0 { Text("· \(tickets.blocked) blocked").foregroundStyle(.orange) }
                }
                .help(chain.epic.map { "Tickets under \($0)" } ?? "Tickets tagged into this chain")
            }
            Spacer(minLength: 0)
            if let lastNote {
                Text("note " + Date(timeIntervalSince1970: Double(lastNote.at) / 1000)
                    .formatted(date: .omitted, time: .shortened))
                    .foregroundStyle(.tertiary)
                    .help(lastNote.text)
            }
        }
        .font(.system(size: 10).monospacedDigit())
        .lineLimit(1)
        .task(id: "\(chain.id)\u{0}\(chain.epic ?? "")") { await poll() }
    }

    private var ticketCounts: (done: Int, total: Int, blocked: Int)? {
        if let epicTickets, !epicTickets.isEmpty, let epic = chain.epic {
            let sections = EpicTickets.sections(epic: epic, children: epicTickets)
            let count = { (s: EpicSection) in sections.first { $0.0 == s }?.1.count ?? 0 }
            return (count(.done), epicTickets.count, count(.blocked))
        }
        let beads = chain.members.filter { $0.kind == .beads }
        guard !beads.isEmpty else { return nil }
        return (beads.filter { $0.done == true }.count, beads.count, 0)
    }

    private func poll() async {
        while !Task.isCancelled {
            let notes = ChainNotes.read(chainId: chain.id)
            lastNote = notes.last { !$0.isSummary }
            if let epic = chain.epic, let cwd = model.beadsCwd(for: chain) {
                let kids = await getEpicTickets(cwd, epic: epic)
                guard !Task.isCancelled else { return }
                epicTickets = kids
            }
            await Nap.duration(.seconds(30))
        }
    }
}

/// Done green, working dark green, waiting on you blue, not started grey, each segment
/// as wide as its share of the chain's worker sessions.
struct ChainProgressBar: View {
    let progress: ChainProgress

    var body: some View {
        let parts: [(Int, Color)] = [
            (progress.done, .green), (progress.working, Color.green.opacity(0.45)),
            (progress.waiting, .blue), (progress.notStarted, Color.appHairline(0.25)),
        ]
        GeometryReader { geo in
            HStack(spacing: 1) {
                if progress.total == 0 {
                    Capsule().fill(Color.appHairline(0.25))
                }
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    if part.0 > 0 {
                        Capsule().fill(part.1)
                            .frame(width: max(0, geo.size.width * CGFloat(part.0) / CGFloat(max(progress.total, 1)) - 1))
                    }
                }
            }
        }
    }
}

/// What dropping onto a chain row tags into it. The app's drags carry plain strings;
/// today a sidebar session row (its session id) is the one that names a taggable item.
/// Other kinds (PR rows, tickets) can learn to drop here by teaching this one place.
enum ChainDrop {
    @MainActor
    static func accept(_ items: [String], into chain: Chain, model: AppModel) -> Bool {
        guard chain.isActive else { return false }
        let ids = items.filter { id in
            model.sessions.contains { $0.id == id }
                && !chain.contains(ChainMemberRef(kind: .session, ref: id))
        }
        guard !ids.isEmpty else { return false }
        Task {
            for id in ids { await model.setChain(chain.slug, for: .session, ref: id) }
        }
        return true
    }
}

extension AppModel {
    /// What the right panel's attention model reads from live state (juancode-gxoe.4).
    /// Only the open questions are handed over: the panel never reads another handoff, and
    /// narrowing here avoids re-scanning the whole history per caller (juancode-m3mt.39).
    var rightPanelLive: RightPanelLive {
        RightPanelLive(
            handoffs: chainHandoffs.openQuestions,
            sessions: Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
            activity: activities,
            prChecks: tracked.mapValues(\.snapshot.checks))
    }

    /// The Chains panel for the current state, built once and reused by the rail, the tab
    /// counts and the collapsed strip until one of its inputs changes (juancode-m3mt.39).
    var chainsPanelNow: ChainsPanel {
        let key = ChainsPanelMemo.Key(book: chains, questions: chainHandoffs.openQuestions, sessions: sessions,
                                      activity: activities, prChecks: tracked.mapValues(\.snapshot.checks))
        if let hit = chainsPanelMemo.hit, hit.key == key { return hit.panel }
        let panel = chainsPanel(chains, live: rightPanelLive)
        chainsPanelMemo.hit = (key, panel)
        return panel
    }

    /// What in `chain`, or any chain nested under it, is waiting on you: sessions at a
    /// prompt, tracked PRs with an open decision.
    func chainAttention(_ chain: Chain) -> ChainAttention {
        ChainAttention(chains.subtree(of: chain.slug, surfaced: false),
                       waiting: { activity($0) == .waitingInput },
                       deciding: { tracked[$0].map { !$0.notifications.isEmpty } ?? false })
    }
}

/// One cached `ChainsPanel` with the inputs it came from. Comparing the key is cheap when
/// nothing changed: arrays and dictionaries short-circuit on identical storage.
@MainActor
final class ChainsPanelMemo {
    struct Key: Equatable {
        var book: ChainBook
        var questions: [ChainHandoff]
        var sessions: [SessionMeta]
        var activity: [String: SessionActivity]
        var prChecks: [String: PrChecks]
    }
    var hit: (key: Key, panel: ChainsPanel)?
}
