import Foundation

/// How a session leaves the Agents at work map (juancode-l4im.8, exit lifecycle). A settled
/// session shrinks to a shell in its own seat; a failure stays full size until the owner
/// acknowledges or retries it; an open question outlives its process. Only the owner
/// archives, only what is settled, and archiving is the existing `archived` flag on the
/// session row: it hides the pebble and keeps the transcript, the daemon's record and the
/// seat (`MapSeatStore` never drops one), so Restore puts it back where it was.
///
/// Design: designs/pebbles-v2-fable.fig ('Exit before', 'Exit after', 'Exit history').
public enum MapExit {
    /// Why a session may not be archived. Every archive path (map, History, keyboard, the
    /// sidebar, bulk and launch-time archiving) asks `archiveRefusal` and stops on one.
    public enum Refusal: Equatable, Sendable {
        case openQuestion, unacknowledgedFailure

        /// The design's wording, shown where the Archive action would be.
        public var reason: String {
            switch self {
            case .openQuestion: "Archive off: open question"
            case .unacknowledgedFailure: "Archive off: acknowledge first"
            }
        }
    }

    /// The owner rule: nothing hides an unresolved owner request. Archive is refused while
    /// `meta`'s session has an open question, or failed and the owner has not acknowledged it.
    public static func archiveRefusal(_ meta: SessionMeta?, openQuestion: Bool,
                                      failureAcknowledged: Bool) -> Refusal? {
        if openQuestion { return .openQuestion }
        if failed(meta), !failureAcknowledged { return .unacknowledgedFailure }
        return nil
    }

    /// A refused or failed prompt, or an abnormal exit: `MapStatus`'s failed evidence.
    public static func failed(_ meta: SessionMeta?) -> Bool {
        MapStatus.of(meta, activity: nil, openQuestion: false).state == .failed
    }

    /// Acknowledgements still standing. One lasts only while its failure does: once the
    /// session's row shows no failure (retried, resumed and healthy), it is dropped, so a
    /// later failure needs a fresh acknowledgement. A session whose row is not loaded keeps
    /// its acknowledgement: there is no evidence either way.
    public static func standingAcknowledgements(_ acks: Set<String>, sessions: [SessionMeta]) -> Set<String> {
        let rows = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return acks.filter { id in rows[id].map(failed) ?? true }
    }

    /// Settled: the process is gone and nothing is outstanding. Only these shrink to a shell
    /// and only these are offered Archive.
    public static func settled(_ status: MapStatus) -> Bool {
        status.processGone && (status.state == .done || status.state == .exited)
    }
}

/// What the History panel lists for one hollow: everything that ever sat in it.
public struct MapHistory: Equatable, Sendable {
    public var live: [MapSession] = []
    /// Open questions and unacknowledged failures: nothing here can be archived.
    public var needsYou: [MapSession] = []
    public var settled: [MapSession] = []
    /// Archived rows that sat in this hollow, newest first.
    public var archived: [SessionMeta] = []
    /// The origin's finished work kept off the field (juancode-l4im.28), also listed in
    /// `needsYou` or `settled`; Show on map brings one back.
    public var offMap: Set<String> = []

    /// - hollow: the dispatcher's id, or "" for the origin (chains' leads and unchained sessions).
    /// - sessions: the store's rows, for the archived ones the map no longer draws.
    public init(hollow: String, map: AgentMap, nav: MapNavigation, sessions: [SessionMeta], chains: ChainBook) {
        let byId = Dictionary(map.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for id in nav.children[hollow] ?? [] {
            guard let s = byId[id] else { continue }
            switch s.status.state {
            case .needsYou, .failed: needsYou.append(s)
            default:
                if MapExit.settled(s.status) { settled.append(s) } else { live.append(s) }
            }
        }
        if hollow.isEmpty {
            for s in map.hidden {
                if s.status.state == .failed { needsYou.append(s) } else { settled.append(s) }
            }
            offMap = Set(map.hidden.map(\.id))
        }
        // An archived row sat here if it was dispatched from the hollow's session, was a member
        // of a chain led by it, or (for the origin) had neither dispatcher nor chain.
        let led = Set(chains.active.filter { c in
            c.members.first { $0.kind == .session && $0.role == "orchestrator" }?.ref == hollow
        }.flatMap { $0.members.map(\.ref) })
        let chained = Set(chains.active.flatMap { $0.members.map(\.ref) })
        archived = sessions.filter { m in
            guard m.kind == .agent, m.archived, m.id != hollow else { return false }
            if hollow.isEmpty { return m.parentSessionId == nil && !chained.contains(m.id) }
            return m.parentSessionId == hollow || led.contains(m.id)
        }.sorted { $0.updatedAt > $1.updatedAt }
    }

    public var count: Int { live.count + needsYou.count + settled.count + archived.count }
}
