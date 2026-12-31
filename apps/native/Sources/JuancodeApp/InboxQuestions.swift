import SwiftUI
import JuancodeCore
import JuancodeWire

private struct InboxRequest: Identifiable {
    let id: String
    let question: QuestionItem?
    let session: String?
    let project: String?
    let title: String
    let at: Int
    var command: String?
    var text: String { question?.asks.joined(separator: "\n\n") ?? command ?? "Waiting for a key" }

    @MainActor static func rows(_ model: AppModel, project: String?, replies: WorkspaceReplyStore) -> [Self] {
        let needs = WorkspaceNeedsYou(model, project: project, replies: replies)
        return needs.questions.map { q in
            let source = model.sessions.first { $0.id == q.sessionId }
            return Self(id: q.replyID, question: q, session: q.sessionId,
                        project: source.map { model.repoRoot(forSession: $0) },
                        title: source?.title ?? q.chainSlug ?? "Question", at: q.askedAt)
        } + needs.sessions.map { session in
            let source = model.sessions.first { $0.id == session.id }
            return Self(id: "terminal:" + session.id, question: nil, session: session.id,
                        project: source.map { model.repoRoot(forSession: $0) },
                        title: session.title, at: Int(source?.updatedAt ?? 0),
                        command: model.terminalPrompts[session.id]?.commandLine)
        }
    }
}

private struct ReplyDraft {
    var text = ""
    var choice: String?
    var saveNote = false
    var initialized = false
    var answer: String { text.isEmpty ? choice ?? "" : text }
}

private extension Dictionary where Key == String, Value == ReplyDraft {
    subscript(draft id: String) -> ReplyDraft {
        get { self[id] ?? ReplyDraft() }
        set { self[id] = newValue }
    }
}

struct InboxQuestions: View {
    let project: String?
    let replies: WorkspaceReplyStore
    let openSession: (String) -> Void
    @Environment(AppModel.self) private var model
    @State private var opened: InboxRequest?
    @State private var expanded: String?
    @State private var drafts: [String: ReplyDraft] = [:]

    var body: some View {
        let rows = InboxRequest.rows(model, project: project, replies: replies)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Needs you").font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(rows.isEmpty ? WorkspaceTheme.secondary : WorkspaceTheme.accent)
                if !rows.isEmpty {
                    Text("\(rows.count)").font(WorkspaceTheme.Typography.action)
                        .foregroundStyle(WorkspaceTheme.canvas).padding(.horizontal, 6).frame(minHeight: 20)
                        .background(WorkspaceTheme.accent, in: Capsule())
                }
                Spacer(minLength: 0)
                if let first = rows.first {
                    Button("Answer all") { opened = first }.buttonStyle(InboxPrimary())
                }
            }.padding(.bottom, 6)
            if rows.isEmpty { Text("No pending decisions").foregroundStyle(WorkspaceTheme.secondary) }
            ForEach(rows) { row in
                let showing = expanded == row.id
                VStack(spacing: 8) {
                    Button {
                        if row.question == nil, let id = row.session {
                            openSession(id)
                        } else {
                            opened = row
                        }
                    } label: {
                        RequestLabel(row: row, receipt: replies.held(row.id), compact: true)
                            .padding(.horizontal, 12).padding(.vertical, 10).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .overlay(alignment: .topTrailing) {
                        if row.question != nil {
                            Button {
                                withAnimation { expanded = showing ? nil : row.id }
                            } label: {
                                Image(systemName: showing ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(showing ? WorkspaceTheme.accent : WorkspaceTheme.secondary)
                                    .frame(width: 40, height: 34).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel(showing ? "Collapse" : "Expand")
                        }
                    }
                    if showing {
                        if let q = row.question, !q.submitting, replies.held(row.id) == nil {
                            InboxEditor(question: q, replies: replies, draft: $drafts[draft: row.id],
                                        read: { opened = row })
                                .padding(.horizontal, 8).padding(.bottom, 12)
                        } else {
                            Button("Review ›") { opened = row }
                                .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.accent).padding(.bottom, 12)
                        }
                    }
                }
                .background(WorkspaceTheme.field, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(WorkspaceTheme.accent.opacity(showing ? 0.45 : 0))
                    .allowsHitTesting(false))
            }
        }
        .background {
            if !rows.isEmpty {
                RoundedRectangle(cornerRadius: 12).fill(WorkspaceTheme.selection)
                    .strokeBorder(WorkspaceTheme.accent.opacity(0.55))
                    .padding(-8)
            }
        }
        .sheet(item: $opened) { row in
            AnswerAll(initial: row, project: project, replies: replies, drafts: $drafts, openSession: openSession)
        }
    }
}

