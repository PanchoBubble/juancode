import SwiftUI
import JuancodeCore

/// The sidebar's My tasks row, under Needs you: the owner's triaged Today items, one
/// collapsible line (collapsed by default). Expanded (designs/sidebar-tasks-assistant.fig),
/// tasks sit in Working and To do groups with no buttons at rest, one quiet fact on the
/// right; hovering a row fills it and swaps the fact for its actions: Do it (hand to the
/// Assistant chat) and Done for a to-do, Open chat and Done for a working one.
struct MyTasksPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @AppStorage("sidebar.myTasks.collapsed") private var collapsed = true
    @State private var hovered: String?

    private static func isWorking(_ item: AssistantItem) -> Bool { ["accepted", "dispatched"].contains(item.state) }

    var body: some View {
        let tasks = oracle.assistant.tasks
        let working = tasks.filter(Self.isWorking)
        let toDo = tasks.filter { !Self.isWorking($0) }
        VStack(alignment: .leading, spacing: 2) {
            Button { withAnimation(.snappy(duration: 0.2)) { collapsed.toggle() } } label: {
                HStack(spacing: 6) {
                    Text("My tasks").font(.system(size: 12, weight: .semibold))
                    Text("\(tasks.count)").font(.system(size: 10, weight: .bold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color.appHairline(0.12)))
                    if !working.isEmpty {
                        Text("\(working.count) working").font(.system(size: 10)).foregroundStyle(SidebarStyle.waiting)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).clickCursor()
            .accessibilityLabel(collapsed ? "Expand My tasks" : "Collapse My tasks")
            if !collapsed {
                if tasks.isEmpty {
                    Text("No tasks. Make one from Today's inbox.").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                group("WORKING", working)
                group("TO DO", toDo)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.appHairline(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.appHairline(0.12)))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func group(_ label: String, _ items: [AssistantItem]) -> some View {
        if !items.isEmpty {
            Text(label).font(.system(size: 9, weight: .semibold)).tracking(0.8)
                .foregroundStyle(SidebarStyle.textFaint)
                .padding(.horizontal, 4).padding(.top, 4)
            ForEach(items) { row($0) }
        }
    }

    private func row(_ item: AssistantItem) -> some View {
        let assistant = oracle.assistant
        let title = TodayText.card(item).title
        let working = Self.isWorking(item)
        let snoozed = item.state == "snoozed"
        let hovering = hovered == item.id
        return HStack(spacing: 6) {
            Button { open(item) } label: {
                HStack(spacing: 7) {
                    Group {
                        if working {
                            WorkingSpinner(color: SidebarStyle.waiting)
                        } else {
                            Circle().fill(snoozed ? SidebarStyle.textFaint : SidebarStyle.warn).frame(width: 6, height: 6)
                        }
                    }
                    .frame(width: SidebarStyle.statusSlot, height: SidebarStyle.statusSlot)
                    Text(title).font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
                        .foregroundStyle(snoozed ? Color.secondary : Color.primary)
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(title).clickCursor()
            if hovering {
                if working {
                    iconButton("bubble.left", "Open chat: the Assistant chat working on it") { openChat() }
                } else if ["proposed", "snoozed"].contains(item.state) {
                    iconButton("sparkles", "Do it: hand this to the Assistant chat", label: "Do it") { await assistant.doIt(item) }
                }
                iconButton("checkmark", "Done · removes it from My tasks") { await assistant.done(item) }
            } else if working {
                Image(systemName: "sparkles").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.purple)
                    .frame(width: 20, height: 18)
                    .help("The Assistant has it")
            } else if let fact = Self.fact(item) {
                HStack(spacing: 4) {
                    if fact.alarm { Image(systemName: "alarm").font(.system(size: 9)) }
                    Text(fact.text).font(.system(size: 11).monospacedDigit())
                }
                .foregroundStyle(fact.today ? SidebarStyle.warn : SidebarStyle.textFaint)
                .padding(.trailing, 4)
            }
        }
        .padding(.leading, 4).padding(.trailing, 2)
        .frame(height: 24)
        .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? SidebarStyle.headerOpen : Color.clear))
        .onHover { hovered = $0 ? item.id : (hovered == item.id ? nil : hovered) }
        .disabled(assistant.pendingItems.contains(item.id))
    }

    /// The one quiet fact on a to-do row: snoozed shows the day it returns (alarm), else the
    /// due time (orange when due today or overdue), else the task's age since it was made.
    static func fact(_ item: AssistantItem, now: Date = .now) -> (text: String, alarm: Bool, today: Bool)? {
        let cal = Calendar.current
        if let due = AssistantModel.date(item.dueAt) {
            let dueSoon = cal.isDate(due, inSameDayAs: now) || due < now
            let text = cal.isDate(due, inSameDayAs: now)
                ? due.formatted(date: .omitted, time: .shortened)
                : due.timeIntervalSince(now) < 6 * 86_400
                    ? due.formatted(.dateTime.weekday(.abbreviated))
                    : due.formatted(.dateTime.day().month(.abbreviated))
            return item.state == "snoozed" ? (text, true, false) : (text, false, dueSoon)
        }
        guard let made = AssistantModel.date(item.triagedAt) else { return nil }
        return (shortAge(Int(made.timeIntervalSince1970 * 1000), now: Int(now.timeIntervalSince1970 * 1000)), false, false)
    }

    private func iconButton(_ symbol: String, _ help: String, label: String? = nil,
                            _ action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: { TaskIconTile(symbol: symbol, label: label) }
            .buttonStyle(.plain).help(help).accessibilityLabel(help)
    }

    /// The chat a working task was handed to: the active Assistant chat (Do it types into it).
    private func openChat() {
        if let id = oracle.oracleSessionId ?? oracle.orderedChats.first?.id { oracle.openAssistantChat(id) }
    }

    /// Opens the task's sheet on the Today board.
    private func open(_ item: AssistantItem) {
        oracle.assistant.showBoard = true
        model.openToday()
        Task { await oracle.assistant.perform(.open(itemId: item.id)) }
    }
}

/// One row action as a rounded tile, the same shape and fill as `RowHoverActions.tile()`
/// (20x18, radius 4, `primary` fill); at rest it is bare and the tile fades in on hover
/// with the glyph going primary, so the highlight is visible. Drawn inside the button's
/// label, so the highlight and the pointing hand cover the whole hit area. With a `label`
/// (Do it) it is a purple pill at rest that lifts on hover.
private struct TaskIconTile: View {
    let symbol: String
    var label: String?
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
            if let label { Text(label).font(.system(size: 11, weight: .semibold)) }
        }
        .foregroundStyle(label != nil ? Color.purple : hovering ? Color.primary : Color.secondary)
        .brightness(label != nil && hovering ? 0.15 : 0)
        .padding(.horizontal, label == nil ? 0 : 7)
        .frame(minWidth: 20, minHeight: 18)
        .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(label != nil ? Color.purple.opacity(hovering ? 0.38 : 0.24) : Color.primary.opacity(hovering ? 0.16 : 0)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .pointerCursor()
        .animation(.easeOut(duration: 0.10), value: hovering)
    }
}
