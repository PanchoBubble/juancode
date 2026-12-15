import SwiftUI
import JuancodeCore
import JuancodeWire

/// Both destinations reuse the durable output and decision presentation.
struct WorkspaceAssistantChrome<Content: View>: View {
    let openSession: (String) -> Void
    var showsInbox = true
    @ViewBuilder var content: () -> Content
    @State private var inbox = false

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if showsInbox && geometry.size.width < 850 {
                        Button("Output inbox · Needs you") { inbox = true }
                            .buttonStyle(WorkspaceButtonStyle()).padding(8)
                    }
                    content()
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                if showsInbox && geometry.size.width >= 850 {
                    Divider()
                    WorkspaceOutputRail(openSession: openSession).frame(width: 276)
                }
            }
        }
        .sheet(isPresented: $inbox) {
            VStack(spacing: 0) {
                Button("Close inbox") { inbox = false }.padding(8)
                WorkspaceOutputRail { id in inbox = false; openSession(id) }
            }.frame(width: 340, height: 650)
        }
        .foregroundStyle(WorkspaceTheme.text).background(WorkspaceTheme.field).tint(WorkspaceTheme.accent)
    }
}

struct WorkspaceAssistantDestination: View {
    var showsInbox = true
    var close: (() -> Void)? = nil
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    var body: some View {
        WorkspaceAssistantChrome(openSession: model.revealSession, showsInbox: showsInbox) {
            BriefChatView(assistant: oracle.assistant, close: close)
        }
    }
}

struct WorkspaceOracleView: View {
    let openSession: (String) -> Void
    var showsInbox = true
    var mapHooks: AssistantMapHooks? = nil
    var initialSessionId: String?
    var readTranscript: ((String) async -> [AssistantChatView.ChatMessage]?)?
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @AppStorage("workspace.oracle.historyCollapsed") private var historyCollapsed = true
    @AppStorage("workspace.oracle.historyWidth") private var historyWidth = 180.0
    @State private var tab = Tab.chat

    init(openSession: @escaping (String) -> Void, mapHooks: AssistantMapHooks? = nil, initialSessionId: String? = nil, tab: Tab = .chat,
         readTranscript: ((String) async -> [AssistantChatView.ChatMessage]?)? = nil, showsInbox: Bool = true) {
        self.openSession = openSession
        self.showsInbox = showsInbox
        self.mapHooks = mapHooks
        self.initialSessionId = initialSessionId
        self.readTranscript = readTranscript
        _tab = State(initialValue: tab)
    }
    @State private var query = ""
    @State private var replying: ChainHandoff?
    enum Tab: String, CaseIterable { case chat = "Chat", assigned = "Assigned work", past = "Past sessions" }

    private var work: [SessionMeta] {
        WorkspaceAssistantState.work(chat: oracle.oracleSessionId, sessions: model.sessions,
            chats: Set(oracle.workspaceChats.map(\.id)), project: model.agentMapProject)
    }
    private var questions: [ChainHandoff] {
        let ids = Set(work.map(\.id))
        return model.assistantQuestions.filter { $0.target == .human && $0.source.sessionId.map(ids.contains) == true }
    }

