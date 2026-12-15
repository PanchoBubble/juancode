import SwiftUI
import JuancodeCore
import JuancodeWire

struct WorkspaceNeedsYou {
    let questions: [ChainHandoff]
    let sessions: [MapSession]
    var count: Int { questions.count + sessions.count }

    @MainActor init(_ model: AppModel, project: String?) {
        let map = MapProjects.showing(model.agentMap, groups: model.mapStore.groups, project: project)
        questions = model.assistantQuestions.filter { q in
            guard q.target == .human else { return false }
            guard let project else { return true }
            guard let source = model.sessions.first(where: { $0.id == q.source.sessionId }) else { return false }
            return model.repoRoot(forSession: source) == project || source.cwd == project
        }
        let asking = Set(questions.compactMap { $0.source.sessionId })
        sessions = MapAttention.requests(map).filter { !asking.contains($0.id) }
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
    @State private var replying: ChainHandoff?
    @State private var ticketDetail: WorkspaceTicketKey?

    private var project: String? { allProjects ? nil : model.agentMapProject }
    private var results: [AttentionItem] { OutputInbox.results(model.savedResults, project: project) }
    private func isUnread(_ item: AttentionItem) -> Bool {
        item.isUnreadResult && reads.transaction?.contains(item) != true
    }
    private var rows: [AttentionItem] { results.filter { isUnread($0) != read } }
    private var currentPage: Int { min(max(0, page), max(0, (rows.count - 1) / 3)) }
    private var recentAnswers: [ChainHandoff] {
        Array(model.chainHandoffs.handoffs.filter { q in
            q.state == .closed && replies.receipts[q.id] != nil && q.target == .human
                && (project == nil || model.sessions.first { $0.id == q.source.sessionId }?.cwd == project)
        }.sorted { $0.updatedAt > $1.updatedAt }.prefix(2))
    }

    var body: some View {
        let needs = WorkspaceNeedsYou(model, project: project)
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Output inbox").font(.system(size: 13, weight: .semibold))
                HStack {
                    Button("Unseen \(results.filter { isUnread($0) }.count)") { read = false; page = 0 }
                        .buttonStyle(WorkspaceButtonStyle(role: read ? .secondary : .selected))
                    Button("Read") { read = true; page = 0 }
                        .buttonStyle(WorkspaceButtonStyle(role: read ? .selected : .secondary))
                }
                HStack(spacing: 4) {
                    let start = currentPage * 3
                    Text(rows.isEmpty ? "0 outputs" : "\(start + 1)–\(min(start + 3, rows.count)) of \(rows.count)")
                        .font(.system(size: 10)).foregroundStyle(WorkspaceTheme.secondary)
                    Button { page = max(0, currentPage - 1) } label: { Image(systemName: "chevron.left") }
                        .disabled(currentPage == 0).help("Previous outputs")
                    Button { page = currentPage + 1 } label: { Image(systemName: "chevron.right") }
                        .disabled(start + 3 >= rows.count).help("Next outputs")
                    Spacer(minLength: 0)
                    if !read {
                        Button("Mark all as read") { reads.stage(rows) }
                            .disabled(rows.isEmpty || reads.transaction != nil)
                    }
                }.buttonStyle(.plain).font(.system(size: 10))
                ForEach(OutputInbox.page(rows, index: page)) { outputRow($0) }
                if rows.isEmpty { Text(read ? "No read outputs" : "No unseen outputs").foregroundStyle(WorkspaceTheme.secondary) }
                if let transaction = reads.transaction {
                    HStack {
                        Text("\(transaction.versions.count) outputs marked as read")
                        Spacer(minLength: 0)
                        Button("Undo") { reads.undo() }.disabled(reads.committing)
                    }.font(.system(size: 10)).padding(8).background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 6))
                }
                if let error = reads.error { Text(error).foregroundStyle(WorkspaceTheme.error) }
                HStack {
                    Text("Needs you").font(.system(size: 13, weight: .semibold))
                    WorkspaceBadge(text: "\(needs.count)", accessibilityLabel: "\(needs.count) pending decisions", color: WorkspaceTheme.attention)
                }.padding(.top, 12)
                ForEach(needs.questions) { question in decisionRow(question) }
                ForEach(needs.sessions) { session in
                    Button { openSession(session.id) } label: {
                        HStack {
                            ProviderIcon(provider: session.provider)
                            Text(session.title).fontWeight(.semibold).lineLimit(2)
                            Spacer()
                            Image(systemName: "terminal")
                        }.padding(8).background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 6))
                    }.buttonStyle(.plain).help("Open terminal for \(session.title)")
                }
                ForEach(recentAnswers) { question in decisionRow(question) }
                if needs.count == 0 && recentAnswers.isEmpty { Text("No pending decisions").foregroundStyle(WorkspaceTheme.secondary) }
                Divider()
                Toggle("All projects", isOn: $allProjects).toggleStyle(.checkbox)
                    .disabled(model.agentMapProject == nil)
            }.padding(14)
        }
        .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.text)
        .background(WorkspaceTheme.panel)
        .task(id: reads.transaction?.id) {
            reads.scheduleCommit(items: { model.savedResults }, acknowledge: { try await model.markResultRead(id: $0) })
        }
        .task(id: Set(results.compactMap { $0.result?.session.cwd }).sorted()) {
            for cwd in Set(results.compactMap { $0.result?.session.cwd }) where FileManager.default.fileExists(atPath: cwd) {
                model.loadBeads(cwd)
            }
        }
        .onChange(of: project) { _, _ in page = 0 }
        .sheet(isPresented: Binding(get: { ticketDetail != nil }, set: { if !$0 { ticketDetail = nil } })) {
            if let ticketDetail { WorkspaceTicketDetail(key: ticketDetail) }
        }
        .sheet(item: $replying) { question in
            WorkspaceReplyModal(question: question, openSession: openSession)
        }
    }

    @ViewBuilder private func outputRow(_ item: AttentionItem) -> some View {
        if let result = item.result {
            let session = result.session
            let ticket = result.ticket ?? result.epic
            let active = outputActions == item.id
            WorkspaceButton(role: active ? .selected : .secondary, action: { outputActions = item.id }) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: isUnread(item) ? "checkmark.circle.fill" : "checkmark.circle")
                            .foregroundStyle(isUnread(item) ? WorkspaceTheme.accent : WorkspaceTheme.secondary)
                        let prefix = Text(ticket.map { $0 + "  " } ?? "").foregroundColor(WorkspaceTheme.accent)
                        Text("\(prefix)\(session.title)").font(.system(size: 12, weight: .semibold))
                            .multilineTextAlignment(.leading).lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        ProviderIcon(provider: session.provider, size: 14, tint: WorkspaceTheme.text)
                    }
                    HStack(alignment: .bottom, spacing: 8) {
                        Text(result.output).font(.system(size: 11)).lineLimit(2)
                            .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                        Text(shortAge(Int(item.createdAt))).font(.system(size: 10)).fixedSize()
                    }.foregroundStyle(WorkspaceTheme.secondary)
                }.padding(.vertical, 10)
            }
            .clickCursor()
            .accessibilityHint("Show output actions")
            .popover(isPresented: Binding(get: { outputActions == item.id }, set: { if !$0 { outputActions = nil } }),
                     arrowEdge: .leading) {
                VStack(spacing: 2) {
                    if isUnread(item) {
                        outputAction("Mark as read", icon: "checkmark") { reads.stage([item]) }
                            .disabled(reads.transaction != nil)
                    }
                    outputAction("Open terminal", icon: "terminal") { model.agentMap(.terminal(session.id)) }
                        .disabled(model.sessionOnAgentMap(session.id) == nil)
                    outputAction("See ticket", icon: "ticket") {
                        if let ticket { ticketDetail = WorkspaceTicketKey(project: session.cwd, ticket: ticket) }
                    }.disabled(ticket == nil)
                    Divider()
                    outputAction("Read output", icon: "doc.text") { model.openSavedOutput(id: item.id) }
                }.padding(6).frame(width: 184).background(WorkspaceTheme.panel)
            }
        }
    }

    private func outputAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        WorkspaceButton(role: .quiet, action: {
            outputActions = nil
            action()
        }) {
            Label(title, systemImage: icon).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func decisionRow(_ q: ChainHandoff) -> some View {
        let source = model.sessions.first { $0.id == q.source.sessionId }
        let receipt = replies.receipts[q.id]
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let source {
                    Button { openSession(source.id) } label: { ProviderIcon(provider: source.provider) }.buttonStyle(.plain)
                    Text(source.title).fontWeight(.semibold).lineLimit(1)
                }
                Spacer(minLength: 0)
                Text(shortAge(q.createdAt)).foregroundStyle(WorkspaceTheme.secondary)
            }
            Text(receipt?.state == "recorded" ? "Answer recorded" : QuestionItem(q).asks.joined(separator: "\n")).fontWeight(.semibold).lineLimit(3)
            if let receipt { Text(receipt.state == "recorded" ? receipt.answer : "Submission unconfirmed. Inspect the session before taking further action.").lineLimit(3) }
            HStack {
                if let ticket = q.beadsIssue, let source { ticketShortcut(ticket, project: source.cwd) }
                Spacer(minLength: 0)
                Button(receipt == nil ? "Reply" : "Review") { replying = q }.buttonStyle(WorkspaceButtonStyle(role: .primary))
                    .disabled(receipt == nil && q.delivery == .submitting)
            }
            if q.delivery == .submitting { Text("Submission uncertain; inspect the session.").foregroundStyle(WorkspaceTheme.attention) }
        }.padding(10).background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 8))
    }

    private func ticketShortcut(_ ticket: String, project: String) -> some View {
        let title = model.beads(project)?.issues.first { $0.id == ticket }?.title ?? "Open ticket"
        return Button {
            ticketDetail = WorkspaceTicketKey(project: project, ticket: ticket)
        } label: { Label(title, systemImage: "ticket").lineLimit(2).multilineTextAlignment(.leading) }
            .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.accent).help("\(ticket) · \(project)")
    }
}
