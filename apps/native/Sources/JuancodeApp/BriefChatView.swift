import SwiftUI
import JuancodeCore

enum AssistantLayout {
    static let showChatsKey = "juancode.assistantShowChats"
    static let sidebarWidth = 168.0
    static let minimumChatWidth = 440.0
    static let sidebarThreshold = minimumChatWidth + sidebarWidth

    static func changingSidebar(_ width: CGFloat, show: Bool) -> CGFloat {
        if show { return width + sidebarWidth }
        return width >= sidebarThreshold ? width - sidebarWidth : width
    }
}

/// The docked and floating Assistant panel (designs/assistant-window.fig): the conversation, with the
/// daily brief, inbox and activity beside it. A section stays mounted once opened, so its
/// scroll position survives switching.
struct BriefChatView: View {
    @Bindable var assistant: AssistantModel
    var visible = true
    var keepOnTop: Binding<Bool>? = nil
    @Environment(\.showJuancode) private var showJuancode
    @AppStorage(AssistantLayout.showChatsKey) private var showChats = true
    @State private var fitsSidebar = false
    var close: (() -> Void)? = nil
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @State private var dropTargeted = false
    @State private var visited: Set<AssistantModel.BriefSection> = []
    @State private var listing = false

    var body: some View {
        let section = assistant.briefSection
        let chat = oracle.conversation
        let compact = showJuancode != nil && !listing && section == .chat
            && chat.sessionId == nil && chat.pending.isEmpty && chat.state != .waking
        let sidebar = fitsSidebar && showChats && section == .chat
        VStack(spacing: 0) {
            AssistantPanelHeader(listing: $listing, showChats: (fitsSidebar || !showChats) && section == .chat && !listing ? $showChats : nil,
                                 keepOnTop: keepOnTop) { if let close { close() } else { model.openAgentMap() } }
            Rectangle().fill(WorkspaceTheme.raised).frame(height: 1)
            if listing {
                conversations(sidebar: false)
            } else {
                AssistantSectionBar(assistant: assistant)
                VStack(spacing: 0) {
                    if compact {
                        Text("What can I help with?").font(.system(size: 20, weight: .semibold))
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.top, 20)
                    } else {
                        pages(section)
                    }
                    if section == .chat || section == .brief {
                        AssistantFooter { assistant.briefSection = .chat }
                    }
                    if compact {
                        Text("Esc to hide").font(.system(size: 13)).foregroundStyle(WorkspaceTheme.secondary)
                            .frame(maxWidth: .infinity, alignment: .trailing).padding(.horizontal, 22).padding(.bottom, 18)
                    }
                }
                // The list takes the composer's height in compact mode, never dictates it.
                .padding(.leading, sidebar ? AssistantLayout.sidebarWidth : 0)
                .overlay(alignment: .leading) {
                    if sidebar {
                        conversations(sidebar: true).frame(width: AssistantLayout.sidebarWidth)
                            .overlay(alignment: .trailing) { Rectangle().fill(WorkspaceTheme.border).frame(width: 1) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: compact ? nil : .infinity)
        .fixedSize(horizontal: false, vertical: compact)
        .onGeometryChange(for: Bool.self) { $0.size.width >= AssistantLayout.sidebarThreshold } action: { fitsSidebar = $0 }
        .onGeometryChange(for: CGFloat?.self) { compact ? $0.size.height : nil } action: { showJuancode?.panel?.fit(compactHeight: $0) }
        .onChange(of: showChats) { _, show in showJuancode?.panel?.resizeSidebar(show: show) }
        .onReceive(NotificationCenter.default.publisher(for: AssistantWindow.newChat)) { note in
            guard let panel = showJuancode?.panel, note.object as? AssistantWindow === panel else { return }
            oracle.startNewConversation()
            assistant.briefSection = .chat
            listing = false
        }
        .background(WorkspaceTheme.panel)
        .dropDestination(for: URL.self) { urls, _ in
            let draft = oracle.conversation.draft
            let files = AssistantChatView.adding(urls, to: draft.files)
            guard files != draft.files else { return false }
            draft.files = files
            if section != .brief { assistant.briefSection = .chat }
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay { if dropTargeted { AssistantChatView.dropOverlay() } }
        .task { if assistant.snapshot == nil { await assistant.load() } }
        .onChange(of: section, initial: true) { visited.insert(section) }
        .onExitCommand {
            if listing { listing = false } else if let close { close() } else { model.openAgentMap() }
        }
        .assistantItemSheet(assistant, floating: showJuancode != nil)
    }

    private func conversations(sidebar: Bool) -> some View {
        AssistantConversationList(assistant: assistant, sidebar: sidebar) {
            listing = false
            assistant.briefSection = .chat
        } onBrief: {
            listing = false
            assistant.briefSection = .brief
        }
    }

    private func pages(_ section: AssistantModel.BriefSection) -> some View {
        ZStack {
            page(.chat, section) { AssistantMessages() }
            page(.brief, section) { AssistantBriefSection(assistant: assistant) }
            page(.inbox, section) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        AssistantErrorLine(assistant: assistant)
                        AssistantInboxView(assistant: assistant) { assistant.briefSection = .brief }
                    }.assistantColumn()
                }
            }
            page(.activity, section) { AssistantActivitySection(assistant: assistant, active: visible && section == .activity) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func page(_ page: AssistantModel.BriefSection, _ shown: AssistantModel.BriefSection,
                                   @ViewBuilder content: () -> some View) -> some View {
        if page == shown || visited.contains(page) {
            content().opacity(page == shown ? 1 : 0).allowsHitTesting(page == shown).accessibilityHidden(page != shown)
        }
    }
}

struct AssistantPanelHeader: View {
    @Environment(\.showJuancode) private var showJuancode
    /// The conversation switcher is open.
    @Binding var listing: Bool
    var showChats: Binding<Bool>?
    /// Only the floating window has a pin.
    var keepOnTop: Binding<Bool>? = nil
    let close: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        let id = oracle.conversation.sessionId
        HStack(spacing: 10) {
            if let showChats {
                let label = showChats.wrappedValue ? "Hide conversations" : "Show conversations"
                Button { showChats.wrappedValue.toggle() } label: {
                    Image(systemName: "sidebar.left").font(.system(size: 16))
                        .foregroundStyle(showChats.wrappedValue ? WorkspaceTheme.focus : WorkspaceTheme.secondary)
                }
                .buttonStyle(.plain).clickCursor().help(label).accessibilityLabel(label)
            } else {
                Image(systemName: "waveform").font(.system(size: 18, weight: .semibold)).foregroundStyle(WorkspaceTheme.accent)
            }
            Button { listing.toggle() } label: {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Conversations").font(.system(size: 12, weight: .medium)).foregroundStyle(WorkspaceTheme.secondary)
                        Text(id.flatMap { id in model.sessions.first { $0.id == id }?.title } ?? "New conversation")
                            .font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    }
                    Image(systemName: listing ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(WorkspaceTheme.focus)
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(listing ? WorkspaceTheme.accent.opacity(0.18) : WorkspaceTheme.raised,
                            in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).clickCursor()
            .help("Switch, start, rename or close conversations")
            Spacer(minLength: 8)
            if let id {
                Button { showJuancode?(); oracle.openAssistantChat(id) } label: {
                    ViewThatFits(in: .horizontal) {
                        Label("Terminal", systemImage: "terminal").fixedSize()
                        Image(systemName: "terminal").accessibilityLabel("Terminal")
                    }
                }
                .buttonStyle(WorkspaceButtonStyle()).clickCursor()
                .help("Open this same conversation as its terminal")
            }
            if showJuancode == nil {
                Button("Pop out") { popOutAssistant(model: model, oracle: oracle) }
                    .buttonStyle(.plain).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WorkspaceTheme.secondary).clickCursor()
                    .help("Open the floating Assistant window")
            }
            if let showJuancode {
                Button("Juancode ↗") {
                    showJuancode()
                    oracle.showAssistant()
                    oracle.conversation.draft.focus()
                }
                .buttonStyle(.plain).font(.system(size: 12, weight: .medium))
                .foregroundStyle(WorkspaceTheme.secondary).clickCursor()
                .help("Open Assistant in Juancode")
            }
            if let keepOnTop {
                let on = keepOnTop.wrappedValue
                Button { keepOnTop.wrappedValue.toggle() } label: {
                    Image(systemName: on ? "pin.fill" : "pin").font(.system(size: 12, weight: .medium))
                        .foregroundStyle(on ? WorkspaceTheme.focus : WorkspaceTheme.secondary)
                        .frame(width: 26, height: 26)
                        .background(on ? WorkspaceTheme.accent.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).clickCursor()
                .help(on ? "Kept on top of other windows. Click to turn off" : "Keep on top of other windows")
                .accessibilityLabel("Keep on top").accessibilityValue(on ? "On" : "Off")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            MapCloseButton(glyph: 13, action: close).foregroundStyle(WorkspaceTheme.secondary)
                .help("Close").accessibilityLabel("Close Assistant")
        }
        .padding(.leading, 20).padding(.trailing, 14).frame(height: 55)
        .background { if showJuancode != nil { WindowDragArea() } }
    }
}

private struct AssistantSectionBar: View {
    @Bindable var assistant: AssistantModel
    @State private var showingSources = false

    var body: some View {
        HStack(spacing: 18) {
            tab(.chat, "Chat")
            tab(.brief, "Daily brief")
            tab(.inbox, assistant.unreadNotificationCount == 0 ? "Inbox" : "Inbox (\(assistant.unreadNotificationCount))")
            tab(.activity, "Activity")
            Spacer(minLength: 0)
            Button("Sources") { showingSources = true }
                .buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(WorkspaceTheme.secondary).clickCursor()
                .popover(isPresented: $showingSources) {
                    AssistantSourcesView(assistant: assistant).padding(16).frame(width: 420)
                }
        }
        .padding(.horizontal, 22).padding(.vertical, 9)
    }

    private func tab(_ section: AssistantModel.BriefSection, _ title: String) -> some View {
        let on = assistant.briefSection == section
        return Button { assistant.briefSection = section } label: {
            Text(title).font(.system(size: 13, weight: on ? .semibold : .regular)).fixedSize()
                .foregroundStyle(on ? WorkspaceTheme.focus : WorkspaceTheme.secondary)
        }
        .buttonStyle(.plain).clickCursor().accessibilityAddTraits(on ? .isSelected : [])
    }
}

private struct AssistantErrorLine: View {
    let assistant: AssistantModel
    var body: some View {
        if let error = assistant.error, !assistant.sidecarDown {
            Text(error).font(.system(size: 13)).foregroundStyle(WorkspaceTheme.error)
        }
    }
}

private extension View {
    func assistantColumn() -> some View {
        frame(maxWidth: AssistantChatView.columnWidth, alignment: .leading)
            .padding(.horizontal, 20).padding(.vertical, 14)
            .frame(maxWidth: .infinity)
    }
}

/// The day's written brief and its tasks. Past days also show the messages of the chat that
/// lived here before the conversation became a real session.
private struct AssistantBriefSection: View {
    @Bindable var assistant: AssistantModel
    @Environment(OracleModel.self) private var oracle
    @State private var selectedDay: Date?

    private var messages: [AssistantMessage] {
        (assistant.snapshot?.messages ?? []).filter { $0.conversationId == assistant.snapshot?.conversationId }
    }

    var body: some View {
        let day = Calendar.current.startOfDay(for: selectedDay ?? .now)
        let today = Calendar.current.isDateInToday(day)
        let shown = WorkspaceAssistantState.messages(assistant.snapshot?.messages ?? [],
                                                     conversation: assistant.snapshot?.conversationId, day: day)
        let brief = shown.last(where: \.isBrief)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                AssistantErrorLine(assistant: assistant)
                title(day, brief)
                if let brief { AssistantMarkdown(text: brief.text, theme: .assistantBrief) }
                else if assistant.snapshot != nil {
                    Text("No written brief for this day.").font(.system(size: 14)).foregroundStyle(WorkspaceTheme.secondary)
                }
                if today { BriefTaskList(assistant: assistant) { draft(about: $0) } }
                actions(brief, today: today)
                earlier(shown.filter { $0.id != brief?.id })
            }.assistantColumn()
        }
        .id(day)
    }

    private func title(_ day: Date, _ brief: AssistantMessage?) -> some View {
        HStack(spacing: 12) {
            Text("Daily brief").font(.system(size: 19, weight: .semibold))
            Spacer(minLength: 8)
            Text(([day.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))]
                  + [AssistantModel.date(brief?.createdAt)?.formatted(date: .omitted, time: .shortened)].compactMap { $0 })
                .joined(separator: "   ·   "))
                .font(.system(size: 13)).foregroundStyle(WorkspaceTheme.secondary)
            Button { Task { await assistant.refresh() } } label: {
                if assistant.refreshing { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
            }
            .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.secondary).disabled(assistant.refreshing).clickCursor()
            .help("Refresh brief").accessibilityLabel("Refresh brief")
        }
    }

    private func actions(_ brief: AssistantMessage?, today: Bool) -> some View {
        HStack(spacing: 10) {
            if let brief {
                Button("Ask about this") {
                    let day = AssistantModel.date(brief.createdAt)?.formatted(date: .abbreviated, time: .shortened)
                    oracle.conversation.draft.about = .init(title: ["Daily brief", day].compactMap { $0 }.joined(separator: ", "), text: brief.text)
                    oracle.conversation.draft.focus()
                }
                .help("Your next message goes with this brief's text")
            }
            if today {
                Button("What's next?") { say("What's next?") }
                if let next = assistant.nextDue {
                    let title = TodayText.card(next.item).title
                    Button("Prep me for \(next.at.formatted(date: .omitted, time: .shortened))") { say("Prep me for \(title)") }.help(title)
                }
            }
            Spacer(minLength: 0)
            Menu {
                Button("Today") { selectedDay = nil }
                ForEach(pastDays, id: \.self) { day in
                    Button(day.formatted(date: .abbreviated, time: .omitted)) { selectedDay = day }
                }
            } label: { Text("Past briefs") }
                .menuStyle(.borderlessButton).font(.system(size: 13)).fixedSize()
        }
        .buttonStyle(WorkspaceButtonStyle()).clickCursor()
    }

    private var pastDays: [Date] {
        Set(messages.compactMap { AssistantModel.date($0.createdAt) }.map { Calendar.current.startOfDay(for: $0) })
            .filter { !Calendar.current.isDateInToday($0) }.sorted(by: >)
    }

    @ViewBuilder private func earlier(_ messages: [AssistantMessage]) -> some View {
        if !messages.isEmpty {
            Text("Messages from this day").font(.system(size: 13, weight: .semibold)).foregroundStyle(WorkspaceTheme.secondary)
            ForEach(messages) { m in
                if m.role == "user" { AssistantBubble(message: m.text) }
                else { AssistantMarkdown(text: m.text, theme: m.isBrief ? .assistantBrief : .assistantPanel) }
            }
        }
    }

    private func say(_ text: String) {
        assistant.briefSection = .chat
        Task { await oracle.conversation.send(text) }
    }

    private func draft(about item: AssistantItem) {
        assistant.briefSection = .chat
        oracle.conversation.draft.add(BriefTaskList.agentPrompt(item))
    }
}

/// What sessions notified about, by day and project.
private struct AssistantActivitySection: View {
    @Bindable var assistant: AssistantModel
    let active: Bool
    @Environment(AppModel.self) private var model
    @State private var replying: ChainHandoff?
    @State private var project: String?
    @State private var day = Calendar.current.startOfDay(for: .now)

