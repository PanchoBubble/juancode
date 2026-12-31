import SwiftUI
import JuancodeClient
import JuancodeCore
import JuancodeDesktop
import JuancodeServices

// The conversation switcher and the new conversation's picker (designs/assistant-window.fig),
// shared by the docked panel and the floating window.

/// Open and closed conversations: switch, start, rename, close and search them.
struct AssistantConversationList: View {
    let assistant: AssistantModel
    var sidebar = false
    /// A conversation was chosen or started.
    let done: () -> Void
    let onBrief: () -> Void
    @Environment(OracleModel.self) private var oracle
    @Environment(AppModel.self) private var model
    @Environment(\.showJuancode) private var showJuancode
    @State private var confirmingDelete: SessionMeta?
    @State private var showingActivity = false
    @State private var dropTarget: String?
    @State private var query = ""
    @State private var showingClosed = false
    @State private var hovered: String?
    @State private var renaming: String?
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = { (chats: [SessionMeta]) in
            search.isEmpty ? chats : chats.filter { $0.title.localizedCaseInsensitiveContains(search) }
        }
        let chats = oracle.orderedChats
        let lineage = AssistantLineage(sessions: model.sessions, chats: Set(chats.map(\.id)))
        let work = lineage.origin.isEmpty ? [:] : AssistantWorkRollup.byChat(map: model.mapStore.map, groups: model.mapStore.groups)
        // Open questions from dispatched sessions, counted against the chat they came from.
        var asks: [String: Int] = [:]
        for q in model.assistantQuestions {
            if let asker = q.source.sessionId, let chat = lineage.origin[asker] { asks[chat, default: 0] += 1 }
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: sidebar ? 4 : 8) {
                Text(sidebar ? "Chats" : "Conversations").font(.system(size: sidebar ? 14 : 19, weight: .semibold))
                Spacer()
                Button { showingActivity.toggle() } label: { Image(systemName: "list.bullet.rectangle") }
                    .buttonStyle(.plain)
                    .help("Activity: the Assistant's recent tool calls")
                    .accessibilityLabel("Activity")
                    .clickCursor()
                    .popover(isPresented: $showingActivity, arrowEdge: .bottom) {
                        AssistantActivityView(assistant: oracle.assistant)
                            .fixesPopoverFirstClick()
                    }
                Button { oracle.startNewConversation(); done() } label: { Label("New", systemImage: "plus") }
                    .buttonStyle(AssistantPrimaryButtonStyle()).fixedSize().clickCursor()
            }
            TextField(sidebar ? "Search chats" : "Search open and closed conversations", text: $query)
                .textFieldStyle(.plain).font(.system(size: 14))
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(WorkspaceTheme.field, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(WorkspaceTheme.border))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if search.isEmpty && !sidebar {
                        briefRow
                        divider
                    }
                    ForEach(matches(chats), id: \.id) { chat in
                        row(chat, closed: false, asks: asks[chat.id] ?? 0,
                            kids: lineage.descendants(of: chat.id), work: work[chat.id])
                            .overlay(alignment: .top) {
                                if dropTarget == chat.id { Color.accentColor.frame(height: 2) }
                            }
                            .draggable(chat.id) { Text(chat.title.isEmpty ? "New chat" : chat.title) }
                            .dropDestination(for: String.self) { items, _ in
                                dropTarget = nil
                                guard let id = items.first, chats.contains(where: { $0.id == id }) else { return false }
                                oracle.moveChat(id, onto: chat.id)
                                return true
                            } isTargeted: { hovering in
                                dropTarget = hovering ? chat.id : (dropTarget == chat.id ? nil : dropTarget)
                            }
                    }
                    let closed = matches(oracle.closedChats)
                    if search.isEmpty {
                        divider
                        HStack {
                            Button { showingClosed.toggle() } label: {
                                Label(sidebar ? "Closed" : "Closed conversations", systemImage: showingClosed ? "chevron.down" : "chevron.right")
                            }.buttonStyle(.plain).clickCursor()
                            Spacer()
                            if !sidebar { Text("History is preserved") }
                        }
                        .font(.system(size: 13)).foregroundStyle(WorkspaceTheme.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 6)
                    }
                    if showingClosed || !search.isEmpty { ForEach(closed, id: \.id) { row($0, closed: true) } }
                }
            }
        }
        .padding(sidebar ? 8 : 20)
        .frame(maxWidth: AssistantChatView.columnWidth, maxHeight: .infinity, alignment: .top)
        .frame(maxWidth: .infinity)
        .alert("Delete \"\(confirmingDelete.map { $0.title.isEmpty ? "New chat" : $0.title } ?? "chat")\"?", isPresented: Binding(
            get: { confirmingDelete != nil },
            set: { if !$0 { confirmingDelete = nil } }
        ), presenting: confirmingDelete) { meta in
            Button("Cancel", role: .cancel) { confirmingDelete = nil }
            Button("Delete chat", role: .destructive) {
                oracle.deleteOracle(meta.id)
                confirmingDelete = nil
            }
        } message: { meta in
            Text(model.isLive(meta.id)
                 ? "This will terminate the running agent and discard the conversation and its scrollback for good."
                 : "This will discard the conversation and its scrollback for good.")
        }
    }

    private var divider: some View {
        Rectangle().fill(WorkspaceTheme.border.opacity(0.6)).frame(height: 1).padding(.vertical, 6)
    }

    private var briefRow: some View {
        let today = WorkspaceAssistantState.messages(assistant.snapshot?.messages ?? [],
                                                     conversation: assistant.snapshot?.conversationId,
                                                     day: Calendar.current.startOfDay(for: .now))
        let at = AssistantModel.date(today.last { $0.id.hasPrefix("brief:") }?.createdAt)
        return Button(action: onBrief) {
            HStack(spacing: 8) {
                Text("Daily brief").font(.system(size: 14, weight: .semibold)).foregroundStyle(WorkspaceTheme.focus)
                Spacer()
                if let at { Text("Today   \(at.formatted(date: .omitted, time: .shortened))") }
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 13)).foregroundStyle(WorkspaceTheme.secondary)
            .padding(.horizontal, 8).padding(.vertical, 6).contentShape(Rectangle())
        }.buttonStyle(.plain).clickCursor()
    }

    private func row(_ chat: SessionMeta, closed: Bool, asks: Int = 0,
                     kids: [String] = [], work: AssistantWorkRollup? = nil) -> some View {
        let chain = model.chain(forSession: chat.id) ?? kids.lazy.compactMap { model.chain(forSession: $0) }.first
        let live = model.isLive(chat.id)
        let compaction = oracle.compaction[chat.id]?.state
        let context = AssistantRowContextSlot.resolve(live: live, compaction: compaction, usagePercent: chat.usage?.contextPercent)
        let current = chat.id == oracle.conversation.sessionId
        let (dot, state): (Color, String) = if !live {
            (WorkspaceTheme.border, closed ? "closed" : "asleep")
        } else {
            switch model.activity(chat.id) {
            case .busy: (WorkspaceTheme.inProgress, "working")
            case .waitingInput: (WorkspaceTheme.attention, "needs you")
            default: (WorkspaceTheme.ready, "ready")
            }
        }
        let pinned = model.pinnedSessions.contains(chat.id)
        let detail = [assistantProviderName(chat.provider), oracle.chatProjects[chat.id].map { MapProjects.name($0) },
                      closed ? "Closed" : nil].compactMap { $0 }.joined(separator: "  ·  ")
        return HStack(spacing: sidebar ? 5 : 10) {
            Circle().fill(dot).frame(width: 8, height: 8).accessibilityLabel(state)
            if renaming == chat.id {
                TextField("Name", text: $name)
                    .textFieldStyle(.roundedBorder).focused($nameFocused)
                    .onSubmit { model.rename(chat.id, to: name); renaming = nil }
                    .onExitCommand { renaming = nil }
                    .onAppear { nameFocused = true }
            } else {
                Button { oracle.showConversation(chat.id); done() } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            if pinned { Image(systemName: "pin.fill").font(.system(size: 9)) }
                            Text(chat.title.isEmpty ? "New chat" : chat.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        }.foregroundStyle(WorkspaceTheme.text)
                        if let work { Text(work.subline).font(.caption).foregroundStyle(WorkspaceTheme.secondary).lineLimit(1) }
                        Text(detail).font(.system(size: 13)).foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).clickCursor()
                .help(chat.title + "\n" + Self.rowHelp(chat, live: live, activity: model.activity(chat.id),
                    failed: !live && (chat.exitCode ?? 0) != 0, unread: model.unreadSessions.contains(chat.id),
                    chain: chain, asks: asks, compaction: compaction))
                .accessibilityAddTraits(current ? .isSelected : [])
                if asks > 0 {
                    Text("\(asks)").foregroundStyle(WorkspaceTheme.attention)
                        .accessibilityLabel("\(asks) open questions")
                } else if context == .compacting {
                    Image(systemName: "arrow.down.right.and.arrow.up.left").accessibilityLabel("Compacting context")
                } else if case let .percent(pct) = context, pct >= 60 {
                    ContextRing(pct: pct, live: live)
                }
                if !sidebar, !closed, current || hovered == chat.id {
                    Button("Rename") { rename(chat) }
                    Button("Close") { oracle.closeAssistantChat(chat.id) }
                        .help("Stops it and keeps its history")
                }
                Menu {
                    actions(chat, closed: closed, chain: chain, hasWork: work != nil)
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Conversation actions")
            }
        }
        .buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(WorkspaceTheme.focus)
        .padding(.horizontal, sidebar ? 6 : 12).padding(.vertical, 9)
        .background(current ? WorkspaceTheme.accent.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contextMenu { actions(chat, closed: closed, chain: chain, hasWork: work != nil) }
        .onHover { hovered = $0 ? chat.id : (hovered == chat.id ? nil : hovered) }
    }

    @ViewBuilder
    private func actions(_ chat: SessionMeta, closed: Bool, chain: Chain?, hasWork: Bool) -> some View {
        if closed {
            Button("Rename") { rename(chat) }
        } else {
            if let chain {
                Button("Open chain") { showJuancode?(); model.openChain(slug: chain.slug) }
            }
            if hasWork {
                Button("Show dispatched work") {
                    showJuancode?()
                    oracle.openAssistantChat(chat.id)
                    model.agentMapFocusScope = .origin(chat.id)
                }
            }
            let entries = AssistantChatMenuEntry.entries(live: model.isLive(chat.id), pinned: model.pinnedSessions.contains(chat.id))
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                switch entry {
                case let .item(title, action, destructive):
                    Button(title, role: destructive ? .destructive : nil) { perform(action, on: chat) }
                case .separator:
                    Divider()
                }
            }
        }
    }

    private func perform(_ action: AssistantChatAction, on chat: SessionMeta) {
        switch action {
        case .rename:
            rename(chat)
        case .togglePin:
            model.togglePinned(chat.id)
        case .restart:
            oracle.restartAgent(chat.id)
        case .kill:
            model.killSession(chat.id)
        case .activity:
            showingActivity = true
        case .close:
            oracle.closeAssistantChat(chat.id)
        case .delete:
            confirmingDelete = chat
        }
    }

    private func rename(_ chat: SessionMeta) {
        name = chat.title
        renaming = chat.id
    }

    /// Status · last message age, then chain and open questions, then context (design pki4 E).
    static func rowHelp(_ chat: SessionMeta, live: Bool, activity: SessionActivity?, failed: Bool,
                        unread: Bool, chain: Chain?, asks: Int,
                        compaction: ChatCompaction.State? = nil) -> String {
        let effectiveCompaction = live ? compaction : nil
        let status = failed
            ? "Exited with code \(chat.exitCode ?? 0)"
            : effectiveCompaction == .running
            ? "Compacting context"
            : SessionStatusAppearance.help(live: live, activity: activity, unread: unread, unseenDone: false)
        let age = shortAge(chat.updatedAt)
        let when = age == "now" ? "just now" : age == "yest." ? "yesterday" : "\(age) ago"
        var lines = ["\(status) · last message \(when)"]
        var work: [String] = []
        if let chain { work.append("Chain \(chain.name)") }
        if asks > 0 { work.append("\(asks) open question\(asks == 1 ? "" : "s")") }
        if !work.isEmpty { lines.append(work.joined(separator: " · ")) }
        if effectiveCompaction == .done {
            lines.append("Context compacted")
        } else if let u = chat.usage, let pct = u.contextPercent {
            var ctx = "Context \(pct)%"
            if let t = u.contextTokens, let w = u.contextWindow {
                ctx += " · \(SessionUsageFormat.tokens(t)) of \(SessionUsageFormat.tokens(w))"
            }
            if let m = u.model { ctx += " · \(m)" }
            lines.append(ctx)
        }
        return lines.joined(separator: "\n")
    }
}

