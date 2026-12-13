import AppKit
import JuancodeCore
import JuancodeDesktop
import JuancodeWire
import SwiftUI

// The Tickets tab on the Agents at work map (juancode-l4im.45). No frame: it follows the PRs
// panel's look. It reads the Beads view's per-project listings (`AppModel.beads`) and the
// tracked Linear issues; no second tracker store. Picking a ticket lights up the pebbles
// working it and travels there; Open reaches the existing Beads detail or Linear page.

enum MapTicketScope: Hashable {
    case epic(String), project(String)
}

struct AgentMapTicketsPanel: View {
    let tabs: AgentMapPanelTabs
    let map: AgentMap
    /// The selected session's chain epic, when it has one: the first scope chip.
    let epic: String?
    /// Projects with sessions on the map, most sessions first.
    let projects: [String]
    @Binding var scope: MapTicketScope?
    /// The picked ticket's key, and the pebbles working it, for the map to light up.
    @Binding var picked: String?
    let pick: ([String]) -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        let scopes = (epic.map { [MapTicketScope.epic($0)] } ?? []) + projects.map { .project($0) }
        let current = scope.flatMap { s in scopes.contains(s) ? s : nil } ?? scopes.first
        let listed = current.map(issues) ?? (cwd: nil, issues: [])
        let sections = MapTickets.sections(listed.issues)
        let linear = model.trackedIssuesList
        VStack(alignment: .leading, spacing: 0) {
            tabs
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Text("Scope").font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                    ForEach(scopes, id: \.self) { s in
                        MapScopeChip(title: "\(title(s)) · \(MapTickets.sections(issues(s).issues).reduce(0) { $0 + $1.issues.count })",
                                     on: s == current) { scope = s }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            Rectangle().fill(AgentMapStyle.groundEdge).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Tickets").font(.system(size: 17, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                        Text(summary(sections, linear: linear.count)).font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                    }
                    .padding(.bottom, 6)
                    if current == nil {
                        note("No project on this map has a beads tracker.")
                    } else if let cwd = listed.cwd, model.beads(cwd) == nil {
                        ProgressView().controlSize(.small)
                    } else if sections.isEmpty {
                        note("No open tickets in this scope.")
                    }
                    if let cwd = listed.cwd {
                        ForEach(sections, id: \.column) { section in
                            sectionTitle(section.column.title, section.issues.count)
                            box(section.issues.map(\.id)) { id in
                                if let issue = section.issues.first(where: { $0.id == id }) { beadsRow(issue, cwd: cwd) }
                            }
                        }
                    }
                    if !linear.isEmpty {
                        sectionTitle("Linear", linear.count).padding(.top, 4)
                        box(linear.map(\.id)) { id in
                            if let issue = linear.first(where: { $0.id == id }) { linearRow(issue) }
                        }
                    }
                }
                .padding(16)
            }
            Spacer(minLength: 0)
            Text("click a ticket: its sessions light up on the map · Open for the ticket · esc back to map")
                .font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
                .padding(.horizontal, 16).padding(.bottom, 10)
        }
        .background(AgentMapStyle.canvas)
        .overlay(alignment: .leading) { Rectangle().fill(AgentMapStyle.groundEdge).frame(width: 1) }
        // A refresh per open; `loadBeads` coalesces a fetch already in flight.
        .onAppear { for cwd in projects { model.loadBeads(cwd) } }
    }

    /// The scope's issues and the tracker they come from: an epic's children wherever the
    /// epic lives, or a project's whole tracker.
    private func issues(_ s: MapTicketScope) -> (cwd: String?, issues: [BeadsIssue]) {
        switch s {
        case let .project(cwd):
            return (cwd, model.beads(cwd)?.issues ?? [])
        case let .epic(id):
            guard let cwd = (projects + model.beadsProjects).first(where: { model.beads($0)?.issues.contains { $0.id == id } == true })
            else { return (nil, []) }
            return (cwd, model.beads(cwd)?.issues.filter { $0.parent == id } ?? [])
        }
    }

    private func title(_ s: MapTicketScope) -> String {
        switch s {
        case let .epic(id): "Epic \(id)"
        case let .project(cwd): URL(fileURLWithPath: cwd).lastPathComponent
        }
    }

    private func summary(_ sections: [(column: BeadsColumn, issues: [BeadsIssue])], linear: Int) -> String {
        let open = sections.reduce(0) { $0 + $1.issues.count }
        let working = sections.first { $0.column == .inProgress }?.issues.count ?? 0
        return "\(open) open · \(working) in progress · \(linear) tracked in Linear"
    }

    private func sectionTitle(_ title: String, _ n: Int) -> some View {
        HStack(spacing: 6) {
            Circle().fill(AgentMapStyle.labelDim).frame(width: 4, height: 4)
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
            Text("\(n)").font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
        }
    }

    /// Rows in one bordered box with hairlines between them, like the PRs panel's Waiting list.
    private func box<Row: View>(_ ids: [String], @ViewBuilder row: @escaping (String) -> Row) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(ids.enumerated()), id: \.element) { i, id in
                if i > 0 { Rectangle().fill(AgentMapStyle.groundEdge).frame(height: 1).padding(.horizontal, 12) }
                row(id)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.1)))
    }

    private func beadsRow(_ issue: BeadsIssue, cwd: String) -> some View {
        let key = "beads:\(issue.id)"
        let workers = MapTickets.workers(chain: model.chain(of: .beads, ref: issue.id), map: map)
        return row(key: key, workers: workers, glyph: glyph(BeadsColumn.of(issue)), title: issue.title,
                   detail: "\(issue.id) · P\(issue.priority) · \(issue.issueType)") {
            model.openBeads(project: cwd)
            model.beadsBoard.ticket = issue.id
        }
    }

    private func linearRow(_ issue: TrackedIssue) -> some View {
        let key = "linear:\(issue.id)"
        let workers = MapTickets.workers(chain: model.chain(of: .linear, ref: issue.identifier), also: [issue.sessionId], map: map)
        return row(key: key, workers: workers, glyph: ("ticket", AgentMapStyle.labelDim), title: issue.title,
                   detail: [issue.identifier, issue.lastStateName].filter { !$0.isEmpty }.joined(separator: " · ")) {
            if let u = URL(string: issue.url) { NSWorkspace.shared.open(u) }
        }
    }

    private func row(key: String, workers: [String], glyph: (String, Color), title: String, detail: String,
                     open: @escaping () -> Void) -> some View {
        let on = picked == key
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: glyph.0).font(.system(size: 12)).foregroundStyle(glyph.1).frame(width: 16).padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(AgentMapStyle.label).lineLimit(2)
                HStack(spacing: 6) {
                    Text(detail).font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
                    if !workers.isEmpty {
                        Text("· \(workers.count) on map").font(.system(size: 11)).foregroundStyle(Color.accentColor)
                    }
                }
            }
            Spacer(minLength: 6)
            Button("Open", action: open)
                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(AgentMapStyle.label)
                .padding(.horizontal, 9).frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.08)))
                .clickCursor().help(key.hasPrefix("linear:") ? "Open in Linear" : "Open in the Beads view")
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(on ? 0.07 : 0)))
        .contentShape(Rectangle())
        .onTapGesture {
            picked = on ? nil : key
            pick(on ? [] : workers)
        }
        .help(workers.isEmpty ? "No session on the map is working this" : "Light up the sessions working this and travel there")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Open", open)
    }

    private func glyph(_ c: BeadsColumn) -> (String, Color) {
        switch c {
        case .inProgress: ("circle.lefthalf.filled", AgentMapStyle.color(.working))
        case .inReview: ("eye.circle", AgentMapStyle.color(.working))
        case .blocked: ("exclamationmark.circle", AgentMapStyle.color(.needsYou))
        case .done: ("checkmark.circle", AgentMapStyle.color(.done))
        default: ("circle", AgentMapStyle.labelDim)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(AgentMapStyle.labelDim).padding(.vertical, 8)
    }
}
