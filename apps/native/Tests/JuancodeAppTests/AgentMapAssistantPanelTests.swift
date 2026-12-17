import Foundation
import Testing
@testable import JuancodeApp
@testable import JuancodeCore
import JuancodeServices
import JuancodeWire

@MainActor @Suite struct AgentMapAssistantPanelTests {
    private func pebble(_ id: String, _ state: MapState = .idle, children: [MapSession] = []) -> MapSession {
        MapSession(id: id, seatKey: id, title: id, role: nil,
                   status: MapStatus(state: state, processGone: false),
                   predecessors: [], children: children, subchains: [])
    }

    private let chat = MapAssistantOrigin(id: "chat", title: "Plan relay")
    private let control = "/Users/me/.juancode/oracle"

    /// Chat "chat" started a chain across two repos (its orchestrator runs in the control dir)
    /// and one solo session; another chat started "other".
    private func fixture() -> (AgentMap, [MapProjects.Group]) {
        let relay = MapChain(slug: "relay", name: "Relay retry",
                             roots: [pebble("orch", .working, children: [
                                pebble("a", .working), pebble("b", .needsYou), pebble("c", .idle),
                             ])],
                             subchains: [], origin: chat)
        let other = MapChain(slug: "other", name: "Other", roots: [pebble("x", .working)], subchains: [],
                             origin: MapAssistantOrigin(id: "chat2", title: "Else"))
        var solo = pebble("s", .needsYou)
        solo.origin = chat
        let map = AgentMap(chains: [relay, other], unchained: [solo], links: [])
        let roots = ["orch": control, "a": "/r/juancode", "b": "/r/juancode", "c": "/r/luma", "x": "/r/luma", "s": "/r/luma"]
        let groups = MapProjects.groups(map, controlDir: control) { roots[$0] }
        return (map, groups)
    }

    @Test func explicitOracleOpensSelectExistingChatWithoutSpawning() {
        func meta(_ id: String, cwd: String, status: SessionStatus = .running) -> SessionMeta {
            SessionMeta(id: id, provider: .codex, cwd: cwd, title: id, status: status, exitCode: nil,
                        createdAt: 1, updatedAt: 1, cliSessionId: nil, skipPermissions: false,
                        worktreePath: nil, usage: nil)
        }
        let core = FakeOracleCore([meta("chat", cwd: OraclePaths.controlDir),
                                   meta("closed", cwd: OraclePaths.controlDir, status: .exited),
                                   meta("worker", cwd: "/repo")])
        let model = AppModel(core: core)
        var opened: [String] = []
        model.openAssistantChat = { opened.append($0) }
        #expect(!model.openMapSession("chat", savedOutput: false))
        #expect(!model.openMapSession("closed"))
        #expect(opened == ["chat", "closed"])
        #expect(core.created.withLock { $0.isEmpty })
        #expect(model.openMapSession("worker"))
        #expect(opened == ["chat", "closed"])
    }

    @Test func rollsUpAChatsChainsAcrossReposWithoutTheControlDir() {
        let (map, groups) = fixture()
        let work = AssistantWorkRollup.build(chat: "chat", map: map, groups: groups)
        #expect(work.rows.map(\.id) == ["relay", "s"])
        #expect(work.rows.map(\.chain) == ["relay", nil])
        #expect(work.rows[0].title == "Relay retry")
        // The orchestrator runs in the Oracle control dir: not work, not a repo.
        #expect(work.rows[0].sessions.map(\.id) == ["a", "b", "c"])
        #expect(!work.repos.contains(control))
        // luma has 2 sessions (c, s), juancode 2 (a, b): ties go by name.
        #expect(Set(work.repos) == ["/r/juancode", "/r/luma"])
        #expect(work.repos.first == "/r/juancode")
        #expect(work.rows[0].projects.count == 2)
        #expect(work.sessionCount == 4)
        #expect(work.working == 1)
        #expect(work.needsYou == 2)
        #expect(work.subline == "juancode +1 · 1 chain · 1 solo · 4 sessions")
    }

    @Test func chatsWithoutWorkHaveNoRollup() {
        let (map, groups) = fixture()
        let all = AssistantWorkRollup.byChat(map: map, groups: groups)
        #expect(Set(all.keys) == ["chat", "chat2"])
        #expect(AssistantWorkRollup.build(chat: "idle-chat", map: map, groups: groups).isEmpty)
    }

    @Test func scopeAskersAreThoseWithAnOpenQuestion() {
        let (map, _) = fixture()
        let handoff = ChainHandoff(id: "h1", chainSlug: "relay", source: .session("b"), target: .human,
                                   beadsIssue: nil, summary: "❓ Ship it?", createdAt: 1, updatedAt: 1, state: .pending)
        let prose: [String: AppModel.ProseQuestion] = ["s": .init(questions: ["Continue?"], reply: "Continue?", at: 2)]
        // "x" is outside the scope; "a" is in it but asks nothing.
        let askers = AgentMapAssistantPanel.askers(in: ["a", "b", "s"], map: map, handoffs: [handoff], prose: prose)
        #expect(askers.map(\.id) == ["b", "s"])
        #expect(AgentMapAssistantPanel.askers(in: ["a"], map: map, handoffs: [handoff], prose: prose).isEmpty)
    }

    @Test func briefStatusCountsUntriagedBriefItems() throws {
        let now = Date()
        let iso = ISO8601DateFormatter().string(from: now)
        func item(_ id: String, triaged: Bool) -> AssistantItem {
            AssistantItem(id: id, assistantId: "a", kind: "task", state: "proposed", sourceRefs: [], whyNow: id,
                          triagedAt: triaged ? iso : nil)
        }
        let brief = AssistantBrief(id: "b", assistantId: "a", localDate: "", timezone: "UTC", generatedAt: iso,
                                   coverage: [], itemIds: ["i1", "i2", "i3"])
        let snapshot = AssistantSnapshot(assistantId: "a", conversationId: "c", brief: brief,
                                         items: [item("i1", triaged: false), item("i2", triaged: true), item("i3", triaged: false)],
                                         memories: [], sources: [], messages: [])
        let status = AssistantGroup.briefStatus(snapshot, now: now)
        #expect(status.new == 2)
        #expect(status.at != nil)
        #expect(AssistantGroup.briefStatus(snapshot, now: now.addingTimeInterval(3 * 86_400)).at == nil)
        #expect(AssistantGroup.briefStatus(nil).new == 0)
    }
}
