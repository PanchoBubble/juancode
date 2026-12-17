import Foundation
import Testing
import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

@MainActor @Suite(.serialized) struct NeedsYouDismissalsAppTests {
    private func makeDefaults() -> UserDefaults {
        let suite = "juancode.tests.needsYouDismissalsApp.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeMeta(_ id: String, title: String = "Session", status: SessionStatus = .running) -> SessionMeta {
        SessionMeta(
            id: id, provider: .claude, cwd: "/tmp/proj", title: title,
            status: status, exitCode: nil, createdAt: 100, updatedAt: 100,
            cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil
        )
    }

    @Test func ignoreChainAskHandoffClearsAllProjectionsAndPersistsAcrossRelaunch() async {
        let defaults = makeDefaults()
        let meta = makeMeta("s-ask", title: "Asker")
        let chain = Chain(slug: "c-ask", members: [.init(kind: .session, ref: meta.id, role: "orchestrator")])
        let handoff = ChainHandoff(
            id: "h-ignore-1", chainSlug: chain.slug, source: .session(meta.id), target: .human,
            summary: "❓ Ship now?\n1. Yes\n2. No", createdAt: Int(Date().timeIntervalSince1970 * 1000) + 1_000
        )

        let core1 = FakeOracleCore([meta], liveIds: [meta.id], chains: [chain], handoffs: [handoff])
        let app1 = AppModel(core: core1, dismissalsDefaults: defaults)
        await Nap.ms(30)
        app1.sessions = [meta]
        app1.setActivity(meta.id, .idle)
        app1.mapStore.rebuild()

        #expect(app1.assistantQuestions.map(\.id) == [handoff.id])
        #expect(app1.openQuestions(in: chain.slug).map(\.id) == [handoff.id])
        #expect(app1.agentMap.tally[.needsYou] == 1)
        #expect(WorkspaceNeedsYou(app1, project: nil).questions.map(\.id) == [handoff.id])

        // Ignore without touching PTY or killing the session.
        app1.ignoreQuestion(handoff)

        #expect(app1.assistantQuestions.isEmpty)
        #expect(app1.openQuestions(in: chain.slug).isEmpty)
        #expect(app1.agentMap.tally[.needsYou] == nil)
        #expect(WorkspaceNeedsYou(app1, project: nil).count == 0)
        #expect(core1.killedIds.withLock { $0 }.isEmpty)
        #expect(core1.liveKillIds.withLock { $0 }.isEmpty)

        // Relaunch with the same UserDefaults keeps the ignored handoff hidden.
        let core2 = FakeOracleCore([meta], liveIds: [meta.id], chains: [chain], handoffs: [handoff])
        let app2 = AppModel(core: core2, dismissalsDefaults: defaults)
        await Nap.ms(30)
        app2.sessions = [meta]
        app2.setActivity(meta.id, .idle)
        app2.mapStore.rebuild()

        #expect(app2.assistantQuestions.isEmpty)
        #expect(app2.openQuestions(in: chain.slug).isEmpty)
        #expect(app2.agentMap.tally[.needsYou] == nil)
    }

