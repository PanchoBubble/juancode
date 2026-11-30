import Testing
import JuancodeCore
@testable import JuancodeClient

@Suite struct PrReviewPromptTests {
    private let url = "https://github.com/acme/widgets/pull/42"

    @Test func urlReviewKeepsReviewerIntentEvenForOwnPrAndTrackedBranch() {
        // Review a pull request explicitly selects reviewer intent, with no checkout.
        let intent = PrReviewIntent.review
        let prompt = diffReviewPrompt(number: 42, url: url, feedback: "Check the nil case", intent: intent)
        expectReviewerPrompt(prompt)
        #expect(prompt.contains(url))
        #expect(prompt.contains("no local checkout"))
        #expect(PrReviewDelivery.resolve(chosenSessionId: nil, trackedSessionId: "author-agent",
                                        intent: intent) == .chooseSession)
        #expect(PrReviewDelivery.resolve(chosenSessionId: "reviewer-agent", trackedSessionId: "author-agent",
                                        intent: intent) == .session("reviewer-agent"))
    }

    @Test func commentsOnAnotherAuthorsPrOrUnknownAuthorshipAreReviewerWork() {
        for (author, viewer) in [("alice", "bob"), ("", "bob"), ("alice", ""), ("", "")] {
            let intent = PrReviewIntent.resolve(author: author, viewer: viewer)
            #expect(intent == .review)
            expectReviewerPrompt(diffReviewPrompt(number: 42, url: url,
                                                   feedback: "Check the nil case", intent: intent))
            #expect(PrReviewDelivery.resolve(chosenSessionId: nil, trackedSessionId: "author-agent",
                                            intent: intent) == .chooseSession)
        }
    }

    @Test func startWithCommentsIncludesCommentEvidenceWithoutAuthorInstructions() {
        let intent = PrReviewIntent.resolve(author: "alice", viewer: "bob")
        let prompt = commentTaskPrompt(number: 42, path: "src/main.swift", line: 12,
                                       author: "carol", body: "Check the nil case", url: url,
                                       diffHunk: "@@ -12 +12 @@\n+unwrap(value)", intent: intent)
        expectReviewerPrompt(prompt)
        #expect(prompt.contains("@carol"))
        #expect(prompt.contains("src/main.swift:12"))
        #expect(prompt.contains("+unwrap(value)"))
        #expect(!prompt.contains("reply on the comment thread"))
    }

    @Test func ownPrCommentsKeepAuthorWorkflow() {
        let intent = PrReviewIntent.resolve(author: "Alice", viewer: "alice")
        #expect(intent == .addressComments)
        let prompt = diffReviewPrompt(number: 42, url: url, feedback: "Fix the nil case", intent: intent)
        #expect(prompt.contains("make the change, commit, and push to the PR branch"))
        #expect(PrReviewDelivery.resolve(chosenSessionId: nil, trackedSessionId: "author-agent",
                                        intent: intent) == .session("author-agent"))
        #expect(PrAddressComments.defaultTemplate.contains("Reply on every thread"))
    }

    private func expectReviewerPrompt(_ prompt: String) {
        #expect(prompt.contains("Check the nil case"))
        #expect(prompt.contains("Assess the PR diff and comments"))
        #expect(prompt.contains("supporting evidence"))
        #expect(prompt.contains("Suggest feedback"))
        #expect(prompt.contains("Do not implement fixes, commit, push, publish feedback"))
        #expect(!prompt.contains("If a point is an obvious fix"))
    }
}
