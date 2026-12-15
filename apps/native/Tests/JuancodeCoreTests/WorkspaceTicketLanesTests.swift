import Foundation
import Testing
@testable import JuancodeCore
import JuancodeWire

@Suite struct WorkspaceTicketLanesTests {
    private func issue(_ id: String, status: String = "open", type: String = "task", parent: String? = nil,
                       blocked: Bool = false) -> BeadsIssue {
        BeadsIssue(id: id, title: id, status: status, priority: 2, issueType: type, parent: parent,
                   dependencyCount: 0, dependentCount: 0, ready: !blocked, blocked: blocked)
    }
    private func session(_ id: String, project: String) -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: project, title: id, status: .running,
                    exitCode: nil, createdAt: 1, updatedAt: 2, cliSessionId: nil,
                    skipPermissions: false, worktreePath: "/checkout", usage: nil)
    }

    @Test func nestedEpicScopeHandlesDeepTreesMissingParentsAndCycles() throws {
        var issues = [issue("root", type: "epic")]
        for i in 0..<300 { issues.append(issue("e\(i)", type: "epic", parent: i == 0 ? "root" : "e\(i - 1)")) }
        issues += [issue("leaf", parent: "e299"), issue("orphan", parent: "missing"),
                   issue("cycle", parent: "loop"), issue("loop", type: "epic", parent: "cycle")]
        let rows = WorkspaceTicketLanes.tickets(project: "/p", issues: issues, closed: [], book: ChainBook(), sessions: [], results: [])
        let leaf = try #require(rows.first { $0.issue.id == "leaf" })
        #expect(leaf.ancestors.count == 301)
        #expect(WorkspaceTicketLanes.contains(leaf, epic: .init(project: "/p", ticket: "root")))
        #expect(!WorkspaceTicketLanes.contains(leaf, epic: .init(project: "/other", ticket: "root")))
        #expect(rows.first { $0.issue.id == "orphan" }?.ancestors.isEmpty == true)
        #expect(rows.first { $0.issue.id == "cycle" }?.ancestors.map(\.id) == ["loop"])
    }

    @Test func questionsAndDependenciesOverrideWorkingButStayProjectScoped() {
        let question = ChainHandoff(id: "q", chainSlug: "chain", source: .session("a"), target: .human,
                                    beadsIssue: "ticket", summary: "Which certificate?")
        let sessions = [session("a", project: "/p")]
        let rows = WorkspaceTicketLanes.tickets(project: "/p", issues: [issue("ticket", status: "in_progress"),
            issue("blocked", status: "in_progress", blocked: true), issue("working", status: "in_review"),
            issue("queued"), issue("deferred", status: "deferred")], closed: [issue("done", status: "closed")],
            book: ChainBook(), sessions: sessions, results: [], handoffs: [question])
        #expect(rows.first?.questions == ["Which certificate?"])
        #expect(rows.first { $0.issue.id == "ticket" }?.lane == .blocked)
        #expect(rows.first { $0.issue.id == "blocked" }?.lane == .blocked)
        #expect(rows.first { $0.issue.id == "working" }?.lane == .working)
        #expect(rows.first { $0.issue.id == "deferred" }?.lane == .queued)
        #expect(rows.first { $0.issue.id == "done" }?.lane == .done)
        let other = WorkspaceTicketLanes.tickets(project: "/other", issues: [issue("ticket", status: "in_progress")],
            closed: [], book: ChainBook(), sessions: sessions, results: [], handoffs: [question])
        #expect(other.first?.questions.isEmpty == true)
        #expect(other.first?.lane == .working)
    }

    @Test func linksSurviveRemovalAndSameTicketIDInAnotherTrackerDoesNotMatch() throws {
        let meta = session("removed", project: "/p")
        let body: [String: Any] = ["id": "output", "sessionId": meta.id, "kind": "completion", "createdAt": 1,
            "updatedAt": 2, "acknowledged": true, "resolved": true,
            "result": ["session": try JSONSerialization.jsonObject(with: JSONEncoder().encode(meta)),
                       "ticket": "ticket", "output": "Final answer", "messages": []]]
        let saved = try JSONDecoder().decode(AttentionItem.self, from: JSONSerialization.data(withJSONObject: body))
        let original = WorkspaceTicketLanes.tickets(project: "/p", issues: [], closed: [issue("ticket", status: "closed")],
            book: ChainBook(), sessions: [], results: [saved])
        #expect(original.first?.links.sessionIDs == ["removed"])
        #expect(original.first?.links.resultIDs == ["output"])
        let other = WorkspaceTicketLanes.tickets(project: "/other", issues: [issue("ticket")], closed: [],
            book: ChainBook(), sessions: [], results: [saved])
        #expect(other.first?.links.sessionIDs.isEmpty == true)
        #expect(original.first?.id != other.first?.id)
    }

    @Test func thousandsOfTasksRemainReachableWithoutDuplicateClosedRows() {
        let issues = [issue("epic", type: "epic")] + (0..<5000).map { issue("t\($0)", parent: "epic") }
        let rows = WorkspaceTicketLanes.tickets(project: "/p", issues: issues, closed: [issue("t0", status: "closed")],
            book: ChainBook(), sessions: [], results: [])
        #expect(rows.count == 5000)
        #expect(Set(rows.map(\.id)).count == 5000)
        #expect(rows.allSatisfy { WorkspaceTicketLanes.contains($0, epic: .init(project: "/p", ticket: "epic")) })
    }
    @Test func ticketHighlightsOnlyItsWorkersAndFollowsSuccessors() throws {
        let chain = Chain(slug: "c", id: "c", members: [
            ChainMember(kind: .session, ref: "a", ticket: "one"),
            ChainMember(kind: .session, ref: "b", ticket: "two"),
        ])
        let rows = WorkspaceTicketLanes.tickets(project: "/p", issues: [issue("one"), issue("two")],
            closed: [], book: ChainBook([chain]), sessions: [session("a", project: "/p"), session("b", project: "/p")], results: [])
        let one = try #require(rows.first { $0.issue.id == "one" })
        let successor = MapSession(id: "a-next", seatKey: "a", title: "A", role: nil,
            status: MapStatus(state: .working, processGone: false), predecessors: ["a"], children: [], subchains: [])
        let unrelated = MapSession(id: "b", seatKey: "b", title: "B", role: nil,
            status: MapStatus(state: .working, processGone: false), predecessors: [], children: [], subchains: [])
        let map = AgentMap(chains: [], unchained: [successor, unrelated], links: [])
        #expect(WorkspaceTicketLanes.workers(one.links, map: map) == ["a-next"])
    }

}
