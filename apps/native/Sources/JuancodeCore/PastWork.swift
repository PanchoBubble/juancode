import Foundation
import JuancodeWire

/// The Lanes list of Agents at work (designs/list-view-split.fig, 'A · Lanes'): which lane a card
/// is in, what its line of facts says, and what a finished piece of work reported.
public enum WorkLane: Equatable, Sendable {
    case needsYou, active, past

    /// How long a card nobody is working in or asking from stays Active, once the owner has seen it.
    public static let restsAfterMs = 24 * 60 * 60 * 1000

    /// What a session records this long after a by-hand move is its kill settling, once its process is gone.
    public static let killSettlesMs = 60 * 1000

    /// All times in ms since epoch. A card moved to Past work stays there until something newer than
    /// the move happens: a session working, a question (`askedAt`), or a session's `recorded` activity.
    /// `unseen`: its lead did something the owner has not opened, which keeps it Active at any age.
    public static func of(_ card: DenseMapList.Card, needsYou: Bool, lastActivity: Int, now: Int,
                          unseen: Bool = false, move: LaneMove? = nil, askedAt: Int? = nil,
                          recorded: (MapSession) -> Int = { _ in 0 }) -> WorkLane {
        var lastActivity = lastActivity
        if let move, move.past {
            let returned = (askedAt ?? 0) > move.at || card.sessions.contains {
                (DenseMapList.isWorking($0) && !$0.status.processGone)
                    || recorded($0) > move.at + ($0.status.processGone ? killSettlesMs : 0)
            }
            if !returned { return .past }
        } else if let move {
            lastActivity = max(lastActivity, move.at)
        }
        if needsYou { return .needsYou }
        if card.sessions.contains(where: DenseMapList.isWorking) { return .active }
        return !unseen && now - lastActivity > restsAfterMs ? .past : .active
    }
}

/// The owner moving one card between Active and Past work, by hand or by closing its sessions.
public struct LaneMove: Codable, Equatable, Sendable {
    public var card: String
    public var at: Int
    /// To Past work; false is 'Move back to Active', which restarts the card's 24h.
    public var past: Bool
    /// The card's sessions when moved: resuming one brings it back, and one a close archived still
    /// shows. Nil in moves saved by older versions.
    public var sessions: [String]?

    public init(card: String, at: Int, past: Bool, sessions: [String]? = nil) {
        self.card = card
        self.at = at
        self.past = past
        self.sessions = sessions
    }

    public static func decode(_ raw: String) -> [LaneMove] {
        (try? JSONDecoder().decode([LaneMove].self, from: Data(raw.utf8))) ?? []
    }

    public static func of(_ card: DenseMapList.Card, in moves: [LaneMove], chains: ChainBook) -> LaneMove? {
        moves.last { DenseMapList.names($0.card, card, chains: chains) }
    }

    /// `sessions` with the ones a close archived shown again: they keep their row, in Past work.
    public static func showing(_ sessions: [SessionMeta], keptBy moves: [LaneMove]) -> [SessionMeta] {
        let kept = Set(moves.flatMap { $0.sessions ?? [] })
        return sessions.map { meta in
            guard meta.archived, kept.contains(meta.id) else { return meta }
            var shown = meta
            shown.archived = false
            return shown
        }
    }

    public static func encode(_ moves: [LaneMove]) -> String {
        (try? JSONEncoder().encode(moves)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }

    /// `moves` with `card`'s earlier move replaced; the earlier move's sessions carry over.
    public static func recording(_ card: DenseMapList.Card, past: Bool, at: Int, in moves: [LaneMove],
                                 chains: ChainBook, sessions: [String] = []) -> [LaneMove] {
        let earlier = moves.filter { DenseMapList.names($0.card, card, chains: chains) }
        let ids = Set(sessions).union(earlier.flatMap { $0.sessions ?? [] }).sorted()
        return moves.filter { !DenseMapList.names($0.card, card, chains: chains) }
            + [LaneMove(card: card.id, at: at, past: past, sessions: ids.isEmpty ? nil : ids)]
    }
}

/// "3 sessions · $9.76 · lead 52%": what a card says about its sessions.
public struct WorkFacts: Equatable, Sendable {
    public var sessions: Int
    /// Every session's spend, earlier sessions of a lineage included; nil when none reports one.
    public var cost: Double?
    /// The lead's context use; the only session a chain's work goes on in.
    public var contextPercent: Int?

    public init(_ card: DenseMapList.Card, metas: [String: SessionMeta]) {
        sessions = card.sessions.count
        cost = Set(card.sessions.flatMap { [$0.id] + $0.predecessors })
            .compactMap { metas[$0] }.aggregateUsage()?.costUsd
        let lead = card.terminalSessionId ?? card.sessions.first?.id
        contextPercent = lead.flatMap { metas[$0]?.usage?.contextPercent }
    }
}

/// The parts of an agent's final reply the detail shows apart: what it did and what it left open.
/// Only the reply's own words; a reply with no list or label yields its first paragraph.
public struct WorkReport: Equatable, Sendable {
    public var did: [String] = []
    public var leftOpen: [String] = []
    /// The commit it names, when it names one.
    public var commit: String?

