import SwiftUI
import JuancodeCore

/// The sidebar's My tasks row, under Needs you: the owner's triaged Today items, one
/// collapsible line (collapsed by default). Expanded, each task can be opened, handed to
/// the Assistant chat (Do it) or marked Done in place.
struct MyTasksPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @AppStorage("sidebar.myTasks.collapsed") private var collapsed = true

    var body: some View {
        let assistant = oracle.assistant
        let tasks = assistant.tasks
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.snappy(duration: 0.2)) { collapsed.toggle() } } label: {
                HStack(spacing: 6) {
                    Text("My tasks").font(.system(size: 12, weight: .semibold))
                    Text("\(tasks.count)").font(.system(size: 10, weight: .bold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color.appHairline(0.12)))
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
                ForEach(tasks) { row($0) }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.appHairline(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.appHairline(0.12)))
        .accessibilityElement(children: .contain)
    }

    private func row(_ item: AssistantItem) -> some View {
        let assistant = oracle.assistant
        let title = TodayText.card(item).title
        let working = ["accepted", "dispatched"].contains(item.state)
        return HStack(spacing: 6) {
            Button { open(item) } label: {
                HStack(spacing: 6) {
                    Circle().fill(working ? Color.blue : item.state == "snoozed" ? Color.secondary : Color.orange)
                        .frame(width: 6, height: 6)
                    Text(title).font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(title).clickCursor()
            if ["proposed", "snoozed"].contains(item.state) {
                iconButton("sparkles", "Do it: hand this to the Assistant chat") { await assistant.doIt(item) }
            } else if working {
                Text("working").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            iconButton("checkmark", "Done") { await assistant.done(item) }
        }
        .disabled(assistant.pendingItems.contains(item.id))
    }

    private func iconButton(_ symbol: String, _ help: String, _ action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                .frame(width: 16, height: 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(help).clickCursor()
    }

    /// Opens the task's sheet on the Today board.
    private func open(_ item: AssistantItem) {
        oracle.assistant.showBoard = true
        model.openToday()
        Task { await oracle.assistant.perform(.open(itemId: item.id)) }
    }
}
