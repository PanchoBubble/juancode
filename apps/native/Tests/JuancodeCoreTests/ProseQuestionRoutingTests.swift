import Testing
@testable import JuancodeCore

@Suite struct ProseQuestionRoutingTests {
    private let worker = ChainMember(kind: .session, ref: "worker", role: "implementer")
    private let owner = ChainMember(kind: .session, ref: "owner", role: "orchestrator")

    @Test func onlyOrchestratorEscalatesButStandaloneAndUnownedChainsStayDirect() {
        let book = ChainBook([Chain(slug: "work", members: [worker, owner])])
        #expect(ProseQuestionRouting.requiresOrchestrator("worker", chains: book))
        #expect(!ProseQuestionRouting.requiresOrchestrator("owner", chains: book))
        #expect(!ProseQuestionRouting.requiresOrchestrator("solo", chains: book))
        #expect(!ProseQuestionRouting.requiresOrchestrator("worker", chains: ChainBook([Chain(slug: "work", members: [worker])])))
    }

    private func meta(_ id: String, parent: String? = nil) -> SessionMeta {
        SessionMeta(id: id, provider: .claude, cwd: "/tmp", title: id, status: .running,
                    exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil,
                    skipPermissions: true, worktreePath: nil, usage: nil, parentSessionId: parent)
    }

    @Test func unroledDispatcherInChainStillOwnsChildDecisionsAndNotifications() {
        let lead = ChainMember(kind: .session, ref: "lead")
        let book = ChainBook([Chain(slug: "work", members: [lead, worker])])
        let sessions = [meta("lead"), meta("worker", parent: "lead")]
        #expect(ProseQuestionRouting.requiresOrchestrator("worker", chains: book, sessions: sessions))
        #expect(!ProseQuestionRouting.requiresOrchestrator("lead", chains: book, sessions: sessions))
        // A worker with no parent and no orchestrator in its chain stays direct.
        #expect(!ProseQuestionRouting.requiresOrchestrator("worker", chains: ChainBook([Chain(slug: "work", members: [worker])]),
                                                           sessions: [meta("worker")]))
    }

    @Test func nestedAndBrokenAncestryNeverFallThroughToHuman() {
        let child = Chain(slug: "child", members: [worker], parent: "parent")
        let parent = Chain(slug: "parent", members: [owner])
        #expect(ProseQuestionRouting.requiresOrchestrator("worker", chains: ChainBook([child, parent])))
        #expect(ProseQuestionRouting.requiresOrchestrator("worker", chains: ChainBook([child])))
        let cycle = Chain(slug: "parent", parent: "child")
        #expect(ProseQuestionRouting.requiresOrchestrator("worker", chains: ChainBook([child, cycle])))
    }

    @Test func bannersOnlyTheEscalationOnceAndClearsItWhenAnswered() {
        let book = ChainBook([Chain(slug: "work", members: [worker, owner])])
        var notices = NeedsYouNotices()
        let workerAsk = NeedsYouAsk(sessionId: "worker", key: "prose", text: "Which origin?")
        let humanAsks = [workerAsk].filter { !ProseQuestionRouting.requiresOrchestrator($0.sessionId, chains: book) }
        #expect(notices.reconcile(humanAsks, isWatched: { _ in false }).post.isEmpty)
        let escalation = NeedsYouAsk(sessionId: "owner", key: "escalated", text: "Which origin? Backend choice needs you.")
        #expect(notices.reconcile([escalation], isWatched: { _ in false }).post == [escalation])
        #expect(notices.reconcile([escalation], isWatched: { _ in false }).post.isEmpty)
        #expect(notices.reconcile([], isWatched: { _ in false }).clear == ["owner"])
        let next = NeedsYouAsk(sessionId: "owner", key: "new", text: "Ship now?")
        #expect(notices.reconcile([next], isWatched: { _ in false }).post == [next])
    }

    @Test func structuredQuestionCannotResurrectAsProseAfterAnswer() {
        var h = ChainHandoff(id: "q", chainSlug: "work", source: .session("worker"), target: .session("owner"),
                             summary: "❓ Which origin?", createdAt: 100)
        #expect(ProseQuestionRouting.covered("worker", questions: ["Which origin?"], since: 50, handoffs: [h]))
        h.state = .closed
        h.target = .human
        h.summary = "Unresolved decision from worker: Which origin?"
        #expect(ProseQuestionRouting.covered("worker", questions: ["Which origin?"], since: 50, handoffs: [h]))
        #expect(ProseQuestionRouting.covered("worker", questions: ["Which origin?"], since: nil, handoffs: [h]))
        // A genuinely new turn may ask the same question again.
        #expect(!ProseQuestionRouting.covered("worker", questions: ["Which origin?"], since: 200, handoffs: [h]))
        #expect(!ProseQuestionRouting.covered("worker", questions: ["Ship?"], since: nil, handoffs: [h]))
        #expect(!ProseQuestionRouting.covered("solo", questions: ["Which origin?"], since: 50, handoffs: [h]))
    }
}
