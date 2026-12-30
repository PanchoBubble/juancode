import Foundation
import Observation
import JuancodeCore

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