/// What a Assistant chat row shows in its context % slot (pki4 frame E).
enum AssistantRowContextSlot: Equatable {
    case compacting
    case percent(Int)
    case empty

    static func resolve(live: Bool, compaction: ChatCompaction.State?, usagePercent: Int?) -> Self {
        switch live ? compaction : nil {
        case .running: .compacting
        case .done: .empty
        case .queued, .failed, nil: usagePercent.map(Self.percent) ?? .empty
        }
    }
}

/// Actions offered for one Assistant chat row (right-click context menu and ⋯ menu).
enum AssistantChatAction: Equatable {
    case rename
    case togglePin
    case restart
    case kill
    case activity
    case close
    case delete
}

/// One row of an Assistant chat's menu. Pure so both the right-click menu and the
/// ⋯ menu render the exact same items and tests can verify them directly.
enum AssistantChatMenuEntry: Equatable {
    case item(title: String, action: AssistantChatAction, destructive: Bool = false)
    case separator

    static func entries(live: Bool, pinned: Bool) -> [AssistantChatMenuEntry] {
        var out: [AssistantChatMenuEntry] = [
            .item(title: "Rename…", action: .rename),
            .item(title: pinned ? "Unpin" : "Pin", action: .togglePin),
        ]
        if live {
            out.append(.item(title: "Restart Agent", action: .restart))
            out.append(.item(title: "Kill Agent", action: .kill, destructive: true))
        }
        out.append(.separator)
        out.append(.item(title: "Activity…", action: .activity))
        out.append(.separator)
        out.append(.item(title: "Close (keep history)", action: .close))
        out.append(.item(title: "Delete…", action: .delete, destructive: true))
        return out
    }
}

