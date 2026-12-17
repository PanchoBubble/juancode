import Foundation
import Testing
@testable import JuancodeCore
import JuancodeWire

@Suite struct NeedsYouDismissalsTests {
    private func makeDefaults() -> UserDefaults {
        let suite = "juancode.tests.needsYouDismissals.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func meta(_ id: String, status: SessionStatus = .running, dormant: Bool = false) -> SessionMeta {
        SessionMeta(
            id: id, provider: .claude, cwd: "/tmp/proj", title: id,
            status: status, exitCode: nil, createdAt: 1, updatedAt: 1,
            cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil,
            dormant: dormant
        )
    }

    @Test func handoffDismissalPersistsAndPrunesOldestBeyondCap() {
        let defaults = makeDefaults()
        var dismissals = NeedsYouDismissals()

        let ignoredFirst = dismissals.ignoreHandoff("h-1", nowMs: 1_000)
        #expect(ignoredFirst == true)
        let ignoredAgain = dismissals.ignoreHandoff("h-1", nowMs: 1_001)
        #expect(ignoredAgain == false)
        #expect(dismissals.isHandoffIgnored("h-1"))
        #expect(!dismissals.isHandoffIgnored("h-2"))

        dismissals.save(to: defaults)
        let reloaded = NeedsYouDismissals.load(from: defaults)
        #expect(reloaded.isHandoffIgnored("h-1"))
        #expect(!reloaded.isHandoffIgnored("h-2"))

        // Bounded retention drops the oldest entries when exceeding maxHandoffs.
        for i in 0..<(NeedsYouDismissals.maxHandoffs + 25) {
            dismissals.ignoreHandoff("h-cap-\(i)", nowMs: 10_000 + i)
        }
        #expect(dismissals.handoffIds.count == NeedsYouDismissals.maxHandoffs)
        #expect(!dismissals.isHandoffIgnored("h-1"))
        #expect(!dismissals.isHandoffIgnored("h-cap-0"))
        #expect(dismissals.isHandoffIgnored("h-cap-\(NeedsYouDismissals.maxHandoffs + 24)"))
    }

    @Test func proseDismissalPersistsBySignatureAndResurfacesOnNewTurnOrNewQuestion() {
        let defaults = makeDefaults()
        var dismissals = NeedsYouDismissals()

        let ignoredProse = dismissals.ignoreProse(
            sessionId: "s1",
            questions: ["Want me to push to main?"],
            reply: "Done refactoring Foo.swift.\n\nWant me to push to main?",
            nowMs: 2_000
        )
        #expect(ignoredProse)
        #expect(dismissals.isProseIgnored(
            sessionId: "s1",
            questions: ["Want me to push to main?"],
            reply: "Done refactoring Foo.swift.\n\nWant me to push to main?"
        ))

        // Relaunch round-trip: same questions + reply still ignored.
        dismissals.save(to: defaults)
        var reloaded = NeedsYouDismissals.load(from: defaults)
        #expect(reloaded.isProseIgnored(
            sessionId: "s1",
            questions: ["Want me to push to main?"],
            reply: "Done refactoring Foo.swift.\n\nWant me to push to main?"
        ))

        // A subsequent turn with a different question or different reply surfaces.
        #expect(!reloaded.isProseIgnored(
            sessionId: "s1",
            questions: ["Which branch should I rebase onto?"],
            reply: "Which branch should I rebase onto?"
        ))
        #expect(!reloaded.isProseIgnored(
            sessionId: "s1",
            questions: ["Want me to push to main?"],
            reply: "Done refactoring Bar.swift.\n\nWant me to push to main?"
        ))

        // Clearing on new turn (.busy) lets even an identical question resurface.
        let clearedProse = reloaded.clearProse(sessionId: "s1")
        #expect(clearedProse)
        #expect(!reloaded.isProseIgnored(
            sessionId: "s1",
            questions: ["Want me to push to main?"],
            reply: "Done refactoring Foo.swift.\n\nWant me to push to main?"
        ))

        // Bounded retention for prose entries.
        for i in 0..<(NeedsYouDismissals.maxProse + 15) {
            reloaded.ignoreProse(sessionId: "sp-\(i)", questions: ["Q\(i)?"], nowMs: 20_000 + i)
        }
        #expect(reloaded.prose.count == NeedsYouDismissals.maxProse)
        #expect(!reloaded.isProseIgnored(sessionId: "sp-0", questions: ["Q0?"]))
        #expect(reloaded.isProseIgnored(sessionId: "sp-\(NeedsYouDismissals.maxProse + 14)",
                                        questions: ["Q\(NeedsYouDismissals.maxProse + 14)?"]))
    }

    @Test func waitingDismissalIsPerEpisodeAndNotPersistedAcrossRelaunch() {
        let defaults = makeDefaults()
        var dismissals = NeedsYouDismissals()

        let ignoredWait = dismissals.ignoreWaiting(sessionId: "s-wait")
        #expect(ignoredWait)
        #expect(dismissals.isWaitingIgnored("s-wait"))

        // Waiting episodes are not persisted across relaunch.
        dismissals.save(to: defaults)
        let reloaded = NeedsYouDismissals.load(from: defaults)
        #expect(!reloaded.isWaitingIgnored("s-wait"))

        // Leaving .waitingInput clears the episode so a future prompt surfaces.
        let clearedWait = dismissals.clearWaiting(sessionId: "s-wait")
        #expect(clearedWait)
        #expect(!dismissals.isWaitingIgnored("s-wait"))
    }

    @Test func mapStatusAndWaitingSessionsRespectIgnoredWaiting() {
        let s = meta("s-term")
        #expect(MapStatus.of(s, activity: .waitingInput, openQuestion: false)
            == MapStatus(state: .needsYou, processGone: false, terminal: true))
        #expect(MapStatus.of(s, activity: .waitingInput, openQuestion: false, waitingIgnored: true)
            == MapStatus(state: .idle, processGone: false, terminal: false))
        // An open (non-ignored) question still marks the pebble Needs you.
        #expect(MapStatus.of(s, activity: .waitingInput, openQuestion: true, waitingIgnored: true)
            == MapStatus(state: .needsYou, processGone: false, terminal: false))

        let mapShown = AgentMap.build(
            sessions: [s], activities: ["s-term": .waitingInput],
            chains: ChainBook(), handoffs: [], trackedPrs: [], questionAskers: []
        )
        #expect(mapShown.tally[.needsYou] == 1)
        #expect(MapAttention.requests(mapShown).map(\.id) == ["s-term"])

        let mapIgnored = AgentMap.build(
            sessions: [s], activities: ["s-term": .waitingInput],
            chains: ChainBook(), handoffs: [], trackedPrs: [], questionAskers: [],
            ignoredWaiting: ["s-term"]
        )
        #expect(mapIgnored.tally[.needsYou] == nil)
        #expect(MapAttention.requests(mapIgnored).isEmpty)

        let candidates = [GlobalPause.Candidate(id: "s-term", isLive: true, isAgent: true)]
        #expect(WaitingSessions.project(candidates, activities: ["s-term": .waitingInput], since: [:]).map(\.id) == ["s-term"])
        #expect(WaitingSessions.project(candidates, activities: ["s-term": .waitingInput], since: [:], ignored: ["s-term"]).isEmpty)
    }
}
