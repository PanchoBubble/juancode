import Foundation
import Testing
@testable import JuancodeApp
@testable import JuancodeCore
import JuancodeWire

@MainActor @Suite struct AgentMapQuestionCardTests {
    private func makeSession(
        id: String = "s1",
        predecessors: [String] = [],
        terminal: Bool = false
    ) -> MapSession {
        MapSession(
            id: id,
            seatKey: predecessors.first ?? id,
            title: "Retry limit",
            role: "implementer",
            status: MapStatus(state: .needsYou, processGone: false, terminal: terminal),
            predecessors: predecessors,
            children: [],
            subchains: []
        )
    }

    private func makeHandoff(
        id: String = "h1",
        sessionId: String = "s1",
        summary: String,
        beadsIssue: String? = nil,
        createdAt: Int = 1_000
    ) -> ChainHandoff {
        ChainHandoff(
            id: id,
            chainSlug: "relay",
            source: .session(sessionId),
            target: .human,
            beadsIssue: beadsIssue,
            summary: summary,
            createdAt: createdAt,
            updatedAt: createdAt,
            state: .pending
        )
    }

    @Test func resolvesChainAskHandoffWithOptionsRecommendedAndBlocked() {
        let handoff = makeHandoff(
            id: "h-retry",
            sessionId: "s-old",
            summary: """
            ❓ Which retry policy should we use for relay reconnect?
            1. Exponential backoff up to 3 tries (recommended)
            2. Fail immediately
            3. Ask every time
            Blocked: reconnect loop in relay client
            """,
            beadsIssue: "juancode-abc",
            createdAt: 4_200
        )
        let pebble = makeSession(id: "s-new", predecessors: ["s-old"])
        let prose: [String: AppModel.ProseQuestion] = [
            "s-new": .init(questions: ["Should I continue?"], reply: "Should I continue?", at: 5_000)
        ]

        let resolved = AgentMapQuestion.resolve(for: pebble, handoffs: [handoff], proseQuestions: prose)
        #expect(resolved.count == 1)
        let q = resolved[0]
        #expect(q.id == "h-retry")
        #expect(q.sessionId == "s-old")
        #expect(q.text == "Which retry policy should we use for relay reconnect?")
        #expect(q.options == ["Exponential backoff up to 3 tries", "Fail immediately", "Ask every time"])
        #expect(q.recommended == 0)
        #expect(q.blocked == "reconnect loop in relay client")
        #expect(q.ticket == "juancode-abc")
    }

    @Test func railRoutesQuestionsToTheirAskerAndOnlyKeyPromptsToTerminal() throws {
        let request = makeSession(id: "current", predecessors: ["original"])
        let terminal = makeSession(id: "picker", terminal: true)
        let prose = ["original": AppModel.ProseQuestion(questions: ["Should I continue?"], reply: "Should I continue?", at: 500)]
        let rail = WorkspaceNeedsYou(pending: [], requests: [request, terminal], prose: prose, replies: .shared)
        let question = try #require(rail.questions.first)
        #expect(question.sessionId == "original")
        #expect(question.options(at: 0) == ["Yes", "No"])
        #expect(rail.sessions.map(\.id) == ["picker"])

        let ask = makeHandoff(sessionId: "original", summary: "❓ Continue?\n1. Resume\n2. Stop")
        let updated = WorkspaceNeedsYou(pending: [ask], requests: [request], prose: prose, replies: .shared)
        #expect(updated.count == 1)
        #expect(updated.questions.first?.options == ["Resume", "Stop"])
    }

