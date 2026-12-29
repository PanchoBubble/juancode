import Foundation

/// When the owner last had each session open, kept across launches so finished work nobody has
/// looked at stays in Active (`WorkLane`). Compared with the session's own last activity, so a turn
/// that ended while the app was closed counts too.
public struct OpenedSessions: Codable, Equatable, Sendable {
    public static let defaultsKey = "agentMap.openedSessions"

    /// Everything up to here counts as seen (ms): the first launch that kept track, or the last "Mark all read".
    public private(set) var since: Int
    private var at: [String: Int] = [:]

    public init(since: Int) { self.since = since }

    public mutating func open(_ ids: some Sequence<String>, at ms: Int) {
        for id in ids { at[id] = max(at[id] ?? 0, ms) }
    }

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
