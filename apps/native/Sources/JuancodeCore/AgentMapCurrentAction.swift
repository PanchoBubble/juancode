import Foundation

/// A pebble's latest tool, from a bounded recent read of its transcript (juancode-l4im.23).
/// Read for the hovered or selected session only, never for every pebble. Carries the
/// tool's name and when it was called: never its arguments or output.
///
/// Rule (docs/design/agents-at-work/README.md, 'Current action'): "Running Edit" only
/// for a call still open in the session's live turn; otherwise "Last tool · Edit".
public struct MapCurrentAction: Equatable, Sendable {
    public var tool: String
    public var running: Bool
    public var atMs: Int?

    public init(tool: String, running: Bool, atMs: Int?) {
        self.tool = tool
        self.running = running
        self.atMs = atMs
    }

    /// One `/messages` row, with its text left undecoded.
    public struct Record: Decodable, Equatable, Sendable {
        public var role: String
        public var tool: String?
        public var atMs: Int?

        public init(role: String, tool: String? = nil, atMs: Int? = nil) {
            self.role = role
            self.tool = tool
            self.atMs = atMs
        }
    }

    /// The newest tool call in `records` (oldest first), nil when there is none.
    /// - live: the session is working right now; a replay of an old turn never counts.
    public static func from(_ records: [Record], live: Bool) -> MapCurrentAction? {
        guard let i = records.lastIndex(where: { $0.role == "toolCall" && $0.tool != nil }) else { return nil }
        let call = records[i]
        // Open: no prose since the call's batch began, and fewer results than calls in it.
        let batchStart = (records[..<i].lastIndex { $0.role == "user" || $0.role == "assistant" } ?? -1) + 1
        let batch = records[batchStart...]
        let calls = batch.filter { $0.role == "toolCall" }.count
        let results = batch.filter { $0.role == "toolResult" }.count
        let prose = batch.contains { $0.role == "user" || $0.role == "assistant" }
        return MapCurrentAction(tool: call.tool!, running: live && !prose && results < calls, atMs: call.atMs)
    }

    /// "Running Edit", or "Last tool · Edit · 4m" with the call's age when it is known.
    public func label(now: Date = Date()) -> String {
        if running { return "Running \(tool)" }
        return (["Last tool · \(tool)"] + [atMs.map { SessionDateFormat.age(msSinceEpoch: $0, now: now) }].compactMap { $0 })
            .joined(separator: " · ")
    }
}
