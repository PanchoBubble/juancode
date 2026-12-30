import SwiftUI
import JuancodeClient
import JuancodeCore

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
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(sidebar ? "Chats" : "Conversations").font(.system(size: sidebar ? 14 : 19, weight: .semibold))
                Spacer()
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
                    ForEach(matches(oracle.orderedChats), id: \.id) { row($0, closed: false) }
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

    private func row(_ chat: SessionMeta, closed: Bool) -> some View {
        let current = chat.id == oracle.conversation.sessionId
        let (dot, state): (Color, String) = if !model.isLive(chat.id) {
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
                        Text(detail).font(.system(size: 13)).foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).clickCursor()
                .help(chat.title)
                .accessibilityAddTraits(current ? .isSelected : [])
                if !sidebar, !closed, current || hovered == chat.id {
                    Button("Rename") { rename(chat) }
                    Button("Close") { oracle.closeAssistantChat(chat.id) }
                        .help("Stops it and keeps its history")
                }
                Menu {
                    Button("Rename") { rename(chat) }
                    if !closed {
                        Button(pinned ? "Unpin" : "Pin") { model.togglePinned(chat.id) }
                        Button("Close") { oracle.closeAssistantChat(chat.id) }
                    }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Conversation actions")
            }
        }
        .buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(WorkspaceTheme.focus)
        .padding(.horizontal, sidebar ? 6 : 12).padding(.vertical, 9)
        .background(current ? WorkspaceTheme.accent.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .onHover { hovered = $0 ? chat.id : (hovered == chat.id ? nil : hovered) }
    }

    private func rename(_ chat: SessionMeta) {
        name = chat.title
        renaming = chat.id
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
