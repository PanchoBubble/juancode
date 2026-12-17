import Foundation
import Testing
@testable import JuancodeCore
import JuancodeWire

@Suite struct DenseMapListTests {
    private func session(_ id: String, project: String = "/w/one", parent: String? = nil) -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: project, title: id, status: .running, exitCode: nil,
                    createdAt: 1, updatedAt: 1, cliSessionId: nil, skipPermissions: false,
                    worktreePath: nil, usage: nil, parentSessionId: parent)
    }

    @Test func crossProjectSwarmOpensOnlyItsOwnSessionsIncludingNestedWork() {
        let rows = [session("lead"), session("child", project: "/w/two", parent: "lead"),
                    session("nested", parent: "child"), session("other"), session("solo")]
        let chains = ChainBook([
            Chain(slug: "swarm", members: ["lead", "child"].map { ChainMember(kind: .session, ref: $0) }),
            Chain(slug: "nested", members: [ChainMember(kind: .session, ref: "nested")], parent: "swarm"),
            Chain(slug: "other", members: [ChainMember(kind: .session, ref: "other")]),
        ])
        let map = AgentMap.build(sessions: rows, activities: ["lead": .busy, "child": .busy, "nested": .busy, "other": .busy, "solo": .busy],
                                 chains: chains, handoffs: [], trackedPrs: [], questionAskers: [])
        let groups = MapProjects.groups(map) { id in rows.first { $0.id == id }?.cwd }
        let filtered = MapProjects.showing(map, groups: groups, project: "/w/two")
        let cards = DenseMapList.cards(filtered)
        #expect(cards.count == 1)
        #expect(cards.first?.id == "swarm:swarm")
        #expect(Set(cards.first?.sessions.map(\.id) ?? []) == ["lead", "child", "nested"])
        #expect(DenseMapList.cards(map).flatMap(\.sessions).map(\.id).count == Set(rows.map(\.id)).count)
    }

    @Test func openRequestsAndFailuresNeverCountAsFinished() {
        for state in MapState.allCases {
            let session = MapSession(id: "s", seatKey: "s", title: "s", status: MapStatus(state: state, processGone: true),
                                     predecessors: [], children: [], subchains: [])
            #expect(DenseMapList.isFinished(session) == (state == .done || state == .exited))
        }
    }
}
