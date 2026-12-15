import Foundation

/// Ticket IDs are local to a project. Callers pass SessionMeta.cwd (the original
/// project), never effectiveCwd/worktreePath or a display name.
public struct WorkspaceTicketKey: Hashable, Sendable {
    public let project: String
    public let ticket: String
    public init(project: String, ticket: String) {
        self.project = project
        self.ticket = ticket
    }
}

/// A read model over authoritative daemon records. It never creates tracker issues
/// or interprets terminal text. Rebuilding from replacement snapshots is idempotent.
public struct WorkspaceTicketLinks: Equatable, Sendable {
    public var sessionIDs: Set<String> = []
    public var chainIDs: Set<String> = []
    public var resultIDs: Set<String> = []
    public var changeRefs: Set<String> = []
}

public enum WorkspaceAssociations {
    public static func links(for key: WorkspaceTicketKey, book: ChainBook,
                             sessions: [SessionMeta], results: [AttentionItem]) -> WorkspaceTicketLinks {
        var links = WorkspaceTicketLinks()
        let projectSessions = Set(sessions.filter { $0.cwd == key.project }.map(\.id))
        func changes(_ members: [ChainMember]) -> Set<String> {
            Set(members.filter { member in
                guard member.kind == .trackedPr, let split = member.ref.lastIndex(of: "#") else { return false }
                return String(member.ref[..<split]) == key.project
            }.map(\.ref))
        }
        for chain in book.chains {
            // A chain may span projects; its epic belongs to its orchestrator's
            // tracker, not every project represented among the workers.
            let owners = Set(chain.members.filter { $0.kind == .session && $0.role == "orchestrator" }
                .compactMap { member in sessions.first { $0.id == member.ref }?.cwd })
            let isEpic = chain.epic == key.ticket && owners == [key.project]
            let members = chain.members.filter {
                $0.kind == .session && projectSessions.contains($0.ref)
                    && ($0.ticket == key.ticket || isEpic)
            }
            guard !members.isEmpty else { continue }
            links.chainIDs.insert(chain.id)
            links.sessionIDs.formUnion(members.map(\.ref))
            links.changeRefs.formUnion(changes(chain.members))
        }
        for item in results {
            guard let result = item.result, result.session.cwd == key.project,
                  result.ticket == key.ticket || result.epic == key.ticket else { continue }
            links.resultIDs.insert(item.id)
            links.sessionIDs.insert(result.session.id)
            if let id = result.chainId { links.chainIDs.insert(id) }
            links.changeRefs.formUnion(changes(result.chainMembers ?? []))
        }
        return links
    }
}
