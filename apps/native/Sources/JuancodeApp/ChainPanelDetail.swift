import SwiftUI
import JuancodeCore
import JuancodeDesktop

// The Chains tab's chain opened in place (state B, docs/design/right-panel/): "‹ Chains"
// back, Graph (the existing overview in the main pane; the panel never draws the graph),
// the orchestrator's summary, progress, sessions by role, PRs, the epic's ticket counts
// with "Open in Tickets ›", then the notes log and field (`ChainNotesPanel`).

struct ChainPanelDetail: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    let back: () -> Void
    @State private var summary: ChainNote?
    @State private var epicTickets: [BeadsIssue]?

    var body: some View {
        let row = chainPanelRow(chain, live: model.rightPanelLive)
        VStack(spacing: 0) {
            topBar
            // Short content sits unscrolled so the notes get the rest; long content scrolls.
            ViewThatFits(in: .vertical) {
                content(row)
                ScrollView { content(row) }
            }
            .layoutPriority(1)
            Divider()
            ChainNotesPanel(chain: chain, showsSummary: false)
                .frame(minHeight: 180)
        }
        .task(id: chain.id) {
            while !Task.isCancelled {
                summary = ChainNotes.read(chainId: chain.id).last(where: \.isSummary)
                await Nap.duration(.seconds(5))
            }
        }
        .task(id: "\(chain.id)\u{0}\(chain.epic ?? "")") {
            while !Task.isCancelled {
                if let epic = chain.epic, let cwd = model.beadsCwd(for: chain) {
                    let kids = await getEpicTickets(cwd, epic: epic)
                    guard !Task.isCancelled else { return }
                    epicTickets = kids
                }
                await Nap.duration(.seconds(30))
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            Button(action: back) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
                    Text("Chains")
                }
            }
            .buttonStyle(.borderless)
            .help("Back to all chains")
            .clickCursor()
            Spacer(minLength: 0)
            Button("Connections", systemImage: "point.3.connected.trianglepath.dotted") {
                model.openChain(slug: chain.slug, mode: .graph)
            }
            .buttonStyle(.bordered).controlSize(.small)
            .help("Open the chain overview in the main pane")
            .clickCursor()
            Menu {
                Button("Show Details…") { model.showChainDetail(slug: chain.slug) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .clickCursor()
        }
        .font(.system(size: 11))
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func content(_ row: ChainPanelRow) -> some View {
        let prs = chain.members.filter { $0.kind == .trackedPr }.compactMap { model.tracked[$0.ref] }
        let sessions = chain.members.filter { $0.kind == .session }.count
        return VStack(alignment: .leading, spacing: 0) {
            ChainBadge(chain: chain, opens: false, size: 12)
                .onTapGesture { model.openDispatchingChat(of: chain) }
                .help(model.dispatchingChat(of: chain) == nil ? chain.name : "Open the chat that started \(chain.name)")
                .padding(.horizontal, 12)
            summaryCard.padding(.horizontal, 10).padding(.top, 8)
            VStack(alignment: .leading, spacing: 4) {
                ChainProgressBar(progress: row.progress).frame(height: 4)
                Text(row.progress.caption).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.top, 8)
            if sessions > 0 {
                header("Sessions", sessions)
                ChainRailSessions(chain: chain, byRole: true).padding(.horizontal, 6)
            }
            if !prs.isEmpty {
                header("Pull requests", prs.count)
                ForEach(prs, id: \.id) { pr in
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.pull").foregroundStyle(.green)
                        Text("#\(pr.number) \(pr.title)").lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: pr.snapshot.checks.icon).foregroundStyle(pr.snapshot.checks.color)
                    }
                    .font(.system(size: 11))
                    .padding(.horizontal, 12).padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .onTapGesture { model.openGitHubForTrackedPr(pr) }
                    .panelRowLinks(session: pr.sessionId, chain: chain)
                    .help("Open #\(pr.number) \(pr.title)")
                }
            }
            tickets
        }
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var summaryCard: some View {
        if let summary {
            VStack(alignment: .leading, spacing: 4) {
                Text(summary.text)
                    .font(.system(size: 11))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text("summary · \(author(summary)) · " + Date(timeIntervalSince1970: Double(summary.at) / 1000)
                    .formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.appHairline(0.08)))
        }
    }

    /// "3 done · 2 in progress · 1 ready · 1 blocked" under the chain's epic, else the
    /// beads tagged into the chain.
    @ViewBuilder
    private var tickets: some View {
        if let epic = chain.epic {
            HStack {
                header("Tickets · epic \(epic.split(separator: "-").last.map(String.init) ?? epic)", nil)
                Spacer(minLength: 0)
                Button("Open in Tickets ›") {
                    RightRailPrefs.setScope(.epic(epic), for: RightRailPanel.tickets.rawValue)
                    model.setRailPanelShown(.tickets, true)
                }
                .buttonStyle(.borderless).font(.system(size: 10))
                .padding(.trailing, 12).padding(.top, 10)
                .help("Show \(epic) in the Tickets tab")
                .clickCursor()
            }
            if let epicTickets {
                countsLine(epicTicketCounts(epic, epicTickets))
            }
        } else {
            let beads = chain.members.filter { $0.kind == .beads }
            if !beads.isEmpty {
                header("Tickets", beads.count)
                let done = beads.filter { $0.done == true }.count
                countsLine("\(done) done · \(beads.count - done) open")
            }
        }
    }

    private func epicTicketCounts(_ epic: String, _ kids: [BeadsIssue]) -> String {
        let sections = EpicTickets.sections(epic: epic, children: kids)
        let count = { (s: EpicSection) in sections.first { $0.0 == s }?.1.count ?? 0 }
        let parts = [(count(.done), "done"), (count(.inProgress), "in progress"),
                     (count(.ready), "ready"), (count(.blocked), "blocked")]
        let text = parts.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
        return text.isEmpty ? "No tickets" : text
    }

    private func countsLine(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checklist").foregroundStyle(.secondary)
            Text(text)
        }
        .font(.system(size: 11).monospacedDigit())
        .padding(.horizontal, 12).padding(.vertical, 2)
    }

    private func header(_ title: String, _ count: Int?) -> some View {
        Text(count.map { "\(title) · \($0)" } ?? title)
            .font(.system(size: 9, weight: .semibold))
            .textCase(.uppercase).tracking(0.5)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 4)
    }

    private func author(_ note: ChainNote) -> String {
        if note.byYou { return "you" }
        let role = chain.members.first { $0.kind == .session && $0.ref == note.author }?.role
        return role ?? note.authorName ?? model.sessions.first { $0.id == note.author }?.title ?? "agent"
    }
}

extension AppModel {
    /// Where bd runs for `chain`: the orchestrator's checkout, else its first session's.
    func beadsCwd(for chain: Chain) -> String? {
        let sessions = chain.members.filter { $0.kind == .session }
        let ref = (sessions.first { $0.role == "orchestrator" } ?? sessions.first)?.ref
        return self.sessions.first { $0.id == ref }?.cwd
    }
}
