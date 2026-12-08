import Foundation
import Testing
import JuancodeWire
@testable import JuancodeCore

@Suite("EpicTickets")
struct EpicTicketsTests {
    private func issue(_ id: String, status: String = "open", type: String = "task", parent: String? = "p-e",
                       ready: Bool = false, blockedBy: [String] = []) -> BeadsIssue {
        BeadsIssue(id: id, title: id, status: status, priority: 2, issueType: type, parent: parent,
                   dependencyCount: 0, dependentCount: 0, ready: ready, blocked: !blockedBy.isEmpty,
                   blockedBy: blockedBy)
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

    @Test func issueDecodesWithoutBlockedBy() throws {
        let json = #"{"id":"a","title":"t","status":"open","priority":1,"issueType":"task","dependencyCount":0,"dependentCount":0,"ready":false,"blocked":false}"#
        let i = try JSONDecoder().decode(BeadsIssue.self, from: Data(json.utf8))
        #expect(i.blockedBy.isEmpty)
    }
}
