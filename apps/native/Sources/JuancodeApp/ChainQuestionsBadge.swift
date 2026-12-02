import AppKit
import SwiftUI
import JuancodeCore

enum ChainQuestionsScope {
    case toolbar
    case chain(String)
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
    private(set) var isAttached = false
    private(set) var canAttach = false
    @ObservationIgnored private weak var parent: NSWindow?
    @ObservationIgnored private var panel: NSPanel?

    func show(_ scope: ChainQuestionsScope, model: AppModel) {
        self.scope = scope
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
    @State private var selection: String?
    @State private var replies: [String: QuestionReply] = [:]

    private var questions: [ChainHandoff] {
        switch model.questionsWindow.scope {
        case .toolbar: model.toolbarQuestions
        case .chain(let slug): model.openQuestions(in: slug)
        }
    }

    var body: some View {
        let questions = questions
        let selected = questions.first { $0.id == selection } ?? questions.first
        let window = model.questionsWindow
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if let selected, questions.count > 1 {
                    Picker("Question", selection: Binding(get: { selected.id }, set: { selection = $0 })) {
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

    private func askerTitle(for question: ChainHandoff) -> String {
        model.sessions.first { $0.id == question.source.sessionId }?.title ?? "Session unavailable"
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
        ChainQuestionDetail(question: question, reply: $reply, insidePanel: false)
            .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct ChainQuestionDetail: View {
    @Environment(AppModel.self) private var model
    let question: ChainHandoff
    @Binding var reply: QuestionReply
    var insidePanel = true
    @FocusState private var composing: Bool

    private var asker: SessionMeta? {
        model.sessions.first { $0.id == question.source.sessionId }
    }

    var body: some View {
        let asker = asker
        let options = question.questionOptions
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Label(asker?.title ?? "Session unavailable", systemImage: "terminal")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                        .lineLimit(2)
                    if let chain = model.chains[question.chainSlug] {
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

            if insidePanel {
                ScrollView { questionText }
                    .frame(maxHeight: .infinity)
            } else {
                questionText
            }

            Divider()
            VStack(alignment: .leading, spacing: 8) {
                TextField("Write a reply…", text: $reply.draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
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
                        .keyboardShortcut(insidePanel ? KeyboardShortcut(.return, modifiers: .command) : nil)
                        .disabled(reply.sending || reply.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .clickCursor()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
    }

    private var questionText: some View {
        Text(question.questionText)
            .font(.body)
            .lineSpacing(4)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
    }

    private func openSession(_ id: String) {
        let member = ChainMemberRef(kind: .session, ref: id)
        if insidePanel { model.questionsWindow.returnToSession() }
        if model.chains[question.chainSlug]?.contains(member) == true {
            if model.chainView?.slug == question.chainSlug {
                model.selectChainMember(member)
            } else {
                model.openChain(slug: question.chainSlug, member: member)
            }
        } else if model.isOracleSession(id) {
            model.revealOracle?(id)
        } else {
            model.collapseOracleDock?()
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
                try await model.answerQuestion(question, answer)
                reply.draft = ""
            } catch {
                reply.failure = error.localizedDescription
            }
        }
    }
}