    @Test func ignoreProseQuestionPersistsAcrossRelaunchAndResurfacesOnNewTurn() async {
        let defaults = makeDefaults()
        let meta = makeMeta("s-prose", title: "Prose worker")
        let core1 = FakeOracleCore([meta], liveIds: [meta.id])
        let app1 = AppModel(core: core1, dismissalsDefaults: defaults)
        await Nap.ms(30)
        app1.sessions = [meta]
        app1.setActivity(meta.id, .idle)
        let firstReply = "Updated config.\n\nWant me to commit this?"
        app1.detectedProseQuestions[meta.id] = .init(
            questions: ["Want me to commit this?"], reply: firstReply, at: 5_000
        )
        app1.mapStore.rebuild()

        #expect(app1.proseQuestions[meta.id]?.questions == ["Want me to commit this?"])
        #expect(app1.sessionProseQuestions.map(\.session.id) == [meta.id])
        #expect(app1.agentMap.tally[.needsYou] == 1)
        #expect(WorkspaceNeedsYou(app1, project: nil).questions.count == 1)

        app1.ignoreProseQuestion(sessionId: meta.id)

        #expect(app1.proseQuestions.isEmpty)
        #expect(app1.sessionProseQuestions.isEmpty)
        #expect(app1.agentMap.tally[.needsYou] == nil)
        #expect(WorkspaceNeedsYou(app1, project: nil).count == 0)

        // Relaunch restores the same idle reply with a brand-new `at` timestamp: still ignored.
        let core2 = FakeOracleCore([meta], liveIds: [meta.id])
        let app2 = AppModel(core: core2, dismissalsDefaults: defaults)
        await Nap.ms(30)
        app2.sessions = [meta]
        app2.setActivity(meta.id, .idle)
        app2.detectedProseQuestions[meta.id] = .init(
            questions: ["Want me to commit this?"], reply: firstReply, at: 99_000, restored: true
        )
        app2.mapStore.rebuild()

        #expect(app2.proseQuestions.isEmpty)
        #expect(app2.agentMap.tally[.needsYou] == nil)

        // A new prose question from a later turn surfaces immediately.
        app2.detectedProseQuestions[meta.id] = .init(
            questions: ["Should I push to main too?"], reply: "Committed.\n\nShould I push to main too?", at: 100_000
        )
        app2.mapStore.rebuild()
        #expect(app2.proseQuestions[meta.id]?.questions == ["Should I push to main too?"])
        #expect(app2.agentMap.tally[.needsYou] == 1)

        // Starting a new busy turn clears any prior prose dismissal so even identical wording resurfaces.
        app2.ignoreProseQuestion(sessionId: meta.id)
        #expect(app2.proseQuestions.isEmpty)
        app2.trackProseQuestion(meta.id, prev: .idle, next: .busy)
        app2.detectedProseQuestions[meta.id] = .init(
            questions: ["Should I push to main too?"], reply: "Committed.\n\nShould I push to main too?", at: 105_000
        )
        app2.mapStore.rebuild()
        #expect(app2.proseQuestions[meta.id]?.questions == ["Should I push to main too?"])
    }

    @Test func ignoreWaitingSessionClearsBadgesAndResurfacesOnNextWaitingEpisode() async {
        let defaults = makeDefaults()
        let meta = makeMeta("s-wait", title: "Terminal prompt")
        let core = FakeOracleCore([meta], liveIds: [meta.id])
        let app = AppModel(core: core, dismissalsDefaults: defaults)
        await Nap.ms(30)
        app.sessions = [meta]
        app.setActivity(meta.id, .waitingInput)
        app.mapStore.rebuild()

        #expect(app.assistantWaitingSessions.map(\.id) == [meta.id])
        #expect(app.isWaitingForNeedsYou(meta.id))
        #expect(app.agentMap.tally[.needsYou] == 1)
        #expect(WorkspaceNeedsYou(app, project: nil).sessions.map(\.id) == [meta.id])

        // Ignore current waiting episode without killing or writing to PTY.
        app.ignoreWaitingSession(meta.id)

        #expect(app.assistantWaitingSessions.isEmpty)
        #expect(!app.isWaitingForNeedsYou(meta.id))
        #expect(app.waitingSessions.isEmpty)
        #expect(app.agentMap.tally[.needsYou] == nil)
        #expect(WorkspaceNeedsYou(app, project: nil).count == 0)
        #expect(core.killedIds.withLock { $0 }.isEmpty)

        // Duplicate waitingInput update keeps the episode ignored.
        app.setActivity(meta.id, .waitingInput)
        #expect(!app.isWaitingForNeedsYou(meta.id))

        // Leaving waitingInput (session resumes busy) clears the episode dismissal.
        app.setActivity(meta.id, .busy)
        #expect(!app.needsYouDismissals.isWaitingIgnored(meta.id))

        // A subsequent waitingInput episode surfaces normally.
        app.setActivity(meta.id, .waitingInput)
        app.mapStore.rebuild()
        #expect(app.isWaitingForNeedsYou(meta.id))
        #expect(app.assistantWaitingSessions.map(\.id) == [meta.id])
        #expect(app.agentMap.tally[.needsYou] == 1)
        #expect(WorkspaceNeedsYou(app, project: nil).sessions.map(\.id) == [meta.id])
    }
}
