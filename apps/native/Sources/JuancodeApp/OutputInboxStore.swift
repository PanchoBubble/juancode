import Foundation
import Observation
import JuancodeCore

/// Retained across panel mounts; a reload resumes only read acknowledgements, never replies.
@MainActor @Observable final class OutputInboxStore {
    static let shared = OutputInboxStore()
    private let defaults: UserDefaults
    private let key = "workspace.outputReadTransaction"
    private(set) var transaction: OutputReadTransaction?
    private(set) var committing = false
    var error: String?
    @ObservationIgnored private var commitTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledID: UUID?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        transaction = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(OutputReadTransaction.self, from: $0) }
    }
    func stage(_ items: [AttentionItem], now: Date = Date()) {
        guard !committing, items.contains(where: \.isUnreadResult) else { return }
        let next = OutputReadTransaction(items: items, now: now, extending: transaction)
        commitTask?.cancel()
        commitTask = nil
        scheduledID = nil
        defaults.set(try? JSONEncoder().encode(next), forKey: key)
        transaction = next
        error = nil
    }
    func undo() {
        guard !committing else { return }
        commitTask?.cancel()
        commitTask = nil
        scheduledID = nil
        defaults.removeObject(forKey: key)
        transaction = nil
    }
    /// A view may disappear during Undo's window. Keep this bounded acknowledgement
    /// task in the store so switching panels does not postpone a read indefinitely.
    func scheduleCommit(items: @escaping () -> [AttentionItem],
                        acknowledge: @escaping (String) async throws -> Void) {
        guard let snapshot = transaction, commitTask == nil else { return }
        scheduledID = snapshot.id
        commitTask = Task {
            await commit(items: items, acknowledge: acknowledge)
            if scheduledID == snapshot.id {
                commitTask = nil
                scheduledID = nil
            }
        }
    }

    func commit(items: () -> [AttentionItem], acknowledge: (String) async throws -> Void) async {
        guard let snapshot = transaction, !committing else { return }
        let delay = max(0, snapshot.expires.timeIntervalSinceNow)
        await Nap.ms(Int(delay * 1000))
        guard !Task.isCancelled, !committing, transaction?.id == snapshot.id else { return }
        committing = true
        defer { committing = false; defaults.removeObject(forKey: key); transaction = nil }
        do {
            for version in snapshot.versions {
                guard let item = items().first(where: { $0.id == version.id }),
                      item.isUnreadResult, snapshot.contains(item) else { continue }
                try await acknowledge(item.id)
            }
        } catch { self.error = error.localizedDescription }
    }
}
