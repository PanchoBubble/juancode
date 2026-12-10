import JuancodeWire
import MarkdownUI
import SwiftUI

/// The Mac's Needs you panel (`NeedsYouPanel.swift`) on the phone, in its order: chain_ask
/// questions, then sessions waiting at a prompt. Questions are answered here with the frame
/// the Mac uses. Assistant approvals and dispatches stay on the Mac (juancode-a4u7.4).
/// shortcut: the Mac's prose questions (a finished turn that asked in prose) are left out:
/// they are read from each idle session's last reply in the desktop's memory, not served.
struct NeedsYouView: View {
    let core: RemoteCore
    let open: (String) -> Void

    var body: some View {
        let questions = core.openQuestions
        let waiting = core.waitingSessions
        List {
            if !questions.isEmpty {
                Section("Questions") {
                    ForEach(questions) { q in
                        NavigationLink {
                            QuestionView(core: core, questionId: q.id, open: open)
                        } label: {
                            row(title: "\(core.sessions.first { $0.id == q.source.sessionId }?.title ?? "A session") asks",
                                why: firstLine(q.questionText), dot: Tok.blue, ms: q.createdAt)
                        }
                    }
                }
            }
            if !waiting.isEmpty {
                Section("Waiting in the terminal") {
                    ForEach(waiting, id: \.id) { s in
                        Button { open(s.id) } label: {
                            row(title: s.title, why: "Waiting for your answer in the terminal", dot: Tok.blue, ms: s.updatedAt)
                        }
                    }
                }
            }
        }
        .overlay {
            if questions.isEmpty && waiting.isEmpty {
                ContentUnavailableView("Nothing needs you", systemImage: "checkmark.circle",
                                       description: Text(core.connected ? "Questions and waiting sessions show up here." : "Not connected."))
            }
        }
    }

    private func row(title: String, why: String, dot: Color, ms: Int?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(dot).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(Tok.text).lineLimit(2)
                if !why.isEmpty { Text(why).font(.caption).foregroundStyle(Tok.secondary).lineLimit(2) }
            }
            Spacer(minLength: 4)
            if let ms, ms > 0 {
                Text(Date(timeIntervalSince1970: Double(ms) / 1000), style: .relative)
                    .font(.caption2).foregroundStyle(Tok.secondary)
            }
        }
    }

    private func firstLine(_ s: String) -> String { String(s.prefix { $0 != "\n" }) }
}

/// One chain_ask question: its text as markdown, the asker's options as buttons (the
/// recommended one prominent), or a typed answer. Answering closes the handoff, which the
/// core queues to the asking session, exactly as the Mac's Questions window does.
struct QuestionView: View {
    let core: RemoteCore
    let questionId: String
    let open: (String) -> Void
    @State private var text = ""
    @State private var sent: String?
    @Environment(\.dismiss) private var dismiss

    private var question: ChainHandoff? { core.handoffs.handoffs.first { $0.id == questionId } }

    var body: some View {
        ScrollView {
            if let q = question {
                let options = q.questionOptions
                VStack(alignment: .leading, spacing: 14) {
                    Markdown(askText(q, options: options)).markdownTheme(.gitHub.text { ForegroundColor(Tok.text) })
                        .textSelection(.enabled)
                    if !q.isOpen {
                        Label("Answered: \(q.closureReason ?? "")", systemImage: "checkmark.circle").foregroundStyle(.green)
                    } else {
                        ForEach(Array(options.enumerated()), id: \.offset) { i, option in
                            let recommended = q.summary.contains("\(i + 1). \(option) (recommended)")
                            Button { send(option) } label: {
                                Text(recommended ? "\(option) (recommended)" : option)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(recommended ? AnyPrimitiveButtonStyle(.borderedProminent) : AnyPrimitiveButtonStyle(.bordered))
                        }
                        HStack {
                            TextField(options.isEmpty ? "Your answer" : "Or type an answer", text: $text, axis: .vertical)
                                .textFieldStyle(.roundedBorder)
                            Button("Send") { send(text) }
                                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .disabled(sent != nil)
                        if let error = core.answerErrors[q.id] {
                            Text("The Mac refused: \(error)").font(.caption).foregroundStyle(Tok.waiting)
                        } else if let sent {
                            Label("Sending “\(sent)”…", systemImage: "paperplane").font(.caption).foregroundStyle(Tok.secondary)
                        }
                    }
                    if let id = q.source.sessionId, core.sessions.contains(where: { $0.id == id }) {
                        Button("Open session") { open(id) }
                    }
                }
                .padding()
            } else {
                ContentUnavailableView("Question gone", systemImage: "questionmark.bubble")
            }
        }
        .navigationTitle("Question")
        .navigationBarTitleDisplayMode(.inline)
        .task { core.loadHandoff(questionId) }
        .onChange(of: core.answerErrors[questionId]) { _, error in if error != nil { sent = nil } }
        .onChange(of: question?.isOpen) { _, isOpen in if isOpen == false, sent != nil { dismiss() } }
    }

    /// The option lines become buttons; the rest is the ask (as the Mac's `QuestionItem`).
    private func askText(_ q: ChainHandoff, options: [String]) -> String {
        let ask = q.questionText.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            return !options.indices.contains { line.hasPrefix("\($0 + 1). \(options[$0])") }
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return ask.isEmpty ? q.questionText : ask
    }

    private func send(_ answer: String) {
        let answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty, sent == nil else { return }
        sent = answer
        core.answer(question: questionId, answer)
    }
}

/// `.buttonStyle` takes one concrete type; this lets a row pick prominent or plain.
struct AnyPrimitiveButtonStyle: PrimitiveButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: PrimitiveButtonStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

extension RemoteCore {
    /// `AppModel.assistantQuestions`: open chain_ask questions whose asker is a live row in an active chain.
    var openQuestions: [ChainHandoff] {
        let ids = Set(sessions.map(\.id))
        return handoffs.handoffs.filter { q in
            q.isQuestion && q.isOpen && q.source.sessionId.map(ids.contains) == true && chains[q.chainSlug]?.isActive == true
        }.sorted { $0.createdAt < $1.createdAt }
    }

    /// `AppModel.assistantWaitingSessions`: live sessions at a prompt that did not ask through chain_ask.
    var waitingSessions: [SessionMeta] {
        let askers = Set(openQuestions.compactMap(\.source.sessionId))
        return sessions.filter { $0.status == .running && !$0.dormant && isWaiting($0) && !askers.contains($0.id) }
    }

    /// What the dock badges: every Needs you entry the phone can see without the Assistant.
    var needsYouCount: Int { openQuestions.count + waitingSessions.count }
}
