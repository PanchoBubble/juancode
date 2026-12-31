import Foundation

/// The sidecar's design-doc routes (juancode-st5u.2, `apps/oracle-mcp/src/design-tools.ts`)
/// as the Designs panel reads them (juancode-st5u.3).

/// One `.fig` under `<project>/designs/`. `mtimeMs` moves on every save, ours or another
/// editor's: it is the panel's change signal (juancode-g6gr).
public struct DesignDoc: Decodable, Sendable, Equatable, Identifiable {
    public var path: String
    public var name: String
    public var mtimeMs: Double
    /// The juancode session that last ran a design tool on it with `fromSessionId`.
    public var sessionId: String? = nil
    public var recipientId: String? = nil
    /// The file's bytes hash; older sidecars omit it.
    public var contentHash: String? = nil
    /// "architecture" for a `model.c4` topic; a `.fig` has none.
    public var kind: String? = nil
    public var id: String { path }
    public var isArchitecture: Bool { kind == "architecture" }
}

extension DesignDoc {
    /// Whether `path` is a doc a listing of `projects` could show: under `<project>/designs/`.
    /// A worktree's copies are not, so their edit events need no relist (juancode-jx9m.9).
    public static func isListable(_ path: String, projects: [String]) -> Bool {
        projects.contains { path.hasPrefix($0.hasSuffix("/") ? $0 + "designs/" : $0 + "/designs/") }
    }
}

/// A top-level layer of a page, in design points, or a child of a top-level Section
/// (`group`), which the panel shows as one screen's states.
public struct DesignFrame: Decodable, Sendable, Equatable, Identifiable, Hashable {
    public struct Group: Decodable, Sendable, Equatable, Hashable {
        public var id: String
        public var name: String
    }
    public var id: String
    public var name: String
    public var width: Double
    public var height: Double
    public var group: Group?
    public init(id: String, name: String, width: Double, height: Double, group: Group? = nil) {
        self.id = id; self.name = name; self.width = width; self.height = height; self.group = group
    }
}

/// One screen in the Designs panel: a Section's frames, or frames named
/// "Screen / State" (or "Screen · State", "Screen - State", …), or a lone frame (one state).
public struct DesignScreen: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    /// The Section holding the states, deleted as one.
    public var sectionId: String?
    public var states: [DesignFrame]

    /// What deleting the screen removes.
    public var deleteIds: [String] { sectionId.map { [$0] } ?? states.map(\.id) }

    public func stateName(_ f: DesignFrame) -> String {
        guard states.count > 1, let (screen, state) = Self.split(f.name), screen == name else { return f.name }
        return state
    }

    /// The separators agents put between a screen and its state (juancode-3jpq).
    static let separators = [" / ", " · ", " — ", " – ", " - ", ": "]
    /// A state word that may come first: "Before · Today" is Today's "Before".
    static let leadingStates: Set<String> = ["before", "after", "now", "current", "proposed", "old", "new"]

    /// "Today · hover" → ("Today", "hover"), at the first separator; nil for a plain name.
    static func split(_ name: String) -> (screen: String, state: String)? {
        guard let r = separators.compactMap({ name.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound })
        else { return nil }
        let head = String(name[..<r.lowerBound]), tail = String(name[r.upperBound...])
        guard !head.isEmpty, !tail.isEmpty else { return nil }
        return leadingStates.contains(head.lowercased()) ? (tail, head) : (head, tail)
    }

    /// Frames in page order, grouped where they share a Section or a screen name before a
    /// separator ("Screen / State", "Screen · State", …).
    public static func group(_ frames: [DesignFrame]) -> [DesignScreen] {
        var out: [DesignScreen] = []
        var at: [String: Int] = [:]
        for f in frames {
            let prefix = split(f.name)?.screen
            let (key, name) = f.group.map { ("s:" + $0.id, $0.name) }
                ?? prefix.map { ("n:" + $0, $0) } ?? (f.id, f.name)
            if let i = at[key] { out[i].states.append(f); continue }
            at[key] = out.count
            out.append(DesignScreen(id: key, name: name, sectionId: f.group?.id, states: [f]))
        }
        // A lone "Screen · State" frame is just a frame.
        return out.map { s in
            s.states.count == 1 && s.sectionId == nil
                ? DesignScreen(id: s.states[0].id, name: s.states[0].name, sectionId: nil, states: s.states) : s
        }
    }
}

public struct DesignPage: Decodable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var frames: [DesignFrame]
    public var components: [DesignComponent]?
}

public struct DesignComponent: Decodable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var frameId: String
}

public enum DesignRoutes {
    public static func docs(_ base: URL, project: String) -> URL {
        url(base, "api/designs", ["project": project])
    }

    public static func frames(_ base: URL, path: String) -> URL {
        url(base, "api/designs/frames", ["path": path])
    }

    /// A frame's comment threads; POST to it creates one (juancode-st5u.4).
    public static func comments(_ base: URL, path: String, frame: String) -> URL {
        url(base, "api/designs/comments", ["path": path, "frame": frame])
    }

