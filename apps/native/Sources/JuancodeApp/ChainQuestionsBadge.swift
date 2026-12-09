import AppKit
import SwiftUI
import JuancodeCore
import MarkdownUI

enum ChainQuestionsScope {
    case toolbar
    case chain(String)
    /// Everything Needs you lists as a question: chain_ask handoffs and prose questions.
    case needsYou
}

/// One question the window shows: a chain_ask handoff, or a question a session's
/// last reply asked in prose (juancode-245v), answered by sending into that session.
struct QuestionItem: Identifiable {
    enum Source { case handoff(ChainHandoff), prose }
    var id: String
    var sessionId: String?
    var chainSlug: String?
    var text: String
    /// The whole reply a prose question came from, shown under it for context.
    var context: String?
    var options: [String]
    var source: Source

    init(_ handoff: ChainHandoff) {
        id = handoff.id; sessionId = handoff.source.sessionId; chainSlug = handoff.chainSlug
        text = handoff.questionText; options = handoff.questionOptions; source = .handoff(handoff)
    }

    init(sessionId: String, _ question: AppModel.ProseQuestion) {
        id = "prose:" + sessionId; self.sessionId = sessionId
        text = question.questions.count == 1 ? question.questions[0]
            : question.questions.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        context = question.reply; options = []; source = .prose
    }
}

struct ChainQuestionsBadge: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let count = model.toolbarQuestions.count
        if count > 0 {
            Button {
                model.questionsWindow.show(.toolbar, model: model)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "questionmark.bubble.fill")
                    Text("\(count)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
            }
            .foregroundStyle(.orange)
            .help("Review chain questions and reply")
            .accessibilityLabel(count == 1 ? "1 unanswered chain question" : "\(count) unanswered chain questions")
            .clickCursor()
        }
    }
}

@MainActor @Observable
final class ChainQuestionsWindow: NSObject, NSWindowDelegate {
    private(set) var scope: ChainQuestionsScope = .toolbar
    /// The question shown; nil shows the first.
    var selection: String?
    private(set) var isAttached = false
    private(set) var canAttach = false
    @ObservationIgnored private weak var parent: NSWindow?
    @ObservationIgnored private var panel: NSPanel?

    func show(_ scope: ChainQuestionsScope, select: String? = nil, model: AppModel) {
        self.scope = scope
        selection = select
        let source = NSApp.mainWindow ?? model.hostWindow
        if let source, source !== parent {
            stopObservingParent()
            parent = source
            canAttach = true
            NotificationCenter.default.addObserver(self, selector: #selector(parentWillClose(_:)),
                                                   name: NSWindow.willCloseNotification, object: source)
            if isAttached { attach() }
        }

        if panel == nil {
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 680, height: 520),
                                 styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "Questions"
            window.collectionBehavior = .fullScreenAuxiliary
            window.hidesOnDeactivate = false
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentView = NSHostingView(rootView: ChainQuestionsView().environment(model))
            window.contentMinSize = NSSize(width: 420, height: 320)
            window.center()
            panel = window
            attach()
        }
        panel?.makeKeyAndOrderFront(nil)
    }

    func toggleAttachment() {
        if isAttached, let panel {
            panel.parent?.removeChildWindow(panel)
            isAttached = false
        } else {
            attach()
        }
    }

    func close() { panel?.close() }

    func returnToSession() {
        let source = parent
        close()
        source?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if let panel { panel.parent?.removeChildWindow(panel) }
        panel = nil
        isAttached = false
        stopObservingParent()
    }

    private func attach() {
        guard let panel, let parent else { return }
        panel.parent?.removeChildWindow(panel)
        let frame = NSRect(x: parent.frame.midX - panel.frame.width / 2,
                           y: parent.frame.midY - panel.frame.height / 2,
                           width: panel.frame.width, height: panel.frame.height)
        panel.setFrameOrigin(panel.constrainFrameRect(frame, to: parent.screen).origin)
        parent.addChildWindow(panel, ordered: .above)
        isAttached = true
    }

    @objc private func parentWillClose(_ notification: Notification) {
        if isAttached { close() }
        else { stopObservingParent() }
    }

    private func stopObservingParent() {
        if let parent {
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: parent)
        }
        parent = nil
        canAttach = false
    }
}

private struct ChainQuestionsView: View {
    @Environment(AppModel.self) private var model
    @State private var replies: [String: QuestionReply] = [:]

    private var questions: [QuestionItem] {
        switch model.questionsWindow.scope {
        case .toolbar: model.toolbarQuestions.map(QuestionItem.init)
        case .chain(let slug): model.openQuestions(in: slug).map(QuestionItem.init)
        case .needsYou:
            model.assistantQuestions.map(QuestionItem.init)
                + model.sessionProseQuestions.map { QuestionItem(sessionId: $0.session.id, $0.question) }
        }
    }

