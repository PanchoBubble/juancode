import Foundation
import Observation
import JuancodeCore
import JuancodeWire

/// Write-ahead UI receipts. An unconfirmed attempt stays held across reloads; the
/// user inspects the session instead of risking a second input submission.
@MainActor @Observable final class WorkspaceReplyStore {
    struct Receipt: Codable, Equatable {
        var answer: String
        var state: String
        var error: String?
    }
    static let shared = WorkspaceReplyStore()
    private let defaults: UserDefaults
    private let key = "workspace.decisionReplies"
    private(set) var receipts: [String: Receipt]
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        receipts = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Receipt].self, from: $0) } ?? [:]
    }
    private func save() { defaults.set(try? JSONEncoder().encode(receipts), forKey: key) }
    func reserve(_ id: String, answer: String) -> Bool {
        guard receipts[id].map({ $0.state == "refused" }) ?? true, !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        receipts[id] = Receipt(answer: answer, state: "submitting")
        save()
        return true
    }
    /// `refused` means nothing was submitted: the typed answer is kept and may be sent again.
    func finish(_ id: String, recorded: Bool, refused: Bool = false, error: String? = nil) {
        guard var receipt = receipts[id] else { return }
        receipt.state = recorded ? "recorded" : (refused ? "refused" : "uncertain")
        receipt.error = error
        receipts[id] = receipt
        save()
    }
}

extension QuestionItem {
    var replyID: String {
        if case .prose = source, let sessionId {
            return AgentMapQuestion.proseId(sessionId: sessionId, at: askedAt)
        }
        return id
    }

    var submitting: Bool {
        if case let .handoff(h) = source { return h.delivery == .submitting }
        return false
    }

    @MainActor func current(in model: AppModel) -> Bool {
        switch source {
        case .handoff:
            return model.assistantQuestions.contains {
                $0.id == id && $0.isQuestion && $0.source.sessionId == sessionId && $0.delivery != .submitting
            }
        case .prose:
            return sessionId.flatMap { model.proseQuestions[$0]?.at } == askedAt
        case .terminal:
            return false
        }
    }
}

extension WorkspaceReplyStore {
    func held(_ id: String) -> Receipt? {
        receipts[id].flatMap { $0.state == "refused" ? nil : $0 }
    }

    func submit(_ item: QuestionItem, answer: String, saveNote: Bool, model: AppModel) async -> Bool {
        let id = item.replyID
        guard !item.submitting, item.current(in: model), let asker = item.sessionId,
              let project = model.sessions.first(where: { $0.id == asker })?.cwd,
              reserve(id, answer: answer) else { return false }
        do {
            switch item.source {
            case let .handoff(question):
                if WorkspaceReplyModal.isWorkspace(question) {
                    try await WorkspaceDecisionClient().reply(id: id, project: project,
                        answer: model.replyText(answer, to: asker, saveNote: saveNote))
                } else {
                    try await model.answerQuestion(question, answer, saveNote: saveNote)
                }
            case .prose:
                try await model.answerProseQuestion(asker, answer, saveNote: saveNote, askedAt: item.askedAt)
            case .terminal:
                return false
            }
            finish(id, recorded: true)
            return true
        } catch {
            let refused = (error as? WorkspaceDecisionClient.Failure)?.retryable == true
                || error is AppModel.ReplyBlocked
            finish(id, recorded: false, refused: refused, error: error.localizedDescription)
            return false
        }
    }
}
