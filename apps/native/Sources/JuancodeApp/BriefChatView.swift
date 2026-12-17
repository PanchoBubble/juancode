import SwiftUI
import MarkdownUI
import JuancodeCore

struct BriefChatView: View {
    @Bindable var assistant: AssistantModel
    var close: (() -> Void)? = nil
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @FocusState private var composerFocused: Bool
    @State private var dropTargeted = false
    @State private var showingSources = false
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
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if let error = assistant.error, assistant.sendError == nil, assistant.recoveryError == nil {
                            Text(error).font(.callout).foregroundStyle(.red)
                        }
                        if assistant.briefSection != .inbox { dayPicker }
                        switch assistant.briefSection {
                        case .brief:
                            conversation
                        case .inbox:
                            AssistantInboxView(assistant: assistant) { selectedDay = nil; assistant.briefSection = .brief }
                        case .activity:
                            activity
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .frame(maxWidth: AssistantChatView.columnWidth, alignment: .leading)
                    .padding(20)
                    .frame(maxWidth: .infinity)
                }
                .id(assistant.briefSection)
                .onChange(of: assistant.sendingText) { _, _ in
                    if assistant.briefSection == .brief { proxy.scrollTo("end", anchor: .bottom) }
                }
                .onChange(of: assistant.snapshot?.recovery) { _, recovery in
                    if assistant.briefSection == .brief, recovery != nil { proxy.scrollTo("end", anchor: .bottom) }
                }
                .onAppear {
                    if assistant.briefSection == .brief, assistant.snapshot?.recovery != nil { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
            if assistant.briefSection == .brief {
                VStack(alignment: .leading, spacing: 8) {
                    if assistant.snapshot?.recovery != nil, !Calendar.current.isDateInToday(day), assistant.sendingText == nil {
                        recoveryBanner
                    } else if let error = assistant.sendError, assistant.snapshot?.recovery == nil {
                        HStack(spacing: 8) {
                            Text(error).font(.callout).foregroundStyle(WorkspaceTheme.attention)
                            if let failed = assistant.failedMessage {
                                Button("Retry") { Task { await assistant.say(failed) } }.help(failed)
                            } else if !assistant.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Button("Retry") { send() }
                            }
                        }
                    }
                    chips
                    composer
                }
                .frame(maxWidth: AssistantChatView.columnWidth)
                .padding(.horizontal, 20).padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .onAppear { composerFocused = true }
            }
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
            Picker("Assistant", selection: $assistant.briefSection) {
                Text("Brief").tag(AssistantModel.BriefSection.brief)
                Text(assistant.unreadNotificationCount == 0 ? "Inbox" : "Inbox (\(assistant.unreadNotificationCount))").tag(AssistantModel.BriefSection.inbox)
                Text("Activity").tag(AssistantModel.BriefSection.activity)
            }.pickerStyle(.segmented).labelsHidden()
            Button { Task { await assistant.refresh() } } label: {
                if assistant.refreshing { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
            }
            .disabled(assistant.busy)
            .help("Refresh brief").accessibilityLabel("Refresh brief").clickCursor()
            Button { showingSources = true } label: { Image(systemName: "slider.horizontal.3") }
                .help("Manage sources").accessibilityLabel("Manage sources")
                .popover(isPresented: $showingSources) {
                    AssistantSourcesView(assistant: assistant).padding(16).frame(width: 420)
                }
            if close == nil {
                Button { model.showingBrief = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("Close").clickCursor()
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private var dayPicker: some View {
        HStack {
            Text(assistant.briefSection == .brief ? "Daily brief" : "Session activity").font(.headline)
            Spacer()
            Picker("Day", selection: $selectedDay) {
                Text("Today").tag(Date?.none)
                ForEach(days.filter { !Calendar.current.isDateInToday($0) }, id: \.self) { date in
                    Text(date.formatted(date: .abbreviated, time: .omitted)).tag(Optional(date))
                }
            }.labelsHidden().fixedSize()
        }
    }

    @ViewBuilder private var conversation: some View {
        if Calendar.current.isDateInToday(day) {
            BriefTaskList(assistant: assistant, draft: draftInAgentChat)
        }
        if assistant.snapshot != nil && !shownMessages.contains(where: \.isBrief) {
            Text("No written brief for this day.").font(.callout).foregroundStyle(.secondary)
        }
        ForEach(shownMessages) { message(for: $0) }
        if assistant.snapshot?.recovery != nil, Calendar.current.isDateInToday(day), assistant.sendingText == nil {
            recoveryBanner
        }
        if let text = assistant.sendingText, Calendar.current.isDateInToday(day) {
            if shownMessages.last?.role != "user" || shownMessages.last?.text != text {
                bubble(text)
            }
            HStack { ProgressView().controlSize(.small); Text("Waiting for a reply…").foregroundStyle(.secondary) }
        }
    }

    private var recoveryBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(WorkspaceTheme.attention)
                VStack(alignment: .leading, spacing: 3) {
                    Text("The last reply was interrupted.")
                        .font(.system(size: 13, weight: .medium))
                    Text(assistant.unansweredUserMessage != nil
                         ? "Your message is saved, but chat is paused until you retry or resume."
                         : "Chat is paused until you resume.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    if let error = assistant.recoveryError {
                        Text(error)
                            .font(.system(size: 12))
                            .foregroundStyle(WorkspaceTheme.error)
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                if assistant.unansweredUserMessage != nil {
                    Button {
                        selectedDay = nil
                        Task { await assistant.reconcile(retryLastMessage: true) }
                    } label: {
                        if assistant.reconciling {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Resuming…")
                            }
                        } else {
                            Text("Retry last message")
                        }
                    }
                    .buttonStyle(WorkspaceButtonStyle(role: .primary))
                    .disabled(assistant.reconciling || assistant.sendingText != nil)
                }
                Button(assistant.reconciling && assistant.unansweredUserMessage == nil ? "Resuming…" : "Resume chat") {
                    selectedDay = nil
                    Task { await assistant.reconcile() }
                }
                .buttonStyle(WorkspaceButtonStyle(role: assistant.unansweredUserMessage == nil ? .primary : .secondary))
                .disabled(assistant.reconciling || assistant.sendingText != nil)
            }
        }
        .padding(12)
        .background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WorkspaceTheme.attention.opacity(0.45)))
    }

