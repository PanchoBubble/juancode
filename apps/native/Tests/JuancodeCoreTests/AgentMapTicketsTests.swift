import Foundation
import Testing
@testable import JuancodeCore
import JuancodeWire

/// The map's Tickets panel (juancode-l4im.45): picking a ticket reaches the pebbles on it.
@Suite struct AgentMapTicketsTests {
    private func pebble(_ id: String, predecessors: [String] = [], children: [MapSession] = []) -> MapSession {
        MapSession(id: id, seatKey: predecessors.first ?? id, title: id, role: nil,
                   status: MapStatus(state: .working, processGone: false),
                   predecessors: predecessors, children: children, subchains: [])
    }

    private func issue(_ id: String, _ status: String, p: Int = 2, type: String = "task", blocked: Bool = false) -> BeadsIssue {
        BeadsIssue(id: id, title: id, status: status, priority: p, issueType: type, parent: nil,
                   dependencyCount: 0, dependentCount: 0, ready: !blocked, blocked: blocked)
    }

    @Test func workersAreTheChainsDoersMappedToTheirLiveSuccessor() {
        let map = AgentMap(chains: [MapChain(slug: "c", name: "C", roots: [
            pebble("lead", children: [pebble("impl2", predecessors: ["impl1"]), pebble("tester")]),
        ], subchains: [])], unchained: [pebble("linear")], links: [])
        var chain = Chain(slug: "c", id: "c", name: "C", state: .active, createdAt: 0)
        chain.members = [
            ChainMember(kind: .session, ref: "lead", role: "orchestrator"),
            ChainMember(kind: .beads, ref: "x-1"),
            ChainMember(kind: .session, ref: "impl1", role: "implementer"),
            ChainMember(kind: .session, ref: "tester", role: "tester"),
            ChainMember(kind: .session, ref: "gone", role: "implementer"),
        ]
        // The handed-off implementer counts as its successor; the orchestrator and a session off the map do not.
        #expect(MapTickets.workers(chain: chain, map: map) == ["impl2", "tester"])
        #expect(MapTickets.workers(chain: nil, also: ["linear"], map: map) == ["linear"])
        // A chain of only its lead still points at the lead.
        chain.members = [ChainMember(kind: .session, ref: "lead", role: "orchestrator")]
        #expect(MapTickets.workers(chain: chain, map: map) == ["lead"])
    }

    @Test func sectionsPutWorkFirstAndLeaveOutEpicsAndClosed() {
        let s = MapTickets.sections([
            issue("a", "open", p: 2), issue("b", "in_progress"), issue("c", "open", p: 1),
            issue("d", "open", blocked: true), issue("e", "closed"), issue("f", "open", type: "epic"),
            issue("g", "deferred"),
        ])
        #expect(s.map(\.column) == [.inProgress, .blocked, .todo, .other("deferred")])
        #expect(s.first { $0.column == .todo }?.issues.map(\.id) == ["c", "a"])
    }
}
