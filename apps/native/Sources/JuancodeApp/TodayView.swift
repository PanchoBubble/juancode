import SwiftUI
import JuancodeCore

/// Today as its own main-area view, like Beads (juancode-kpnx): the day's plan as a
/// board of cards. An overlay over the detail area, so the panes underneath stay
/// mounted; Esc, the x, or selecting a session closes it.
struct TodayView: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "sun.max").foregroundStyle(.secondary)
                Text("Today").font(.system(size: 14, weight: .semibold))
                Spacer()
                Text("esc").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
                Button { model.showingToday = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("Close").clickCursor()
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            AssistantViews(assistant: oracle.assistant)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.appSurface)
        // The window key monitor in SwiftTermLive mirrors this for a focused terminal.
        .onExitCommand { model.showingToday = false }
    }
}

/// Today's own toolbar icon, beside the bell; orange when something needs you.
struct TodayToolbarButton: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        // Pending trust-gate approvals live on AssistantModel, which AppModel cannot see.
        let needsYou = model.todayNeedsYouCount + oracle.assistant.approvals.count
        Button { model.toggleTodayView() } label: {
            Label("Today", systemImage: model.showingToday ? "sun.max.fill" : "sun.max")
        }
        .help(needsYou > 0 ? "Today: \(needsYou) need you (⇧⌘A)" : "Today (⇧⌘A)")
        .foregroundStyle(needsYou > 0 ? Color.orange : Color.primary)
        .clickCursor()
    }
}

extension AppModel {
    func openToday() {
        showingToday = true
    }

    func toggleTodayView() {
        showingToday.toggle()
    }

    /// The Today button's badge: what sessions are waiting on you for.
    var todayNeedsYouCount: Int { assistantQuestions.count + assistantWaitingSessions.count }
}

/// Where an assistant item sits on the Today board. Session cards (questions,
/// waiting terminals, finished updates) are placed by the view; this places items.
enum TodayColumn: CaseIterable {
    case needsYou, todo, working, done

    var title: String {
        switch self {
        case .needsYou: "Needs you"
        case .todo: "To do"
        case .working: "Agent working"
        case .done: "Done"
        }
    }

    static func columns(items: [AssistantItem], ranked: [String], seenOpen: Set<String>) -> [TodayColumn: [AssistantItem]] {
        var out: [TodayColumn: [AssistantItem]] = [:]
        // The plan's ranking first, then the rest in the order the sidecar keeps them.
        let rank = Dictionary(ranked.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let ordered = items.enumerated().sorted { a, b in
            let ra = rank[a.element.id] ?? ranked.count + a.offset, rb = rank[b.element.id] ?? ranked.count + b.offset
            return ra < rb
        }.map(\.element)
        for item in ordered {
            let column: TodayColumn?
            switch item.state {
            case "dismissed": column = nil
            // No completion time is stored, so "done today" means: in today's plan, or
            // seen open while this app ran.
            case "completed", "failed": column = rank[item.id] != nil || seenOpen.contains(item.id) ? .done : nil
            case "dispatched", "accepted": column = .working
            default: column = item.kind == "dispatch" && item.state != "snoozed" ? .needsYou : .todo
            }
            if let column { out[column, default: []].append(item) }
        }
        // Snoozed sits at the bottom of To do.
        out[.todo] = out[.todo].map { $0.filter { $0.state != "snoozed" } + $0.filter { $0.state == "snoozed" } }
        return out
    }
}