    /// Whether the sidecar has the live canvas page, and why not (juancode-wq6i.12).
    public static func canvas(_ base: URL) -> URL { base.appendingPathComponent("api/designs/canvas") }

    /// Server-sent design events (juancode-r9e3.1).
    public static func events(_ base: URL) -> URL { base.appendingPathComponent("api/designs/events") }

    /// A doc's design chat; `chat/draft`, `chat/send` and `chat/delivery` under it (juancode-r9e3.4).
    public static func chat(_ base: URL, path: String) -> URL { url(base, "api/designs/chat", ["path": path]) }
    public static func chatAction(_ base: URL, _ action: String) -> URL {
        base.appendingPathComponent("api/designs/chat/\(action)")
    }

    /// POST {path, sessionId}: the owner links a doc to a session (juancode-khpn.7).
    public static func linkSession(_ base: URL) -> URL { base.appendingPathComponent("api/designs/session") }

    public static func deleteFrames(_ base: URL) -> URL { base.appendingPathComponent("api/designs/frames/delete") }

    public static func newComment(_ base: URL) -> URL { base.appendingPathComponent("api/designs/comments") }
    public static func updateComment(_ base: URL) -> URL { base.appendingPathComponent("api/designs/comments/update") }

    /// `version` (the doc's `mtimeMs`) only busts caches; the sidecar ignores it.
    public static func png(_ base: URL, path: String, frame: String, scale: Double, version: Double) -> URL {
        url(base, "api/designs/frame.png",
            ["path": path, "id": frame, "scale": String(format: "%.2f", scale),
             "v": String(format: "%.0f", version)])
    }

    /// A render scale that gives about `pixels` across, within the sidecar's (0, 4].
    public static func scale(fitting pixels: Double, width: Double) -> Double {
        guard width > 0 else { return 1 }
        return min(4, max(0.05, pixels / width))
    }

    private static func url(_ base: URL, _ path: String, _ query: [String: String]) -> URL {
        var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        c.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        // `+` in a path would read back as a space on the server.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }
}

/// A rectangle in frame-local design points; 0 × 0 for a pin.
public struct DesignRegion: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public var isPin: Bool { width == 0 && height == 0 }
}

/// A comment thread on a frame (juancode-st5u.4). The text lives in the .fig as a core
/// comment; the region and the layers inside it in the sidecar's side store.
public struct DesignComment: Decodable, Sendable, Equatable, Identifiable {
    public struct Reply: Decodable, Sendable, Equatable, Identifiable {
        public var id: String
        public var author: String
        public var text: String
    }
    public var id: String
    public var text: String
    public var author: String
    public var resolved: Bool
    public var region: DesignRegion
    public var nodeIds: [String]
    public var replies: [Reply]
}

/// A change to a design doc, pushed by the sidecar per edit (juancode-r9e3.1,
/// `apps/oracle-mcp/src/design-events.ts`) over `GET /api/designs/events`.
public struct DesignEvent: Decodable, Sendable, Equatable {
    public struct Node: Decodable, Sendable, Equatable {
        public var id: String
        public var frameId: String
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double
    }
    /// edit, comment or chat.
    public var kind: String
    public var path: String
    public var mtimeMs: Double?
    /// Touched top-level frames; empty means the whole doc.
    public var frames: [String]
    public var nodes: [Node]
    /// False when the frame list is unchanged (an in-frame edit); nil from an older sidecar.
    public var relist: Bool?
    public var sessionId: String?
    public var tool: String?
    public var summary: String?
    public var at: Double

    /// The event in one SSE `data:` line, or nil for any other line.
    public static func parse(sseLine line: String) -> DesignEvent? {
        guard line.hasPrefix("data:") else { return nil }
        return try? JSONDecoder().decode(DesignEvent.self, from: Data(line.dropFirst(5).utf8))
    }
}

/// A pin of an owner message in the design chat (juancode-r9e3.4): a draft until Send makes
/// it a core comment (`commentId`). `quote` marks a follow-up on an earlier pin's thread.
public struct DesignChatPin: Codable, Sendable, Equatable, Identifiable {
    public var key: String
    public var frameId: String
    public var region: DesignRegion
    public var nodeIds: [String]
    public var text: String
    public var commentId: String?
    public var quote: Bool?
    /// draft, open, addressed or question; derived by the sidecar.
    public var state: String?
    public var id: String { key }
    public init(key: String, frameId: String, region: DesignRegion, nodeIds: [String] = [], text: String,
                commentId: String? = nil, quote: Bool? = nil, state: String? = nil) {
        self.key = key; self.frameId = frameId; self.region = region; self.nodeIds = nodeIds
        self.text = text; self.commentId = commentId; self.quote = quote; self.state = state
    }
}

/// One line of a doc's design chat: the owner's message (`owner`), the agent's reply
/// (`agent`) or a run of its edits (`edit`).
public struct DesignChatEntry: Decodable, Sendable, Equatable, Identifiable {
    public struct AgentPin: Decodable, Sendable, Equatable {
        public var commentId: String
        public var status: String
        public var note: String?
    }
    public var kind: String
    public var id: String
    public var turn: Int?
    public var at: Double
    public var text: String
    /// owner: the session it went to; agent / edit: who wrote it.
    public var to: String?
    public var sessionId: String?
    /// owner: draft, sending, delivered or failed.
    public var state: String?
    public var reason: String?
    public var pins: [DesignChatPin]
    public var replies: [AgentPin]
    /// edit: frames touched, pins addressed, what changed.
    public var frames: [String]
    public var nodes: [DesignEvent.Node]
    public var edited: [String]
    public var summary: String?
    public var likely: Bool
    public var count: Int

