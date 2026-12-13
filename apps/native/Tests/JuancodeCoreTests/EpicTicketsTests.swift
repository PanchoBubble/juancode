import Foundation
import Testing
import JuancodeWire
@testable import JuancodeCore

@Suite("EpicTickets")
struct EpicTicketsTests {
    private func issue(_ id: String, status: String = "open", type: String = "task", parent: String? = "p-e",
                       ready: Bool = false, blockedBy: [String] = [], updatedAt: String? = nil) -> BeadsIssue {
        BeadsIssue(id: id, title: id, status: status, priority: 2, issueType: type, parent: parent,
                   dependencyCount: 0, dependentCount: 0, ready: ready, blocked: !blockedBy.isEmpty,
                   blockedBy: blockedBy, updatedAt: updatedAt)
    }

    @Test func groupsFourSectionsWithShortBlockers() {
        let kids = [
            issue("p-e.1", status: "in_progress"),
            issue("p-e.2", ready: true),
            issue("p-e.3", blockedBy: ["p-e.1", "p-x"]),
            issue("p-e.4", status: "closed"),
        ]
        let out = EpicTickets.sections(epic: "p-e", children: kids)
        #expect(out.map(\.0) == [.inProgress, .ready, .blocked, .done])
        let blocked = out[2].1[0]
        #expect(blocked.issue.id == "p-e.3")
        #expect(blocked.blockers == [".1", "p-x"])
        #expect(out[0].1[0].unblocks == ["p-e.3"])
    }

    @Test func progressCountsClosedChildrenOfOtherEpics() {
        let all = [
            issue("p-e", type: "epic", parent: nil),
            issue("p-f", type: "epic", parent: nil),
            issue("p-f.1", status: "closed", parent: "p-f"),
            issue("p-f.2", parent: "p-f"),
            issue("p-g", status: "closed", type: "epic", parent: nil),
        ]
        let out = EpicTickets.progress(all: all, except: "p-e")
        #expect(out.map(\.epic.id) == ["p-f"])
        #expect(out[0].done == 1 && out[0].total == 2)
    }

    @Test func issueDecodesWithoutBlockedByOrUpdatedAt() throws {
        let json = #"{"id":"a","title":"t","status":"open","priority":1,"issueType":"task","dependencyCount":0,"dependentCount":0,"ready":false,"blocked":false}"#
        let i = try JSONDecoder().decode(BeadsIssue.self, from: Data(json.utf8))
        #expect(i.blockedBy.isEmpty)
        #expect(i.updatedAt == nil)
        let withStamp = #"{"id":"b","title":"t","status":"open","priority":1,"issueType":"epic","dependencyCount":0,"dependentCount":0,"ready":false,"blocked":false,"updatedAt":"2026-12-13T10:00:00Z"}"#
        let b = try JSONDecoder().decode(BeadsIssue.self, from: Data(withStamp.utf8))
        #expect(b.updatedAt == "2026-12-13T10:00:00Z")
    }

    @Test func defaultEpicPicksMostRecentlyUpdatedOpenEpic() {
        let all = [
            issue("p-old", type: "epic", parent: nil, updatedAt: "2026-12-01T10:00:00Z"),
            issue("p-closed", status: "closed", type: "epic", parent: nil, updatedAt: "2026-12-13T12:00:00Z"),
            issue("p-new", type: "epic", parent: nil, updatedAt: "2026-12-10T10:00:00Z"),
            issue("p-nostamp", type: "epic", parent: nil, updatedAt: nil),
        ]
        #expect(EpicTickets.defaultEpic(in: all)?.id == "p-new")

        // A child updated more recently than another epic counts as activity on its epic.
        let withChildUpdate = all + [
            issue("p-old.1", status: "closed", parent: "p-old", updatedAt: "2026-12-13T11:00:00Z"),
        ]
        #expect(EpicTickets.defaultEpic(in: withChildUpdate)?.id == "p-old")

        // When no epic has a timestamp, list order is kept.
        let unstamped = [
            issue("p-a", type: "epic", parent: nil),
            issue("p-b", type: "epic", parent: nil),
        ]
        #expect(EpicTickets.defaultEpic(in: unstamped)?.id == "p-a")
    }

    @Test func workingSessionMatchesExactTicketAcrossMultiTicketLoopChain() {
        let loop = Chain(slug: "loop", members: [
            ChainMember(kind: .session, ref: "orch", addedAt: 1, role: "orchestrator"),
            ChainMember(kind: .beads, ref: "p-e.1", addedAt: 2),
            ChainMember(kind: .session, ref: "impl-1", addedAt: 3, role: "implementer", ticket: "p-e.1"),
            ChainMember(kind: .beads, ref: "p-e.2", addedAt: 4),
            ChainMember(kind: .session, ref: "impl-2", addedAt: 5, role: "implementer", ticket: "p-e.2"),
            ChainMember(kind: .session, ref: "impl-1-next", addedAt: 6, role: "implementer", ticket: "p-e.1"),
            ChainMember(kind: .beads, ref: "p-e.3", addedAt: 7),
        ], epic: "p-e")
        let book = ChainBook([loop])
        let live: Set<String> = ["orch", "impl-1", "impl-2", "impl-1-next"]

        // Latest matching session wins (handles rollover successors), never picking another ticket's worker.
        #expect(EpicTickets.workingSession(for: "p-e.1", in: book, exists: live.contains) == "impl-1-next")
        #expect(EpicTickets.workingSession(for: "p-e.2", in: book, exists: live.contains) == "impl-2")
        // A ticket with no session tagged for it must not falsely match impl-1/impl-2.
        #expect(EpicTickets.workingSession(for: "p-e.3", in: book, exists: live.contains) == nil)
        // Exact match works even when the ticket was not added as a separate `.beads` member.
        let dispatchOnly = Chain(slug: "d", members: [
            ChainMember(kind: .session, ref: "orch", addedAt: 1, role: "orchestrator"),
            ChainMember(kind: .session, ref: "impl-9", addedAt: 2, role: "implementer", ticket: "p-e.9"),
        ])
        let dBook = ChainBook([dispatchOnly])
        #expect(EpicTickets.workingSession(for: "p-e.9", in: dBook, exists: { $0 == "impl-9" }) == "impl-9")
        #expect(EpicTickets.chain(for: "p-e.9", in: dBook)?.slug == "d")

        // Fallback still works for legacy chains whose session members carry no ticket.
        let legacy = Chain(slug: "old", members: [
            ChainMember(kind: .session, ref: "orch", addedAt: 1, role: "orchestrator"),
            ChainMember(kind: .beads, ref: "p-old.1", addedAt: 2),
            ChainMember(kind: .session, ref: "legacy-worker", addedAt: 3, role: "implementer"),
        ])
        let lBook = ChainBook([legacy])
        #expect(EpicTickets.workingSession(for: "p-old.1", in: lBook, exists: { $0 == "legacy-worker" }) == "legacy-worker")
    }
}