    @Test func resolvesProseQuestionsWithYesNoOptionsAndTerminalFallback() {
        let pebble = makeSession(id: "s1")
        let yesNo: [String: AppModel.ProseQuestion] = [
            "s1": .init(questions: ["Should I push straight to main?"], reply: "Should I push straight to main?", at: 2_000)
        ]
        let yesNoResolved = AgentMapQuestion.resolve(for: pebble, handoffs: [], proseQuestions: yesNo)
        #expect(yesNoResolved.count == 1)
        #expect(yesNoResolved[0].id == "prose:s1:2000")
        #expect(yesNoResolved[0].options == ["Yes", "No"])
        #expect(yesNoResolved[0].recommended == nil)

        let openEnded: [String: AppModel.ProseQuestion] = [
            "s1": .init(questions: ["Which port should the proxy listen on?"], reply: "Which port?", at: 3_000)
        ]
        let openResolved = AgentMapQuestion.resolve(for: pebble, handoffs: [], proseQuestions: openEnded)
        #expect(openResolved.count == 1)
        #expect(openResolved[0].options.isEmpty)

        let multiAsk: [String: AppModel.ProseQuestion] = [
            "s1": .init(questions: ["Keep the cache?", "Which TTL?"], reply: "Questions", at: 4_000)
        ]
        let multiResolved = AgentMapQuestion.resolve(for: pebble, handoffs: [], proseQuestions: multiAsk)
        #expect(multiResolved.count == 1)
        #expect(multiResolved[0].text == "1. Keep the cache?\n2. Which TTL?")
        #expect(multiResolved[0].options.isEmpty)

        // Terminal-waiting session has no chain_ask or prose questions.
        let terminalPebble = makeSession(id: "s-term", terminal: true)
        #expect(AgentMapQuestion.resolve(for: terminalPebble, handoffs: [], proseQuestions: [:]).isEmpty)
    }

    @Test func optionClickFillsDraftWithoutAutoSendingAndSupportsEditing() {
        var store = AgentMapQuestionStore()
        let options = ["Exponential backoff", "Fail immediately"]

        // Selecting an option fills the draft and does NOT start sending.
        store.selectOption(0, options: options, for: "q1")
        #expect(store.draft(for: "q1").text == "Exponential backoff")
        #expect(store.draft(for: "q1").selectedOption == 0)
        #expect(store.draft(for: "q1").sending == false)
        #expect(store.draft(for: "q1").canSend == true)

        // Clicking another option replaces the draft without sending.
        store.selectOption(1, options: options, for: "q1")
        #expect(store.draft(for: "q1").text == "Fail immediately")
        #expect(store.draft(for: "q1").selectedOption == 1)
        #expect(store.draft(for: "q1").sending == false)

        // Editing the draft keeps custom text and clears option highlight.
        store.updateText("Fail immediately and log", options: options, for: "q1")
        #expect(store.draft(for: "q1").text == "Fail immediately and log")
        #expect(store.draft(for: "q1").selectedOption == nil)

        // Re-selecting option 1, then clicking it again unmodified, toggles it off.
        store.selectOption(1, options: options, for: "q1")
        #expect(store.draft(for: "q1").selectedOption == 1)
        store.selectOption(1, options: options, for: "q1")
        #expect(store.draft(for: "q1").text.isEmpty)
        #expect(store.draft(for: "q1").selectedOption == nil)
        #expect(store.draft(for: "q1").canSend == false)
    }

    @Test func sendLocksControlsPreservesDraftOnRefusalAndClearsOnSuccess() {
        var store = AgentMapQuestionStore()
        let options = ["Yes", "No"]

        // Empty / whitespace draft refuses send.
        store.updateText("   \n ", options: options, for: "q1")
        #expect(store.beginSend(for: "q1") == nil)

        store.selectOption(0, options: options, for: "q1")
        let payload = store.beginSend(for: "q1")
        #expect(payload == "Yes")
        #expect(store.draft(for: "q1").sending == true)
        #expect(store.draft(for: "q1").canSend == false)

        // While sending, edits, option clicks and duplicate sends are ignored.
        #expect(store.beginSend(for: "q1") == nil)
        store.selectOption(1, options: options, for: "q1")
        store.updateText("Changed while sending", options: options, for: "q1")
        #expect(store.draft(for: "q1").text == "Yes")
        #expect(store.draft(for: "q1").selectedOption == 0)

        // Refusal while still open unlocks controls, preserves draft and surfaces the error.
        store.finishSend(for: "q1", error: "Daemon refused", stillOpen: true)
        #expect(store.draft(for: "q1").sending == false)
        #expect(store.draft(for: "q1").text == "Yes")
        #expect(store.draft(for: "q1").selectedOption == 0)
        #expect(store.draft(for: "q1").error == "Daemon refused")
        #expect(store.draft(for: "q1").canSend == true)

        // Retry succeeds: draft clears, error clears, and ID stays hidden until daemon removes it.
        #expect(store.beginSend(for: "q1") == "Yes")
        #expect(store.draft(for: "q1").error == nil)
        store.finishSend(for: "q1", error: nil, stillOpen: true)
        #expect(store.draft(for: "q1").text.isEmpty)
        #expect(store.isAnswered("q1") == true)

        // Once daemon drops q1, reconcile removes the answered marker.
        store.reconcile(openIds: [])
        #expect(store.isAnswered("q1") == false)
    }

