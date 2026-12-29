import AppKit
import Testing
import JuancodeClient
import JuancodeCore
import JuancodeDesktop
@testable import JuancodeApp

/// With `a` selected in the covered terminal view and `b` open on Agents at
/// work, every action hits `b`; with no panel open, nothing hits `a`.
@MainActor @Suite(.serialized) struct CurrentSessionTests {
    private func meta(_ id: String, cwd: String? = nil) -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: cwd ?? "/tmp/givn4-\(id)", title: id, status: .running,
                    exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: "cli-\(id)",
                    skipPermissions: false, worktreePath: nil, usage: nil)
    }

    private func open(_ panel: String?, chains: [Chain] = []) -> (AppModel, FakeOracleCore) {
        _ = NSApplication.shared
        let rows = [meta("a"), meta("b"), meta("c")]
        let core = FakeOracleCore(rows, liveIds: ["a", "b", "c"], chains: chains)
        let app = AppModel(core: core)
        app.sessions = rows
        app.mapStore.rebuild()
        app.selection = "a"
        app.showingAgentMap = true
        app.agentMapLastSession = panel
        return (app, core)
    }

    @Test func actionsHitTheOpenPanelAndNeverTheCoveredSelection() async {
        let chain = Chain(slug: "work", name: "Work", members: [ChainMember(kind: .session, ref: "b")])
        let (app, _) = open("b", chains: [chain])
        let oracle = OracleModel(app: app)
        #expect(app.currentSessionId == "b")
        #expect(pinShortcutTarget(model: app, oracle: oracle) == "b")
        #expect(app.newSessionTarget()?.cwd == "/tmp/givn4-b")
        #expect(app.activeProjectFolder == app.repoRoot(forSession: meta("b")))
        #expect(app.splitTarget(for: "c") == (TerminalBackend.shared.useGhostty ? "b" : nil))

        // A tool that covers the panel leaves nothing to act on; PRs sit beside it.
        app.agentMapActivePanel = .assistant
        #expect(app.currentSessionId == nil)
        app.agentMapActivePanel = .prs
        #expect(app.currentSessionId == "b")

        await Nap.ms(100) // the chain book arrives on the next main-actor turn
        app.toggleChainForSelection()
        #expect(app.chainView?.slug == "work" && app.chainView?.returnTo.mapSession == "b")

        let (review, _) = open("b")
        performShortcut(.openChangesForCurrentSession, model: review, oracle: OracleModel(app: review))
        #expect(review.showingDiffReview && review.diffReviewTargetId == "b")
    }

    @Test func noPanelMeansNoSessionOrTheProjectDefault() {
        let (app, core) = open(nil)
        let filter = app.agentMapProject
        defer { app.agentMapProject = filter }
        app.agentMapProject = "/tmp/givn4-default"
        let oracle = OracleModel(app: app)
        #expect(pinShortcutTarget(model: app, oracle: oracle) == nil)
        #expect(app.newSessionTarget() == nil)
        #expect(app.splitTarget(for: "c") == nil)
        #expect(app.activeProjectFolder == "/tmp/givn4-default")
        for action in [ShortcutAction.togglePin, .diffReview, .openChangesForCurrentSession, .refreshTerminal, .toggleChain] {
            performShortcut(action, model: app, oracle: oracle)
        }
        #expect(app.showingAgentMap && app.selection == "a")
        #expect(!app.isPinned("a") && !app.showingDiffReview && app.chainView == nil)
        #expect(core.liveKillIds.withLock { $0 }.isEmpty)
    }

    @Test func deepRefreshRestartsOnlyTheOpenPanelsSession() async {
        let (app, core) = open("b")
        core.resumeWorks.withLock { $0 = true }
        app.deepRefreshSelectedTerminal()
        app.deepRefreshSelectedTerminal() // a second press while it restarts does nothing
        for _ in 0..<30 where core.resumedIds.withLock({ $0 }).isEmpty { await Nap.ms(100) }
        await Nap.ms(200)
        #expect(core.liveKillIds.withLock { $0 } == ["b"])
        #expect(core.resumedIds.withLock { $0 } == ["b"])
        #expect(core.isLiveForTest("a") && app.showingAgentMap)
    }

    @Test func reaperNeverSleepsTheOpenPanelOrItsPartner() async {
        guard TerminalBackend.shared.useGhostty else { return }
        let (app, core) = open("b")
        app.splitOnAgentMap("b", with: "c")
        await Nap.ms(100)
        #expect(core.reaperProtected.withLock { $0 }.isSuperset(of: ["a", "b", "c"]))
    }

    @Test func handoffFollowsInThePanelAndLeavesTheOwnerOnTheMap() {
        let (app, _) = open("b")
        app.sessions[2].cwd = app.sessions[1].cwd
        app.handoffOutcomes["b"] = .succeeded(successor: "c", warnings: [])
        #expect(app.showingAgentMap && app.agentMapLastSession == "c" && app.selection == "a")

        // The covered selection's handoff moves nothing.
        let (other, _) = open("b")
        other.sessions[2].cwd = other.sessions[0].cwd
        other.handoffOutcomes["a"] = .succeeded(successor: "c", warnings: [])
        #expect(other.showingAgentMap && other.agentMapLastSession == "b" && other.selection == "a")
    }

    @Test func closingOrKillingTheCoveredSessionStaysOnTheMap() {
        let (killed, _) = open("b")
        killed.killSession("a")
        #expect(killed.showingAgentMap && killed.currentSessionId == "b")

        let (closed, core) = open("b")
        closed.closeSessions(["a", "c"])
        #expect(closed.showingAgentMap && closed.selection == nil && closed.currentSessionId == "b")
        #expect(core.isLiveForTest("b"))
        closed.closeSessions(["b"])
        #expect(closed.showingAgentMap && closed.currentSessionId == nil)

        let (deleted, _) = open("b")
        deleted.delete("a")
        #expect(deleted.showingAgentMap && deleted.selection == nil && deleted.currentSessionId == "b")
    }

    @Test func templatesNeverReachASessionOutOfSight() async {
        let template = PromptTemplate(id: "t", title: "T", body: "hello", createdAt: 1, updatedAt: 1)
        let (app, core) = open("b")
        app.submitTemplate(template)
        await Nap.ms(200)
        #expect(app.showingAgentMap && app.selection == "a")
        #expect(core.created.withLock { $0 }.isEmpty)

        // `a` lives in the default project, but nothing is open: a fresh session gets it.
        let (none, noneCore) = open(nil)
        let filter = none.agentMapProject
        defer { none.agentMapProject = filter }
        none.agentMapProject = "/tmp/givn4-a"
        none.submitTemplate(template)
        await Nap.ms(300)
        #expect(none.showingAgentMap && none.selection == "a")
        #expect(noneCore.created.withLock { $0 }.map(\.cwd) == ["/tmp/givn4-a"])
    }

    @Test func newSplitAndSwapUseTheOpenPanel() async {
        guard TerminalBackend.shared.useGhostty else { return }
        let (app, _) = open("b")
        app.quickNewSplitSession()
        for _ in 0..<30 where app.creatingSplit { await Nap.ms(100) }
        #expect(app.showingAgentMap && app.selection == "a")
        #expect(app.sessionPair(for: "b")?.second == "spawned-1")
        #expect(app.currentSessionId == "spawned-1")
        app.swapSessionSplit("b")
        #expect(app.sessionPair(for: "b")?.first == "spawned-1")

        // A sidebar session dropped on the panel's left half takes the other pane there.
        app.splitSession("b", with: "c", zone: .leading)
        #expect(app.showingAgentMap && app.selection == "a")
        #expect(app.sessionPair(for: "b")?.first == "c")
    }
}

private extension FakeOracleCore {
    func isLiveForTest(_ id: String) -> Bool { liveSession(id) != nil }
}