struct InboxPrimary: ButtonStyle {
    var selected = true
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold))
            .foregroundStyle(selected ? WorkspaceTheme.canvas : WorkspaceTheme.text)
            .padding(.horizontal, 12).frame(minHeight: 28)
            .background(selected ? WorkspaceTheme.accent : WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 8))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
    }
}

private struct RequestLabel: View {
    let row: InboxRequest
    let receipt: WorkspaceReplyStore.Receipt?
    var compact = false

    private var terminalIcon: some View {
        let tint = Color(red: 0.47, green: 0.86, blue: 0.91)
        return Text(">_").font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(tint).frame(width: 24, height: 18)
            .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(tint))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(row.title).fontWeight(.semibold).lineLimit(1)
                Spacer(minLength: 4)
                if !compact && row.question == nil { terminalIcon.accessibilityLabel("Live terminal") }
                if row.at > 0 { Text(shortAge(row.at)).font(.system(size: 12)).foregroundStyle(WorkspaceTheme.secondary) }
                if compact && row.question == nil {
                    terminalIcon.accessibilityLabel("Open session terminal").help("Open session terminal")
                }
            }.foregroundStyle(compact ? WorkspaceTheme.secondary : WorkspaceTheme.text)
                .padding(.trailing, compact && row.question != nil ? 30 : 0)
            Text(row.text).font(row.command == nil ? .system(size: 13) : .system(size: 11, design: .monospaced))
                .lineLimit(row.question == nil ? 1 : 2).fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(compact ? WorkspaceTheme.text : WorkspaceTheme.secondary)
            if let receipt, receipt.state == "recorded" {
                Text("✓ Sent: \(receipt.answer)").lineLimit(1).foregroundStyle(WorkspaceTheme.ready)
            } else if receipt != nil || row.question?.submitting == true {
                Text("Submission unconfirmed").foregroundStyle(WorkspaceTheme.attention)
            }
        }.font(.system(size: 13)).multilineTextAlignment(.leading)
    }
}

private struct AnswerAll: View {
    let initial: InboxRequest
    @State var project: String?
    let replies: WorkspaceReplyStore
    @Binding var drafts: [String: ReplyDraft]
    let openSession: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var selection: String?
    @State private var search = ""
    @State private var history: [InboxRequest] = []
    @State private var ignored: Set<String> = []

    private var selected: String { selection ?? initial.id }

