import Foundation
import JuancodeWire

/// The map's Tickets panel (juancode-l4im.45): beads issues by status and the pebbles
/// working a ticket. Pure, so the grouping and the worker lookup are testable.
public enum MapTickets {
    /// Work under way first, then what waits.
    public static let order: [BeadsColumn] = [.inProgress, .inReview, .blocked, .todo]

    /// Open issues by board column in `order`, then any other status bd reports; epics
    /// are left out (they are the scope, not the work).
    public static func sections(_ issues: [BeadsIssue]) -> [(column: BeadsColumn, issues: [BeadsIssue])] {
        let open = issues.filter { !$0.isClosed && $0.issueType != "epic" }
        let byColumn = Dictionary(grouping: open, by: BeadsColumn.of)
        let others = byColumn.keys.filter { !order.contains($0) && $0 != .done }
            .sorted { $0.title < $1.title }
        return (order + others).compactMap { c in
            byColumn[c].map { (c, $0.sorted { ($0.priority, $0.id) < ($1.priority, $1.id) }) }
        }
    }

    /// The pebbles working a ticket: the session members of the chain holding it, leaving
    /// out its orchestrator and planner unless nobody else is in it, plus `also` (a Linear
    /// issue's tracking session). Each maps to the pebble standing for its lineage; ids
    /// not on the map are dropped.
    public static func workers(chain: Chain?, also: [String] = [], map: AgentMap) -> [String] {
        let sessions = chain?.members.filter { $0.kind == .session } ?? []
        let doers = sessions.filter { $0.role != "orchestrator" && $0.role != "planner" }
        let refs = (doers.isEmpty ? sessions : doers).map(\.ref) + also
        var pebble: [String: String] = [:]
        for s in map.sessions {
            pebble[s.id] = s.id
            for p in s.predecessors { pebble[p] = s.id }
        }
        var seen = Set<String>()
        return refs.compactMap { pebble[$0] }.filter { seen.insert($0).inserted }
    }
}
