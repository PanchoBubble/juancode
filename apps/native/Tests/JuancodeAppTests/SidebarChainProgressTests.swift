import Testing
import JuancodeCore
@testable import JuancodeApp

@Suite @MainActor struct SidebarChainProgressTests {
    private func session(_ id: String, status: SessionStatus = .running,
                         successorOf: String? = nil) -> SessionMeta {
        var meta = SessionMeta(id: id, provider: .claude, cwd: "/tmp", title: id, status: status,
                               exitCode: nil, createdAt: 0, updatedAt: 0, cliSessionId: nil,
                               skipPermissions: false, worktreePath: nil, usage: nil, dormant: false)
        meta.successorOf = successorOf
        return meta
    }

    private func member(_ ref: String, role: String?, done: Bool? = nil) -> ChainMember {
        var m = ChainMember(kind: .session, ref: ref, role: role)
        m.done = done
        return m
    }

    @Test func skipsLiveBuildWhenNoChainsAreVisible() {
        var liveBuilds = 0
        let progress = SidebarView.chainProgresses(for: []) {
            liveBuilds += 1
            return RightPanelLive()
        }
        #expect(progress.isEmpty)
        #expect(liveBuilds == 0)
    }

    @Test func buildsLiveOnceAcrossManyChainsAndMatchesChainPanelRow() throws {
        let alpha = Chain(slug: "alpha", members: [
            member("orch", role: "orchestrator"),
            member("p1", role: "planner", done: true),
            member("i1", role: "implementer"),
            member("i2", role: "implementer"),
            member("i3", role: "implementer"),
        ])
        let beta = Chain(slug: "beta", members: [
            member("old", role: "implementer"),
            member("new", role: "implementer"),
            member("t1", role: "tester"),
        ])
        var closedQ = ChainHandoff(id: "q-closed", chainSlug: "alpha", source: .session("i2"),
                                   target: .human, summary: "❓ old")
        closedQ.state = .closed
        let openQ = ChainHandoff(id: "q-open", chainSlug: "alpha", source: .session("i3"),
                                 target: .human, summary: "❓ ship?")
        let note = ChainHandoff(id: "h-note", chainSlug: "beta", source: .human,
                                target: .session("t1"), summary: "note")
        let fullLive = RightPanelLive(
            handoffs: [closedQ, openQ, note],
            sessions: [
                "i1": session("i1", status: .exited),
                "old": session("old", status: .exited),
                "new": session("new", successorOf: "old"),
            ],
            activity: ["i2": .busy, "new": .waitingInput],
            prChecks: ["o/r#1": .failing])

        var liveBuilds = 0
        // Duplicate `alpha` verifies deduplication alongside single-pass live build.
        let progress = SidebarView.chainProgresses(for: [alpha, beta, alpha]) {
            liveBuilds += 1
            return RightPanelLive(handoffs: fullLive.handoffs,
                                  sessions: fullLive.sessions,
                                  activity: fullLive.activity)
        }

        #expect(liveBuilds == 1)
        #expect(progress["alpha"] == chainPanelRow(alpha, live: fullLive).progress)
        #expect(progress["beta"] == chainPanelRow(beta, live: fullLive).progress)
        let alphaProgress = try #require(progress["alpha"])
        #expect(alphaProgress.done == 2 && alphaProgress.working == 1 && alphaProgress.waiting == 1 && alphaProgress.notStarted == 0)
        let betaProgress = try #require(progress["beta"])
        #expect(betaProgress.done == 0 && betaProgress.working == 0 && betaProgress.waiting == 1 && betaProgress.notStarted == 1)
    }
}
