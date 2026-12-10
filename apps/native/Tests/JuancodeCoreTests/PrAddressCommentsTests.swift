import Foundation
import Testing
@testable import JuancodeCore

/// "Address comments" decides which PRs get an agent and what that agent is told. A
/// wrong answer here is a duplicate agent racing on one branch, or an agent pushing to
/// a PR that is not the viewer's.
@Suite struct PrAddressCommentsTests {
    private func pr(_ n: Int, author: String = "me", unresolved: Int = 2,
                    title: String = "Fix it", fork: Bool? = nil) -> PullRequest {
        PullRequest(number: n, title: title, url: "https://github.com/acme/widgets/pull/\(n)",
                    branch: "feat/\(n)", draft: false, checks: .passing, author: author,
                    unresolvedComments: unresolved, isCrossRepository: fork)
    }

    @Test func onlyTheViewersOwnPrsWithOpenThreadsAreEligible() {
        #expect(PrAddressComments.isEligible(pr(1), viewer: "Me"))
        #expect(!PrAddressComments.isEligible(pr(1, unresolved: 0), viewer: "me"))
        #expect(!PrAddressComments.isEligible(pr(1, author: "someone"), viewer: "me"))
        #expect(!PrAddressComments.isEligible(pr(1, fork: true), viewer: "me"))
        #expect(!PrAddressComments.isEligible(pr(1), viewer: ""))
    }

    @Test func aPrAlreadyCoveredNeverSpendsABatchSlot() {
        let plan = PrAddressComments.plan(
            numbers: [1, 2, 3, 4, 5, 6], cap: 2,
            isAddressing: { $0 == 1 }, isTracked: { $0 == 2 })
        #expect(plan.start == [3, 4])
        #expect(plan.skipped.map(\.number) == [1, 2, 5, 6])
        #expect(plan.skipped.map(\.why) == [.alreadyAddressing, .tracked, .overCap, .overCap])
    }

    @Test func promptIsFilledOnceAndCarriesTheReviewTrigger() {
        let p = pr(7, title: "Handle {number} and {branch}")
        let text = PrAddressComments.prompt(
            template: "PR #{number} {title} on {branch}\n{review_step}\n{stack_note}", pr: p,
            repo: "acme/widgets", reviewCommand: "/review", stackSiblings: [])
        // A title that looks like a placeholder is data, not a second expansion.
        #expect(text.contains("PR #7 Handle {number} and {branch} on feat/7"))
        #expect(text.contains("only if you pushed at least one fix commit"))
        #expect(text.contains("gh pr comment 7 --body '/review'"))
        let none = PrAddressComments.prompt(
            template: "{review_step}", pr: p, repo: "acme/widgets",
            reviewCommand: "  ", stackSiblings: [])
        #expect(none == "")
    }

    /// The trigger is read from the checkout: an issue_comment workflow listening for
    /// `/review` (luma-core's claude-review.yaml) has one; anything else does not.
    @Test func reviewTriggerIsDetectedFromTheRepoWorkflows() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("prac-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let workflows = root.appendingPathComponent(".github/workflows")
        try fm.createDirectory(at: workflows, withIntermediateDirectories: true)
        #expect(PrAddressComments.detectedReviewCommand(repoRoot: root.path) == nil)
        try "on:\n  push:\nrun: echo '/review'\n".write(
            to: workflows.appendingPathComponent("ci.yml"), atomically: true, encoding: .utf8)
        #expect(PrAddressComments.detectedReviewCommand(repoRoot: root.path) == nil)
        try """
        on:
            issue_comment:
                types: [created]
        jobs:
            review:
                if: startsWith(github.event.comment.body, '/review')
        """.write(to: workflows.appendingPathComponent("claude-review.yaml"), atomically: true, encoding: .utf8)
        #expect(PrAddressComments.detectedReviewCommand(repoRoot: root.path) == "/review")
        #expect(PrAddressComments.detectedReviewCommand(repoRoot: root.appendingPathComponent("nope").path) == nil)
    }