    /// A dispatched agent's closing RESULT block says it stopped on a blocker or a question.
    public static func endedBlocked(_ reply: String) -> Bool {
        let tail = reply.suffix(2000)
        return tail.contains("status: blocked") || tail.contains("status: question")
    }

    private static let openWords = ["skipped", "not checked", "not done", "not tested", "left open", "left out",
                                    "open:", "remaining", "still to do", "follow-up", "followup", "todo", "next step"]

    public init(_ reply: String) {
        var prose: [String] = []
        var underOpen = false, fenced = false
        for raw in OutputInbox.stripANSI(String(reply.prefix(20_000))).split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") { fenced.toggle(); continue }
            if fenced || line.isEmpty || line == "RESULT" { continue }
            let lower = line.lowercased()
            if ["status:", "ticket:", "verified:"].contains(where: lower.hasPrefix) { continue }
            let bullet = line.firstMatch(of: #/^(?:[-*+•]|\d+[.)])\s+/#)
            let body = bullet.map { String(line[$0.range.upperBound...]) } ?? line
            let text = OutputInbox.preview(body)
            guard !text.isEmpty else { continue }
            // A heading or a "Left open:" label opens a section; its bullets belong to it.
            let heading = bullet == nil && (line.hasPrefix("#") || line.hasSuffix(":")
                || (line.hasPrefix("**") && line.hasSuffix("**")))
            let saysOpen = Self.openWords.contains { text.lowercased().hasPrefix($0) }
            if heading { underOpen = saysOpen; continue }
            if saysOpen || (underOpen && bullet != nil) {
                leftOpen.append(text)
            } else if bullet != nil {
                did.append(text)
            } else {
                underOpen = false
                prose.append(text.hasPrefix("changed: ") ? String(text.dropFirst("changed: ".count)) : text)
            }
        }
        commit = reply.firstMatch(of: #/(?i)\b(?:commit|sha)[\s:`(]*([0-9a-f]{7,40})\b/#).map { String($0.1) }
        if did.isEmpty { did = Array(prose.prefix(2)) }
        did = Array(did.prefix(6))
        leftOpen = Array(leftOpen.prefix(4))
    }
}

public enum PastWork {
    /// Context use from which adding work starts a fresh session instead of filling this one.
    public static let fullContextPercent = 80

    /// Past work's groups, newest first.
    public enum Period: Int, CaseIterable, Sendable {
        case today, yesterday, thisWeek, earlier

        public var label: String {
            switch self {
            case .today: "Today"
            case .yesterday: "Yesterday"
            case .thisWeek: "This week"
            case .earlier: "Earlier"
            }
        }

        public static func of(_ ms: Int, now: Date = Date(), calendar: Calendar = .current) -> Period {
            let day = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(ms) / 1000))
            let days = calendar.dateComponents([.day], from: day, to: calendar.startOfDay(for: now)).day ?? 0
            return days <= 0 ? .today : days == 1 ? .yesterday : days < 7 ? .thisWeek : .earlier
        }
    }

    /// A fresh session's first prompt: the request, then the earlier work's final reply as the note.
    public static func handoffPrompt(title: String, sessionId: String, checkout: String,
                                     reply: String?, request: String) -> String {
        var parts = ["Continue the earlier work \"\(title)\". What to do now:", request]
        if let reply = reply.map({ OutputInbox.stripANSI($0).trimmingCharacters(in: .whitespacesAndNewlines) }), !reply.isEmpty {
            parts.append("Handoff note, the earlier session's final reply:\n\n" + String(reply.prefix(8000)))
        }
        parts.append("The earlier session is \(sessionId); read its transcript only if you need more. "
            + "It worked in \(checkout); anything it did not push may still be there.")
        return parts.joined(separator: "\n\n")
    }

    /// Where `text` is in a reply, as the search snippets the daemon cuts: "…kept the [voice]…".
    public static func excerpt(of text: String, in reply: String) -> String? {
        let body = OutputInbox.stripANSI(String(reply.prefix(20_000)))
        guard let hit = body.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        let from = body.index(hit.lowerBound, offsetBy: -40, limitedBy: body.startIndex) ?? body.startIndex
        let to = body.index(hit.upperBound, offsetBy: 80, limitedBy: body.endIndex) ?? body.endIndex
        func plain(_ part: Substring) -> String { part.replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")") }
        return (from > body.startIndex ? "…" : "") + plain(body[from..<hit.lowerBound]) + "[" + plain(body[hit]) + "]" + plain(body[hit.upperBound..<to]) + (to < body.endIndex ? "…" : "")
    }
}
