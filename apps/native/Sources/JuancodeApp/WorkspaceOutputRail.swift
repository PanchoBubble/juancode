import MarkdownUI
import SwiftUI
import JuancodeCore
import JuancodeWire

struct WorkspaceNeedsYou {
    let questions: [QuestionItem]
    let sessions: [MapSession]
    var count: Int { questions.count + sessions.count }

    @MainActor init(_ model: AppModel, project: String?, replies: WorkspaceReplyStore = .shared) {
        let map = MapProjects.showing(model.agentMap, groups: model.mapStore.groups, project: project)
        let pending = model.assistantQuestions.filter { q in
            guard q.target == .human else { return false }
            guard let project else { return true }
            guard let source = model.sessions.first(where: { $0.id == q.source.sessionId }) else { return false }
            return model.repoRoot(forSession: source) == project || source.cwd == project
        }
        self.init(pending: pending, requests: MapAttention.requests(map), prose: model.proseQuestions, replies: replies)
    }

    @MainActor init(pending: [ChainHandoff], requests: [MapSession], prose: [String: AppModel.ProseQuestion],
                    replies: WorkspaceReplyStore) {
        var items = pending.map(QuestionItem.init)
        let asking = Set(pending.compactMap { $0.source.sessionId })
        var terminals: [MapSession] = []
        for session in requests {
            let ids = [session.id] + session.predecessors
            guard asking.isDisjoint(with: ids) else { continue }
            if session.status.terminal {
                terminals.append(session)
            } else {
                for id in ids {
                    if let question = prose[id] { items.append(QuestionItem(sessionId: id, question)) }
                }
            }
        }
        questions = items.filter { replies.receipts[$0.replyID]?.state != "recorded" }
        sessions = terminals
    }
}

/// The approved output inbox and decision rail. Inputs are durable daemon snapshots;
/// no terminal scraping or completion generation happens in this presentation.
struct WorkspaceOutputRail: View {
    var openSession: (String) -> Void
    @Environment(AppModel.self) private var model
    @State private var reads = OutputInboxStore.shared
    @State private var replies = WorkspaceReplyStore.shared
    init(openSession: @escaping (String) -> Void,
         readStore: OutputInboxStore = .shared, replyStore: WorkspaceReplyStore = .shared) {
        self.openSession = openSession
        _reads = State(initialValue: readStore)
        _replies = State(initialValue: replyStore)
    }

    @AppStorage("workspace.outputs.read") private var read = false
    @AppStorage("workspace.outputs.page") private var page = 0
    /// Nil shows every project.
    @AppStorage("workspace.outputs.project") private var project: String?
    @Environment(OracleModel.self) private var oracle
    @State private var showingNotes = false
    @State private var showingTasks = false
    @State private var outputActions: String?
    @State private var ticketDetail: WorkspaceTicketKey?

