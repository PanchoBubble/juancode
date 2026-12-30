import Foundation
import os

/// The one status of a session, a chain and an Agents at work row (design 'Chain statuses B',
/// juancode-jx9m.15; juancode-givn.18): does it need the owner, is it blocked and why, is it
/// working, idle, done or stopped. Done takes a saved result: a session that only ended is Stopped.
public enum ChainStatus: Equatable, Sendable {
    case needsYou
    case blocked(reason: String)
    case working
    case idle
    case done
    case stopped

    /// - superseded: the chain moved past this session (a later sibling took over), so a
    ///   crash here no longer blocks anything.
    /// - settled: the whole chain is over (an Older card): nothing waits on it, so a stall or
    ///   failure there has just ended, never Blocked (juancode-jx9m.17).
    public static func of(_ s: MapSession, superseded: Bool = false, settled: Bool = false) -> ChainStatus {
        let ended: ChainStatus = s.result == nil ? .stopped : .done
        switch s.status.state {
        case .needsYou: return .needsYou
        case .stalled where settled, .failed where settled: return ended
        case .stalled: return .blocked(reason: "Stalled: stuck, or a handoff it owns was not picked up")
        case .working, .starting: return .working
        case .idle: return .idle
        // Marked done by its chain while its process is still up: done only with a result.
        case .done: return s.result != nil ? .done : s.status.processGone ? .stopped : .idle
        case .exited: return ended
        case .failed:
            guard let code = s.exitCode else { return .blocked(reason: "Never started: the prompt was not delivered") }
            return superseded || isKilled(code) ? ended : .blocked(reason: "Crashed (exit \(code)) and nothing took over")
        }
    }

    /// 128 + SIGHUP/SIGKILL/SIGTERM: closed or killed on purpose, not a crash.
    public static func isKilled(_ exitCode: Int) -> Bool { [129, 137, 143].contains(exitCode) }

    /// Statuses of sessions in dispatch order: a session with a later sibling is superseded.
    public static func of(siblings: [MapSession]) -> [ChainStatus] {
        siblings.indices.map { of(siblings[$0], superseded: $0 < siblings.count - 1) }
    }

    /// Every pebble's status, siblings judged together (a chain's roots, a dispatcher's children).
    public static func all(in map: AgentMap) -> [String: ChainStatus] {
        var out: [String: ChainStatus] = [:]
        func level(_ list: [MapSession]) {
            for (s, status) in zip(list, of(siblings: list)) {
                out[s.id] = status
                level(s.children)
                s.subchains.forEach(chain)
            }
        }
        func chain(_ c: MapChain) { level(c.roots); c.subchains.forEach(chain) }
        map.chains.forEach(chain)
        // Unchained sessions are unrelated work: none supersedes another.
        for s in map.unchained { level([s]) }
        return out
    }

    /// Needs you or Blocked: the attention band.
    public var needsAttention: Bool { rank < 2 }

    /// Sort order: Needs you, Blocked, Working, Idle, Done, Stopped.
    public var rank: Int {
        switch self {
        case .needsYou: 0
        case .blocked: 1
        case .working: 2
        case .idle: 3
        case .done: 4
        case .stopped: 5
        }
    }

    public var label: String {
        switch self {
        case .needsYou: "Needs you"
        case .blocked: "Blocked"
        case .working: "Working"
        case .idle: "Idle"
        case .done: "Done"
        case .stopped: "Stopped"
        }
    }

    public var reason: String? {
        if case .blocked(let r) = self { return r }
        return nil
    }
}

/// What a top-level row says: one status and one latest-activity line (juancode-givn.18).
public struct WorkRow: Equatable, Sendable {
    public var status: ChainStatus
    public var line: String
    /// The session the status and line speak for: what a click on the request opens.
    public var sessionId: String

    public init(status: ChainStatus, line: String, sessionId: String) {
        self.status = status
        self.line = line
        self.sessionId = sessionId
    }

    private static let summaryCache = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    private static func savedSummary(for result: String) -> String {
        if let cached = summaryCache.withLock({ $0[result] }) { return cached }
        let line = WorkReport(result).did.first ?? "Saved a result"
        summaryCache.withLock { cache in
            if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
            cache[result] = line
        }
        return line
    }

    /// Just the row's status (same speaker selection as `of(_:question:action:)`), without
    /// formatting its activity line or parsing saved result markdown.
    public static func status(of sessions: [MapSession]) -> ChainStatus? {
        guard let lead = sessions.first else { return nil }
        var status = ChainStatus.of(lead)
        for s in sessions.dropFirst() {
            let other = ChainStatus.of(s)
            if other.rank <= ChainStatus.working.rank, other.rank < status.rank { status = other }
        }
        return status
    }

    /// - sessions: the lead first, then everything under it. A child that needs you, is blocked
    ///   or is working speaks for the row; otherwise the lead does. Nil only when empty.
    /// - question: the newest open question among them.
    /// - action: a session's latest tool call, when one has been read.
    public static func of(_ sessions: [MapSession], question: String? = nil,
                          action: (String) -> MapCurrentAction? = { _ in nil }) -> WorkRow? {
        guard let lead = sessions.first else { return nil }
        var speaker = lead, status = ChainStatus.of(lead)
        for s in sessions.dropFirst() {
            let other = ChainStatus.of(s)
            if other.rank <= ChainStatus.working.rank, other.rank < status.rank { (speaker, status) = (s, other) }
        }
        var saved: String? {
            speaker.result.map(Self.savedSummary)
        }
        let line: String = switch status {
        case .needsYou: question ?? (speaker.status.terminal ? "Asking in its terminal" : "Has a question for you")
        case let .blocked(reason): speaker.exitCode == nil ? reason : "Crashed and nothing took over"
        case .working:
            if speaker.id != lead.id {
                "Waiting on " + sessions.dropFirst().filter(DenseMapList.isWorking).map(\.title).joined(separator: ", ")
            } else if let call = action(speaker.id) {
                call.running ? [call.tool, call.target].compactMap { $0 }.joined(separator: " ") : "Thinking"
            } else {
                speaker.status.state == .starting ? "Starting" : "Working"
            }
        case .idle: saved ?? "No result saved yet"
        case .done: saved ?? "Saved a result"
        case .stopped: "Stopped without saving a result"
        }
        return WorkRow(status: status, line: line, sessionId: speaker.id)
    }
}
