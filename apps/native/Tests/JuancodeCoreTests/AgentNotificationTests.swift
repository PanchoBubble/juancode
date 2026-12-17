import Testing
@testable import JuancodeCore

/// Edge → OS-notification rules for background sessions (juancode-bao).
@Suite struct AgentNotificationTests {
    @Test func turnFinishingInBackgroundNotifies() {
        // App inactive: even the selected session finishing is worth a ding.
        #expect(agentNotificationEffect(prev: .busy, next: .idle, notify: true,
                                        isSelected: true, appActive: false) == .turnFinished)
        // App active but a different (unselected) pane finishes.
        #expect(agentNotificationEffect(prev: .busy, next: .idle, notify: true,
                                        isSelected: false, appActive: true) == .turnFinished)
    }

    @Test func workerCompletionIsSilentButApprovalStillNotifies() {
        #expect(agentNotificationEffect(prev: .busy, next: .idle, notify: true,
                                        isSelected: false, appActive: false, hasOrchestrator: true) == nil)
        #expect(agentNotificationEffect(prev: .busy, next: .waitingInput, notify: true,
                                        isSelected: false, appActive: false, hasOrchestrator: true) == .waitingForInput)
    }

    @Test func watchedSessionNeverNotifies() {
        // App frontmost and this is the session you're looking at — no surprise.
        #expect(agentNotificationEffect(prev: .busy, next: .idle, notify: true,
                                        isSelected: true, appActive: true) == nil)
        #expect(agentNotificationEffect(prev: .idle, next: .waitingInput, notify: true,
                                        isSelected: true, appActive: true) == nil)
    }

    @Test func waitingForInputNotifiesWhenNotWatched() {
        #expect(agentNotificationEffect(prev: .busy, next: .waitingInput, notify: true,
                                        isSelected: false, appActive: true) == .waitingForInput)
        #expect(agentNotificationEffect(prev: .idle, next: .waitingInput, notify: true,
                                        isSelected: true, appActive: false) == .waitingForInput)
    }

    @Test func teardownResetEdgeDoesNotNotify() {
        // ActivityDetector.reset() emits busy → idle with notify == false.
        #expect(agentNotificationEffect(prev: .busy, next: .idle, notify: false,
                                        isSelected: false, appActive: false) == nil)
    }

    @Test func newTurnStartingDoesNotNotify() {
        // Going busy is not a boundary you need to be told about.
        #expect(agentNotificationEffect(prev: .idle, next: .busy, notify: false,
                                        isSelected: false, appActive: false) == nil)
        #expect(agentNotificationEffect(prev: nil, next: .busy, notify: true,
                                        isSelected: false, appActive: false) == nil)
    }

    @Test func promptClearingBackToIdleDoesNotNotify() {
        // waitingInput → idle is emitted with notify == false (answered/repainted
        // away) and prev != .busy, so it is not a turn end either.
        #expect(agentNotificationEffect(prev: .waitingInput, next: .idle, notify: false,
                                        isSelected: false, appActive: false) == nil)
    }
}

/// Needs-you asks → one banner each, cleared once answered (juancode-needs-you-notify).
@Suite struct NeedsYouNoticesTests {
    let none: (String) -> Bool = { _ in false }

    @Test func asksOpenBeforeLaunchNeverBanner() {
        var notices = NeedsYouNotices()
        let old = NeedsYouAsk(sessionId: "a", key: "q1", text: "Ship?", preexisting: true)
        #expect(notices.reconcile([old], isWatched: none).post.isEmpty)
        // Answering it still clears whatever banner the session has.
        #expect(notices.reconcile([], isWatched: none).clear == ["a"])
    }

    @Test func newAskBannersOnce() {
        var notices = NeedsYouNotices()
        let ask = NeedsYouAsk(sessionId: "a", key: "q1", text: "Ship?")
        #expect(notices.reconcile([ask], isWatched: none).post == [ask])
        #expect(notices.reconcile([ask], isWatched: none).post.isEmpty)
        let prose = NeedsYouAsk(sessionId: "b", key: "prose:b:5", text: "Which one?")
        #expect(notices.reconcile([ask, prose], isWatched: none).post == [prose])
    }

    @Test func watchedSessionAskIsSilent() {
        var notices = NeedsYouNotices()
        let ask = NeedsYouAsk(sessionId: "a", key: "q1", text: "Ship?")
        #expect(notices.reconcile([ask], isWatched: { $0 == "a" }).post.isEmpty)
        // Looking away later does not replay it.
        #expect(notices.reconcile([ask], isWatched: none).post.isEmpty)
    }

    @Test func clearsOnlyWhenTheSessionHasNoOpenAsk() {
        var notices = NeedsYouNotices()
        let q1 = NeedsYouAsk(sessionId: "a", key: "q1", text: "One?")
        let q2 = NeedsYouAsk(sessionId: "a", key: "q2", text: "Two?")
        _ = notices.reconcile([q1, q2], isWatched: none)
        #expect(notices.reconcile([q2], isWatched: none).clear.isEmpty)
        #expect(notices.reconcile([], isWatched: none).clear == ["a"])
    }
}

/// The waiting_input edge on the map: only the session open in the map panel is watched.
@Suite struct WaitingInputOnMapTests {
    @Test func mapHidesStaleSelection() {
        #expect(isWatchingSession("a", appActive: true, showingAgentMap: true, selection: "a", mapPanelSession: nil) == false)
        #expect(isWatchingSession("a", appActive: true, showingAgentMap: true, selection: "b", mapPanelSession: "a"))
        #expect(isWatchingSession("a", appActive: true, showingAgentMap: false, selection: "a", mapPanelSession: nil))
        #expect(isWatchingSession("a", appActive: false, showingAgentMap: false, selection: "a", mapPanelSession: nil) == false)
        // Not watched → the waiting edge notifies.
        #expect(agentNotificationEffect(prev: .busy, next: .waitingInput, notify: true,
                                        isSelected: false, appActive: true) == .waitingForInput)
    }
}
