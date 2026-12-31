import SwiftUI
import JuancodeCore
import JuancodeWire

struct WorkspaceReplyModal: View {
    let question: ChainHandoff
    let openSession: (String) -> Void
    /// The option already chosen where the reply was opened, instead of the recommended one.
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var replies = WorkspaceReplyStore.shared
    init(question: ChainHandoff, openSession: @escaping (String) -> Void,
         replyStore: WorkspaceReplyStore = .shared) {
        self.question = question
        self.openSession = openSession
        _replies = State(initialValue: replyStore)
    }

    @State private var contentHeight: CGFloat = 480
    @State private var answer = ""
    @State private var selected: Int?
    @State private var custom = false
    @State private var details: WorkspaceDecisionClient.Details?
    @State private var error: String?
    @State private var sending = false
    @State private var saveNote = false
    @FocusState private var focused: Bool

    private var project: String? { model.sessions.first { $0.id == question.source.sessionId }?.cwd }
    private var options: [String] { details?.options ?? QuestionItem(question).options }
    /// Workspace decisions carry a 64-hex id and are answered through their own receipt.
    static func isWorkspace(_ question: ChainHandoff) -> Bool { question.id.count == 64 && question.id.allSatisfy(\.isHexDigit) }
    private var isWorkspace: Bool { Self.isWorkspace(question) }
    private var unavailable: Bool {
        held != nil || question.delivery == .submitting
            || !model.assistantQuestions.contains { $0.id == question.id && $0.target == .human }
    }
    /// The receipt that blocks another send; a refused one only restores its draft.
    private var held: WorkspaceReplyStore.Receipt? {
        replies.receipts[question.id].flatMap { $0.state == "refused" ? nil : $0 }
    }
    private var canSend: Bool {
        !sending && !unavailable && (!isWorkspace || details != nil)
            && !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                if let source = model.sessions.first(where: { $0.id == question.source.sessionId }) {
                    ProviderIcon(provider: source.provider)
                    Text(source.title).lineLimit(1).foregroundStyle(WorkspaceTheme.secondary)
                }
                Spacer()
                WorkspaceIconButton(label: "Close reply", systemImage: "xmark") { dismiss() }
            }
            if let receipt = held {
                Text(receipt.state == "recorded" ? "Answer recorded" : (sending ? "Recording answer…" : "Submission unconfirmed")).font(.headline)
                Text(receipt.answer).textSelection(.enabled)
                if let error = receipt.error { Text(error).foregroundStyle(WorkspaceTheme.error) }
                Text("Queue acceptance does not confirm submission to the terminal. Inspect the session for progress.")
                    .foregroundStyle(WorkspaceTheme.secondary)
                Button("Open session") { if let id = question.source.sessionId { openSession(id) }; dismiss() }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(Self.prompt(details?.question ?? QuestionItem(question).asks.joined(separator: "\n\n")))
                            .font(.system(size: 16, weight: .medium)).lineSpacing(3).textSelection(.enabled)
                        if let blocked = details?.blocked ?? QuestionItem(question).blocked, !blocked.isEmpty {
                            Text(blocked).font(.system(size: 13)).lineSpacing(2)
                                .foregroundStyle(WorkspaceTheme.secondary).textSelection(.enabled)
                        }
                        if !options.isEmpty {
                            Text("Choose an answer").font(.headline).padding(.top, 4)
                        }
                        ForEach(options.indices, id: \.self) { index in
                            Button {
                                selected = index; custom = false; answer = options[index]
                            } label: {
                                HStack(alignment: .top) {
                                    Image(systemName: selected == index && !custom ? "largecircle.fill.circle" : "circle")
                                    Text(options[index]).font(.system(size: 14)).lineSpacing(2).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 0)
                                }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(selected == index && !custom ? WorkspaceTheme.selection : WorkspaceTheme.raised,
                                                in: RoundedRectangle(cornerRadius: 6))
                            }.buttonStyle(.plain)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 14)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .frame(idealHeight: contentHeight, maxHeight: contentHeight)
                .scrollBounceBehavior(.basedOnSize)
                if custom || options.isEmpty {
                    TextField("Your response", text: $answer, axis: .vertical).lineLimit(2...5)
                        .textFieldStyle(.plain).focused($focused).padding(10).workspaceField(isFocused: focused)
                        .multilineSubmit(send)
                }
                if let error { Text(error).foregroundStyle(WorkspaceTheme.error).textSelection(.enabled) }
                if unavailable { Text("This decision is closed or its submission is uncertain. Inspect the session.").foregroundStyle(WorkspaceTheme.attention) }
                Divider()
                HStack {
                    if !custom && !options.isEmpty {
                        Button("Write a different answer…") {
                            custom = true; selected = nil; answer = ""; focused = true
                        }.buttonStyle(WorkspaceButtonStyle(role: .secondary))
                    }
                    Spacer()
                    Button("Ignore") {
                        model.ignoreQuestion(question)
                        dismiss()
                    }
                    .buttonStyle(WorkspaceButtonStyle(role: .secondary))
                    .disabled(sending)
                    .help("Ignore this question without replying")
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    SaveNoteToggle(asker: question.source.sessionId, isOn: $saveNote).disabled(sending)
                    Button(sending ? "Recording…" : "Reply") { send() }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(WorkspaceButtonStyle(role: .primary))
                        .disabled(!canSend)
                }
            }
        }
        .padding(20)
        .frame(width: 680)
        .frame(maxHeight: min(640, (NSScreen.main?.visibleFrame.height ?? 760) - 120))
        .fixedSize(horizontal: false, vertical: true)
        .background(WorkspaceTheme.panel)
        .foregroundStyle(WorkspaceTheme.text)
        .task {
            do {
                // An unconfirmed workspace answer the sidecar never reserved can be sent again;
                // `details` succeeds only for a decision with no answer receipt.
                if isWorkspace, replies.receipts[question.id]?.state == "uncertain", let project {
                    _ = try await WorkspaceDecisionClient().details(id: question.id, project: project)
                    replies.finish(question.id, recorded: false, refused: true,
                                   error: replies.receipts[question.id]?.error)
                }
                guard held == nil else { return }
                if isWorkspace {
                    guard let project else { throw WorkspaceDecisionClient.Failure.unavailable }
                    details = try await WorkspaceDecisionClient().details(id: question.id, project: project)
                    selected = details.flatMap { $0.options.firstIndex(of: $0.recommended) }
                } else {
                    selected = QuestionItem(question).recommended
                }
                if options.isEmpty { focused = true }
                if let selected, options.indices.contains(selected) { answer = options[selected] }
                if let draft = replies.receipts[question.id] {
                    answer = draft.answer; error = draft.error; custom = true; selected = nil
                }
            } catch { self.error = "Decision receipt unavailable: \(error.localizedDescription)" }
        }
    }

    static func prompt(_ text: String) -> AttributedString {
        var result = AttributedString()
        var start = text.startIndex
        for match in text.matches(of: #/https:\/\/github\.com\/([\w.-]+\/[\w.-]+)\/pull\/(\d+)(#discussion_r\d+)?/#) {
            guard let url = URL(string: String(match.0)) else { continue }
            result += AttributedString(text[start..<match.range.lowerBound])
            var link = AttributedString("\(match.1)#\(match.2)" + (match.3 == nil ? "" : " review"))
            link.link = url
            result += link
            start = match.range.upperBound
        }
        result += AttributedString(text[start...])
        return result
    }

    private func send() {
        guard canSend, let project, replies.reserve(question.id, answer: answer) else { return }
        sending = true
        Task {
            do {
                if isWorkspace {
                    try await WorkspaceDecisionClient().reply(id: question.id, project: project,
                        answer: model.replyText(answer, to: question.source.sessionId, saveNote: saveNote))
                } else {
                    try await model.answerQuestion(question, answer, saveNote: saveNote)
                }
                replies.finish(question.id, recorded: true)
                dismiss()
            } catch {
                let refused = (error as? WorkspaceDecisionClient.Failure)?.retryable == true
                    || error is AppModel.ReplyBlocked
                replies.finish(question.id, recorded: false, refused: refused, error: error.localizedDescription)
                self.error = error.localizedDescription
            }
            sending = false
        }
    }
}
