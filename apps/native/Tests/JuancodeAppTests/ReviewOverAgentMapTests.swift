import AppKit
import JuancodeCore
import Testing
@testable import JuancodeApp

/// juancode-givn.6: the uncommitted-changes review and Quick Open stay on Agents at work.
@MainActor @Suite struct ReviewOverAgentMapTests {
    private func model() -> AppModel {
        _ = NSApplication.shared
        let rows = ["hidden", "open"].map {
            SessionMeta(id: $0, provider: .codex, cwd: "/tmp/review-map", title: $0,
                        status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                        cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        }
        let app = AppModel(core: FakeOracleCore(rows, liveIds: Set(rows.map(\.id))))
        app.sessions = rows
        app.selection = "hidden"
        app.showingAgentMap = true
        app.agentMapLastSession = "open"
        return app
    }

    @Test func openAndCloseKeepAgentsAtWorkAndTheOpenSession() {
        let app = model()
        for open in [{ app.toggleDiffReview() }, { app.openChanges(for: "open") }] {
            open()
            #expect(app.showingDiffReview && app.showingAgentMap)
            #expect(app.diffReviewTargetId == "open")
            #expect(app.selection == "hidden")
            app.toggleDiffReview()
            #expect(!app.showingDiffReview && app.showingAgentMap)
            #expect(app.currentSessionId == "open" && app.selection == "hidden")
        }
    }

    @Test func goingToAnotherSessionUncoversIt() {
        let app = model()
        app.mapStore.rebuild()
        app.openDiffReview()
        app.openOnAgentMap("hidden")
        #expect(!app.showingDiffReview && app.showingAgentMap)
    }

    @Test func quickOpenIsForTheOpenSession() {
        let app = model()
        app.openQuickOpen()
        #expect(app.showingQuickOpen && app.quickOpenSessionId == "open")
    }
}