    enum CodingKeys: String, CodingKey {
        case kind, id, turn, at, text, to, sessionId, state, reason, pins, frames, nodes, summary, likely, count
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind)
        id = try c.decode(String.self, forKey: .id)
        turn = try c.decodeIfPresent(Int.self, forKey: .turn)
        at = try c.decode(Double.self, forKey: .at)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        to = try c.decodeIfPresent(String.self, forKey: .to)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        state = try c.decodeIfPresent(String.self, forKey: .state)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        // `pins` differs per kind: owner pins, the agent's per-pin status, an edit's comment ids.
        pins = kind == "owner" ? try c.decodeIfPresent([DesignChatPin].self, forKey: .pins) ?? [] : []
        replies = kind == "agent" ? try c.decodeIfPresent([AgentPin].self, forKey: .pins) ?? [] : []
        edited = kind == "edit" ? try c.decodeIfPresent([String].self, forKey: .pins) ?? [] : []
        frames = try c.decodeIfPresent([String].self, forKey: .frames) ?? []
        nodes = try c.decodeIfPresent([DesignEvent.Node].self, forKey: .nodes) ?? []
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        likely = try c.decodeIfPresent(Bool.self, forKey: .likely) ?? false
        count = try c.decodeIfPresent(Int.self, forKey: .count) ?? 1
    }
}

/// POST /api/designs/chat/send's answer: the sent message and the text for the agent's pty.
public struct DesignChatSent: Decodable, Sendable {
    public var entry: DesignChatEntry
    public var prompt: String
}

/// Tracks which design docs have been reviewed (`seen[path] = mtimeMs`) and which projects
/// have completed their initial baseline load. The first successful fetch for a project seeds
/// pre-existing `.fig` docs as seen so existing repos don't flood badges on launch, while any
/// `.fig` created or updated afterward counts as unseen until opened (`markSeen`).
public struct DesignSeenState: Sendable, Equatable {
    public private(set) var seen: [String: Double]
    public private(set) var baselinedProjects: Set<String>
    /// Each seen doc's `contentHash` at that time: a git checkout that rewrites unchanged bytes
    /// moves `mtimeMs` but not the hash, so the doc stays seen.
    public private(set) var seenHashes: [String: String]

    public init(seen: [String: Double] = [:], baselinedProjects: Set<String> = [], seenHashes: [String: String] = [:]) {
        self.seen = seen
        self.baselinedProjects = baselinedProjects
        self.seenHashes = seenHashes
    }

    public func isUnseen(_ doc: DesignDoc) -> Bool {
        guard let mtime = seen[doc.path] else { return true }
        guard doc.mtimeMs > mtime else { return false }
        return doc.contentHash == nil || seenHashes[doc.path] != doc.contentHash
    }

    public func isNew(_ doc: DesignDoc) -> Bool {
        seen[doc.path] == nil
    }

    public func unseenCount(in docs: [String: [DesignDoc]]) -> Int {
        docs.values.reduce(0) { sum, list in sum + list.count { isUnseen($0) } }
    }

    /// Reconciles one project's successfully fetched docs. Returns `true` if `seen` or
    /// `baselinedProjects` changed and should be persisted.
    @discardableResult
    public mutating func reconcile(project: String, docs: [DesignDoc], shownPath: String? = nil) -> Bool {
        var changed = false
        let isBaseline = baselinedProjects.insert(project).inserted
        if isBaseline { changed = true }
        for doc in docs {
            if doc.path == shownPath || (isBaseline && seen[doc.path] == nil) || (seen[doc.path] != nil && !isUnseen(doc)) {
                // Shown, baseline-seeded, or already seen: track its current mtime and hash, so
                // the hash is known before the next checkout bumps the mtime.
                if markSeen(doc) { changed = true }
            }
        }
        return changed
    }

    @discardableResult
    public mutating func markSeen(_ doc: DesignDoc) -> Bool {
        markSeen(path: doc.path, mtimeMs: doc.mtimeMs, contentHash: doc.contentHash)
    }

    @discardableResult
    public mutating func markSeen(path: String, mtimeMs: Double, contentHash: String? = nil) -> Bool {
        var changed = false
        if seen[path] != mtimeMs {
            seen[path] = mtimeMs
            changed = true
        }
        if let contentHash, seenHashes[path] != contentHash {
            seenHashes[path] = contentHash
            changed = true
        }
        return changed
    }

    /// Marks every listed doc seen. Returns `true` if anything changed.
    @discardableResult
    public mutating func markAllSeen(in docs: [String: [DesignDoc]]) -> Bool {
        docs.values.joined().reduce(false) { changed, doc in markSeen(doc) || changed }
    }
}