    private var shownFeed: [NotifyFeedEntry] {
        WorkspaceAssistantState.notifications(assistant.feed, sessions: model.sessions + model.externalSessions, project: project, day: day)
    }
    private var days: [Date] {
        Set(assistant.feed.map { Calendar.current.startOfDay(for: Date(timeIntervalSince1970: $0.at / 1000)) }
            + [Calendar.current.startOfDay(for: .now)]).sorted(by: >)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                AssistantErrorLine(assistant: assistant)
                rows
            }.assistantColumn()
        }
        .sheet(item: $replying) { WorkspaceReplyModal(question: $0, openSession: model.revealSession) }
        .task(id: active) {
            // Polled while shown: the router is the record, so a missed poll only delays a row.
            while active, !Task.isCancelled {
                await assistant.loadFeed()
                await Nap.duration(.seconds(3))
            }
        }
    }

    @ViewBuilder private var rows: some View {
        HStack {
            Picker("Project", selection: $project) {
                Text("All projects").tag(String?.none)
                ForEach(model.sessionProjects, id: \.self) { path in
                    Text(MapProjects.name(path)).tag(Optional(path))
                }
            }.pickerStyle(.menu)
            Picker("Day", selection: $day) {
                ForEach(days, id: \.self) { Text(Calendar.current.isDateInToday($0) ? "Today" : $0.formatted(date: .abbreviated, time: .omitted)).tag($0) }
            }.labelsHidden().fixedSize()
            if !shownFeed.isEmpty {
                Button("Clear activity") { let ids = shownFeed.map(\.id); Task { await assistant.clearFeed(ids) } }
                    .help("Clear this day and project and stop pending Telegram alerts")
            }
        }
        if shownFeed.isEmpty { Text("No session activity for this day.").foregroundStyle(.secondary) }
        ForEach(shownFeed.reversed()) { feedRow($0) }
    }

    /// The session a feed row is about, by its pane title.
    private func sessionTitle(_ entry: NotifyFeedEntry) -> String? {
        guard let id = entry.sessionId else { return nil }
        return (model.sessions + model.externalSessions).first { $0.id == id }?.title
    }

    private func feedRow(_ entry: NotifyFeedEntry) -> some View {
        let session = sessionTitle(entry)
        let icon = switch entry.kind {
        case "urgent": "exclamationmark.triangle.fill"
        case "blocking": "bell.badge.fill"
        default: "bell"
        }
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(entry.resolved ? Color.secondary : entry.kind == "info" ? .blue : .orange)
                .accessibilityLabel(entry.kind)
            VStack(alignment: .leading, spacing: 3) {
                stamp([session ?? "Notification", entry.resolved ? "handled" : nil].compactMap { $0 }.joined(separator: " · "),
                      Date(timeIntervalSince1970: entry.at / 1000))
                Text(entry.title).font(.system(size: 13, weight: .medium))
                if !entry.body.isEmpty {
                    Text(entry.body).font(.system(size: 12)).foregroundStyle(.secondary)
                        .lineLimit(6).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    if let id = entry.approvalId, !entry.resolved {
                        Button("Review…") { assistant.reviewApproval(id: id) }
                            .buttonStyle(.borderedProminent).help("See what it wants to run, then approve or deny")
                    }
                    if let decision = WorkspaceAssistantState.decision(for: entry, questions: model.assistantQuestions) {
                        Button("Reply") { replying = decision }.buttonStyle(WorkspaceButtonStyle(role: .primary))
                    }
                    if let id = entry.sessionId {
                        Button("Open") { model.showingBrief = false; model.revealSession(id) }
                            .help("Go to the session")
                    }
                    Button("Task") {
                        let title = session.map { "\($0): \(entry.title)" } ?? entry.title
                        Task { await assistant.feedToTask(entry, title: title) }
                    }
                    .help("Turn this into a task and clear it")
                    Button("Clear") { Task { await assistant.clearFeed([entry.id]) } }
                        .help("Clear it here; it won't go to Telegram")
                }
                .controlSize(.small).padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .opacity(entry.resolved ? 0.6 : 1)
        .padding(10)
        .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 8))
        .clickCursor()
    }

    private func stamp(_ who: String, _ at: Date) -> some View {
        Text("\(who) · \(at.formatted(date: .omitted, time: .shortened))").font(.system(size: 11)).foregroundStyle(.secondary)
    }
}

private extension AssistantMessage {
    /// The scheduler's written brief (assistant-scheduler.ts postBriefMessage).
    var isBrief: Bool { role == "assistant" && id.hasPrefix("brief:") }
}
