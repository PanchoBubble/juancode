import SwiftUI
import JuancodeCore
import JuancodeDesktop

// The chain overview's Overview state (juancode-hd99.3, designs/chains.fig "Chain overview /
// Proposed · Overview"): the headline, the blocking question, epic progress, worker stages,
// related work and handoffs, every piece read from what the chain already records.

/// The latest `summary` note and the epic's children, re-read while shown. Shared by
/// Overview and the headline strip above Connections.
@MainActor @Observable
final class ChainOverviewData {
    var summary: ChainNote?
    /// nil until bd answered, or when the chain has no epic.
    var epicTickets: [BeadsIssue]?

    func poll(_ chain: Chain, model: AppModel) async {
        var lastEpicRead = Date.distantPast
        while !Task.isCancelled {
            summary = ChainNotes.read(chainId: chain.id).last(where: \.isSummary)
            if let epic = chain.epic, let cwd = model.beadsCwd(for: chain),
               Date().timeIntervalSince(lastEpicRead) >= 30 {
                let kids = await getEpicTickets(cwd, epic: epic)
                guard !Task.isCancelled else { return }
                epicTickets = kids
                lastEpicRead = Date()
            }
            await Nap.duration(.seconds(5))
        }
    }

    /// (closed, total) under the epic; nil while unknown.
    var ticketCounts: (done: Int, total: Int)? {
        guard let kids = epicTickets else { return nil }
        return (kids.filter { $0.status == "closed" }.count, kids.count)
    }
}

/// Who wrote a note: you, the member's role, or its session title.
@MainActor
func chainNoteAuthor(_ note: ChainNote, chain: Chain, model: AppModel) -> String {
    if note.byYou { return "you" }
    let role = chain.members.first { $0.kind == .session && $0.ref == note.author }?.role
    return role ?? note.authorName ?? model.sessions.first { $0.id == note.author }?.title ?? "agent"
}

/// "HEADLINE / ORCHESTRATOR · 4m ago" over the summary text; a quiet placeholder without one.
struct ChainHeadline: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    let summary: ChainNote?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text("HEADLINE")
                if let summary {
                    Text("/")
                    Text(chainNoteAuthor(summary, chain: chain, model: model).uppercased())
                    Text("· \(relativeTime(summary.at))")
                }
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color.accentColor)
            Text(summary?.text ?? "No headline yet. The orchestrator sets one with chain_note kind summary.")
                .font(summary == nil ? .callout : .title3.weight(.semibold))
                .foregroundStyle(summary == nil ? .secondary : .primary)
                .textSelection(.enabled)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "AT-42 Export reports ›" with a bar and "3 of 6 tickets closed".
struct ChainEpicProgress: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    let counts: (done: Int, total: Int)?

    var body: some View {
        if let epic = chain.epic {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button {
                        RightRailPrefs.setScope(.epic(epic), for: RightRailPanel.tickets.rawValue)
                        model.setRailPanelShown(.tickets, true)
                    } label: {
                        HStack(spacing: 6) {
                            Text(epic).fontWeight(.semibold)
                            Text(model.knownTicketTitles[epic] ?? "Epic")
                            Image(systemName: "chevron.right").font(.caption2)
                        }
                        .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help("Show \(epic) in the Tickets tab")
                    .clickCursor()
                    Spacer(minLength: 8)
                    Text(counts.map { "\($0.done) of \($0.total) tickets closed" } ?? "Ticket count unknown")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                ProgressView(value: Double(counts?.done ?? 0), total: Double(max(counts?.total ?? 1, 1)))
                    .tint(.green)
            }
        }
    }
}

