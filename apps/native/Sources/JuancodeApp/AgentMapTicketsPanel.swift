import AppKit
import JuancodeCore
import JuancodeDesktop
import JuancodeWire
import SwiftUI

enum MapTicketScope: Hashable {
    case all, epic(String), project(String), scopedEpic(WorkspaceTicketKey)

    static func selection(chain: Chain?, sessions: [SessionMeta]) -> MapTicketScope {
        guard let chain, let epic = chain.epic else { return .all }
        let owners = chain.members.filter { $0.kind == .session && $0.role == "orchestrator" }
        let projects = Set(owners.compactMap { owner in sessions.first { $0.id == owner.ref }?.cwd })
        guard projects.count == 1, let project = projects.first else { return .epic(epic) }
        return .scopedEpic(WorkspaceTicketKey(project: project, ticket: epic))
    }
}

struct AgentMapTicketsPanel: View {
    let tabs: AgentMapPanelTabs
    let map: AgentMap
    let epic: String?
    let projects: [String]
    @Binding var scope: MapTicketScope?
    @Binding var picked: String?
    let pick: ([String]) -> Void
    @Environment(AppModel.self) private var model
    @State private var detail: WorkspaceTicketKey?
    @FocusState private var focusedTicket: WorkspaceTicketKey?

    private var trackers: [String] { Array(Set(projects + model.beadsTrackers)).sorted() }
    private var tickets: [WorkspaceLaneTicket] {
        trackers.filter { selectedProject == nil || $0 == selectedProject }.flatMap { cwd in
            WorkspaceTicketLanes.tickets(project: cwd, issues: model.beads(cwd)?.issues ?? [],
                                        closed: model.beadsBoard.closed(cwd), book: model.chains,
                                        sessions: model.sessions, results: model.savedResults,
                                        handoffs: model.chainHandoffs.handoffs)
        }
    }
    private var epics: [WorkspaceTicketKey] {
        trackers.flatMap { cwd in
            (model.beads(cwd)?.issues ?? []).filter { $0.issueType == "epic" }
                .map { WorkspaceTicketKey(project: cwd, ticket: $0.id) }
        }
    }
    private var selectedProject: String? {
        switch scope {
        case let .project(cwd): cwd
        case let .scopedEpic(key): key.project
        default: nil
        }
    }
    private var visible: [WorkspaceLaneTicket] {
        let epicCounts = Dictionary(grouping: epics, by: \.ticket).mapValues(\.count)
        return tickets.filter { row in
            switch scope ?? .all {
            case .all: true
            case let .project(cwd): row.key.project == cwd
            case let .scopedEpic(key): WorkspaceTicketLanes.contains(row, epic: key)
            case let .epic(id):
                // Legacy callers pass only an id. Never guess across multiple trackers.
                epicCounts[id] == 1 && row.ancestors.contains { $0.id == id }
            }
        }
    }

