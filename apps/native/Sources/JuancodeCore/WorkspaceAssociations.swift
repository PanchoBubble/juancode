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
        index(book: book, sessions: sessions, results: results)[key] ?? WorkspaceTicketLinks()
    }

    /// Join each snapshot once, rather than scanning all chains and sessions for every ticket.
    public static func index(book: ChainBook, sessions: [SessionMeta],
                             results: [AttentionItem]) -> [WorkspaceTicketKey: WorkspaceTicketLinks] {
        let metas = Dictionary(grouping: sessions, by: \.id)
        var indexed: [WorkspaceTicketKey: WorkspaceTicketLinks] = [:]
        func changes(_ members: [ChainMember]) -> [String: Set<String>] {
            var refs: [String: Set<String>] = [:]
            for member in members where member.kind == .trackedPr {
                guard let split = member.ref.lastIndex(of: "#") else { continue }
                refs[String(member.ref[..<split]), default: []].insert(member.ref)
            }
            return refs
        }
        for chain in book.chains {
            // An epic belongs only to its unambiguous orchestrator project.
            let owners = Set(chain.members.filter { $0.kind == .session && $0.role == "orchestrator" }
                .compactMap { metas[$0.ref]?.first?.cwd })
            let refs = changes(chain.members)
            for member in chain.members where member.kind == .session {
                for project in Set((metas[member.ref] ?? []).map(\.cwd)) {
                    var tickets = Set([member.ticket].compactMap { $0 })
                    if owners == [project], let epic = chain.epic { tickets.insert(epic) }
                    for ticket in tickets {
                        let key = WorkspaceTicketKey(project: project, ticket: ticket)
                        indexed[key, default: WorkspaceTicketLinks()].chainIDs.insert(chain.id)
                        indexed[key, default: WorkspaceTicketLinks()].sessionIDs.insert(member.ref)
                        indexed[key, default: WorkspaceTicketLinks()].changeRefs.formUnion(refs[project] ?? [])
                    }
                }
            }
        }
        for item in results {
            guard let result = item.result else { continue }
            let project = result.session.cwd
            let refs = changes(result.chainMembers ?? [])[project] ?? []
            for ticket in Set([result.ticket, result.epic].compactMap { $0 }) {
                let key = WorkspaceTicketKey(project: project, ticket: ticket)
                indexed[key, default: WorkspaceTicketLinks()].resultIDs.insert(item.id)
                indexed[key, default: WorkspaceTicketLinks()].sessionIDs.insert(result.session.id)
                if let id = result.chainId { indexed[key, default: WorkspaceTicketLinks()].chainIDs.insert(id) }
                indexed[key, default: WorkspaceTicketLinks()].changeRefs.formUnion(refs)
            }
        }
        return indexed
    }
}
