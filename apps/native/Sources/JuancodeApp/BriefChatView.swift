import SwiftUI
import MarkdownUI
import JuancodeCore

/// The pinned Assistant chat in the main pane (juancode-i2hv.11, juancode-la7e): today's
/// messages, the written brief first among them (juancode-a4u7.9), interleaved with the live
/// notification feed (everything the notify router routes toward Telegram), chips and a composer.
struct BriefChatView: View {
    @Bindable var assistant: AssistantModel
    var close: (() -> Void)? = nil
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @FocusState private var composerFocused: Bool
    @State private var dropTargeted = false
    @State private var selectedDay: Date?
    @State private var replying: ChainHandoff?
    @State private var project: String?

    private var day: Date { Calendar.current.startOfDay(for: selectedDay ?? .now) }
    private var days: [Date] {
        Array(Set((assistant.snapshot?.messages ?? []).filter { $0.conversationId == assistant.snapshot?.conversationId }
            .compactMap { AssistantModel.date($0.createdAt) }.map { Calendar.current.startOfDay(for: $0) } + [Calendar.current.startOfDay(for: .now)])).sorted(by: >)
    }
    private var shownMessages: [AssistantMessage] {
        WorkspaceAssistantState.messages(assistant.snapshot?.messages ?? [], conversation: assistant.snapshot?.conversationId, day: day)
    }
    private var shownFeed: [NotifyFeedEntry] {
        WorkspaceAssistantState.notifications(assistant.feed, sessions: model.sessions + model.externalSessions, project: project, day: day)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if let error = assistant.error {
                            Text(error).font(.system(size: 12)).foregroundStyle(.red)
                        }
                        HStack {
                            Text("Daily brief").font(.system(size: 17, weight: .semibold))
                            Spacer()
                            Picker("Brief", selection: $selectedDay) {
                                Text("Today").tag(Date?.none)
                                ForEach(days.filter { !Calendar.current.isDateInToday($0) }, id: \.self) { date in
                                    Text(date.formatted(date: .abbreviated, time: .omitted)).tag(Optional(date))
                                }
                            }.fixedSize()
                        }
                        if Calendar.current.isDateInToday(day) {
                            AssistantInboxView(assistant: assistant)
                            BriefTaskList(assistant: assistant, draft: draftInAgentChat)
                        }
                        Picker("Notifications", selection: $project) {
                            Text("All projects").tag(String?.none)
                            ForEach(Array(Set(model.sessions.filter { !model.isOracleSession($0.id) }.map(\.cwd))).sorted(), id: \.self) { path in
                                Text(MapProjects.name(path)).tag(Optional(path))
                            }
                        }.pickerStyle(.menu)
                        Text("Daily brief covers all projects; notification scope: \(project.map(MapProjects.name) ?? "All projects")")
                            .font(.caption).foregroundStyle(WorkspaceTheme.secondary)
                        if assistant.snapshot != nil && !shownMessages.contains(where: \.isBrief) {
                            Text("No written brief for this day.").font(.system(size: 13)).foregroundStyle(.secondary)
                        }
                        ForEach(timeline) { row in
                            switch row {
                            case let .message(m): message(for: m)
                            case let .notice(entry): feedRow(entry)
                            }
                        }
                        if assistant.busy && !assistant.refreshing {
                            ProgressView().controlSize(.small)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .frame(maxWidth: AssistantChatView.columnWidth, alignment: .leading)
                    .padding(20)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: timeline.count) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            }
            VStack(alignment: .leading, spacing: 8) {
                chips
                composer
            }
            .frame(maxWidth: AssistantChatView.columnWidth)
            .padding(.horizontal, 20).padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        }
        .background(WorkspaceTheme.field)
        .sheet(item: $replying) { WorkspaceReplyModal(question: $0, openSession: model.revealSession) }
        // Today's runner has no tools to read a file, so a drop goes to the Assistant chat's composer.
        .dropDestination(for: URL.self) { urls, _ in
            let files = AssistantChatView.adding(urls, to: [])
            guard !files.isEmpty else { return false }
            oracle.handedFiles = AssistantChatView.adding(files, to: oracle.handedFiles)
            openAgentChat()
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                AssistantChatView.dropOverlay("Drop to attach in agent chat (\(oracle.oracleProvider.rawValue.capitalized)) — nothing is sent")
            }
        }
        .task { if assistant.snapshot == nil { await assistant.load() } }
        .task {
            // Polled while open: the router is the record, so a missed poll only delays a row.
            while !Task.isCancelled {
                await assistant.loadFeed()
                await Nap.duration(.seconds(3))
            }
        }
        .onAppear { composerFocused = true }
        .onExitCommand { if let close { close() } else { model.showingBrief = false } }
        .assistantItemSheet(assistant)
    }

    private func openAgentChat() {
        model.showingBrief = false
        if let id = oracle.oracleSessionId { oracle.openAssistantChat(id) } else { oracle.startAgent() }
    }

    /// "Draft a prompt for this task in agent chat": the prompt lands in the agent chat's
    /// composer after any unsent text, with no attachments, and waits for Send.
    private func draftInAgentChat(_ item: AssistantItem) {
        oracle.handedDraft = BriefTaskList.agentPrompt(item)
        openAgentChat()
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "sun.max").foregroundStyle(.orange)
            Text("Assistant").font(.system(size: 14, weight: .semibold))
            Spacer()
            Text(summary).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            if !shownFeed.isEmpty {
                Button("Mark notifications read") { let ids = shownFeed.map(\.id); Task { await assistant.clearFeed(ids) } }
                    .controlSize(.small).help("Clear notifications in this day and project; none of them will go to Telegram").clickCursor()
            }
            Button { model.showingBrief = false } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless).help("Close").clickCursor()
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private var summary: String {
        guard let next = assistant.nextDue else { return "" }
        return "next: \(TodayText.card(next.item).title) \(next.at.formatted(date: .omitted, time: .shortened))"
    }

    // MARK: Brief, messages and the feed

    private enum Row: Identifiable {
        case message(AssistantMessage)
        case notice(NotifyFeedEntry)
        var id: String {
            switch self {
            case let .message(m): "m:\(m.id)"
            case let .notice(e): "n:\(e.id)"
            }
        }
    }

    /// Today's messages and the feed, in time order.
    private var timeline: [Row] {
        let dated = shownMessages.map { (AssistantModel.date($0.createdAt) ?? .distantPast, Row.message($0)) }
            + shownFeed.map { (Date(timeIntervalSince1970: $0.at / 1000), Row.notice($0)) }
        // Stable for equal times: messages keep their order.
        return dated.enumerated().sorted { ($0.element.0, $0.offset) < ($1.element.0, $1.offset) }.map(\.element.1)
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

    @ViewBuilder private func message(for m: AssistantMessage) -> some View {
        if m.role == "user" {
            HStack {
                Spacer(minLength: 60)
                Text(m.text).font(.system(size: 13)).textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 14))
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                stamp(m.isBrief ? "Brief" : "Today", AssistantModel.date(m.createdAt))
                Markdown(m.text).markdownTheme(.assistantChat).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func stamp(_ who: String, _ at: Date?) -> some View {
        Text(at.map { "\(who) · \($0.formatted(date: .omitted, time: .shortened))" } ?? who)
            .font(.system(size: 11)).foregroundStyle(.secondary)
    }

    // MARK: Chips and composer

    private var chips: some View {
        HStack(spacing: 6) {
            chip("What's next?") { await assistant.say("What's next?") }
            if let next = assistant.nextDue {
                let title = TodayText.card(next.item).title
                chip("Prep me for \(next.at.formatted(date: .omitted, time: .shortened))") {
                    await assistant.say("Prep me for \(title)")
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func chip(_ label: String, _ action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            Text(label).font(.system(size: 11))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .overlay(Capsule().strokeBorder(Color.appDivider))
        }
        .buttonStyle(.plain).disabled(assistant.busy).clickCursor()
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("Ask about your day…", text: $assistant.draft, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 13)).lineLimit(1...6)
                .focused($composerFocused)
                .multilineSubmit { Task { await assistant.send() } }
                .disabled(assistant.snapshot == nil)
            Button("Send") { Task { await assistant.send() } }
                .buttonStyle(WorkspaceButtonStyle(role: .primary))
                .disabled(assistant.snapshot == nil || assistant.busy || assistant.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("Send (⌘Return)")
        }
        .padding(10)
        .background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(composerFocused ? WorkspaceTheme.accent.opacity(0.6) : WorkspaceTheme.border))
    }
}

private extension AssistantMessage {
    /// The scheduler's written brief (assistant-scheduler.ts postBriefMessage).
    var isBrief: Bool { role == "assistant" && id.hasPrefix("brief:") }
}