func assistantProviderName(_ provider: ProviderId) -> String {
    provider == .opencode ? "OpenCode" : provider.rawValue.capitalized
}

/// "Sonnet" for Claude's aliases and ids; other CLIs' ids read as they are.
private func assistantModelName(_ id: String, _ provider: ProviderId) -> String {
    guard provider == .claude else { return id }
    return id.hasPrefix("claude-") ? SessionUsageFormat.modelLabel(id) : id.capitalized
}

/// Under the composer's text: what a new conversation will start with, opening the picker,
/// or what the open one runs on.
struct AssistantSetupLine: View {
    @Binding var choosing: Bool
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        if let id = oracle.conversation.sessionId {
            if let chat = oracle.workspaceChats.first(where: { $0.id == id }) {
                let model = (chat.usage?.model ?? chat.pinnedModel).map { assistantModelName($0, chat.provider) }
                Text([assistantProviderName(chat.provider), model, oracle.chatProjects[id].map { MapProjects.name($0) }]
                    .compactMap { $0 }.joined(separator: "  ·  "))
                    .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
            }
        } else {
            let setup = oracle.setup
            Button { choosing.toggle() } label: {
                HStack(spacing: 5) {
                    Text([assistantProviderName(setup.provider) + (setup.model.map { " " + assistantModelName($0, setup.provider) } ?? ""),
                          setup.project.map { MapProjects.name($0) }].compactMap { $0 }.joined(separator: "  ·  "))
                        .lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.secondary).contentShape(Rectangle())
            }
            .buttonStyle(.plain).clickCursor()
            .help("Provider, model and project of this conversation")
        }
    }
}

