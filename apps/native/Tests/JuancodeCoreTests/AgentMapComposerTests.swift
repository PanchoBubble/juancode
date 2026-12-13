import Foundation
import Testing
@testable import JuancodeCore

/// Who the map's work composer aims at (juancode-tsoj.6): the lead a task is queued to,
/// Flow A's fallback without one, Flow B's parent, Flow C's project.
@Suite struct AgentMapComposerTests {
    private func meta(_ id: String, running: Bool = true, dormant: Bool = false) -> SessionMeta {
        var m = SessionMeta(id: id, provider: .claude, cwd: "/r", title: id, status: running ? .running : .exited,
                            exitCode: nil, createdAt: 0, updatedAt: 0, cliSessionId: nil, skipPermissions: true,
                            worktreePath: nil, usage: nil)
        m.dormant = dormant
        return m
    }

    private func chain(_ members: [(String, String?)]) -> Chain {
        Chain(slug: "c", members: members.map { ChainMember(kind: .session, ref: $0.0, role: $0.1) })
    }

    @Test func leadIsTheOrchestratorEvenWhenNotFirst() {
        let c = chain([("impl", "implementer"), ("orch", "orchestrator")])
        #expect(AgentMapComposerModel.lead(of: c, sessions: [meta("impl"), meta("orch")])?.id == "orch")
    }

    @Test func goneOrchestratorFallsBackToFirstReachableRoot() {
        let c = chain([("orch", "orchestrator"), ("child", nil), ("root", nil)])
        let sessions = [meta("orch", running: false), meta("child"), meta("root")]
        let lead = AgentMapComposerModel.lead(of: c, sessions: sessions) { $0 == "child" ? "root" : nil }
        #expect(lead?.id == "root")
        // A dormant orchestrator still takes a queued prompt.
        #expect(AgentMapComposerModel.lead(of: c, sessions: [meta("orch", running: false, dormant: true)])?.id == "orch")
    }

    @Test func noReachableSessionMeansNewSessionInChain() {
        let c = chain([("gone", "orchestrator")])
        let lead = AgentMapComposerModel.lead(of: c, sessions: [meta("gone", running: false)])
        #expect(lead == nil)
        #expect(AgentMapComposerModel.defaultRouting(lead: lead) == .newInChain)
        #expect(AgentMapComposerModel.routings(lead: lead, selected: nil) == [.newInChain])
        #expect(AgentMapComposerModel.defaultRouting(lead: meta("x")) == .lead)
        #expect(AgentMapComposerModel.routings(lead: meta("x"), selected: "s") == [.lead, .newInChain, .underSelected])
    }

    @Test func childHangsUnderThePebbleSiblingUnderItsDispatcher() {
        let dispatcher: (String) -> String? = { $0 == "worker" ? "lead" : nil }
        #expect(AgentMapComposerModel.parent(of: "worker", sibling: false, dispatcher: dispatcher) == "worker")
        #expect(AgentMapComposerModel.parent(of: "worker", sibling: true, dispatcher: dispatcher) == "lead")
        // A sibling of the lead is a loose member of the chain.
        #expect(AgentMapComposerModel.parent(of: "lead", sibling: true, dispatcher: dispatcher) == nil)
    }

    @Test func newWorkTakesTheClickedTerritoryThenFilterThenFallback() {
        let territories = [(project: "/a", rect: CGRect(x: 0, y: 0, width: 100, height: 100)),
                           (project: "/b", rect: CGRect(x: 200, y: 0, width: 100, height: 100))]
        let hit = AgentMapComposerModel.territory(at: CGPoint(x: 250, y: 50), in: territories)
        #expect(hit == "/b")
        #expect(AgentMapComposerModel.territory(at: CGPoint(x: 150, y: 50), in: territories) == nil)
        #expect(AgentMapComposerModel.project(among: [hit, "/a"], fallback: "/f") == "/b")
        #expect(AgentMapComposerModel.project(among: [nil, "/a"], fallback: "/f") == "/a")
        #expect(AgentMapComposerModel.project(among: [nil, nil], fallback: "/f") == "/f")
    }

    /// juancode-map-composer-fix: an Assistant chat selected on the map aimed new work at
    /// `~/.juancode/oracle`, which is not a repo.
    @Test func newWorkNeverStartsInTheAssistantControlDir() {
        let oracle = "/Users/me/.juancode/oracle"
        #expect(AgentMapComposerModel.project(among: [nil, oracle, "/repo/a"], fallback: "/f") == "/repo/a")
        #expect(AgentMapComposerModel.project(among: [oracle], fallback: "/f") == "/f")
        #expect(AgentMapComposerModel.project(among: ["/x/ctl/sub"], fallback: "/f", controlDir: "/x/ctl") == "/f")
        #expect(AgentMapComposerModel.projects(["/repo/b", oracle, "/repo/a", "/repo/b"], current: oracle)
            == ["/repo/a", "/repo/b"])
    }
}
