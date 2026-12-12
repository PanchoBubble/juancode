import Foundation

/// The daemon's `stuck` frame (juancode-1vo0): an advisory that a session is going
/// nowhere. Unsolicited and advisory only; the sidecar mirrors it in native-events.ts.
public struct StuckAdvisory: Equatable, Sendable {
    public enum Kind: String, Sendable { case `repeat`, stall, undelivered }

    public var sessionId: String
    public var kind: Kind

    /// A stuck agent, as opposed to `undelivered`, which is a stuck delivery to one
    /// (the map already shows that as a failed prompt delivery).
    public var agentIsStuck: Bool { kind != .undelivered }

    /// Nil for a frame missing its session or carrying a kind this build does not know.
    public init?(frame body: [String: Any]) {
        guard let id = body["sessionId"] as? String, !id.isEmpty,
              let raw = body["kind"] as? String, let kind = Kind(rawValue: raw) else { return nil }
        self.sessionId = id
        self.kind = kind
    }
}