    @ViewBuilder private var activity: some View {
        HStack {
            Picker("Project", selection: $project) {
                Text("All projects").tag(String?.none)
                ForEach(Array(Set(model.sessions.filter { !model.isOracleSession($0.id) }.map(\.cwd))).sorted(), id: \.self) { path in
                    Text(MapProjects.name(path)).tag(Optional(path))
                }
            }.pickerStyle(.menu)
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

    @ViewBuilder private func message(for m: AssistantMessage) -> some View {
        if m.role == "user" {
            bubble(m.text)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                stamp(m.isBrief ? "Brief" : "Today", AssistantModel.date(m.createdAt))
                Markdown(m.text).markdownTheme(.assistantChat).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func bubble(_ text: String) -> some View {
        HStack {
            Spacer(minLength: 60)
            Text(text).font(.system(size: 13)).textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 14))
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
        Button { selectedDay = nil; Task { await action() } } label: {
            Text(label).font(.system(size: 11))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .overlay(Capsule().strokeBorder(Color.appDivider))
        }
        .buttonStyle(.plain)
        .disabled(assistant.sendingText != nil || assistant.reconciling || assistant.snapshot == nil || assistant.snapshot?.recovery != nil)
        .clickCursor()
    }

    private func send() {
        guard assistant.sendingText == nil, !assistant.reconciling, assistant.snapshot?.recovery == nil,
              !assistant.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        selectedDay = nil
        composerFocused = true
        Task { await assistant.send() }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("Ask about your day…", text: $assistant.draft, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 13)).lineLimit(1...6)
                .focused($composerFocused)
                .multilineSubmit(send)
                .disabled(assistant.snapshot == nil)
            Button("Send  ↵", action: send)
                .keyboardShortcut(composerFocused ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .buttonStyle(WorkspaceButtonStyle(role: .primary))
                .disabled(assistant.snapshot == nil || assistant.sendingText != nil || assistant.reconciling
                          || assistant.snapshot?.recovery != nil
                          || assistant.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help(assistant.snapshot?.recovery != nil
                      ? "Resume chat above before sending"
                      : "Return sends · Shift-Return adds a line")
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