    @Test func reconcilesByIdWhenTelegramOrAnotherWindowAnswersFirst() {
        var store = AgentMapQuestionStore()
        store.updateText("Draft for q1", options: [], for: "q1")
        store.updateText("Draft for q2", options: [], for: "q2")

        // External surface answers q1; q2 remains open.
        store.reconcile(openIds: ["q2"])
        #expect(store.draft(for: "q1").text.isEmpty)
        #expect(store.draft(for: "q2").text == "Draft for q2")

        // If an in-flight send fails AFTER Telegram already closed q2, no ghost draft/error lingers.
        #expect(store.beginSend(for: "q2") == "Draft for q2")
        store.finishSend(for: "q2", error: "Handoff already closed", stillOpen: false)
        #expect(store.draft(for: "q2").text.isEmpty)
        #expect(store.draft(for: "q2").error == nil)

        // A later prose question on the same session gets a distinct reconciliation ID.
        let first = AgentMapQuestion.proseId(sessionId: "s1", at: 1_000)
        let second = AgentMapQuestion.proseId(sessionId: "s1", at: 2_000)
        #expect(first != second)
        store.updateText("Old reply", options: [], for: first)
        store.reconcile(openIds: [second])
        #expect(store.draft(for: first).text.isEmpty)
        #expect(store.draft(for: second).text.isEmpty)
    }

    @Test func needsYouRoutingFocusesMapPebbleAndFallsBackOutsideMap() {
        // Map open + pebble on map -> focuses map pebble instead of opening docked Questions panel.
        #expect(
            NeedsYouPanel.questionReviewTarget(
                sessionId: "s1",
                selectId: "h1",
                showingAgentMap: true,
                hasMapPebble: { $0 == "s1" }
            ) == .focusMap(sessionId: "s1")
        )
        #expect(
            NeedsYouPanel.questionReviewTarget(
                sessionId: "s1",
                selectId: "prose:s1",
                showingAgentMap: true,
                hasMapPebble: { $0 == "s1" }
            ) == .focusMap(sessionId: "s1")
        )

        // Map open + session has no pebble -> falls back to Questions window.
        #expect(
            NeedsYouPanel.questionReviewTarget(
                sessionId: "s-offmap",
                selectId: "h2",
                showingAgentMap: true,
                hasMapPebble: { _ in false }
            ) == .questionsWindow(select: "h2")
        )

        // Outside the map -> opens Questions window as before.
        #expect(
            NeedsYouPanel.questionReviewTarget(
                sessionId: "s1",
                selectId: "h1",
                showingAgentMap: false,
                hasMapPebble: { _ in true }
            ) == .questionsWindow(select: "h1")
        )
    }

    @Test func questionCardOffsetClampsInsideMapViewport() {
        let clamped = AgentMapQuestionCard.offset(
            pebbleCenter: CGPoint(x: 490, y: 760),
            pebbleRadius: 21,
            cardSize: CGSize(width: 360, height: 340),
            in: CGSize(width: 520, height: 800)
        )
        #expect(clamped.x == 148)
        #expect(clamped.y == 298) // 800 - 340 card - 146 bottom chrome - 16
    }
}
