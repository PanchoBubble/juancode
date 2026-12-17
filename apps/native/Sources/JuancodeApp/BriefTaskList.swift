import SwiftUI

/// The Daily brief's tasks (juancode-npx3.1, designs/assistant.fig "Daily brief"): the
/// total, then the brief's open items grouped by timing in collapsible groups with
/// counts, each marked as an existing ticket or a new suggestion. Selecting one offers
/// "Draft a prompt for this task in agent chat"; nothing is sent from here.
struct BriefTaskList: View {
    @Bindable var assistant: AssistantModel
    let draft: (AssistantItem) -> Void

    @State private var selected: String?
    /// Groups the owner opened or closed; the rest follow `defaultOpen`.
    @State private var toggled: Set<String> = []
    @State private var showingAll: Set<String> = []
    @State private var showingSources = false

    /// Tasks a group shows before "Show N more tasks".
    static let preview = 3

    private var items: [AssistantItem] {
        guard let snapshot = assistant.snapshot, let brief = snapshot.brief else { return [] }
        let byId = Dictionary(snapshot.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return brief.itemIds.compactMap { byId[$0] }.filter { Self.open.contains($0.state) }
    }

    private static let open: Set<String> = ["proposed", "accepted", "snoozed", "dispatched"]

    var body: some View {
        let items = items
        if let brief = assistant.snapshot?.brief, !items.isEmpty {
            let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let groups = BriefTaskGroup.groups(items.map { ($0.id, AssistantModel.date($0.dueAt)) },
                                     next: assistant.nextDue.map { (TodayText.card($0.item).title, $0.at) })
            VStack(alignment: .leading, spacing: 8) {
                header(brief, total: items.count)
                ForEach(groups) { group in
                    groupView(group, byId: byId, open: toggled.contains(group.id) != (group.id == groups.first?.id))
                }
            }
            .padding(12)
            .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// One banner line for every source that was not ok when the brief was written, and a tooltip with each reason.
    nonisolated static func staleSummary(_ coverage: [AssistantCoverage]) -> (text: String, help: String)? {
        let stale = coverage.filter { !["ok", "fixture"].contains($0.status) && $0.accountId != "unconfigured" }
        guard let first = stale.first else { return nil }
        let text = stale.count == 1 ? "\(first.sourceKind.capitalized) data is \(first.status)"
            : Set(stale.map(\.status)).count == 1 ? "\(stale.count) sources \(first.status)"
            : "\(stale.count) sources unavailable"
        let help = stale.map { "\($0.sourceKind.capitalized): \($0.reason ?? $0.status)" }.joined(separator: "\n")
        return (text, help)
    }

    private func header(_ brief: AssistantBrief, total: Int) -> some View {
        HStack(spacing: 6) {
            let at = AssistantModel.date(brief.generatedAt)?.formatted(date: .omitted, time: .shortened)
            Text(["BRIEF", at, "\(total) \(total == 1 ? "TASK" : "TASKS")"].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 10, weight: .semibold)).foregroundStyle(.orange)
            Spacer()
            // From the brief's own snapshot: what was stale when these tasks were written.
            if let stale = Self.staleSummary(brief.coverage) {
                Text(stale.text)
                    .font(.system(size: 11)).foregroundStyle(.orange)
                    .help(stale.help)
            }
            Button("Sources ›") { showingSources = true }
                .buttonStyle(.link).font(.system(size: 11))
                .clickCursor()
                .popover(isPresented: $showingSources, arrowEdge: .bottom) {
                    AssistantSourcesView(assistant: assistant).padding(16).frame(width: 420)
                }
        }
    }

    private func groupView(_ group: BriefTaskGroup, byId: [String: AssistantItem], open: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                toggled.formSymmetricDifference([group.id])
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).frame(width: 10)
                    Text(group.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Spacer()
                    Text("\(group.items.count) \(group.items.count == 1 ? "task" : "tasks")")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(group.title), \(group.items.count) tasks, \(open ? "expanded" : "collapsed")")
            .clickCursor()
            if open {
                let all = showingAll.contains(group.id)
                let shown = all ? group.items : Array(group.items.prefix(Self.preview))
                ForEach(shown, id: \.self) { id in
                    if let item = byId[id] { row(item) }
                }
                if !all, group.items.count > Self.preview {
                    let more = group.items.count - Self.preview
                    Button("Show \(more) more \(more == 1 ? "task" : "tasks")") { showingAll.insert(group.id) }
                        .buttonStyle(.link).font(.system(size: 11))
                        .padding(.leading, 16)
                        .clickCursor()
                }
            }
        }
    }

    private func row(_ item: AssistantItem) -> some View {
        let isSelected = selected == item.id
        return VStack(alignment: .leading, spacing: 4) {
            Button { selected = isSelected ? nil : item.id } label: {
                HStack(spacing: 8) {
                    Text(TodayText.card(item).title).font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    ticketTag(item.ticket)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickCursor()
            if isSelected {
                Button("Draft a prompt for this task in agent chat ›") { draft(item) }
                    .buttonStyle(.link).font(.system(size: 11))
                    .help("Opens agent chat with an editable prompt for this task only; nothing is sent until you send it")
                    .clickCursor()
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .padding(.leading, 8)
        .background(RoundedRectangle(cornerRadius: 6).fill(isSelected ? Color.accentColor.opacity(0.14) : .clear))
    }

    @ViewBuilder private func ticketTag(_ ticket: AssistantItem.Ticket?) -> some View {
        switch ticket?.kind {
        case "match":
            Text("Existing ticket").font(.system(size: 10)).foregroundStyle(.green)
                .help(ticket?.id.map { "Open ticket \($0)" } ?? "An open ticket covers this")
        case "new":
            Text("New task").font(.system(size: 10)).foregroundStyle(.purple)
                .help(ticket?.project.map { "A suggested new task in \($0)" } ?? "A suggested new task")
        default:
            EmptyView()
        }
    }

    /// The editable prompt for one task: what it is, whether a ticket covers it, and why now.
    static func agentPrompt(_ item: AssistantItem) -> String {
        var lines = ["Help me with this task from today's brief: \(TodayText.card(item).title)"]
        switch item.ticket?.kind {
        case "match": if let id = item.ticket?.id { lines.append("It is the open ticket \(id).") }
        case "new":
            lines.append("No ticket covers it yet" + (item.ticket?.project.map { " (project: \($0))." } ?? "."))
        default: break
        }
        let why = TodayText.clean(item.body ?? item.whyNow)
        if !why.isEmpty { lines.append("Why now: \(why)") }
        return lines.joined(separator: "\n")
    }
}

/// One timing group of the Daily brief's tasks: item ids in brief order.
struct BriefTaskGroup: Identifiable, Equatable {
    var id: String
    var title: String
    var items: [String]

    /// Items (in brief order) by timing: before the next due item, later today, later
    /// on, and those with no time. Empty groups are left out.
    static func groups(_ items: [(id: String, due: Date?)], next: (title: String, at: Date)?,
                       now: Date = .now, calendar: Calendar = .current) -> [BriefTaskGroup] {
        var before: [String] = [], today: [String] = [], later: [String] = [], anytime: [String] = []
        for (id, due) in items {
            guard let due else { anytime.append(id); continue }
            if let next, due <= next.at { before.append(id) }
            else if calendar.isDate(due, inSameDayAs: now) || due < now { today.append(id) }
            else { later.append(id) }
        }
        return [
            BriefTaskGroup(id: "before", title: next.map { "Before \($0.title)" } ?? "", items: before),
            BriefTaskGroup(id: "today", title: "Later today", items: today),
            BriefTaskGroup(id: "later", title: "This week and later", items: later),
            BriefTaskGroup(id: "anytime", title: "No set time", items: anytime),
        ].filter { !$0.items.isEmpty }
    }

}
