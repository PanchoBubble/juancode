import AppKit
import Testing
import JuancodeClient
import JuancodeWire
@testable import JuancodeApp

@MainActor @Suite struct AgentMapSidebarTests {
    @Test func historyRowOpensInMapWithoutPinningOrActivating() {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        let id = UUID().uuidString
        app.sessions = [SessionMeta(id: id, provider: .claude, cwd: "/p", title: "old", status: .exited,
                                    exitCode: 0, createdAt: 1, updatedAt: 1, cliSessionId: nil,
                                    skipPermissions: false, worktreePath: nil, usage: nil)]
        app.showingAgentMap = true
        app.mapStore.rebuild()
        #expect(app.agentMap.hidden.contains { $0.id == id })
        let before = app.selection
        #expect(app.pickOnAgentMap(.session(id)))
        #expect(app.agentMapSidebarRequest == .session(id))
        #expect(app.showingAgentMap && app.selection == before)
        #expect(!app.mapPinned.contains(id))
    }
}