    @Test func aStackedPrIsToldNotToTouchItsSiblings() {
        let stacked = PrAddressComments.prompt(
            template: PrAddressComments.defaultTemplate, pr: pr(7), repo: "acme/widgets",
            reviewCommand: "/review", stackSiblings: [6, 8])
        #expect(stacked.contains("#6, #8"))
        #expect(stacked.contains("Do not rebase"))
        let alone = PrAddressComments.prompt(
            template: PrAddressComments.defaultTemplate, pr: pr(7), repo: "acme/widgets",
            reviewCommand: "/review", stackSiblings: [])
        #expect(!alone.contains("part of a stack"))
        #expect(!alone.contains("{"))
    }

    @Test func dispatchIdsAreFoundByPrefixAndNeverCollideAcrossPrs() {
        let id = PrAddressComments.dispatchId(repo: "Acme/Widgets", number: 12, nonce: "ab12")
        #expect(id.hasPrefix(PrAddressComments.dispatchIdPrefix(repo: "acme/widgets", number: 12)))
        // #1 must not match #12's agent.
        #expect(!id.hasPrefix(PrAddressComments.dispatchIdPrefix(repo: "acme/widgets", number: 1)))
    }

    /// The PRs tab's "Start session": each toggle pair must say exactly what to do, and
    /// "request review" must use the repo's trigger when it has one, gh otherwise.
    @Test func sessionPromptFollowsTheToggles() {
        let p = pr(9)
        func prompt(_ fix: Bool, _ review: Bool, _ cmd: String = "") -> String {
            PrAddressComments.sessionPrompt(
                template: PrAddressComments.defaultTemplate, pr: p, repo: "acme/widgets",
                fixComments: fix, requestReview: review, reviewCommand: cmd, stackSiblings: [])
        }
        let both = prompt(true, true, "/review")
        #expect(both.contains("Address the unresolved review comments on pull request #9"))
        #expect(both.contains("gh pr comment 9 --body '/review'"))
        let fixOnly = prompt(true, false, "/review")
        #expect(fixOnly.contains("Address the unresolved"))
        #expect(!fixOnly.contains("new review"))
        #expect(fixOnly.contains("\n6. If CI is failing"))
        #expect(!fixOnly.contains("7."))
        #expect(!fixOnly.contains("gh pr comment"))
        let reviewOnly = prompt(false, true)
        #expect(!reviewOnly.contains("Address the unresolved"))
        #expect(reviewOnly.contains("gh pr edit 9 --add-reviewer"))
        let neither = prompt(false, false)
        #expect(neither.contains("gh pr checkout 9"))
        #expect(neither.contains("wait for my instructions"))
        #expect(!neither.contains("review from") && !neither.contains("gh pr comment"))
    }

    /// The popover's Instructions box: the text follows the PR context and toggles; in
    /// Ask-agent mode the message is one line per toggle, then the text, or nothing.
    @Test func instructionsFollowTheContextAndToggles() {
        let p = pr(9)
        #expect(PrAddressComments.withInstructions("ctx", "  \n ") == "ctx")
        #expect(PrAddressComments.withInstructions("ctx", " keep the API\nas is \n") == "ctx\n\nkeep the API\nas is")
        func ask(_ fix: Bool, _ review: Bool, _ text: String) -> String {
            PrAddressComments.agentMessage(pr: p, fixComments: fix, requestReview: review,
                                           reviewCommand: "/review", instructions: text)
        }
        #expect(ask(false, false, " ") == "")
        #expect(ask(false, false, "rebase first") == "rebase first")
        let both = ask(true, true, "rebase first").components(separatedBy: "\n")
        #expect(both.count == 4)
        #expect(both[0].contains("unresolved review thread on PR #9"))
        #expect(both[1].contains("`/review`"))
        #expect(both[3] == "rebase first")
    }
}
