import Foundation
import Testing
import JuancodeCore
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
}
