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
        app.agentMapLastSession = "open"
        return app
    }

    @Test func openAndCloseKeepAgentsAtWorkAndTheOpenSession() {
        let app = model()
        for open in [{ app.toggleDiffReview() }, { app.openChanges(for: "open") }] {
            open()
            #expect(app.showingDiffReview && app.showingAgentMap)
            #expect(app.diffReviewTargetId == "open")
            app.toggleDiffReview()
            #expect(!app.showingDiffReview && app.showingAgentMap)
            #expect(app.currentSessionId == "open")
        }
    }

    @Test func aPrReviewOpenedFromGitHubClosesBackToIt() {
        let app = model()
        let pr = PullRequest(number: 7, title: "Fix", url: "https://github.com/test/repo/pull/7",
                             branch: "fix", draft: false, checks: .pending, author: "owner")
        app.showingGitHub = true
        app.openPrDiffReview(pr, cwd: "/tmp/review-map")
        #expect(app.showingDiffReview && !app.showingGitHub)
        app.closeDiffReview()
        #expect(app.showingGitHub && !app.showingAgentMap)
        app.openAgentMap()
        app.openPrDiffReview(pr, cwd: "/tmp/review-map")
        app.closeDiffReview()
        #expect(app.showingAgentMap)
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
