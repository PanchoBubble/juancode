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

    @Test func cardTargetUsesOwnOrchestratorSuccessorBeforeLeadFallback() throws {
        let worker = session("worker")
        let old = session("lead", parent: "worker")
        var successor = session("successor", parent: "worker")
        successor.successorOf = old.id
        let nested = session("nested", parent: "worker")
        let chains = ChainBook([
            Chain(slug: "parent", members: [ChainMember(kind: .session, ref: worker.id),
                                           ChainMember(kind: .session, ref: old.id, role: "orchestrator")]),
            Chain(slug: "nested", members: [ChainMember(kind: .session, ref: nested.id, role: "orchestrator")], parent: "parent"),
        ])
        let map = AgentMap.build(sessions: [worker, old, successor, nested], activities: [:], chains: chains,
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        var chain = try #require(map.chains.first)
        #expect(DenseMapList.cards(map).first?.terminalSessionId == "successor")
        chain.roots = chain.roots.map { root in
            var root = root
            root.children = root.children.filter { $0.id != "successor" }
            return root
        }
        #expect(DenseMapList.cards(AgentMap(chains: [chain], unchained: [], links: [])).first?.terminalSessionId == "worker")
        chain.roots = []
        #expect(DenseMapList.cards(AgentMap(chains: [chain], unchained: [], links: [])).first?.terminalSessionId == nil)
    }

    @Test func workingCardsComeBeforeIdleAndFinishedCards() {
        func card(_ id: String, _ state: MapState) -> MapSession {
            MapSession(id: id, seatKey: id, title: id, status: MapStatus(state: state, processGone: state == .exited),
                       predecessors: [], children: [], subchains: [])
        }
        let map = AgentMap(chains: [], unchained: [card("done", .done), card("idle", .idle), card("working", .working),
                                                   card("exited", .exited), card("starting", .starting), card("idle2", .idle)],
                           links: [])
        #expect(DenseMapList.cards(map).map(\.id) == ["working", "starting", "idle", "idle2", "done", "exited"].map { "session:\($0)" })
    }

    @Test func openRequestsAndFailuresNeverCountAsFinished() {
        for state in MapState.allCases {
            let session = MapSession(id: "s", seatKey: "s", title: "s", status: MapStatus(state: state, processGone: true),
                                     predecessors: [], children: [], subchains: [])
            #expect(DenseMapList.isFinished(session) == (state == .done || state == .exited))
        }
    }
}
