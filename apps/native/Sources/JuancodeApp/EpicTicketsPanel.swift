// The right panel's Tickets tab (juancode-gxoe.10, design state D): one beads epic in
// dependency order, with a beads | Linear source switch. Linear shows the existing
// `LinearTicketsRail` unchanged.

import SwiftUI
import JuancodeCore
import JuancodeClient
import JuancodeDesktop

struct EpicTicketsPanel: View {
    @Environment(AppModel.self) private var model
    let linearStore: LinearTicketsStore
    /// The selected session's project; the beads folder unless the scope names one.
    let root: String?
    @AppStorage("rightRail.tickets.source") private var source = "beads"
    @AppStorage(RightRailPrefs.scopeKey("tickets")) private var scopeRaw: String?
    @State private var all: [BeadsIssue] = []
    @State private var children: [BeadsIssue] = []
    @State private var loaded = false
    /// The folder has no bd tracker (state F, "No beads here").
    @State private var noBeads = false
    @State private var expanded: String?
    @State private var showDone = false

    private var scope: RightRailPrefs.Scope { RightRailPrefs.Scope(raw: scopeRaw) }

    private var cwd: String? {
        if case .project(let path) = scope { return path }
        return root
    }

    /// Scope's epic, else the selected chain's, else the first open epic bd lists.
    private var epicId: String? {
        if case .epic(let id) = scope { return id }
        if let sel = model.selection, let epic = model.chain(forSession: sel)?.epic { return epic }
        // shortcut: bd's list order, not "most recently updated" (BeadsIssue carries no
        // updated_at); add it to the wire row if the pick feels wrong.
        return all.first { $0.issueType == "epic" && !$0.isClosed }?.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            sourceSwitch
            Divider()
            if source == "linear" {
                LinearTicketsRail(store: linearStore, root: root)
            } else {
                beads
            }
        }
        .task(id: "\(source)\u{0}\(cwd ?? "")\u{0}\(epicId ?? "")") { await poll() }
    }

    private var sourceSwitch: some View {
        Picker("Source", selection: $source) {
            Text("beads").tag("beads")
            Text("Linear").tag("linear")
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .padding(.horizontal, 10).padding(.vertical, 5)
    }

    // MARK: Loading

    private func poll() async {
        loaded = false
        while !Task.isCancelled {
            await load()
            await Nap.duration(.seconds(30))
        }
    }

    private func load() async {
        guard source == "beads", let cwd else { all = []; children = []; noBeads = false; loaded = true; return }
        let everything = await getBeadsAll(cwd)
        guard !Task.isCancelled else { return }
        all = everything
        // An empty listing is either an empty tracker or none: only getBeads can tell.
        noBeads = everything.isEmpty ? !(await getBeads(cwd).available) : false
        // Read after `all` lands, so the default epic is the one just listed.
        if let epic = epicId {
            let kids = await getEpicTickets(cwd, epic: epic)
            guard !Task.isCancelled else { return }
            children = kids
        } else {
            children = []
        }
        loaded = true
    }

    // MARK: Beads body

    @ViewBuilder private var beads: some View {
        if cwd == nil {
            empty("Select a session to see its project's tickets.")
        } else if !loaded {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.top, 20)
        } else if noBeads {
            EmptyPanelState(icon: "tray", title: "No beads here",
                            text: "This project has no .beads. Linear tickets show if it is linked.") {
                EmptyPanelLink(title: "Use Linear") { source = "linear" }
            }
        } else if let epicId {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header(epicId)
                    if !children.isEmpty && children.allSatisfy(\.isClosed) { epicDone(epicId) }
                    let sections = EpicTickets.sections(epic: epicId, children: children)
                    if sections.isEmpty { empty("No tickets under \(epicId).") }
                    ForEach(sections, id: \.0) { section, tickets in
                        sectionView(section, tickets, epic: epicId)
                    }
                    otherEpics(except: epicId)
                }
                .padding(.bottom, 10)
            }
        } else {
            empty("No open epic in this project.")
        }
    }

    private func header(_ epicId: String) -> some View {
        let epic = all.first { $0.id == epicId }
        let done = children.filter(\.isClosed).count
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "flag").font(.system(size: 10)).foregroundStyle(.secondary)
                Text(epic?.title ?? epicId).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 0)
                Text("\(done)/\(children.count)").font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .help(epicId)
            ProgressView(value: Double(done), total: Double(max(children.count, 1)))
                .progressViewStyle(.linear).tint(.green).controlSize(.small)
        }
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 4)
    }

    private func epicDone(_ epicId: String) -> some View {
        let others = EpicTickets.progress(all: all, except: epicId)
        return EmptyPanelState(icon: "checklist", title: "Epic done · \(children.count)/\(children.count)",
                               text: "Every ticket under \(epicId) is closed. Close the epic, or pick another.") {
            Button("Close epic", systemImage: "checkmark.circle") {
                guard let cwd else { return }
                Task { _ = await closeBeadsIssue(cwd, id: epicId); await load() }
            }
            Menu("Pick epic") {
                ForEach(others, id: \.epic.id) { p in
                    Button("\(p.epic.title) · \(p.done)/\(p.total)") {
                        RightRailPrefs.setScope(.epic(p.epic.id), for: RightRailPanel.tickets.rawValue)
                        expanded = nil
                    }
                }
            }
            .menuIndicator(.visible).fixedSize().disabled(others.isEmpty)
        }
    }

    private func sectionTitle(_ s: EpicSection) -> String {
        switch s {
        case .inProgress: "IN PROGRESS"
        case .ready: "READY"
        case .blocked: "BLOCKED"
        case .done: "DONE"
        }
    }

    @ViewBuilder
    private func sectionView(_ section: EpicSection, _ tickets: [EpicTicket], epic: String) -> some View {
        if section == .done {
            HStack {
                Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                Text("\(tickets.count) done").foregroundStyle(.secondary)
                Spacer()
                Button(showDone ? "Hide" : "Show") { showDone.toggle() }.buttonStyle(.link)
            }
            .font(.system(size: 11))
            .padding(.horizontal, 10).padding(.vertical, 6)
            if showDone { ForEach(tickets, id: \.issue.id) { row($0, section, epic: epic) } }
        } else {
            Text("\(sectionTitle(section)) · \(tickets.count)")
                .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 3)
            ForEach(tickets, id: \.issue.id) { row($0, section, epic: epic) }
        }
    }

    private func short(_ id: String, _ epic: String) -> String {
        id.hasPrefix(epic + ".") ? String(id.dropFirst(epic.count)) : id
    }

    private func row(_ t: EpicTicket, _ section: EpicSection, epic: String) -> some View {
        let id = t.issue.id
        let open = expanded == id
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: icon(section)).font(.system(size: 11)).foregroundStyle(tint(section))
                Text(short(id, epic)).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                Text(t.issue.title).font(.system(size: 11)).lineLimit(1)
                    .foregroundStyle(section == .done ? .secondary : .primary)
                Spacer(minLength: 4)
                switch section {
                case .ready:
                    Text("P\(t.issue.priority)").font(.system(size: 9)).foregroundStyle(.secondary)
                    Button("Work on it") { workOn(t.issue, epic: epic) }
                        .buttonStyle(.link).font(.system(size: 10))
                case .blocked:
                    Text("after " + t.blockers.joined(separator: " "))
                        .font(.system(size: 10)).foregroundStyle(.orange).lineLimit(1)
                default:
                    if let s = session(working: id) { ProviderIcon(provider: s.provider, size: 11) }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .contentShape(Rectangle())
            .onTapGesture { expanded = open ? nil : id }
            .background(open ? Color.accentColor.opacity(0.12) : .clear)
            // Not on Ready or Blocked rows: the pill would cover "Work on it" / "after …".
            .panelRowLinks(session: section == .ready || section == .blocked ? nil : session(working: id)?.id,
                           chain: section == .ready || section == .blocked ? nil : model.chain(of: .beads, ref: id))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(open ? "Collapse" : "Show what it waits on and who works it")
            if open { detail(t, epic: epic) }
        }
    }

    private func detail(_ t: EpicTicket, epic: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            detailLine("arrow.up", "after", t.blockers.isEmpty ? "nothing" : t.blockers.joined(separator: " "))
            detailLine("arrow.down", "unblocks",
                       t.unblocks.isEmpty ? "nothing" : t.unblocks.map { short($0, epic) }.joined(separator: " "))
            if let s = session(working: t.issue.id) {
                linkLine(s.provider, s.title.isEmpty ? s.id : s.title) { model.openFromPanel(session: s.id) }
            }
            if let chat = dispatchingChat(of: t.issue.id) {
                linkLine(chat.provider, "dispatched from \(chat.title.isEmpty ? "assistant chat" : chat.title)") {
                    model.openFromPanel(session: chat.id)
                }
            }
            if let cwd {
                Button("Open ticket ›") { model.openTicket(t.issue.id, cwd: cwd) }
                    .buttonStyle(.link)
                    .help("Open \(t.issue.id) in Beads with its actions")
            }
        }
        .font(.system(size: 10))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .padding(.leading, 18)
    }

    private func detailLine(_ symbol: String, _ label: String, _ value: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value).foregroundStyle(.orange).lineLimit(1)
        }
    }

    private func linkLine(_ provider: ProviderId, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                ProviderIcon(provider: provider, size: 10)
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open it")
    }

    private func otherEpics(except epic: String) -> some View {
        let others = EpicTickets.progress(all: all, except: epic)
        return Group {
            if !others.isEmpty {
                Divider().padding(.top, 10)
                Menu {
                    ForEach(others, id: \.epic.id) { p in
                        Button("\(p.epic.title) · \(p.done)/\(p.total)") {
                            RightRailPrefs.setScope(.epic(p.epic.id), for: RightRailPanel.tickets.rawValue)
                            expanded = nil
                        }
                        .help(p.epic.id)
                    }
                } label: {
                    Text("Other epics: " + others.prefix(4).map {
                        "\($0.epic.id.split(separator: "-").last ?? "") \($0.done)/\($0.total)"
                    }.joined(separator: " · "))
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .padding(.horizontal, 10).padding(.top, 6)
                .help("Switch the Tickets scope to another epic")
            }
        }
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity).padding(.top, 20).padding(.horizontal, 10)
    }

    private func icon(_ s: EpicSection) -> String {
        switch s {
        case .inProgress: "circle.dotted.circle"
        case .ready: "circle"
        case .blocked: "pause.circle"
        case .done: "checkmark.circle"
        }
    }

    private func tint(_ s: EpicSection) -> Color {
        switch s {
        case .inProgress: .green
        case .ready: .secondary
        case .blocked: .orange
        case .done: .secondary
        }
    }

    // MARK: Chain membership

    private func meta(_ id: String) -> SessionMeta? { model.sessions.first { $0.id == id } }

    /// The session working `ticket`: in the chain holding it, the latest non-orchestrator
    /// session member. shortcut: a loop chain holding several tickets can name the wrong
    /// one; needs the dispatch's ticket on the member to be exact.
    private func session(working ticket: String) -> SessionMeta? {
        guard let chain = model.chain(of: .beads, ref: ticket) else { return nil }
        return chain.members
            .filter { $0.kind == .session && $0.role != "orchestrator" && $0.role != "planner" }
            .sorted { $0.addedAt > $1.addedAt }
            .lazy.compactMap { meta($0.ref) }.first
    }

    /// The assistant chat that dispatched work on `ticket`: its chain's orchestrator, or
    /// the chain's assistant session.
    private func dispatchingChat(of ticket: String) -> SessionMeta? {
        model.chain(of: .beads, ref: ticket).flatMap(model.dispatchingChat(of:)).flatMap(meta)
    }

    // MARK: Work on it

    /// A fresh selected session on its own worktree, seeded with the ticket, joined to
    /// the epic's chain when one drives it.
    private func workOn(_ issue: BeadsIssue, epic: String) {
        guard let cwd else { return }
        Task {
            let description = await getBeadsDescription(cwd, id: issue.id)
            guard let session = await model.create(
                provider: .claude, cwd: cwd, skipPermissions: true, isolateWorktree: true,
                initialInput: issuePrompt(id: issue.id, title: issue.title, description: description),
                select: true, worktreeName: "\(issue.id.lowercased())-\(String(UUID().uuidString.prefix(4)).lowercased())") else { return }
            guard model.supportsChains,
                  let chain = model.chains.activeRoots.first(where: { $0.epic == epic }) else { return }
            await model.setChain(chain.slug, for: .beads, ref: issue.id, title: issue.title)
            await model.setChain(chain.slug, for: .session, ref: session.id)
        }
    }
}