    var body: some View {
        let live = InboxRequest.rows(model, project: nil, replies: replies)
        let byID = Dictionary(live.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = history.isEmpty ? live : history.map { byID[$0.id] ?? $0 }
        let current = rows.first { $0.id == selected } ?? initial
        let visible = rows.filter {
            !ignored.contains($0.id) && (project == nil || $0.project == project)
                && (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search)
                    || $0.text.localizedCaseInsensitiveContains(search))
        }
        let waiting = visible.filter { byID[$0.id] != nil }
        let next = (visible.drop { $0.id != selected }.dropFirst() + visible.prefix { $0.id != selected })
            .first { byID[$0.id] != nil }

        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Needs you").font(.system(size: 17, weight: .semibold))
                Text("\(waiting.count) waiting").foregroundStyle(WorkspaceTheme.accent)
                Menu {
                    Button("All projects") { project = nil }
                    ForEach(Set(rows.compactMap(\.project)).sorted(), id: \.self) { path in
                        Button(MapProjects.name(path)) { project = path }
                    }
                } label: {
                    HStack {
                        Text(project.map(MapProjects.name) ?? "All projects").lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption)
                    }
                }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(WorkspaceButtonStyle())
                Spacer()
                TextField("Search questions", text: $search).textFieldStyle(.plain).padding(.horizontal, 12)
                    .frame(width: 230, height: 28).overlay(RoundedRectangle(cornerRadius: 8).stroke(WorkspaceTheme.border))
                WorkspaceIconButton(label: "Close", systemImage: "xmark") { dismiss() }
                    .keyboardShortcut(current.question == nil ? nil : .cancelAction)
            }.padding(.horizontal, 20).frame(height: 55)
            Divider()
            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(visible) { row in
                                Button { selection = row.id } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        RequestLabel(row: row, receipt: replies.held(row.id))
                                        if byID[row.id] == nil && replies.held(row.id) == nil {
                                            Text("No longer waiting").foregroundStyle(WorkspaceTheme.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 20).padding(.vertical, 11).contentShape(Rectangle())
                                    .background(selected == row.id ? WorkspaceTheme.selection : Color.clear)
                                    .overlay(alignment: .leading) {
                                        if selected == row.id { WorkspaceTheme.accent.frame(width: 3) }
                                    }
                                }.buttonStyle(.plain).id(row.id)
                            }
                        }.padding(.vertical, 8)
                    }.onChange(of: selected, initial: true) { _, id in proxy.scrollTo(id) }
                }.frame(width: 400)
                Divider()
                detail(current, active: byID[selected] != nil, next: next)
                    .id(selected).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(width: 1080, height: 700)
        .font(.system(size: 13)).foregroundStyle(WorkspaceTheme.text).background(WorkspaceTheme.panel)
        .onChange(of: live.map(\.id), initial: true) { _, _ in
            // Keep the opened question and sent rows even after the daemon drops them.
            var known = Set(history.map(\.id))
            history.append(contentsOf: (live + [initial]).filter { known.insert($0.id).inserted })
        }
    }

    @ViewBuilder private func detail(_ row: InboxRequest, active: Bool, next: InboxRequest?) -> some View {
        let receipt = replies.held(row.id)
        let advance = { if selected == row.id, let next { selection = next.id } }
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(row.title).fontWeight(.semibold).lineLimit(1)
                Text([row.project.map(MapProjects.name), row.question == nil ? "Live terminal" : "Decision",
                      row.at > 0 ? shortAge(row.at) : nil].compactMap { $0 }.joined(separator: "  ·  "))
                    .foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
                Spacer()
                if active {
                    Button("Ignore") {
                        if let q = row.question { model.ignoreQuestion(q) }
                        else if let id = row.session { model.ignoreWaitingSession(id) }
                        ignored.insert(row.id)
                        if next == nil { dismiss() } else { advance() }
                    }.disabled(receipt?.state == "submitting")
                }
                if let id = row.session {
                    Button("Open session") {
                        dismiss()
                        openSession(id)
                    }
                }
            }.buttonStyle(WorkspaceButtonStyle()).padding(.horizontal, 24).padding(.vertical, 12)
            if let q = row.question {
                InboxEditor(question: q, replies: replies, draft: $drafts[draft: row.id],
                            active: active, next: next?.title, advance: advance)
            } else if let id = row.session {
                AnswerAllTerminal(id: id)
                Divider()
                HStack {
                    Text("Click the terminal to type your answer").foregroundStyle(WorkspaceTheme.secondary)
                    Spacer()
                    Button("Next", action: advance).buttonStyle(WorkspaceButtonStyle()).disabled(next == nil)
                }.padding(.horizontal, 24).frame(height: 64)
            }
        }
    }
}

struct AnswerAllTerminal: View {
    let id: String
    @Environment(AppModel.self) private var model