    var body: some View {
        let questions = questions
        let window = model.questionsWindow
        let selected = questions.first { $0.id == window.selection } ?? questions.first
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if let selected, questions.count > 1 {
                    Picker("Question", selection: Binding(get: { selected.id }, set: { window.selection = $0 })) {
                        ForEach(Array(questions.enumerated()), id: \.element.id) { index, question in
                            Text("\(index + 1) of \(questions.count) · \(askerTitle(for: question))").tag(question.id)
                        }
                    }
                    .labelsHidden()
                    .accessibilityLabel("Question")
                }
                Spacer(minLength: 0)
                Button(window.isAttached ? "Detach" : "Attach") { window.toggleAttachment() }
                    .disabled(!window.canAttach)
                    .help(window.isAttached ? "Move Questions independently" : "Attach Questions to the main window")
                    .clickCursor()
                Button("Close") { window.close() }
                    .keyboardShortcut(.cancelAction)
                    .clickCursor()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            Divider()
            if let selected {
                ChainQuestionDetail(question: selected, reply: Binding(
                    get: { replies[selected.id, default: QuestionReply()] },
                    set: { replies[selected.id] = $0 }
                ))
                .id(selected.id)
            } else {
                ContentUnavailableView("You're all caught up", systemImage: "checkmark.bubble")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .preferredColorScheme(model.themePreference.colorScheme)
    }

    private func askerTitle(for question: QuestionItem) -> String {
        model.sessions.first { $0.id == question.sessionId }?.title ?? "Session unavailable"
    }
}

private struct QuestionReply {
    var draft = ""
    var sending = false
    var failure: String?
}

struct AssistantQuestionCard: View {
    let question: ChainHandoff
    @State private var reply = QuestionReply()

    var body: some View {
        ChainQuestionDetail(question: QuestionItem(question), reply: $reply, insidePanel: false)
            .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct ChainQuestionDetail: View {
    @Environment(AppModel.self) private var model
    let question: QuestionItem
    @Binding var reply: QuestionReply
    var insidePanel = true
    @FocusState private var composing: Bool

    private var asker: SessionMeta? {
        model.sessions.first { $0.id == question.sessionId }
    }

    var body: some View {
        let asker = asker
        let options = question.options
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Label(asker?.title ?? "Session unavailable", systemImage: "terminal")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                        .lineLimit(2)
                    if let slug = question.chainSlug, let chain = model.chains[slug] {
                        Text(chain.name).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let asker {
                    Button("Open session") { openSession(asker.id) }
                        .controlSize(.small)
                        .clickCursor()
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 10)
            .background(.background)

            if insidePanel {
                Divider()
                ScrollView { questionText }
                    .frame(maxHeight: .infinity)
            } else {
                questionText
            }

            Divider()
            VStack(alignment: .leading, spacing: 8) {
                // Return is a newline; ⌘Return sends.
                TextEditor(text: $reply.draft)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 44, maxHeight: 120)
                    .padding(4)
                    .background(Color.appPanel)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)))
                    .focused($composing)
                    .accessibilityLabel("Reply to \(asker?.title ?? "session")")
                    .disabled(reply.sending)

                if let failure = reply.failure {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                HStack {
                    if !options.isEmpty {
                        Menu("Use an option") {
                            ForEach(options.indices, id: \.self) { index in
                                Button("\(index + 1). \(options[index])") {
                                    reply.draft = options[index]
                                    composing = true
                                }
                            }
                        }
                        .fixedSize()
                        .disabled(reply.sending)
                    }
                    Spacer()
                    Button(reply.sending ? "Sending…" : "Send reply", action: send)
                        .buttonStyle(.borderedProminent)
                        // Several cards share a page outside the panel, so only the panel binds it.
                        .keyboardShortcut(insidePanel ? KeyboardShortcut(.return, modifiers: .command) : nil)
                        .disabled(reply.sending || reply.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .clickCursor()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        // The draft outlives a relaunch until it is sent.
        .onAppear {
            if reply.draft.isEmpty, let saved = UserDefaults.standard.string(forKey: draftKey) { reply.draft = saved }
        }
        .onChange(of: reply.draft) { _, draft in
            if draft.isEmpty { UserDefaults.standard.removeObject(forKey: draftKey) }
            else { UserDefaults.standard.set(draft, forKey: draftKey) }
        }
    }

    private var draftKey: String { "questions.draft." + question.id }

    private var questionText: some View {
        VStack(alignment: .leading, spacing: 12) {
            Markdown(question.text)
                .markdownTheme(.assistantChat)
            if let context = question.context {
                Divider()
                Markdown(context)
                    .markdownTheme(.assistantChat)
                    .foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private func openSession(_ id: String) {
        let member = ChainMemberRef(kind: .session, ref: id)
        if insidePanel { model.questionsWindow.returnToSession() }
        model.showingToday = false
        if let slug = question.chainSlug, model.chains[slug]?.contains(member) == true {
            if model.chainView?.slug == slug {
                model.selectChainMember(member)
            } else {
                model.openChain(slug: slug, member: member)
            }
        } else if model.isOracleSession(id) {
            model.openAssistantChat?(id)
        } else {
            model.selectSidebarSession(id)
        }
    }

    private func send() {
        let answer = reply.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.sending, !answer.isEmpty else { return }
        reply.sending = true
        reply.failure = nil
        Task {
            defer { reply.sending = false }
            do {
                switch question.source {
                case let .handoff(handoff): try await model.answerQuestion(handoff, answer)
                case .prose: if let id = question.sessionId { try await model.answerProseQuestion(id, answer) }
                }
                reply.draft = ""
            } catch {
                reply.failure = error.localizedDescription
            }
        }
    }
}
