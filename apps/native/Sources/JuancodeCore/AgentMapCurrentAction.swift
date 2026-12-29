import Foundation

/// A pebble's latest tool, from a bounded recent read of its transcript (juancode-l4im.23).
/// Carries the tool's name, a short target (a file name, a command's first words, at most
/// 32 characters) and when it was called: never its full arguments or output.
///
/// Rule (docs/design/agents-at-work/README.md, 'Current action'): "Running Edit" only
/// for a call still open in the session's live turn; otherwise "Last tool · Edit".
public struct MapCurrentAction: Equatable, Sendable {
    public var tool: String
    public var running: Bool
    public var atMs: Int?
    /// What the call works on, already cut to `targetLimit`: never the whole input.
    public var target: String?

    public init(tool: String, running: Bool, atMs: Int?, target: String? = nil) {
        self.tool = tool
        self.running = running
        self.atMs = atMs
        self.target = target
    }

    /// One `/messages` row. Its text is read only for the call's short target and dropped.
    public struct Record: Decodable, Equatable, Sendable {
        public var role: String
        public var tool: String?
        public var atMs: Int?
        public var target: String?
        /// The row's transcript sequence number: a follower with this one has nothing to read.
        public var seq: UInt64?

        public init(role: String, tool: String? = nil, atMs: Int? = nil, target: String? = nil, seq: UInt64? = nil) {
            self.seq = seq
            self.role = role
            self.tool = tool
            self.atMs = atMs
            self.target = target
        }

        private enum CodingKeys: String, CodingKey { case role, tool, atMs, text, seq }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            role = try c.decode(String.self, forKey: .role)
            tool = try c.decodeIfPresent(String.self, forKey: .tool)
            seq = try c.decodeIfPresent(UInt64.self, forKey: .seq)
            atMs = try c.decodeIfPresent(Int.self, forKey: .atMs)
            target = role == "toolCall" ? (try? c.decodeIfPresent(String.self, forKey: .text)).flatMap { $0 }
                .flatMap(MapCurrentAction.target(input:)) : nil
        }
    }

    public static let targetLimit = 32

    /// The daemon's `toolRecords` frame (juancode-m3mt.21): a session's recent rows, pushed
    /// when a transcript batch moves them, in the `/messages` row shape. Nil when malformed.
    public static func records(frame body: [String: Any]) -> (sessionId: String, records: [Record])? {
        guard let id = body["sessionId"] as? String, !id.isEmpty, let rows = body["records"] as? [Any],
              let data = try? JSONSerialization.data(withJSONObject: rows),
              let records = try? JSONDecoder().decode([Record].self, from: data) else { return nil }
        return (id, records)
    }

    /// A tool call's input (JSON) cut to what it works on: a path's file name, a command's
    /// first line, a pattern, a URL's host. Nil for anything else.
    public static func target(input: String) -> String? {
        guard let data = input.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func str(_ k: String) -> String? {
            if let s = o[k] as? String { return s }
            if let a = o[k] as? [String] { return a.last }  // codex: ["bash", "-lc", "bd ready"]
            return nil
        }
        let raw: String?
        if let path = str("file_path") ?? str("notebook_path") ?? str("path") {
            raw = (path as NSString).lastPathComponent
        } else if let cmd = str("command") ?? str("cmd") {
            raw = cmd.split(separator: "\n").first.map(String.init)
        } else if let url = str("url") {
            raw = URL(string: url)?.host ?? url
        } else {
            raw = str("pattern") ?? str("query") ?? str("description")
        }
        let flat = raw?.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
        guard !flat.isEmpty else { return nil }
        return flat.count > targetLimit ? String(flat.prefix(targetLimit - 1)) + "…" : flat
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
        return MapCurrentAction(tool: call.tool!, running: live && !prose && results < calls, atMs: call.atMs,
                                target: call.target)
    }

    /// "Running Edit", or "Last tool · Edit · 4m" with the call's age when it is known.
    public func label(now: Date = Date()) -> String {
        if running { return "Running \(tool)" }
        return (["Last tool · \(tool)"] + [atMs.map { SessionDateFormat.age(msSinceEpoch: $0, now: now) }].compactMap { $0 })
            .joined(separator: " · ")
    }

    /// "Edit SidebarChainRow.swift · 2m" for an open call, "thinking · 12s" after a finished one.
    public func cue(now: Date = Date()) -> String {
        let what = running ? ([tool] + [target].compactMap { $0 }).joined(separator: " ") : "thinking"
        return ([what] + [atMs.map { MapLiveCue.elapsed(sinceMs: $0, now: now) }].compactMap { $0 }).joined(separator: " · ")
    }
}

/// The one-line cue under a pebble and in the LIVE NOW strip (juancode-tsoj.4).
public enum MapLiveCue {
    /// "12s", "2m", "3h": a running clock, seconds first.
    public static func elapsed(sinceMs ms: Int, now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince1970 - Double(ms) / 1000))
        return s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m" : "\(s / 3600)h"
    }

    /// What a pebble is doing, nil when it has nothing to say (needs you shows its question).
    /// - action: its latest tool from a live read, nil before one answered.
    /// - updatedAtMs: when its row last changed, for an idle pebble's age.
    public static func text(_ s: MapSession, action: MapCurrentAction?, updatedAtMs: Int?, now: Date = Date()) -> String? {
        switch s.status.state {
        case .working: action?.cue(now: now) ?? "working"
        case .starting: action.map { $0.cue(now: now) } ?? "queued"
        case .stalled: "stalled" + (updatedAtMs.map { " " + elapsed(sinceMs: $0, now: now) } ?? "")
        case .failed: s.exitCode.map { "exit \($0)" } ?? "failed"
        case .idle: updatedAtMs.map { "idle " + elapsed(sinceMs: $0, now: now) } ?? "idle"
        case .needsYou, .done, .exited: nil
        }
    }

    /// States the "Live only" filter keeps a group for. An acknowledged failure is already idle.
    public static let liveStates: Set<MapState> = [.working, .starting, .needsYou, .stalled, .failed]

    /// "Live only": whether a top-level group (its pebble ids) shows.
    public static func keeps(_ sessions: [String], states: [String: MapState]) -> Bool {
        sessions.contains { states[$0].map(liveStates.contains) == true }
    }
}
