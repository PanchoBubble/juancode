import Foundation
import JuancodeWire

public enum WorkspaceTicketLane: String, CaseIterable, Sendable {
    case blocked = "Blocked", working = "Working", queued = "Queued", done = "Done recently"
}

public struct WorkspaceLaneTicket: Identifiable, Sendable {
    public var id: WorkspaceTicketKey { key }
    public let key: WorkspaceTicketKey
    public let issue: BeadsIssue
    /// Root-to-parent path; iterative traversal tolerates missing parents and cycles.
    public let ancestors: [BeadsIssue]
    public let lane: WorkspaceTicketLane
    public let questions: [String]
    public let links: WorkspaceTicketLinks
}

public enum WorkspaceTicketLanes {
    public static func tickets(project: String, issues: [BeadsIssue], closed: [BeadsIssue],
                               book: ChainBook, sessions: [SessionMeta], results: [AttentionItem],
                               handoffs: [ChainHandoff] = []) -> [WorkspaceLaneTicket] {
        let openIDs = Set(issues.map(\.id))
        let all = issues + closed.filter { !openIDs.contains($0.id) }
        let lookup = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let associations = WorkspaceAssociations.index(book: book, sessions: sessions, results: results)
        let sourceIDs = Set(sessions.filter { $0.cwd == project }.map(\.id))
            .union(results.compactMap { $0.result }.filter { $0.session.cwd == project }.map { $0.session.id })
        let questionsByTicket = Dictionary(grouping: handoffs.filter {
            guard let source = $0.source.sessionId else { return false }
            return $0.isOpen && $0.isQuestion && sourceIDs.contains(source)
        }, by: \.beadsIssue)
        return all.filter { $0.issueType != "epic" }.map { issue in
            let key = WorkspaceTicketKey(project: project, ticket: issue.id)
            let links = associations[key] ?? WorkspaceTicketLinks()
            // Only sources with original-project evidence can block a local ticket.
            let questions = (questionsByTicket[issue.id] ?? []).map(\.summary)
            var path: [BeadsIssue] = []
            var seen: Set<String> = [issue.id]
            var parent = issue.parent
            while let id = parent, seen.insert(id).inserted, let ancestor = lookup[id] {
                path.append(ancestor)
                parent = ancestor.parent
            }
            let lane: WorkspaceTicketLane
            if issue.isClosed { lane = .done }
            else if issue.blocked || !questions.isEmpty { lane = .blocked }
            else if issue.status == "in_progress" || issue.status == "in_review" { lane = .working }
            else { lane = .queued }
            return WorkspaceLaneTicket(key: key, issue: issue, ancestors: path.reversed(),
                                       lane: lane, questions: questions, links: links)
        }.sorted {
            if $0.lane != $1.lane {
                return (WorkspaceTicketLane.allCases.firstIndex(of: $0.lane) ?? 0)
                    < (WorkspaceTicketLane.allCases.firstIndex(of: $1.lane) ?? 0)
            }
            if $0.questions.isEmpty != $1.questions.isEmpty { return !$0.questions.isEmpty }
            if $0.lane == .done && $1.lane == .done && $0.issue.updatedAt != $1.issue.updatedAt {
                return ($0.issue.updatedAt ?? "") > ($1.issue.updatedAt ?? "")
            }
            return ($0.issue.priority, $0.issue.id) < ($1.issue.priority, $1.issue.id)
        }
    }

    /// Descendant scope includes arbitrarily nested epics, rather than only direct children.
    public static func contains(_ ticket: WorkspaceLaneTicket, epic: WorkspaceTicketKey) -> Bool {
        ticket.key.project == epic.project && ticket.ancestors.contains { $0.id == epic.ticket }
    }

    public static func workers(_ links: WorkspaceTicketLinks, map: AgentMap) -> [String] {
        map.sessions.filter { links.sessionIDs.contains($0.id) || $0.predecessors.contains { links.sessionIDs.contains($0) } }
            .map(\.id).sorted()
    }
}