struct ChainOverviewPane: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    let data: ChainOverviewData
    let showConnections: () -> Void

    var body: some View {
        let row = chainPanelRow(chain, live: model.rightPanelLive)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ChainHeadline(chain: chain, summary: data.summary)
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.appHairline(0.05)))
                if let question = row.questions.first { blocker(question, more: row.questions.count - 1) }
                ChainEpicProgress(chain: chain, counts: data.ticketCounts)
                workers(row)
                related
                handoffs
            }
            .padding(.bottom, 12)
        }
    }

    private func blocker(_ q: ChainHandoff, more: Int) -> some View {
        let asker = q.source.sessionId
        let member = chain.members.first { $0.kind == .session && $0.ref == asker }
        let title = model.sessions.first { $0.id == asker }?.title
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(q.questionText.split(separator: "\n").first.map(String.init) ?? q.questionText)
                    .font(.headline).foregroundStyle(.orange).lineLimit(2)
                Text([title, member?.role?.capitalized, relativeTime(q.createdAt),
                      more > 0 ? "+\(more) more" : nil].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Answer in Needs you ›") {
                model.questionsWindow.show(.chain(chain.slug), select: q.id, model: model)
            }
            .controlSize(.small)
            .help("Open this question to reply")
            .clickCursor()
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Blocking question: \(q.questionText)")
    }

    private func workers(_ row: ChainPanelRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("WORKERS  /  \(row.progress.caption.uppercased())")
                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            HStack(spacing: 24) {
                stage("Plan", row.plan, missing: "No planner assigned")
                stage("Build", row.build, missing: "No implementer assigned")
                stage("Test", row.test, missing: "No tester assigned")
                Spacer(minLength: 0)
            }
        }
    }

    private func stage(_ name: String, _ s: RoleStage, missing: String) -> some View {
        Group {
            if s.total == 0 {
                Text(missing).foregroundStyle(.secondary)
            } else {
                Text("\(name)  \(s.done)/\(s.total) done")
                    .foregroundStyle(s.done >= s.total ? Color.green : Color.orange)
            }
        }
        .font(.callout)
    }

    @ViewBuilder
    private var related: some View {
        let prs = chain.members.filter { $0.kind == .trackedPr }.compactMap { model.tracked[$0.ref] }
        let subs = model.chains.children(of: chain.slug)
        HStack(spacing: 8) {
            ForEach(prs, id: \.id) { pr in
                chip("#\(pr.number) \(pr.title)", systemImage: "arrow.triangle.pull", tint: pr.snapshot.checks.color) {
                    model.openGitHubForTrackedPr(pr)
                }
            }
            ForEach(subs, id: \.slug) { sub in
                chip("\(sub.name) · Sub-chain", systemImage: "link", tint: .secondary) {
                    model.openChain(slug: sub.slug)
                }
            }
            chip("View connections", systemImage: "point.3.connected.trianglepath.dotted", tint: .secondary, action: showConnections)
            Spacer(minLength: 0)
        }
    }

    private func chip(_ title: String, systemImage: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: 260, alignment: .leading)
        }
        .buttonStyle(.bordered).controlSize(.small)
        .tint(tint)
        .clickCursor()
    }

    @ViewBuilder
    private var handoffs: some View {
        let list = model.chainHandoffs.handoffs(in: chain.slug)
            .filter { !$0.isQuestion && $0.sessionUpdate == nil }
            .sorted { ($0.isOpen ? 0 : 1, -$0.updatedAt) < ($1.isOpen ? 0 : 1, -$1.updatedAt) }
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("HANDOFFS").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Button("View connections ›", action: showConnections)
                        .buttonStyle(.plain).foregroundStyle(Color.accentColor).font(.caption)
                        .clickCursor()
                }
                .padding(.bottom, 6)
                ForEach(list.prefix(8)) { h in
                    Divider()
                    let handover = handoverText(h)
                    HStack(spacing: 12) {
                        Text(handover == nil ? "\(ownerName(h.source))  →  \(ownerName(h.target))" : ownerName(h.target))
                            .font(.callout.weight(.medium)).lineLimit(1)
                            .frame(width: 260, alignment: .leading)
                        Text(handover ?? h.summary.split(separator: "\n").first.map(String.init) ?? "")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 8)
                        Text(h.state.title).font(.callout.weight(.medium))
                            .foregroundStyle(handoffColor(h.state))
                    }
                    .padding(.vertical, 8)
                    .help("\(h.summary)\n\n\(h.state.title) · \(h.delivery.title) · updated \(relativeTime(h.updatedAt))"
                        + (h.closureReason.map { "\nClosed: \($0)" } ?? ""))
                }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.appHairline(0.04)))
        }
    }

    /// "Context handover · 82% → 12%" when the target's recorded predecessor is the
    /// source (juancode-hd99.9); nil for an ordinary handoff.
    private func handoverText(_ h: ChainHandoff) -> String? {
        guard let s = h.source.sessionId, let t = h.target.sessionId,
              let successor = model.sessions.first(where: { $0.id == t }), successor.successorOf == s else { return nil }
        let before = model.sessions.first { $0.id == s }?.usage?.contextPercent
        let now = successor.usage?.contextPercent
        let pcts = [before, now].map { $0.map { "\($0)%" } ?? "unknown" }
        return "Context handover · \(pcts[0]) → \(pcts[1])"
    }

    private func ownerName(_ owner: ChainHandoffOwner) -> String {
        guard let id = owner.sessionId else { return "You" }
        return model.sessions.first { $0.id == id }?.title ?? "Gone session"
    }
}

func handoffColor(_ state: ChainHandoffState) -> Color {
    switch state {
    case .pending: .orange
    case .acknowledged: .purple
    case .closed: .green
    }
}
