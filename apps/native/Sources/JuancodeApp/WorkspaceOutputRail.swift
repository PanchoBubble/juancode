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
        var items = pending.filter { replies.receipts[$0.id]?.state != "recorded" }.map(QuestionItem.init)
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
        questions = items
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
    @AppStorage("workspace.outputs.allProjects") private var allProjects = true
    @State private var outputActions: String?
    @State private var prompt: MapSession?
    @State private var replying: QuestionItem?
    @State private var ticketDetail: WorkspaceTicketKey?

    private var project: String? { allProjects ? nil : model.agentMapProject }

    var body: some View {
        let results = OutputInbox.scoped(model.savedResults, project: project)
        let pending = Set(reads.transaction?.versions ?? [])
        let rows = results.filter { item in
            let unseen = item.isUnreadResult && !pending.contains(OutputReadTransaction.Version(item))
            return unseen != read
        }
        let currentPage = min(max(0, page), max(0, (rows.count - 1) / 3))
        let needs = WorkspaceNeedsYou(model, project: model.showingAgentMap ? model.agentMapProject : project, replies: replies)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Output inbox").font(WorkspaceTheme.Typography.heading).padding(.top, 8)
                Text("Needs you   \(needs.count)").font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(needs.count > 0 ? WorkspaceTheme.accent : WorkspaceTheme.secondary)
                ForEach(needs.questions) { question in decisionRow(question) }
                ForEach(needs.sessions) { session in
                    HStack(spacing: 6) {
                        Button { prompt = session } label: {
                            HStack {
                                ProviderIcon(provider: session.provider)
                                Text(session.title).fontWeight(.semibold).lineLimit(2)
                                Spacer()
                                Image(systemName: "terminal")
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).help("Preview terminal prompt for \(session.title)")
                        Button("Ignore") { model.ignoreWaitingSession(session.id) }
                            .buttonStyle(WorkspaceButtonStyle(role: .secondary))
                            .help("Ignore this waiting prompt without sending input")
                    }.padding(8).background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 6))
                }
                if needs.count == 0 { Text("No pending decisions").foregroundStyle(WorkspaceTheme.secondary) }
                Divider().padding(.vertical, 9)
                HStack {
                    Button("Unseen \(read ? results.count - rows.count : rows.count)") { read = false; page = 0 }
                        .buttonStyle(WorkspaceButtonStyle(role: read ? .secondary : .primary))
                    Button("Read") { read = true; page = 0 }
                        .buttonStyle(WorkspaceButtonStyle(role: read ? .primary : .secondary))
                }
                HStack(spacing: 4) {
                    let start = currentPage * 3
                    Text(rows.isEmpty ? "0 outputs" : "\(start + 1)–\(min(start + 3, rows.count)) of \(rows.count)")
                        .font(WorkspaceTheme.Typography.label).foregroundStyle(WorkspaceTheme.secondary)
                    Button { page = max(0, currentPage - 1) } label: { Image(systemName: "chevron.left") }
                        .disabled(currentPage == 0).help("Previous outputs")
                    Button { page = currentPage + 1 } label: { Image(systemName: "chevron.right") }
                        .disabled(start + 3 >= rows.count).help("Next outputs")
                    Spacer(minLength: 0)
                    if !read {
                        Button("Mark all as read") { reads.stage(rows) }
                            .disabled(rows.isEmpty || reads.committing)
                    }
                }.buttonStyle(.plain).font(WorkspaceTheme.Typography.label).foregroundStyle(WorkspaceTheme.secondary)
                ForEach(OutputInbox.page(rows, index: page)) { outputRow($0) }
                if rows.isEmpty { Text(read ? "No read outputs" : "No unseen outputs").foregroundStyle(WorkspaceTheme.secondary) }
                if let transaction = reads.transaction {
                    HStack {
                        Text("\(transaction.versions.count) outputs marked as read")
                        Spacer(minLength: 0)
                        Button("Undo") { reads.undo() }.disabled(reads.committing)
                    }.font(WorkspaceTheme.Typography.label).padding(8).background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 6))
                }
                if let error = reads.error { Text(error).foregroundStyle(WorkspaceTheme.error) }
                WorkspaceNotesSection(project: project).padding(.top, 24)
            }.padding(16)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Menu {
                Toggle("Outputs from all projects", isOn: $allProjects)
            } label: {
                HStack {
                    Text(project.map(MapProjects.name) ?? "All projects").lineLimit(1)
                    Image(systemName: "chevron.right").font(.caption)
                }
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .disabled(model.agentMapProject == nil).help("Filter outputs and notes by project")
            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(WorkspaceTheme.panel)
        }
        .font(WorkspaceTheme.Typography.body).foregroundStyle(WorkspaceTheme.text)
        .background(WorkspaceTheme.panel)
        .task(id: reads.transaction?.id) {
            reads.scheduleCommit(items: { model.savedResults }, acknowledge: { try await model.markResultRead(id: $0) })
        }
        .onChange(of: project) { _, _ in page = 0 }
        .sheet(isPresented: Binding(get: { ticketDetail != nil }, set: { if !$0 { ticketDetail = nil } })) {
            if let ticketDetail { WorkspaceTicketDetail(key: ticketDetail) }
        }
        .sheet(item: $prompt) { session in
            TerminalPromptPreview(session: session, openSession: openSession)
        }
        .sheet(item: $replying) { question in
            switch question.source {
            case let .handoff(handoff):
                WorkspaceReplyModal(question: handoff, openSession: openSession, replyStore: replies)
            case .prose:
                ProseReplySheet(question: question, openSession: openSession)
            case .terminal:
                EmptyView() // never listed here
            }
        }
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

    private func decisionRow(_ q: QuestionItem) -> some View {
        let source = model.sessions.first { $0.id == q.sessionId }
        let receipt = replies.receipts[q.id].flatMap { $0.state == "refused" ? nil : $0 }
        let handoff: ChainHandoff? = if case let .handoff(h) = q.source { h } else { nil }
        return VStack(alignment: .leading, spacing: 12) {
            Button { replying = q } label: {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(source?.title ?? q.chainSlug ?? "Question").fontWeight(.semibold).lineLimit(2)
                        Spacer(minLength: 0)
                        Text(shortAge(q.askedAt)).font(WorkspaceTheme.Typography.body)
                            .foregroundStyle(WorkspaceTheme.secondary).fixedSize()
                    }
                    Text(q.asks.joined(separator: "\n")).lineLimit(3)
                        .frame(maxWidth: .infinity, minHeight: 54, alignment: .topLeading)
                }.multilineTextAlignment(.leading).contentShape(Rectangle())
            }.buttonStyle(.plain).clickCursor().help("Preview question and responses")
            if let ticket = handoff?.beadsIssue, let source { ticketShortcut(ticket, project: source.cwd) }
            if receipt != nil || handoff?.delivery == .submitting {
                Text("Submission unconfirmed. Inspect the session before taking further action.")
                    .foregroundStyle(WorkspaceTheme.attention)
            }
            AgentMapQuestionCard.Actions(open: q.sessionId.map { id in { openSession(id) } },
                                         ignore: { model.ignoreQuestion(q) }) {
                Button(receipt == nil && handoff?.delivery != .submitting ? "Reply…" : "Review") { replying = q }
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(WorkspaceTheme.canvas)
                    .frame(width: 84, height: 29)
                    .background(WorkspaceTheme.accent, in: RoundedRectangle(cornerRadius: 7))
                    .clickCursor()
            }.font(WorkspaceTheme.Typography.field)
        }
        .font(.system(size: 15)).padding(14)
        .background(WorkspaceTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(WorkspaceTheme.accent.opacity(0.3)))
    }

    private func ticketShortcut(_ ticket: String, project: String) -> some View {
        let title = model.beads(project)?.issues.first { $0.id == ticket }?.title ?? "Open ticket"
        return Button {
            ticketDetail = WorkspaceTicketKey(project: project, ticket: ticket)
        } label: { Label(title, systemImage: "ticket").lineLimit(2).multilineTextAlignment(.leading) }
            .task(id: project) { if FileManager.default.fileExists(atPath: project) { model.loadBeads(project) } }
            .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.accent).help("\(ticket) · \(project)")
    }
}

/// Key-driven pickers cannot safely accept a queued text answer.
private struct TerminalPromptPreview: View {
    let session: MapSession
    let openSession: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var screen: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(session.title).font(.headline)
            ScrollView([.vertical, .horizontal]) {
                if let screen {
                    Text(verbatim: screen).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                } else {
                    ProgressView()
                }
            }
            .defaultScrollAnchor(.bottomLeading)
            HStack {
                Text("This prompt needs keyboard input.").foregroundStyle(.secondary)
                Spacer()
                Button("Ignore") {
                    model.ignoreWaitingSession(session.id)
                    dismiss()
                }
                .help("Ignore this waiting prompt without sending input")
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Answer in terminal") {
                    dismiss()
                    openSession(session.id)
                }.buttonStyle(WorkspaceButtonStyle(role: .primary))
            }
        }
        .padding(18).frame(width: 680, height: min(520, (NSScreen.main?.visibleFrame.height ?? 760) - 120))
        .task {
            do { screen = try await model.core.promptScreen(sessionId: session.id) }
            catch { screen = "Preview unavailable. Open the terminal to see the prompt." }
        }
        .onChange(of: model.isWaitingForNeedsYou(session.id)) { _, waiting in
            if !waiting { dismiss() }
        }
    }
}