    var body: some View {
        let results = OutputInbox.scoped(model.savedResults, project: project)
        let pending = Set(reads.transaction?.versions ?? [])
        let rows = results.filter { item in
            let unseen = item.isUnreadResult && !pending.contains(OutputReadTransaction.Version(item))
            return unseen != read
        }
        let currentPage = min(max(0, page), max(0, (rows.count - 1) / 3))
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Output inbox").font(WorkspaceTheme.Typography.heading).padding(.top, 8)
                InboxQuestions(project: model.showingAgentMap ? model.agentMapProject : project,
                               replies: replies, openSession: openSession)
                Divider().padding(.vertical, 9)
                HStack(spacing: 12) {
                    let unseen = read ? results.count - rows.count : rows.count
                    readTab(unseen > 0 ? "Unseen \(unseen)" : "Unseen", read: false)
                    readTab("Read", read: true)
                }
                if !rows.isEmpty {
                    HStack(spacing: 4) {
                        let start = currentPage * 3
                        Text("\(start + 1)–\(min(start + 3, rows.count)) of \(rows.count)")
                            .font(WorkspaceTheme.Typography.label).foregroundStyle(WorkspaceTheme.secondary)
                        Button { page = max(0, currentPage - 1) } label: { Image(systemName: "chevron.left") }
                            .disabled(currentPage == 0).help("Previous outputs")
                        Button { page = currentPage + 1 } label: { Image(systemName: "chevron.right") }
                            .disabled(start + 3 >= rows.count).help("Next outputs")
                        Spacer(minLength: 0)
                        if !read {
                            Button("Mark all as read") { reads.stage(rows) }
                                .disabled(reads.committing)
                        }
                    }.buttonStyle(.plain).font(WorkspaceTheme.Typography.label).foregroundStyle(WorkspaceTheme.secondary)
                    ForEach(OutputInbox.page(rows, index: page)) { outputRow($0) }
                } else if read {
                    Text("No read outputs").foregroundStyle(WorkspaceTheme.secondary)
                }
                if let transaction = reads.transaction {
                    HStack {
                        Text("\(transaction.versions.count) outputs marked as read")
                        Spacer(minLength: 0)
                        Button("Undo") { reads.undo() }.disabled(reads.committing)
                    }.font(WorkspaceTheme.Typography.label).padding(8).background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 6))
                }
                if let error = reads.error { Text(error).foregroundStyle(WorkspaceTheme.error) }
            }.padding(16)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 8) {
                MapProjectMenu(selection: $project).help("Filter outputs and notes by project")
                Spacer(minLength: 0)
                WorkspaceIconButton(label: "Notes", systemImage: "note.text", isSelected: showingNotes) {
                    showingNotes.toggle()
                }
                .popover(isPresented: $showingNotes) {
                    WorkspaceNotesSection(project: project).padding(16).frame(width: 340)
                        .background(WorkspaceTheme.panel)
                }
                let count = oracle.assistant.tasks.count
                WorkspaceIconButton(label: "My tasks", systemImage: "checklist", isSelected: showingTasks) {
                    showingTasks.toggle()
                }
                .accessibilityValue(Text("\(count)"))
                .overlay(alignment: .topTrailing) {
                    if count > 0 {
                        Text("\(count)").font(.system(size: 10, weight: .bold))
                            .foregroundStyle(WorkspaceTheme.canvas).padding(.horizontal, 4).frame(minHeight: 14)
                            .background(WorkspaceTheme.secondary, in: Capsule())
                            .offset(x: 5, y: -5).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .popover(isPresented: $showingTasks) {
                    ViewThatFits(in: .vertical) {
                        MyTasksPanel().fixedSize(horizontal: false, vertical: true)
                        ScrollView { MyTasksPanel() }
                    }
                    .padding(16).frame(width: 340).frame(maxHeight: 360)
                    .background(WorkspaceTheme.panel)
                }
            }.padding(16).background(WorkspaceTheme.panel)
        }
        .onChange(of: model.notesModal) { _, modal in if modal != nil { showingNotes = false } }
        .font(WorkspaceTheme.Typography.body).foregroundStyle(WorkspaceTheme.text)
        .background(WorkspaceTheme.panel)
        .task(id: reads.transaction?.id) {
            reads.scheduleCommit(items: { model.savedResults }, acknowledge: { try await model.markResultRead(id: $0) })
        }
        .onChange(of: project) { _, _ in page = 0 }
        .sheet(isPresented: Binding(get: { ticketDetail != nil }, set: { if !$0 { ticketDetail = nil } })) {
            if let ticketDetail { WorkspaceTicketDetail(key: ticketDetail) }
        }
    }

    private func readTab(_ title: String, read value: Bool) -> some View {
        let on = read == value
        return Button { read = value; page = 0 } label: {
            Text(title).font(WorkspaceTheme.Typography.label.weight(on ? .medium : .regular))
                .foregroundStyle(on ? WorkspaceTheme.text : WorkspaceTheme.secondary)
                .frame(minHeight: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickCursor().accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private func outputRow(_ item: AttentionItem) -> some View {
        if let result = item.result {
            let session = result.session
            let ticket = result.ticket ?? result.epic
            WorkspaceButton(action: { outputActions = item.id }) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 6) {
                        if !read {
                            Circle().fill(WorkspaceTheme.text).frame(width: 8, height: 8).padding(.top, 5)
                                .accessibilityLabel("Unseen")
                        }
                        let prefix = Text(ticket.map { $0 + "  " } ?? "").foregroundColor(WorkspaceTheme.secondary)
                        Text("\(prefix)\(session.title)").font(.system(size: 14, weight: .semibold))
                            .multilineTextAlignment(.leading).lineLimit(2, reservesSpace: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text(OutputInbox.orPlaceholder(OutputInbox.preview(result.output)))
                        .font(WorkspaceTheme.Typography.field).lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(WorkspaceTheme.secondary).padding(.vertical, 6)
                    Text(shortAge(Int(item.createdAt))).font(WorkspaceTheme.Typography.label)
                        .foregroundStyle(WorkspaceTheme.secondary).frame(maxWidth: .infinity, alignment: .trailing)
                }.padding(.vertical, 12)
            }
            .clickCursor()
            .help("Show full output and actions")
            .accessibilityHint("Show full output and actions")
            .popover(isPresented: Binding(get: { outputActions == item.id }, set: { if !$0 { outputActions = nil } }),
                     arrowEdge: .leading) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(session.title).font(.headline).padding(.horizontal, 8)
                    ScrollView {
                        Group {
                            if result.messages.isEmpty {
                                Text(OutputInbox.orPlaceholder(OutputInbox.stripANSI(result.output)))
                                    .font(.system(size: 12, design: .monospaced))
                            } else {
                                Markdown(result.output.isEmpty ? "No output saved." : result.output)
                                    .markdownTheme(.assistantChat)
                            }
                        }
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                    }.frame(height: 280)
                    Divider()
                    HStack {
                        if !read {
                            outputAction("Mark as read", icon: "checkmark") { reads.stage([item]) }
                                .disabled(reads.committing)
                        }
                        outputAction("Terminal", icon: "terminal") { openSession(session.id) }
                            .disabled(!model.canOpenMapTerminal(session.id))
                        outputAction("Ticket", icon: "ticket") {
                            if let ticket { ticketDetail = WorkspaceTicketKey(project: session.cwd, ticket: ticket) }
                        }.disabled(ticket == nil)
                        outputAction("Expand", icon: "doc.text") { model.openSavedOutput(id: item.id) }
                    }
                }.padding(12).frame(width: 540).background(WorkspaceTheme.panel)
            }
        }
    }

    private func outputAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        WorkspaceButton(role: .quiet, action: {
            outputActions = nil
            action()
        }) {
            Label(title, systemImage: icon).fixedSize()
        }
    }
}
