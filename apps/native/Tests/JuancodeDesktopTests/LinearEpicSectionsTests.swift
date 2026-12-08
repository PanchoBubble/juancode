import Foundation
import Testing
import JuancodeCore
@testable import JuancodeDesktop

/// How a Linear project's tickets fall into the Tickets tab's four sections
/// (juancode-gxoe.15). No network.

private func ticket(_ id: String, _ type: String, priority: Int = 0, blockedBy: [String] = []) -> LinearTicket {
    LinearTicket(id: "id-\(id)", identifier: id, title: id, url: "", priority: priority,
                 stateName: type, stateType: type, stateColor: "", teamKey: "ENG",
                 branchName: "", updatedAt: nil, blockedBy: blockedBy)
}

@Suite struct LinearEpicSectionsTests {
    @Test func stateTypesMapToSections() {
        #expect(LinearEpicSections.section(of: ticket("A", "started")) == .inProgress)
        #expect(LinearEpicSections.section(of: ticket("A", "unstarted")) == .ready)
        #expect(LinearEpicSections.section(of: ticket("A", "backlog")) == .ready)
        #expect(LinearEpicSections.section(of: ticket("A", "triage")) == .ready)
        #expect(LinearEpicSections.section(of: ticket("A", "completed")) == .done)
        #expect(LinearEpicSections.section(of: ticket("A", "canceled")) == .done)
    }

    @Test func openBlockersMakeUnstartedWorkBlockedButNotStartedOrFinishedWork() {
        let blockers = ["ENG-1"]
        #expect(LinearEpicSections.section(of: ticket("A", "unstarted", blockedBy: blockers)) == .blocked)
        #expect(LinearEpicSections.section(of: ticket("A", "backlog", blockedBy: blockers)) == .blocked)
        #expect(LinearEpicSections.section(of: ticket("A", "started", blockedBy: blockers)) == .inProgress)
        #expect(LinearEpicSections.section(of: ticket("A", "completed", blockedBy: blockers)) == .done)
    }

    @Test func sectionsComeInDisplayOrderSortedByPriorityThenId() {
        let tickets = [
            ticket("ENG-10", "unstarted", priority: 0), ticket("ENG-9", "unstarted", priority: 3),
            ticket("ENG-2", "unstarted", priority: 3), ticket("ENG-5", "unstarted", priority: 1),
            ticket("ENG-7", "completed"), ticket("ENG-3", "started"),
        ]
        let sections = LinearEpicSections.sections(tickets)
        #expect(sections.map(\.0) == [.inProgress, .ready, .done])
        #expect(sections[1].1.map(\.identifier) == ["ENG-5", "ENG-2", "ENG-9", "ENG-10"])
    }

    @Test func progressCountsFinishedOverAll() {
        let p = LinearEpicSections.progress([ticket("A", "completed"), ticket("B", "canceled"),
                                             ticket("C", "started"), ticket("D", "unstarted")])
        #expect(p.done == 2 && p.total == 4)
    }

    @Test func onlyUnfinishedBlockingRelationsAreParsedAsBlockers() throws {
        let json = """
        {"data":{"viewer":{"assignedIssues":{"nodes":[{"id":"1","identifier":"ENG-4","title":"t",
        "state":{"type":"unstarted"},"inverseRelations":{"nodes":[
        {"type":"blocks","issue":{"identifier":"ENG-1","state":{"type":"started"}}},
        {"type":"blocks","issue":{"identifier":"ENG-2","state":{"type":"completed"}}},
        {"type":"related","issue":{"identifier":"ENG-3","state":{"type":"started"}}}]}}],
        "pageInfo":{"hasNextPage":false}}}}}
        """
        let raw = try JSONDecoder().decode(RawTicketsForTest.self, from: Data(json.utf8))
        let page = try parseLinearTickets(raw).get()
        #expect(page.tickets.first?.blockedBy == ["ENG-1"])
    }
}
