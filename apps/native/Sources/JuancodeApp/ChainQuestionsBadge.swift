import SwiftUI
import JuancodeCore

enum ChainQuestionsScope: Hashable, Identifiable {
    case toolbar
    case chain(String)

    var id: Self { self }
}

struct ChainQuestionsBadge: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let count = model.toolbarQuestions.count
        if count > 0 {
            Button {
                model.chainQuestionsScope = .toolbar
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

struct ChainQuestionsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let scope: ChainQuestionsScope

    private var questions: [ChainHandoff] {
        switch scope {
        case .toolbar: model.toolbarQuestions
        case .chain(let slug): model.openQuestions(in: slug)
        }
    }

    var body: some View {
        let questions = questions
        VStack(spacing: 0) {
            HStack {
                Text("Questions")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .clickCursor()
            }
            .padding(20)
            Divider()
            if questions.isEmpty {
                ContentUnavailableView("You're all caught up", systemImage: "checkmark.bubble")
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        ForEach(questions) { question in
                            if question.id != questions.first?.id { Divider() }
                            ChainQuestionReply(question: question)
                        }
                    }
                    .padding(20)
                }
            }
        }
        .frame(width: 640, height: 460)
    }
}

private struct ChainQuestionReply: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let question: ChainHandoff
    @State private var draft = ""
    @State private var sending = false
    @State private var failure: String?

    private var asker: SessionMeta? {
        model.sessions.first { $0.id == question.source.sessionId }
    }

    var body: some View {
        let asker = asker
        let options = question.questionOptions
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Label(asker?.title ?? "Session unavailable", systemImage: "terminal")
                    .font(.headline)
                    .lineLimit(2)
                Spacer()
                if let asker {
                    Button("Open session") { openSession(asker.id) }
                        .controlSize(.small)
                        .clickCursor()
                }
            }

            Text(question.summary.hasPrefix("❓ ") ? String(question.summary.dropFirst(2)) : question.summary)
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)

            if !options.isEmpty {
                HStack(spacing: 6) {
                    ForEach(options.indices, id: \.self) { index in
                        Button("Use option \(index + 1)") { draft = options[index] }
                            .controlSize(.small)
                            .help(options[index])
                            .accessibilityHint("Fills the reply with \(options[index])")
                            .clickCursor()
                    }
                }
                .disabled(sending)
            }

            HStack(alignment: .bottom, spacing: 8) {
                TextField("Write a reply…", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...5)
                    .accessibilityLabel("Reply to \(asker?.title ?? "session")")
                    .disabled(sending)
                Button(sending ? "Sending…" : "Send reply", action: send)
                    .buttonStyle(.borderedProminent)
                    .disabled(sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .clickCursor()
            }

            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func openSession(_ id: String) {
        let member = ChainMemberRef(kind: .session, ref: id)
        dismiss()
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
        let answer = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sending, !answer.isEmpty else { return }
        sending = true
        failure = nil
        Task {
            defer { sending = false }
            do {
                try await model.answerQuestion(question, answer)
                draft = ""
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
