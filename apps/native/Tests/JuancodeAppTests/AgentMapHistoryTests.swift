import Foundation
import Testing
@testable import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

@Suite struct AgentMapHistoryTests {
    @Test func nestedChainsShareTheTopLevelSwarm() {
        let book = ChainBook([
            Chain(slug: "root", name: "Whole swarm"),
            Chain(slug: "child", members: [ChainMember(kind: .session, ref: "worker")], parent: "root")
        ])
        #expect(AgentMapHistory.swarm(for: "worker", in: book)?.id == "root")
        #expect(AgentMapHistory.swarm(for: "worker", in: book)?.title == "Whole swarm")
        #expect(AgentMapHistory.swarm(for: "solo", in: book) == nil)
    }

    private func session(_ id: String, project: String = "/project", time: Int = 10) -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: project, title: id,
                    status: .exited, exitCode: 0, createdAt: time, updatedAt: time,
                    cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
    }

    @Test func finishedSwarmStaysTogetherAcrossProjectsAndDays() {
        let entries = AgentMapHistory.entries(
            sessions: [session("lead"), session("child", project: "/other", time: 100_000_000), session("solo")],
            results: [], active: []) { id in id == "solo" ? nil : ("chain", "Swarm") }
        #expect(entries.map(\.id) == ["swarm:chain", "session:solo"])
        #expect(entries[0].sessions.map(\.id) == ["child", "lead"])
        #expect(entries[0].updatedAt == 100_000_000)
        #expect(entries[0].title == "Swarm")
        #expect(entries.filter { $0.matches(project: "/other", kind: "Swarms", projectOf: \.cwd) }.first?.sessions.count == 2)
        #expect(entries.filter { $0.matches(project: nil, kind: "Solo", projectOf: \.cwd) }.map(\.id) == ["session:solo"])
        #expect(entries.filter { $0.matches(project: "/missing", kind: "All", projectOf: \.cwd) }.isEmpty)
        let active = AgentMapHistory.entries(sessions: [session("lead"), session("child")], results: [], active: ["child"]) { _ in
            ("chain", "Swarm")
        }
        #expect(active.isEmpty)
    }

    @Test func retainedSnapshotsRecoverRemovedSwarmAndLatestReply() throws {
        func result(_ id: String, session meta: SessionMeta, time: Int) throws -> AttentionItem {
            let body: [String: Any] = ["id": id, "sessionId": meta.id, "kind": "completion", "createdAt": time,
                "updatedAt": time, "acknowledged": false, "resolved": true,
                "result": ["session": try JSONSerialization.jsonObject(with: JSONEncoder().encode(meta)),
                           "chainId": "removed", "chainName": "Retained swarm", "messages": [], "output": id,
                           "role": meta.id == "lead" ? "orchestrator" : "implementer"]]
            return try JSONDecoder().decode(AttentionItem.self, from: JSONSerialization.data(withJSONObject: body))
        }
        let results = try [result("old", session: session("lead"), time: 10),
                           result("latest", session: session("lead"), time: 30),
                           result("child-output", session: session("child", project: "/other"), time: 40)]
        let entries = AgentMapHistory.entries(sessions: [], results: results, active: []) { _ in nil }
        #expect(entries.count == 1)
        #expect(entries[0].sessions.count == 2)
        #expect(entries[0].finalReply?.result?.output == "latest")
        #expect(entries[0].title == "Retained swarm")
        #expect(entries[0].updatedAt == 40)
    }

    @Test func liveDoneSessionsStayActiveAndAreExcludedFromHistory() throws {
        func meta(_ id: String, status: SessionStatus, time: Int = 20) -> SessionMeta {
            SessionMeta(id: id, provider: .codex, cwd: "/project", title: id,
                        status: status, exitCode: status == .exited ? 0 : nil,
                        createdAt: time, updatedAt: time, cliSessionId: nil,
                        skipPermissions: false, worktreePath: nil, usage: nil)
        }
        func pebble(_ id: String, _ state: MapState, gone: Bool, children: [MapSession] = []) -> MapSession {
            MapSession(id: id, seatKey: id, title: id,
                       status: MapStatus(state: state, processGone: gone),
                       predecessors: [], children: children, subchains: [])
        }
        func savedResult(_ id: String, for session: SessionMeta) throws -> AttentionItem {
            let body: [String: Any] = [
                "id": id, "sessionId": session.id, "kind": "completion", "createdAt": session.updatedAt,
                "updatedAt": session.updatedAt, "acknowledged": false, "resolved": true,
                "result": ["session": try JSONSerialization.jsonObject(with: JSONEncoder().encode(session)),
                           "messages": [], "output": "output-\(session.id)", "role": "solo"],
            ]
            return try JSONDecoder().decode(AttentionItem.self, from: JSONSerialization.data(withJSONObject: body))
        }

        let liveOrch = meta("live-orch", status: .running, time: 50)
        let exitedChild = meta("exited-child", status: .exited, time: 45)
        let liveSolo = meta("live-solo", status: .running, time: 40)
        let exitedDoneSolo = meta("exited-done", status: .exited, time: 30)
        let exitedSolo = meta("exited-solo", status: .exited, time: 20)

        let map = AgentMap(
            chains: [
                MapChain(slug: "live-swarm", name: "Live swarm", roots: [
                    pebble("live-orch", .done, gone: false, children: [pebble("exited-child", .done, gone: true)]),
                ], subchains: []),
            ],
            unchained: [
                pebble("live-solo", .done, gone: false),
                pebble("exited-done", .done, gone: true),
                pebble("exited-solo", .exited, gone: true),
                pebble("needs-you-exited", .needsYou, gone: true),
            ],
            links: []
        )

        let active = AgentMapHistory.activeSessionIds(in: map)
        #expect(active == ["live-orch", "live-solo", "needs-you-exited"])

        let allRows = [liveOrch, exitedChild, liveSolo, exitedDoneSolo, exitedSolo]
        let results = try allRows.map { try savedResult("res-\($0.id)", for: $0) }
        let entries = AgentMapHistory.entries(sessions: allRows, results: results, active: active) { id in
            (id == "live-orch" || id == "exited-child") ? ("live-swarm", "Live swarm") : nil
        }
        #expect(entries.map(\.id) == ["session:exited-done", "session:exited-solo"])
    }
}
