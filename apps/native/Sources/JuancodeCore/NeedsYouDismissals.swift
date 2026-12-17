import Foundation

/// Client-side Skip / Ignore dismissals for Needs you items:
/// `chain_ask` handoff questions, detected prose questions, and `waiting_input` terminal episodes.
///
/// Handoff and prose dismissals persist across relaunches (via `UserDefaults`) with bounded
/// retention; waiting-input dismissals are per-episode and clear automatically once the session
/// leaves `.waitingInput`. Nothing here writes to any PTY or mutates daemon handoffs.
public struct NeedsYouDismissals: Equatable, Sendable {
    public static let defaultsKey = "needsYou.dismissals.v1"
    public static let maxHandoffs = 500
    public static let maxProse = 200

    public struct ProseEntry: Codable, Equatable, Sendable {
        public var signature: String
        public var dismissedAt: Int

        public init(signature: String, dismissedAt: Int) {
            self.signature = signature
            self.dismissedAt = dismissedAt
        }
    }

    /// Ignored `chain_ask` handoff id → timestamp (ms) when dismissed.
    public private(set) var handoffIds: [String: Int]
    /// Ignored prose question per session id → deterministic signature + timestamp (ms).
    public private(set) var prose: [String: ProseEntry]
    /// Sessions whose current `.waitingInput` episode is ignored (in-memory only;
    /// cleared automatically when the session leaves `.waitingInput`).
    public private(set) var waitingSessions: Set<String>

    public init(
        handoffIds: [String: Int] = [:],
        prose: [String: ProseEntry] = [:],
        waitingSessions: Set<String> = []
    ) {
        self.handoffIds = handoffIds
        self.prose = prose
        self.waitingSessions = waitingSessions
        prune()
    }

    /// Deterministic 64-bit FNV-1a hex signature for a prose question set (and optional reply).
    /// Stable across app relaunches (unlike `Hasher`), compact in `UserDefaults`, and distinct
    /// when a later turn produces a different question or reply.
    public static func proseSignature(questions: [String], reply: String = "") -> String {
        let q = questions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !q.isEmpty else { return "" }
        let r = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = r.isEmpty ? q : "\(q)\u{0}\(r)"
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    // MARK: - Chain handoff questions

    public func isHandoffIgnored(_ id: String) -> Bool {
        handoffIds[id] != nil
    }

    @discardableResult
    public mutating func ignoreHandoff(_ id: String, nowMs: Int = Int(Date().timeIntervalSince1970 * 1000)) -> Bool {
        guard !id.isEmpty else { return false }
        let changed = handoffIds[id] == nil
        handoffIds[id] = nowMs
        pruneHandoffs()
        return changed
    }

    // MARK: - Prose questions

    public func isProseIgnored(sessionId: String, questions: [String], reply: String = "") -> Bool {
        guard let entry = prose[sessionId] else { return false }
        let sig = Self.proseSignature(questions: questions, reply: reply)
        return !sig.isEmpty && entry.signature == sig
    }

    @discardableResult
    public mutating func ignoreProse(
        sessionId: String,
        questions: [String],
        reply: String = "",
        nowMs: Int = Int(Date().timeIntervalSince1970 * 1000)
    ) -> Bool {
        let sig = Self.proseSignature(questions: questions, reply: reply)
        guard !sessionId.isEmpty, !sig.isEmpty else { return false }
        let changed = prose[sessionId]?.signature != sig
        prose[sessionId] = ProseEntry(signature: sig, dismissedAt: nowMs)
        pruneProse()
        return changed
    }

    /// Clear a session's prose dismissal when it starts a new turn (`.busy`), so a future
    /// turn's prose question surfaces even if it repeats the same wording.
    @discardableResult
    public mutating func clearProse(sessionId: String) -> Bool {
        prose.removeValue(forKey: sessionId) != nil
    }

    // MARK: - Waiting terminal sessions

    public func isWaitingIgnored(_ sessionId: String) -> Bool {
        waitingSessions.contains(sessionId)
    }

    @discardableResult
    public mutating func ignoreWaiting(sessionId: String) -> Bool {
        guard !sessionId.isEmpty else { return false }
        return waitingSessions.insert(sessionId).inserted
    }

    /// Clear a session's waiting-episode dismissal once it leaves `.waitingInput`.
    @discardableResult
    public mutating func clearWaiting(sessionId: String) -> Bool {
        waitingSessions.remove(sessionId) != nil
    }

    // MARK: - Persistence & bounded pruning

    private struct Persisted: Codable {
        var handoffIds: [String: Int]
        var prose: [String: ProseEntry]
    }

    public func encoded() -> Data? {
        try? JSONEncoder().encode(Persisted(handoffIds: handoffIds, prose: prose))
    }

    public static func decode(_ data: Data?) -> NeedsYouDismissals {
        guard let data, let saved = try? JSONDecoder().decode(Persisted.self, from: data) else {
            return NeedsYouDismissals()
        }
        return NeedsYouDismissals(handoffIds: saved.handoffIds, prose: saved.prose)
    }

    public static func load(from defaults: UserDefaults = .standard, key: String = defaultsKey) -> NeedsYouDismissals {
        decode(defaults.data(forKey: key))
    }

    public func save(to defaults: UserDefaults = .standard, key: String = defaultsKey) {
        if handoffIds.isEmpty && prose.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = encoded() {
            defaults.set(data, forKey: key)
        }
    }

    private mutating func prune() {
        pruneHandoffs()
        pruneProse()
    }

    private mutating func pruneHandoffs() {
        guard handoffIds.count > Self.maxHandoffs else { return }
        let keep = handoffIds.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.prefix(Self.maxHandoffs)
        handoffIds = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }

    private mutating func pruneProse() {
        guard prose.count > Self.maxProse else { return }
        let keep = prose.sorted { ($0.value.dismissedAt, $0.key) > ($1.value.dismissedAt, $1.key) }.prefix(Self.maxProse)
        prose = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }
}