    var body: some View {
        let lanes = Dictionary(grouping: visible, by: \.lane)
        VStack(alignment: .leading, spacing: 0) {
            tabs
            HStack {
                Text("Tickets").font(WorkspaceTheme.Typography.heading)
                Spacer()
                Menu {
                    Button("All projects") { scope = .all }
                    ForEach(trackers, id: \.self) { cwd in
                        Button(cwd) { scope = .project(cwd) }
                    }
                } label: { Label(projectTitle, systemImage: "chevron.down") }
                .menuStyle(.borderlessButton).fixedSize()
                Menu {
                    Button("All epics") {
                        scope = selectedProject.map { .project($0) } ?? .all
                    }
                    ForEach(epics.filter { selectedProject == nil || $0.project == selectedProject }, id: \.self) { key in
                        Button("\(projectName(key.project)) / \(key.ticket)") { scope = .scopedEpic(key) }
                    }
                } label: { Label(epicTitle, systemImage: "chevron.down") }
                .menuStyle(.borderlessButton).fixedSize()
                WorkspaceIconButton(label: "Refresh tickets", systemImage: "arrow.clockwise") { refresh() }
            }.padding(16)
            if trackers.allSatisfy({ model.beads($0) == nil }) {
                WorkspaceProgress(value: nil, label: "Loading project trackers").padding(.horizontal, 16)
            }
            Divider()
            ScrollView([.horizontal, .vertical]) {
                HStack(alignment: .top, spacing: 18) {
                    VStack(alignment: .leading, spacing: 22) {
                        lane(.blocked, rows: lanes[.blocked] ?? [])
                        lane(.done, rows: lanes[.done] ?? [])
                    }
                    lane(.working, rows: lanes[.working] ?? [])
                    lane(.queued, rows: lanes[.queued] ?? [])
                }.padding(16)
            }
            if !model.trackedIssuesList.isEmpty {
                DisclosureGroup("Linear · \(model.trackedIssuesList.count)") {
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(model.trackedIssuesList, id: \.id) { issue in
                                HStack {
                                    Button(issue.title) {
                                        picked = "linear:\(issue.id)"
                                        pick(MapTickets.workers(chain: model.chain(of: .linear, ref: issue.identifier),
                                                                also: [issue.sessionId], map: map))
                                    }.buttonStyle(WorkspaceButtonStyle(role: .quiet))
                                    Spacer()
                                    if let url = URL(string: issue.url) { Link("Open in Linear ↗", destination: url) }
                                }
                            }
                        }
                    }.frame(maxHeight: 140)
                }.padding(16)
            }
        }
        .foregroundStyle(WorkspaceTheme.text).tint(WorkspaceTheme.accent)
        .background(WorkspaceTheme.canvas)
        .onAppear { refresh() }
        .onChange(of: trackers) { _, _ in refresh() }
        .sheet(isPresented: Binding(get: { detail != nil }, set: { if !$0 { detail = nil } })) {
            if let detail { WorkspaceTicketDetail(key: detail) }
        }
    }

    private var projectTitle: String {
        if case let .project(cwd) = scope { return projectName(cwd) }
        if case let .scopedEpic(key) = scope { return projectName(key.project) }
        return "All projects"
    }
    private var epicTitle: String {
        if case let .scopedEpic(key) = scope { return key.ticket }
        if case let .epic(id) = scope { return id }
        return "All epics"
    }
    private func projectName(_ cwd: String) -> String { URL(fileURLWithPath: cwd).lastPathComponent }
    private func refresh() {
        for cwd in trackers { model.loadBeads(cwd); model.beadsBoard.loadClosed(cwd) }
    }
    private func color(_ lane: WorkspaceTicketLane) -> Color {
        switch lane {
        case .blocked: WorkspaceTheme.attention
        case .working: WorkspaceTheme.inProgress
        case .queued: WorkspaceTheme.secondary
        case .done: WorkspaceTheme.ready
        }
    }
    private func lane(_ lane: WorkspaceTicketLane, rows: [WorkspaceLaneTicket]) -> some View {
        // Group by the complete project-qualified parent path. Every task remains
        // reachable in a lazy list, even in deeply nested or very large epics.
        let groups = Dictionary(grouping: rows) { row in
            [row.key.project] + row.ancestors.map(\.id)
        }
        let paths = groups.keys.sorted { a, b in
            let aQuestion = groups[a]?.contains { !$0.questions.isEmpty } == true
            let bQuestion = groups[b]?.contains { !$0.questions.isEmpty } == true
            if aQuestion != bQuestion { return aQuestion }
            return a.lexicographicallyPrecedes(b)
        }
        return LazyVStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(lane.rawValue).font(.system(size: 13, weight: .semibold))
                Text("\(rows.count)").monospacedDigit()
            }.foregroundStyle(color(lane))
            if rows.isEmpty { Text("No \(lane.rawValue.lowercased()) tickets").font(.system(size: 11)).foregroundStyle(WorkspaceTheme.secondary) }
            ForEach(paths, id: \.self) { path in
                if let grouped = groups[path], let first = grouped.first {
                    Text(([projectName(first.key.project)] + first.ancestors.map(\.title)).joined(separator: " / "))
                        .font(.system(size: 10)).foregroundStyle(WorkspaceTheme.secondary)
                        .lineLimit(2)
                        .help(([first.key.project] + first.ancestors.map(\.title)).joined(separator: " / "))
                        .textSelection(.enabled)
                    ForEach(grouped) { row in ticket(row) }
                }
            }
        }.frame(width: 232, alignment: .leading)
    }
    private func ticket(_ row: WorkspaceLaneTicket) -> some View {
        let workers = WorkspaceTicketLanes.workers(row.links, map: map)
        let key = "beads:\(row.key.project):\(row.key.ticket)"
        return VStack(alignment: .leading, spacing: 8) {
            Button { detail = row.key } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("P\(row.issue.priority)").foregroundStyle(WorkspaceTheme.secondary)
                        Spacer()
                        Text(row.issue.id).foregroundStyle(WorkspaceTheme.accent)
                    }.font(.system(size: 10))
                    Text(row.issue.title).font(.system(size: 13, weight: .semibold)).multilineTextAlignment(.leading)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain)
                .focused($focusedTicket, equals: row.key)
                .workspaceFocusRing(focusedTicket == row.key)
                .accessibilityLabel("Open \(row.issue.id): \(row.issue.title)")
            if let question = row.questions.first {
                Text(question).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.attention)
            } else if !row.issue.blockedBy.isEmpty {
                Text("After " + row.issue.blockedBy.joined(separator: ", ")).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.secondary)
            } else if row.issue.status != "open" && row.issue.status != "closed" {
                Text(row.issue.status.replacingOccurrences(of: "_", with: " "))
                    .font(.system(size: 11)).foregroundStyle(color(row.lane))
            }
            HStack {
                if !workers.isEmpty {
                    WorkspaceButton(role: .quiet, action: { picked = key; pick(workers) }) {
                        Text("\(workers.count) on map")
                    }
                }
                if !row.links.resultIDs.isEmpty {
                    Text("\(row.links.resultIDs.count) outputs").font(.system(size: 11)).foregroundStyle(WorkspaceTheme.secondary)
                }
            }
        }
        .padding(12)
        .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 7))
        .overlay(alignment: .leading) { RoundedRectangle(cornerRadius: 1).fill(color(row.lane)).frame(width: 3) }
    }
}