/// Provider, model and default project, chosen before the first message.
struct AssistantSetupPicker: View {
    @Environment(OracleModel.self) private var oracle
    @Environment(AppModel.self) private var model
    @State private var warning: String?

    var body: some View {
        let setup = oracle.setup
        VStack(alignment: .leading, spacing: 12) {
            Picker("Provider", selection: Binding(
                get: { setup.provider },
                set: { oracle.setupChoice = ChatSetup(provider: $0, project: setup.project) })) {
                ForEach(OracleModel.chatProviders, id: \.self) { Text(assistantProviderName($0)).tag($0) }
            }
            AgentModelPicker(provider: setup.provider, selection: Binding(
                get: { setup.model },
                set: { oracle.setupChoice = ChatSetup(provider: setup.provider, model: $0, project: setup.project) }))
                .id(setup.provider)
            Picker("Project", selection: Binding(
                get: { setup.project },
                set: { oracle.setupChoice = ChatSetup(provider: setup.provider, model: setup.model, project: $0) })) {
                Text("None").tag(String?.none)
                ForEach(model.sessionProjects, id: \.self) { Text(MapProjects.name($0)).tag(Optional($0)) }
            }
            if let warning {
                Divider()
                AssistantGateWarning(reason: warning)
            }
        }
        .padding(16).frame(width: 340)
        .task(id: setup.provider) {
            warning = nil
            let next = await oracle.gateWarning(setup.provider, nil)
            if !Task.isCancelled { warning = next }
        }
    }
}

struct AssistantGateWarning: View {
    let reason: String
    var body: some View {
        Text("Sends are not asked first. \(reason)")
            .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.focus)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}
