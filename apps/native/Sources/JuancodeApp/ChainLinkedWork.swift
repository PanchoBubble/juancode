import SwiftUI
import JuancodeCore
import JuancodeDesktop

// The chain overview's Linked work state (juancode-hd99.6, designs/chains.fig "Linked
// work / Proposed"): one row per ticket, following only recorded links across it — the
// handoffs that name the ticket (their target session, state and age) and the PRs those
// sessions' tracked watches name. Members no row reaches are counted as unlinked.

struct ChainLinkedWorkView: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    let data: ChainOverviewData
    let query: String
    @State private var showUnlinked = false

    private struct Row: Identifiable {
        var id: String
        var title: String
        var status: String
        var handoffs: [ChainHandoff]
        var prs: [TrackedPr]
    }

    private var rows: [Row] {
        let handoffs = model.chainHandoffs.handoffs(in: chain.slug).filter { !$0.isQuestion && $0.sessionUpdate == nil }
        var tickets: [(String, String, String)] = (data.epicTickets ?? []).map { ($0.id, $0.title, $0.isClosed ? "Closed" : $0.ready ? "Ready" : $0.blocked ? "Blocked" : $0.status.replacingOccurrences(of: "_", with: " ").capitalized) }
        for m in chain.members where m.kind == .beads && !tickets.contains(where: { $0.0 == m.ref }) && m.ref != chain.epic {
            tickets.append((m.ref, m.title ?? m.ref, m.done == true ? "Closed" : "Open"))
        }
        return tickets.map { id, title, status in
            let named = handoffs.filter { $0.beadsIssue == id }.sorted { $0.updatedAt > $1.updatedAt }
            let sessions = Set(named.compactMap { $0.target.sessionId })
            let prs = model.tracked.values.filter { sessions.contains($0.sessionId) }.sorted { $0.number < $1.number }
            return Row(id: id, title: title, status: status, handoffs: named, prs: prs)
        }
        .filter { row in
            let q = query.trimmingCharacters(in: .whitespaces).lowercased()
            guard !q.isEmpty else { return true }
            let text = [row.id, row.title] + row.handoffs.map { sessionTitle($0.target) } + row.prs.map { "#\($0.number) \($0.title)" }
            return text.contains { $0.lowercased().contains(q) }
        }
    }

    /// Members no row links to: sessions not targeted by a ticket's handoff, PRs not
    /// reached from one, tickets outside the rows.
    private func unlinked(_ rows: [Row]) -> [ChainMember] {
        let sessions = Set(rows.flatMap { $0.handoffs.compactMap { $0.target.sessionId } })
        let prs = Set(rows.flatMap { $0.prs.map(\.id) })
        let tickets = Set(rows.map(\.id))
        return chain.members.filter { m in
            switch m.kind {
            case .session: !sessions.contains(m.ref) && m.role != "orchestrator"
            case .trackedPr: !prs.contains(m.ref)
            case .beads: !tickets.contains(m.ref) && m.ref != chain.epic
            case .linear: true
            }
        }
    }

    var body: some View {
        let rows = rows
        let loose = unlinked(rows)
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    header(chain.epic.map { "Ticket  /  \($0)" } ?? "Ticket")
                    header("Session  /  Handoff")
                    header("Pull request")
                }
                if rows.isEmpty {
                    Text(chain.epic != nil && data.epicTickets == nil ? "Reading the epic's tickets…"
                         : query.isEmpty ? "No tickets in this chain yet." : "No matching tickets.")
                        .font(.callout).foregroundStyle(.secondary).padding(.vertical, 12)
                }
                ForEach(rows) { row in
                    HStack(alignment: .top) {
                        cell {
                            link("\(row.id)  \(row.title)") { _ = model.openTerminalRef(row.id) }
                            Text(row.status).font(.caption).foregroundStyle(.secondary)
                        }
                        cell {
                            if row.handoffs.isEmpty { Text("No linked session").foregroundStyle(.secondary) }
                            ForEach(row.handoffs.prefix(3)) { h in
                                link(sessionTitle(h.target)) { open(h.target) }
                                Text("\(h.state.title) · \(relativeTime(h.updatedAt))")
                                    .font(.caption).foregroundStyle(handoffColor(h.state))
                                    .help("\(h.summary)\n\nFrom \(sessionTitle(h.source)) · \(h.delivery.title)"
                                          + (h.closureReason.map { "\nClosed: \($0)" } ?? ""))
                            }
                        }
                        cell {
                            if row.prs.isEmpty { Text("No linked PR").foregroundStyle(.secondary) }
                            ForEach(row.prs, id: \.id) { pr in
                                link("#\(pr.number)  \(pr.title)") { model.openGitHubForTrackedPr(pr) }
                                Image(systemName: pr.snapshot.checks.icon).font(.caption)
                                    .foregroundStyle(pr.snapshot.checks.color)
                            }
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.appHairline(0.05)))
                }
                HStack {
                    if !loose.isEmpty {
                        Button("Unlinked members  \(loose.count) \(showUnlinked ? "⌃" : "›")") { showUnlinked.toggle() }
                            .buttonStyle(.plain).foregroundStyle(Color.accentColor).clickCursor()
                    }
                    Spacer()
                    if let epic = chain.epic {
                        Button("Open epic in Tickets ›") {
                            RightRailPrefs.setScope(.epic(epic), for: RightRailPanel.tickets.rawValue)
                            model.setRailPanelShown(.tickets, true)
                        }
                        .buttonStyle(.plain).foregroundStyle(Color.accentColor).clickCursor()
                    }
                }
                .padding(.top, 6)
                if showUnlinked {
                    ForEach(loose, id: \.memberRef) { m in
                        let label = ChainTabLabel(m, model: model)
                        Button { model.selectChainMember(m.memberRef) } label: {
                            Label(label.title + (label.detail.map { " · \($0)" } ?? ""), systemImage: label.icon)
                        }
                        .buttonStyle(.plain).clickCursor()
                    }
                }
            }
            .padding(.bottom, 12)
        }
    }

    private func header(_ text: String) -> some View {
        Text(text.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cell<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func link(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title + " ›").fontWeight(.medium).foregroundStyle(Color.accentColor).lineLimit(1)
        }
        .buttonStyle(.plain)
        .clickCursor()
    }

    private func sessionTitle(_ owner: ChainHandoffOwner) -> String {
        guard let id = owner.sessionId else { return "You" }
        return model.sessions.first { $0.id == id }?.title ?? "Gone session"
    }

    /// A member session opens as a chain tab, so leaving it returns to this view.
    private func open(_ owner: ChainHandoffOwner) {
        guard let id = owner.sessionId else { return }
        let ref = ChainMemberRef(kind: .session, ref: id)
        if chain.contains(ref) { model.selectChainMember(ref) } else { model.selectSidebarSession(id) }
    }
}
