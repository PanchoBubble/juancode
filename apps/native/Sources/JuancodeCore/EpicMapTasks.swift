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

    public struct SessionInfo: Equatable, Sendable {
        public var id: String
        public var cwd: String
        public var updatedAt: Int
        public init(id: String, cwd: String, updatedAt: Int) {
            self.id = id; self.cwd = cwd; self.updatedAt = updatedAt
        }
    }

    public struct ResultLink: Equatable, Sendable {
        public var id: String
        public var sessionID: String
        public var cwd: String
        public var ticket: String?
        public var epic: String?
        public init(id: String, sessionID: String, cwd: String, ticket: String?, epic: String?) {
            self.id = id; self.sessionID = sessionID; self.cwd = cwd
            self.ticket = ticket; self.epic = epic
        }
    }

    /// Structural inputs only: excludes live session status/activity, token usage,
    /// non-linked session timestamps, and unrelated attention items.
    public struct Input: Equatable, Sendable {
        public var epics: [EpicMapGeometry.Epic]
        public var issues: [String: [BeadsIssue]]
        public var book: ChainBook
        public var lineage: [String: String]
        public var sessions: [SessionInfo]
        public var results: [ResultLink]

        public init(epics: [EpicMapGeometry.Epic], issues: [String: [BeadsIssue]], book: ChainBook,
                    lineage: [String: String], sessions: [SessionInfo], results: [ResultLink]) {
            self.epics = epics
            self.issues = issues
            self.book = book
            self.lineage = lineage
            self.sessions = sessions
            self.results = results
        }

        public static func lineage(from mapSessions: [MapSession]) -> [String: String] {
            var current: [String: String] = [:]
            current.reserveCapacity(mapSessions.count)
            for session in mapSessions {
                current[session.id] = session.id
                for old in session.predecessors { current[old] = session.id }
            }
            return current
        }

        public init(epics: [EpicMapGeometry.Epic], issues: [String: [BeadsIssue]], book: ChainBook,
                    lineage: [String: String], sessions: [SessionMeta], results: [AttentionItem]) {
            var resultLinks: [ResultLink] = []
            var linkedIDs = Set<String>()
            for chain in book.chains {
                let hasEpic = chain.epic != nil
                for member in chain.members where member.kind == .session {
                    if hasEpic || member.ticket != nil {
                        linkedIDs.insert(member.ref)
                        if let head = lineage[member.ref] { linkedIDs.insert(head) }
                    }
                }
            }
            for item in results {
                guard let result = item.result, result.ticket != nil || result.epic != nil else { continue }
                resultLinks.append(ResultLink(id: item.id, sessionID: result.session.id,
                                              cwd: result.session.cwd, ticket: result.ticket, epic: result.epic))
                linkedIDs.insert(result.session.id)
                if let head = lineage[result.session.id] { linkedIDs.insert(head) }
            }
            let linkedSessions: [SessionInfo] = linkedIDs.isEmpty ? [] : sessions.compactMap { s in
                linkedIDs.contains(s.id) ? SessionInfo(id: s.id, cwd: s.cwd, updatedAt: s.updatedAt) : nil
            }
            self.init(epics: epics, issues: issues, book: book, lineage: lineage,
                      sessions: linkedSessions, results: resultLinks)
        }

        public init(epics: [EpicMapGeometry.Epic], issues: [String: [BeadsIssue]], book: ChainBook,
                    sessions: [SessionMeta], results: [AttentionItem], map: AgentMap) {
            self.init(epics: epics, issues: issues, book: book,
                      lineage: Self.lineage(from: map.sessions), sessions: sessions, results: results)
        }
    }

    public var epics: [EpicMapGeometry.Epic]
    public var tickets: [String: Ticket] = [:]

    public init(epics: [EpicMapGeometry.Epic]) { self.epics = epics }

    public init(epics: [EpicMapGeometry.Epic], issues: [String: [BeadsIssue]], book: ChainBook,
                sessions: [SessionMeta], results: [AttentionItem], map: AgentMap) {
        self.init(Input(epics: epics, issues: issues, book: book, sessions: sessions, results: results, map: map))
    }

    public init(_ input: Input) {
        self.epics = input.epics
        guard !input.issues.isEmpty, !input.book.chains.isEmpty, !input.epics.isEmpty else { return }

        // Index chains once by "chain:" + slug instead of scanning per epic.
        var chainsByEpicID: [String: Chain] = [:]
        chainsByEpicID.reserveCapacity(input.book.chains.count)
        for chain in input.book.chains {
            let key = "chain:" + chain.slug
            if chainsByEpicID[key] == nil { chainsByEpicID[key] = chain }
        }
        guard self.epics.contains(where: { chainsByEpicID[$0.id]?.epic != nil }) else { return }

        let metas = Dictionary(input.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let cwdsBySession = Dictionary(grouping: input.sessions, by: \.id).mapValues { Set($0.map(\.cwd)) }
        let current = input.lineage

        var linkedSessions: [WorkspaceTicketKey: Set<String>] = [:]
        var retainedSessions: [WorkspaceTicketKey: Set<String>] = [:]
        for chain in input.book.chains {
            let hasEpic = chain.epic != nil
            var owners: Set<String>?
            for member in chain.members where member.kind == .session {
                guard hasEpic || member.ticket != nil else { continue }
                guard let projects = cwdsBySession[member.ref], !projects.isEmpty else { continue }
                if hasEpic && owners == nil {
                    owners = Set(chain.members.filter { $0.kind == .session && $0.role == "orchestrator" }
                        .compactMap { metas[$0.ref]?.cwd })
                }
                for project in projects {
                    if let ticket = member.ticket {
                        linkedSessions[WorkspaceTicketKey(project: project, ticket: ticket), default: []].insert(member.ref)
                    }
                    if let epic = chain.epic, owners == [project] {
                        linkedSessions[WorkspaceTicketKey(project: project, ticket: epic), default: []].insert(member.ref)
                    }
                }
            }
        }
        for result in input.results {
            if let ticket = result.ticket {
                let key = WorkspaceTicketKey(project: result.cwd, ticket: ticket)
                linkedSessions[key, default: []].insert(result.sessionID)
                retainedSessions[key, default: []].insert(result.sessionID)
            }
            if let epic = result.epic {
                let key = WorkspaceTicketKey(project: result.cwd, ticket: epic)
                linkedSessions[key, default: []].insert(result.sessionID)
                retainedSessions[key, default: []].insert(result.sessionID)
            }
        }

        // Group each project's BeadsIssues once per cwd outside the epic loop.
        var issuesByIDByCwd: [String: [String: BeadsIssue]] = [:]
        var childrenByParentByCwd: [String: [String: [BeadsIssue]]] = [:]
        for (cwd, listed) in input.issues {
            issuesByIDByCwd[cwd] = Dictionary(listed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            childrenByParentByCwd[cwd] = Dictionary(grouping: listed, by: { $0.parent ?? "" })
        }

        for index in self.epics.indices {
            let epic = self.epics[index]
            guard let chain = chainsByEpicID[epic.id], let ticket = chain.epic else { continue }
            let owners = Set(chain.members.filter { $0.kind == .session && $0.role == "orchestrator" }
                .compactMap { metas[$0.ref]?.cwd })
            guard owners.count == 1, let cwd = owners.first,
                  let root = issuesByIDByCwd[cwd]?[ticket],
                  let children = childrenByParentByCwd[cwd] else { continue }

            var explicitByTicket: [String: Set<String>] = [:]
            for member in chain.members where member.kind == .session {
                if let memberTicket = member.ticket, let live = current[member.ref] {
                    explicitByTicket[memberTicket, default: []].insert(live)
                }
            }

            var represented = Set<String>()
            func node(_ issue: BeadsIssue, ancestors: Set<String>) -> EpicMapGeometry.Node {
                let key = WorkspaceTicketKey(project: cwd, ticket: issue.id)
                let id = "ticket:\(cwd.utf8.count):\(cwd):\(issue.id)"
                tickets[id] = Ticket(key: key, issue: issue)
                let linked = linkedSessions[key] ?? []
                var candidates = retainedSessions[key] ?? []
                for sid in linked {
                    if let live = current[sid] { candidates.insert(live) }
                }
                // Prefer this ticket's explicit worker over its epic's orchestrator, then the
                // latest live lineage. All other linked sessions stay in the ticket details.
                let explicit = explicitByTicket[issue.id] ?? []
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