    var body: some View {
        WorkspaceAssistantChrome(openSession: openSession, showsInbox: showsInbox) {
            VStack(spacing: 0) {
                header
                Divider()
                HStack(spacing: 12) {
                    ForEach(Tab.allCases, id: \.self) { item in
                        Button(item.rawValue) { tab = item }
                            .buttonStyle(WorkspaceButtonStyle(role: tab == item ? .selected : .secondary))
                    }
                    Spacer(minLength: 0)
                }.padding(10)
                GeometryReader { geometry in
                    HStack(spacing: 0) {
                        if !historyCollapsed {
                            history.frame(width: min(historyWidth, geometry.size.width * 0.45))
                                .overlay(alignment: .trailing) {
                                    DragResizeHandle(axis: .vertical, value: $historyWidth,
                                        min: 130, max: max(130, min(320, geometry.size.width * 0.45)))
                                }
                            Divider()
                        }
                        Group {
                            switch tab {
                            case .chat:
                                if let id = oracle.oracleSessionId {
                                    if let readTranscript {
                                        AssistantChatView(sessionId: id, map: scopedHooks, readTranscript: readTranscript)
                                    } else {
                                        AssistantChatView(sessionId: id, map: scopedHooks)
                                    }
                                } else {
                                    ContentUnavailableView("No Oracle conversation", systemImage: "bubble.left",
                                        description: Text("Start a new chat or choose a saved conversation."))
                                }
                            case .assigned: workList(past: false)
                            case .past: workList(past: true)
                            }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .onChange(of: oracle.showTerminal) { _, terminal in
            if terminal, let id = oracle.oracleSessionId { openSession(id) }
        }
        .onChange(of: initialSessionId, initial: true) { _, id in
            if let id { oracle.browseWorkspaceChat(id) }
        }
        .onAppear {
            if oracle.oracleSessionId == nil, let first = oracle.orderedChats.first { oracle.browseWorkspaceChat(first.id) }
        }
        .sheet(item: $replying) { WorkspaceReplyModal(question: $0, openSession: openSession) }
    }

    private var scopedHooks: AssistantMapHooks? {
        guard let project = model.agentMapProject else { return mapHooks }
        return AssistantMapHooks(scopeNote: "\(AssistantChatView.mapScopePrefix) project \(project)]",
            sessions: work.map { ($0.id, $0.title) }, select: openSession)
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            headerContents
            VStack(alignment: .leading, spacing: 8) { headerIdentity; headerActions }
        }.padding(12)
    }

    private var headerContents: some View {
        HStack(spacing: 8) { headerIdentity; Spacer(minLength: 0); headerActions }
    }

    private var headerIdentity: some View {
        HStack(spacing: 8) {
            WorkspaceIconButton(label: historyCollapsed ? "Show conversation history" : "Hide conversation history",
                systemImage: "sidebar.left") { historyCollapsed.toggle() }
            Text("Oracle").font(.system(size: 17, weight: .semibold))
            Menu {
                ForEach(oracle.workspaceChats, id: \.id) { chat in
                    Button(chat.title.isEmpty ? "New chat" : chat.title) { oracle.browseWorkspaceChat(chat.id); tab = .chat }
                }
            } label: {
                Text(oracle.workspaceChats.first { $0.id == oracle.oracleSessionId }?.title ?? "Conversations").lineLimit(1)
            }.menuStyle(.borderlessButton)
        }
    }

    private var headerActions: some View {
        HStack(spacing: 8) {
            Menu("+ New chat") {
                ForEach(OracleModel.chatProviders, id: \.self) { provider in
                    Button(provider.rawValue.capitalized) { oracle.newAssistantChat(provider: provider, open: !model.showingAgentMap); tab = .chat }
                }
            }.fixedSize()
            Menu(model.agentMapProject.map(MapProjects.name) ?? "All projects") {
                Button("All projects") { model.agentMapProject = nil }
                ForEach(Array(Set(model.sessions.filter { !model.isOracleSession($0.id) }.map(\.cwd))).sorted(), id: \.self) { path in
                    Button(MapProjects.name(path)) { model.agentMapProject = path }
                }
            }.fixedSize()
            WorkspaceIconButton(label: "Close Oracle", systemImage: "xmark") {
                if model.showingAgentMap { model.agentMap(.assistant) } else { model.showingAgentMap = true }
            }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Conversations").font(.headline)
            TextField("Find a chat", text: $query).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(oracle.workspaceChats.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }, id: \.id) { chat in
                        Button { oracle.browseWorkspaceChat(chat.id); tab = .chat } label: {
                            HStack {
                                ProviderIcon(provider: chat.provider)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(chat.title.isEmpty ? "New chat" : chat.title).lineLimit(2)
                                    Text(model.isLive(chat.id) ? "Open" : "Saved conversation").font(.caption).foregroundStyle(WorkspaceTheme.secondary)
                                }
                                Spacer(minLength: 0)
                            }.padding(7).background(oracle.oracleSessionId == chat.id ? WorkspaceTheme.selection : .clear,
                                in: RoundedRectangle(cornerRadius: 5))
                        }.buttonStyle(.plain)
                    }
                }
            }
        }.padding(10).background(WorkspaceTheme.panel)
    }

    private func workList(past: Bool) -> some View {
        let sessions = work.filter { model.isLive($0.id) != past }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Text(model.agentMapProject ?? "All projects").font(.caption).foregroundStyle(WorkspaceTheme.secondary)
                if !past {
                    ForEach(questions) { q in
                        Button { replying = q } label: { Label(QuestionItem(q).asks.joined(separator: "\n"), systemImage: "bubble.left.and.exclamationmark.bubble.right") }
                            .buttonStyle(WorkspaceButtonStyle())
                    }
                }
                if sessions.isEmpty { Text(past ? "No past sessions from this chat." : "No active assignments from this chat.").foregroundStyle(WorkspaceTheme.secondary) }
                ForEach(sessions, id: \.id) { session in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack { ProviderIcon(provider: session.provider); Text(session.title).fontWeight(.semibold); Spacer(); Text(shortAge(session.updatedAt)).font(.caption) }
                        Text(session.cwd).font(.caption).foregroundStyle(WorkspaceTheme.secondary)
                        HStack {
                            Button("Open terminal") { openSession(session.id) }
                            if let ticket = model.chains.chains.flatMap(\.members).first(where: { $0.kind == .session && $0.ref == session.id })?.ticket {
                                Button("Open ticket") { model.openBeads(project: session.cwd); model.beadsBoard.ticket = ticket }
                            }
                            ForEach(model.savedResults.filter { $0.result?.session.id == session.id }) { output in
                                Button("Saved output") { model.openSavedOutput(id: output.id) }
                            }
                        }.buttonStyle(WorkspaceButtonStyle())
                    }.padding(12).background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 8))
                }
            }.padding(16)
        }
    }
}