    var body: some View {
        content.frame(maxWidth: .infinity, maxHeight: .infinity).background(WorkspaceTheme.canvas)
            .onAppear { model.sessionPopOuts.answerAllSession = id }
            .onDisappear {
                if model.sessionPopOuts.answerAllSession == id { model.sessionPopOuts.answerAllSession = nil }
            }
    }

    @ViewBuilder private var content: some View {
        let _ = model.panePhase(id)
        if let session = model.liveSession(id), session.isRunning {
            switch model.sessionPopOuts.owner(of: id) {
            case .popOut: PoppedOutPlaceholder(sessionId: id)
            case .answerAll:
                MapLiveTerminal(session: session, sessionId: id, focusToken: 0, autoFocusOnAppear: false)
                    .environment(\.terminalRequiresClick, true)
                    .id(ObjectIdentifier(session))
            case .map: Color.clear
            }
        } else {
            Text("This session is not running.").foregroundStyle(WorkspaceTheme.secondary)
        }
    }
}

private struct InboxEditor: View {
    let question: QuestionItem
    let replies: WorkspaceReplyStore
    @Binding var draft: ReplyDraft
    var read: (() -> Void)?
    var active = true
    var next: String?
    var advance: () -> Void = {}
    @Environment(AppModel.self) private var model
    @FocusState private var focused: Bool
    @State private var details: WorkspaceDecisionClient.Details?
    @State private var error: String?
    @State private var sending = false

