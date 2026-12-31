import AppKit
import SwiftUI
import JuancodeCore
import JuancodeDesktop
import JuancodeServices

/// Which assistant chat each agent session's work traces back to, by walking
/// `parentSessionId` up to an Oracle session (juancode-i2hv.10).
struct AssistantLineage {
    /// Session id → the chat it descends from. Chats themselves are not keys.
    private(set) var origin: [String: String] = [:]

    init(sessions: [SessionMeta], chats: Set<String>) {
        // Editors also carry a parent (the agent they were opened from); they are not work.
        let parent = Dictionary(
            sessions.compactMap { m in m.kind == .agent ? m.parentSessionId.map { (m.id, $0) } : nil },
            uniquingKeysWith: { a, _ in a })
        for id in parent.keys where !chats.contains(id) {
            var seen: Set<String> = [id]
            var cur = parent[id]
            while let p = cur, seen.insert(p).inserted {
                if chats.contains(p) { origin[id] = p; break }
                cur = parent[p]
            }
        }
    }

    func descendants(of chat: String) -> [String] {
        origin.compactMap { $0.value == chat ? $0.key : nil }
    }
}

/// "5m", "2 h", "yest.", "3 d": a compact last-message age.
func shortAge(_ msEpoch: Int, now: Int = Int(Date().timeIntervalSince1970 * 1000)) -> String {
    let minutes = max(0, now - msEpoch) / 60_000
    if minutes < 1 { return "now" }
    if minutes < 60 { return "\(minutes)m" }
    if minutes < 24 * 60 { return "\(minutes / 60) h" }
    if minutes < 48 * 60 { return "yest." }
    return "\(minutes / (24 * 60)) d"
}

/// Bootstraps the Oracle (its dispatch/ask mailbox loop), keeps the assistant snapshot fresh
/// for the Brief row and chat, and wires the notifier hooks.
/// Invisible; RootView mounts it once so it runs whether or not the sidebar or any panel is up.
struct AssistantPolling: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        Color.clear
            .task {
                oracle.bootstrap()
                oracle.assistant.enableNotifications = { model.agentNotifier.enableNotifications() }
                oracle.assistant.handToAgent = { oracle.receiveAsk($0) }
                model.openApprovalSheet = { oracle.assistant.reviewApproval(id: $0) }
                model.agentNotifier.onApprovalAnswer = { id, decision in
                    Task { await oracle.assistant.answer(id: id, decision: decision) }
                }
                async let pushed: Void = oracle.assistant.followGateEvents(using: model.agentNotifier)
                while !Task.isCancelled {
                    await oracle.assistant.reconcileNotifications(using: model.agentNotifier) {
                        model.openBrief()
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    await Nap.duration(.seconds(15))
                }
                await pushed
            }
    }
}

struct AssistantGroup: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Divider()
            briefRow
        }
        .foregroundStyle(WorkspaceTheme.text)
    }

    /// The pinned Assistant row (juancode-i2hv.11, juancode-la7e): always first; opens the Assistant panel.
    private var briefRow: some View {
        let assistant = oracle.assistant
        let selected = model.showingBrief || (model.showingAgentMap && model.agentMapActivePanel == .assistant)
        return HStack(spacing: 6) {
            Button { oracle.showAssistant() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "waveform").font(.system(size: 10, weight: .semibold)).foregroundStyle(Self.amber)
                    Text("Assistant").font(.system(size: 12, weight: .bold)).lineLimit(1)
                }.frame(height: 24).contentShape(Rectangle())
            }.help("Open the Assistant")
            Button { oracle.showAssistant(.brief) } label: {
                HStack(spacing: 6) {
                    Text("Daily brief").font(.system(size: 10)).foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    if let at = Self.briefStatus(assistant.snapshot).at {
                        Text(at).font(.system(size: 10).monospacedDigit()).foregroundStyle(SidebarStyle.textDim)
                    }
                }.frame(height: 24).contentShape(Rectangle())
            }.help("Open today's brief")
            if assistant.unreadNotificationCount > 0 {
                Button {
                    oracle.showAssistant(.inbox)
                } label: {
                    Text("\(assistant.unreadNotificationCount) unread")
                        .font(.system(size: 9, weight: .bold).monospacedDigit())
                        .foregroundStyle(AgentMapStyle.badgeInk)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Capsule().fill(Self.amber)).fixedSize()
                }.help("Open Assistant inbox")
            }
        }
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 5).fill(Self.amber.opacity(selected ? 0.18 : 0.071)))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Self.amber.opacity(selected ? 0.55 : 0.333), lineWidth: 1))
        .buttonStyle(.plain)
        .padding(.horizontal, 2).padding(.bottom, 2)
        .clickCursor()
        .task { if assistant.snapshot == nil { await assistant.load() } }
    }

    /// Fable v3 warm amber (#E8C254), the brief's and Working's colour.
    static let amber = AgentMapStyle.color(.working)

    /// The brief's untriaged item count and, when it landed today, its time.
    static func briefStatus(_ snapshot: AssistantSnapshot?, now: Date = .now) -> (new: Int, at: String?) {
        guard let snapshot, let brief = snapshot.brief else { return (0, nil) }
        let inbox = Set(snapshot.items.filter(\.inInbox).map(\.id))
        let new = brief.itemIds.filter(inbox.contains).count
        let at = AssistantModel.date(brief.generatedAt)
            .flatMap { Calendar.current.isDate($0, inSameDayAs: now) ? $0.formatted(date: .omitted, time: .shortened) : nil }
        return (new, at)
    }
}
