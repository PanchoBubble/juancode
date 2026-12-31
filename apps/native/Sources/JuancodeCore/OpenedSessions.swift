import Foundation

/// When the owner last had each session open, kept across launches so finished work nobody has
/// looked at stays in Active (`WorkLane`). Compared with the session's own last activity, so a turn
/// that ended while the app was closed counts too.
public struct OpenedSessions: Codable, Equatable, Sendable {
    public static let defaultsKey = "agentMap.openedSessions"

    /// Everything up to here counts as seen (ms): the first launch that kept track, or the last "Mark all read".
    public private(set) var since: Int
    private var at: [String: Int] = [:]
    /// When each session was last opened while unseen. Optional so records saved before it still decode.
    private var rested: [String: Int]?

    public init(since: Int) { self.since = since }

    public mutating func open(_ ids: some Sequence<String>, at ms: Int,
                              lastActivity: (String) -> Int? = { _ in nil }) {
        for id in ids {
            if let last = lastActivity(id), isUnseen(id, lastActivity: last) { rested = (rested ?? [:]).merging([id: ms]) { max($0, $1) } }
            at[id] = max(at[id] ?? 0, ms)
        }
    }

    /// "Mark all read". What opening already kept in Active keeps its rest period.
    public mutating func seeAll(at ms: Int) {
        since = ms
        at = [:]
    }

    /// Opening unseen work restarts its rest period from here, so the open alone never moves its card.
    public func restsFrom(_ id: String) -> Int { rested?[id] ?? 0 }

    /// Whether `id` did something after the owner last had it open.
    public func isUnseen(_ id: String, lastActivity: Int) -> Bool {
        lastActivity > max(at[id] ?? 0, since)
    }

    /// The stored record, or one that starts now and is saved at once, so `since` holds from here on.
    public static func load(from defaults: UserDefaults, now: Int) -> OpenedSessions {
        if let data = defaults.data(forKey: defaultsKey),
           let stored = try? JSONDecoder().decode(OpenedSessions.self, from: data) { return stored }
        let fresh = OpenedSessions(since: now)
        fresh.save(to: defaults)
        return fresh
    }

    public func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}