    private var workspace: Bool {
        if case let .handoff(h) = question.source { return WorkspaceReplyModal.isWorkspace(h) }
        return false
    }
    private var options: [String] { details?.options ?? question.options }
    private var recommended: Int? {
        if let details { return options.firstIndex(of: details.recommended) }
        return question.recommended
    }
    private var receipt: WorkspaceReplyStore.Receipt? { replies.held(question.replyID) }
    private var review: Bool { receipt != nil || question.submitting }
    private var canSend: Bool {
        active && !sending && !review && (!workspace || details != nil)
            && !draft.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && question.current(in: model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let read {
                choices
                if options.isEmpty || !draft.text.isEmpty { field }
                if let error { Text(error).foregroundStyle(WorkspaceTheme.error) }
                note.padding(.top, 4)
                HStack(spacing: 12) {
                    Button("Send reply", action: send).buttonStyle(InboxPrimary()).disabled(!canSend)
                    Button("Read in full ›", action: read).buttonStyle(.plain)
                        .foregroundStyle(WorkspaceTheme.accent).fontWeight(.semibold)
                }.padding(.leading, 4).padding(.top, 10).padding(.bottom, 8)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        prompt
                        if review {
                            Text(receipt?.state == "recorded" ? "✓ Sent" : "Submission unconfirmed")
                                .foregroundStyle(receipt?.state == "recorded" ? WorkspaceTheme.ready : WorkspaceTheme.attention)
                            if let receipt { Text(receipt.answer).textSelection(.enabled) }
                            if let reason = receipt?.error { Text(reason).foregroundStyle(WorkspaceTheme.error) }
                            if receipt?.state != "recorded" {
                                Text("Open the session to review progress before taking further action.")
                            }
                        } else if active { choices }
                        else { Text("No longer waiting").foregroundStyle(WorkspaceTheme.secondary) }
                        if let error { Text(error).foregroundStyle(WorkspaceTheme.error) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24).padding(.bottom, 16)
                }
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    if !review { field.disabled(!active) }
                    HStack {
                        if let next { Text("Next: \(next)").lineLimit(1).foregroundStyle(WorkspaceTheme.secondary) }
                        Spacer()
                        if active && !review { note }
                        Button("Skip", action: advance).buttonStyle(WorkspaceButtonStyle()).disabled(next == nil)
                        if active && !review {
                            Button("Send, next  ↩", action: send).buttonStyle(InboxPrimary())
                                .keyboardShortcut(.return, modifiers: .command).disabled(!canSend)
                        }
                    }
                }.padding(.horizontal, 24).padding(.vertical, 16)
            }
        }.task { await prepare() }
    }

    @ViewBuilder private var note: some View {
        if let id = question.sessionId, model.chain(forSession: id) != nil {
            SaveNoteToggle(asker: id, isOn: $draft.saveNote).font(.system(size: 12)).disabled(sending)
        }
    }

    private var field: some View {
        TextField(options.isEmpty ? "Your response" : "Or write another answer…", text: $draft.text, axis: .vertical)
            .lineLimit(2...5).textFieldStyle(.plain).focused($focused).padding(12)
            .workspaceField(isFocused: focused).multilineSubmit(send)
    }

    @ViewBuilder private var prompt: some View {
        let text = details?.question ?? question.asks.joined(separator: "\n\n")
        let parts = text.split(separator: "\n", maxSplits: 1)
        Text(WorkspaceReplyModal.prompt(String(parts.first ?? ""))).font(.system(size: 16, weight: .semibold))
            .textSelection(.enabled)
        if parts.count > 1 {
            Text(WorkspaceReplyModal.prompt(String(parts[1]))).foregroundStyle(WorkspaceTheme.secondary).textSelection(.enabled)
        }
        if let context = question.context, context != text {
            Text(context).foregroundStyle(WorkspaceTheme.secondary).textSelection(.enabled)
        }
        if let blocked = details?.blocked ?? question.blocked, !blocked.isEmpty {
            HStack(alignment: .top) {
                Text("Blocked").foregroundStyle(WorkspaceTheme.accent).fontWeight(.semibold)
                Text(blocked).foregroundStyle(WorkspaceTheme.secondary).textSelection(.enabled)
            }
        }
    }

    private var choices: some View {
        VStack(spacing: read == nil ? 8 : 2) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let chosen = draft.choice == option && draft.text.isEmpty
                let parts = option.split(separator: #/ — | – | - |: |\n/#, maxSplits: 1)
                Button {
                    draft.choice = option
                    draft.text = ""
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: chosen ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(chosen ? WorkspaceTheme.accent : WorkspaceTheme.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(String(parts.first ?? "")).lineLimit(read == nil ? nil : 1)
                                if read == nil && recommended == index {
                                    Text("Recommended").font(.system(size: 12)).foregroundStyle(WorkspaceTheme.accent)
                                }
                            }
                            if read == nil && parts.count > 1 {
                                Text(String(parts[1])).font(.system(size: 12)).foregroundStyle(WorkspaceTheme.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }.font(.system(size: read == nil ? 14 : 13)).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, read == nil ? 12 : 8).padding(.vertical, read == nil ? 10 : 7)
                        .background(chosen ? WorkspaceTheme.accent.opacity(0.10) : (read == nil ? WorkspaceTheme.raised : Color.clear),
                                    in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(chosen && read == nil ? WorkspaceTheme.accent : Color.clear))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
    }

    private func prepare() async {
        guard active, !review else { return }
        if workspace {
            guard let project = model.sessions.first(where: { $0.id == question.sessionId })?.cwd else {
                error = "Session unavailable"
                return
            }
            do {
                details = try await WorkspaceDecisionClient().details(id: question.id, project: project)
            } catch {
                self.error = "Decision receipt unavailable: \(error.localizedDescription)"
                return
            }
        }
        if !draft.initialized {
            if let refused = replies.receipts[question.replyID], refused.state == "refused" {
                draft.text = refused.answer
                error = refused.error
            } else if let recommended, options.indices.contains(recommended) {
                draft.choice = options[recommended]
            }
            draft.initialized = true
        }
        if read == nil && options.isEmpty { focused = true }
    }

    private func send() {
        guard canSend else { return }
        sending = true
        Task { [draft] in
            if await replies.submit(question, answer: draft.answer, saveNote: draft.saveNote, model: model) {
                advance()
            } else {
                error = replies.receipts[question.replyID]?.error
            }
            sending = false
        }
    }
}
