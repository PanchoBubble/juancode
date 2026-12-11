// The right panel's Tickets tab (juancode-gxoe.10, design state D): one beads epic in
// dependency order, with a beads | Linear source switch. Linear shows the repository's
// linked project in the same four sections (juancode-gxoe.15).

import AppKit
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
    @State private var linkingProject = false
    @State private var workTicket: LinearTicket?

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
                linear
            } else {
                beads
            }
        }
        .task(id: "\(source)\u{0}\(cwd ?? "")\u{0}\(epicId ?? "")") { await poll() }
        // The panel lists the linked project whole, whatever the old rail left selected.
        .onChange(of: source, initial: true) {
            guard source == "linear" else { return }
            linearStore.setRoot(root)
            linearStore.setShowAll(false)
            linearStore.setScope(.every)
        }
        .onChange(of: root) { if source == "linear" { linearStore.setRoot(root) } }
        // Every page, and again whenever a refresh lands (it fetches from the top).
        .task(id: "\(source)|\(linearStore.query?.cacheKey ?? "")|\(linearStore.fetchedAt?.timeIntervalSince1970 ?? 0)") {
            if source == "linear" { await linearStore.loadAll() }
        }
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
                // juancode-hd99.1: the chain sheet opens on this epic.
                if let epic, let cwd, !epic.isClosed {
                    Button { model.startLoop(epic: epic, cwd: cwd) } label: {
                        Image(systemName: "link.badge.plus").font(.system(size: 10))
                    }
                    .buttonStyle(.borderless)
                    .help("Start a chain on \(epicId)")
                    .accessibilityLabel("Start chain on \(epicId)")
                    .clickCursor()
                }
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

// MARK: - Linear source (juancode-gxoe.15)

extension EpicTicketsPanel {
    @ViewBuilder var linear: some View {
        Group {
            switch linearStore.source {
            case .noProject, .all:
                empty("Select a session to see its project's tickets.")
            case .unmapped(let root):
                EmptyPanelState(icon: "link", title: "No Linear project linked",
                                text: "Link \((root as NSString).lastPathComponent) to a Linear project or team to see its tickets here.") {
                    Button("Link a project") { linkingProject = true }
                    EmptyPanelLink(title: "Use beads") { source = "beads" }
                }
            case .project(_, let target):
                linearProject(target)
            }
        }
        .popover(isPresented: $linkingProject, arrowEdge: .leading) {
            if let root {
                LinearTargetPicker(store: linearStore, root: root,
                                   suggestions: suggestedLinearTargets(root: root, trackedIssues: model.trackedIssuesList,
                                                                       known: linearStore.targets)) {
                    linkingProject = false
                }
            }
        }
        .sheet(item: $workTicket) { ticket in
            if let start = linearStore.startWork(for: ticket).root {
                AgentPromptSheet(title: "Work on \(ticket.identifier)", subtitle: ticket.title, url: ticket.url,
                                 promptHelp: "The ticket and your prompt are sent when the agent starts.") { provider, prompt in
                    await model.workOnLinearTicket(ticket, cwd: start, provider: provider, prompt: prompt)
                }
            }
        }
    }

    @ViewBuilder private func linearProject(_ target: LinearTicketTarget) -> some View {
        let tickets = linearStore.tickets
        if tickets.isEmpty, linearStore.error == .noToken {
            EmptyPanelState(icon: "key", title: "No Linear token", text: LinearTicketsError.noToken.message) {
                EmptyPanelLink(title: "Use beads") { source = "beads" }
            }
        } else if tickets.isEmpty, let error = linearStore.error {
            empty(error.message)
        } else if tickets.isEmpty {
            if linearStore.loading || linearStore.fetchedAt == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.top, 20)
            } else {
                empty("No tickets assigned to you in \(target.name).")
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    linearHeader(target, tickets)
                    ForEach(LinearEpicSections.sections(tickets), id: \.0) { section, items in
                        linearSection(section, items)
                    }
                }
                .padding(.bottom, 10)
            }
        }
    }

    private func linearHeader(_ target: LinearTicketTarget, _ tickets: [LinearTicket]) -> some View {
        let (done, total) = LinearEpicSections.progress(tickets)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "flag").font(.system(size: 10)).foregroundStyle(.secondary)
                Text(target.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 0)
                if linearStore.hasMore || linearStore.loading { ProgressView().controlSize(.mini) }
                Text("\(done)/\(total)").font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
            }
            .help(target.label)
            ProgressView(value: Double(done), total: Double(max(total, 1)))
                .progressViewStyle(.linear).tint(.green).controlSize(.small)
            if let error = linearStore.error {
                Text(error.message).font(.system(size: 10)).foregroundStyle(.red).lineLimit(2)
            }
        }
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 4)
    }

    @ViewBuilder
    private func linearSection(_ section: EpicSection, _ tickets: [LinearTicket]) -> some View {
        if section == .done {
            HStack {
                Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                Text("\(tickets.count) done").foregroundStyle(.secondary)
                Spacer()
                Button(showDone ? "Hide" : "Show") { showDone.toggle() }.buttonStyle(.link)
            }
            .font(.system(size: 11))
            .padding(.horizontal, 10).padding(.vertical, 6)
            if showDone { ForEach(tickets) { linearRow($0, section) } }
        } else {
            Text("\(sectionTitle(section)) · \(tickets.count)")
                .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 3)
            ForEach(tickets) { linearRow($0, section) }
        }
    }

    private func linearRow(_ t: LinearTicket, _ section: EpicSection) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon(section)).font(.system(size: 11)).foregroundStyle(tint(section))
            Text(t.identifier).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
            Text(t.title).font(.system(size: 11)).lineLimit(1)
                .foregroundStyle(section == .done ? .secondary : .primary)
            Spacer(minLength: 4)
            switch section {
            case .ready:
                Button("Work on it") { workTicket = t }
                    .buttonStyle(.link).font(.system(size: 10))
                    .disabled(linearStore.startWork(for: t).root == nil)
            case .blocked:
                Text("after " + t.blockedBy.joined(separator: " "))
                    .font(.system(size: 10)).foregroundStyle(.orange).lineLimit(1)
            default:
                EmptyView()
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .contentShape(Rectangle())
        .onTapGesture { if let url = URL(string: t.url) { NSWorkspace.shared.open(url) } }
        .help("\(t.identifier) · \(t.stateName)\nOpen in Linear")
        .panelRowLinks(session: nil,
                       chain: section == .ready || section == .blocked ? nil : model.chain(of: .linear, ref: t.identifier))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Open in Linear")
    }
}
