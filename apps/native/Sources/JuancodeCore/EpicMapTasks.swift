import Foundation
import JuancodeWire

/// Read-only ticket projection for the map. Tracker ancestry is independent of dispatch
/// ancestry. Unloaded trackers and chains without an unambiguous original cwd keep the
/// session map; no guessed tickets, queued work, or cross-project ID matches are introduced.
public struct EpicMapTasks: Equatable, Sendable {
    public struct Ticket: Equatable, Sendable {
        public var key: WorkspaceTicketKey
        public var issue: BeadsIssue
    }
    public var epics: [EpicMapGeometry.Epic]
    public var tickets: [String: Ticket] = [:]

    public init(epics: [EpicMapGeometry.Epic]) { self.epics = epics }

    public init(epics: [EpicMapGeometry.Epic], issues: [String: [BeadsIssue]], book: ChainBook,
                sessions: [SessionMeta], results: [AttentionItem], map: AgentMap) {
        self.epics = epics
        let metas = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var current: [String: String] = [:]
        for session in map.sessions {
            current[session.id] = session.id
            for old in session.predecessors { current[old] = session.id }
        }
        let associations = WorkspaceAssociations.index(book: book, sessions: sessions, results: results)
        for index in self.epics.indices {
            let epic = self.epics[index]
            guard let chain = book.chains.first(where: { "chain:" + $0.slug == epic.id }), let ticket = chain.epic else { continue }
            let owners = Set(chain.members.filter { $0.kind == .session && $0.role == "orchestrator" }
                .compactMap { metas[$0.ref]?.cwd })
            guard owners.count == 1, let cwd = owners.first, let listed = issues[cwd],
                  let root = listed.first(where: { $0.id == ticket }) else { continue }
            let children = Dictionary(grouping: listed, by: { $0.parent ?? "" })
            var represented = Set<String>()
            func node(_ issue: BeadsIssue, ancestors: Set<String>) -> EpicMapGeometry.Node {
                let key = WorkspaceTicketKey(project: cwd, ticket: issue.id)
                let id = "ticket:\(cwd.utf8.count):\(cwd):\(issue.id)"
                tickets[id] = Ticket(key: key, issue: issue)
                let links = associations[key] ?? WorkspaceTicketLinks()
                let retained = Set(results.filter { links.resultIDs.contains($0.id) }.compactMap { $0.result?.session.id })
                let candidates = Set(links.sessionIDs.compactMap { current[$0] }).union(retained)
                // Prefer this ticket's explicit worker over its epic's orchestrator, then the
                // latest live lineage. All other linked sessions stay in the ticket details.
                let explicit = Set(chain.members.filter { $0.kind == .session && $0.ticket == issue.id }.compactMap { current[$0.ref] })
                let chosen = candidates.sorted { a, b in
                    if explicit.contains(a) != explicit.contains(b) { return explicit.contains(a) }
                    if metas[a]?.updatedAt != metas[b]?.updatedAt { return (metas[a]?.updatedAt ?? 0) > (metas[b]?.updatedAt ?? 0) }
                    return a < b
                }.first
                if issue.id != root.id, let chosen { represented.insert(chosen) }
                let next = ancestors.union([issue.id])
                let nested = (children[issue.id] ?? []).filter { !next.contains($0.id) }
                    .sorted { ($0.priority, $0.id) < ($1.priority, $1.id) }
                    .map { node($0, ancestors: next) }
                return .init(id: id, sessionID: chosen, children: nested)
            }
            let lead = node(root, ancestors: [])
            tickets[epic.id] = Ticket(key: WorkspaceTicketKey(project: cwd, ticket: root.id), issue: root)
            self.epics[index].lead = .init(id: lead.id, sessionID: epic.lead?.sessionID ?? lead.sessionID, children: lead.children)
            // Keep every other agent reachable, including a second worker on the same task.
            // Tracker ancestry owns the task branches; these extra avatars do not duplicate
            // their dispatch subtrees (which may contain agents already placed as task nodes).
            var extra: [String: EpicMapGeometry.Node] = [:]
            func gather(_ node: EpicMapGeometry.Node) {
                if let id = node.sessionID, id != epic.lead?.sessionID, !represented.contains(id) {
                    extra[id] = .init(id: node.id, sessionID: id)
                }
                node.children.forEach(gather)
            }
            epic.lead.map(gather); epic.agents.forEach(gather)
            self.epics[index].agents = lead.children + extra.values.sorted { $0.id < $1.id }
        }
    }
}
