import Testing
import JuancodeWire
@testable import JuancodeCore

/// juancode-rqks: a design whose author is gone must not default to an unrelated session.
@Suite struct DesignChatRecipientTests {
    private let chain = Chain(slug: "c", members: [
        ChainMember(kind: .session, ref: "orch", role: "orchestrator"),
        ChainMember(kind: .session, ref: "author", role: "implementer"),
        ChainMember(kind: .session, ref: "other", role: "implementer"),
    ])

    @Test func authorWinsWhileRunning() {
        #expect(DesignChatRecipient.fallback(author: "author", chain: chain) { _ in true } == "author")
    }

    @Test func goneAuthorFallsBackToOrchestratorNotASibling() {
        #expect(DesignChatRecipient.fallback(author: "author", chain: chain) { $0 != "author" } == "orch")
    }

    @Test func noRunningOrchestratorMeansNoDefault() {
        #expect(DesignChatRecipient.fallback(author: "author", chain: chain) { $0 == "other" } == nil)
        let noOrch = Chain(slug: "c", members: [ChainMember(kind: .session, ref: "other", role: nil)])
        #expect(DesignChatRecipient.fallback(author: "gone", chain: noOrch) { $0 != "gone" } == nil)
    }
}
