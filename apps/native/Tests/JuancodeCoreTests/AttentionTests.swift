import Foundation
import Testing
@testable import JuancodeCore

struct AttentionTests {
    private func item(_ id: String, session: String = "s", kind: String = "completion",
                      at: Int = 1, read: Bool = false, resolved: Bool = false) throws -> AttentionItem {
        let body: [String: Any] = ["id": id, "sessionId": session, "kind": kind,
                                  "createdAt": at, "updatedAt": at,
                                  "acknowledged": read, "resolved": resolved]
        return try JSONDecoder().decode(AttentionItem.self, from: JSONSerialization.data(withJSONObject: body))
    }
    @Test func oldestTargetsTheCorrectSessionAndReadStateSurvivesRoundTrip() throws {
        let newer = try item("newer", session: "session-new", at: 3)
        let oldest = try item("oldest", session: "session-old", at: 1)
        let read = try item("read", at: 0, read: true)
        let waiting = try item("waiting", kind: "waiting", at: 2, read: true)
        let resolved = try item("resolved", at: 0, resolved: true)
        let snapshot = [newer, read, oldest, resolved, waiting]
        let decoded = try JSONDecoder().decode([AttentionItem].self, from: JSONEncoder().encode(snapshot))
        let active = AttentionItem.actionable(decoded)
        #expect(active.map(\.id) == ["oldest", "waiting", "newer"])
        #expect(active.first?.sessionId == "session-old")
        #expect(decoded == snapshot)
    }
    @Test func programEvidenceIsLabelledWithoutChangingActions() throws {
        let body = Data(#"{"id":"p","sessionId":"s","kind":"error","createdAt":1,"updatedAt":1,"acknowledged":false,"resolved":false,"source":"program"}"#.utf8)
        let program = try JSONDecoder().decode(AttentionItem.self, from: body)
        #expect(program.title == "Program reported an error")
        #expect(program.isActionable)
        #expect(try item("old", kind: "error").title == "Session exited with an error")
    }
    @Test func tiesAreStableAndFutureKindsRemainReadable() throws {
        let a = try item("a", kind: "future")
        let z = try item("z")
        #expect(AttentionItem.actionable([z, a]).map(\.id) == ["a", "z"])
        #expect(a.title == "Session needs attention")
    }
    @Test func savedOutputRemainsUnreadAfterResolutionAndRoundTrip() throws {
        let meta = SessionMeta(id: "closed", provider: .codex, cwd: "/project", title: "Restore tabs",
                               status: .exited, exitCode: 0, createdAt: 1, updatedAt: 2,
                               cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        var body = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(try item("result", resolved: true))) as? [String: Any])
        body["result"] = ["session": try JSONSerialization.jsonObject(with: JSONEncoder().encode(meta)),
                          "chainId": "chain", "chainName": "Workspace", "role": "orchestrator",
                          "ticket": "p-1.2", "epic": "p-1", "chainParent": "parent",
                          "chainMembers": [["kind": "tracked_pr", "ref": "/project#7", "addedAt": 1]],
                          "messages": [["seq": 1, "role": "assistant", "text": "Final output"]],
                          "output": "Final output", "closedAt": 3]
        let saved = try JSONDecoder().decode(AttentionItem.self, from: JSONSerialization.data(withJSONObject: body))
        let restored = try JSONDecoder().decode(AttentionItem.self, from: JSONEncoder().encode(saved))
        #expect(restored.id == saved.id)
        #expect(restored.isUnreadResult)
        #expect(restored.result?.session == meta)
        #expect(restored.result?.messages.last?.text == "Final output")
        #expect(restored.result?.role == "orchestrator")
        #expect(restored.result?.ticket == "p-1.2")
        #expect(restored.result?.epic == "p-1")
        #expect(restored.result?.chainParent == "parent")
        // Saved links still work after both the live session and chain disappear.
        let key = WorkspaceTicketKey(project: "/project", ticket: "p-1.2")
        let links = WorkspaceAssociations.links(for: key, book: ChainBook(), sessions: [], results: [restored, restored])
        #expect(links.sessionIDs == ["closed"])
        #expect(links.resultIDs == ["result"])
        #expect(links.chainIDs == ["chain"])
        #expect(links.changeRefs == ["/project#7"])
        let other = WorkspaceAssociations.links(for: .init(project: "/other", ticket: key.ticket),
                                                book: ChainBook(), sessions: [], results: [restored])
        #expect(other == WorkspaceTicketLinks())
        #expect(AttentionItem.savedResults([try item("waiting", kind: "waiting"), restored]) == [restored])
        body["acknowledged"] = true
        let read = try JSONDecoder().decode(AttentionItem.self, from: JSONSerialization.data(withJSONObject: body))
        #expect(!read.isUnreadResult)
        #expect(read.result == restored.result)
        var legacy = try #require(body["result"] as? [String: Any])
        for field in ["ticket", "epic", "chainParent", "chainMembers"] { legacy.removeValue(forKey: field) }
        body["result"] = legacy
        let old = try JSONDecoder().decode(AttentionItem.self, from: JSONSerialization.data(withJSONObject: body))
        #expect(old.result?.ticket == nil)
        #expect(old.result?.chainMembers == nil)
        #expect(old.result?.output == "Final output")
    }

    @Test func liveTicketLinksUseProjectNotWorktreeOrTicketPrefix() {
        let a = SessionMeta(id: "a", provider: .codex, cwd: "/project", title: "Worker",
                            status: .running, exitCode: nil, createdAt: 1, updatedAt: 2, cliSessionId: nil,
                            skipPermissions: false, worktreePath: "/worktree", usage: nil)
        var b = a
        b.id = "b"
        b.cwd = "/other"
        let chain = Chain(slug: "slug", id: "uuid", members: [
            ChainMember(kind: .session, ref: "a", role: "orchestrator", ticket: "p-1.2"),
            ChainMember(kind: .session, ref: "b", ticket: "p-1.2"),
            ChainMember(kind: .trackedPr, ref: "/project#7"),
            ChainMember(kind: .trackedPr, ref: "/other#7")
        ], epic: "p-1")
        let links = WorkspaceAssociations.links(for: .init(project: "/project", ticket: "p-1.2"),
                                                book: ChainBook([chain]), sessions: [a, b], results: [])
        #expect(links.sessionIDs == ["a"])
        #expect(links.chainIDs == ["uuid"])
        #expect(links.changeRefs == ["/project#7"])
        let epic = WorkspaceAssociations.links(for: .init(project: "/project", ticket: "p-1"),
                                               book: ChainBook([chain]), sessions: [a, b], results: [])
        #expect(epic == links)
        let otherEpic = WorkspaceAssociations.links(for: .init(project: "/other", ticket: "p-1"),
                                                    book: ChainBook([chain]), sessions: [a, b], results: [])
        #expect(otherEpic.sessionIDs.isEmpty)
    }
}
