import Foundation

/// "Address comments": one agent session per PR that has unresolved review threads.
///
/// This is deliberately not Track. Tracking is a standing watch — one agent per PR that
/// reacts to *new* activity for as long as the PR is open. Addressing comments is a
/// one-shot: work through what is unresolved *now*, answer each thread, resolve it, ask
/// for a fresh review, and stop. Nothing here fetches or spawns; the app does that.
/// What lives here is the part that must stay predictable: which PRs are eligible, how
/// a batch is trimmed to the cap, the prompt, and the id that lets a second click find
/// the session the first one started.
public enum PrAddressComments {
    /// How many agents one batch starts. A live session costs ~300 MB and ~6% of a core,
    /// and the PRs left over are one more click once these are done.
    public static let batchCap = 4

    /// The repo's re-review trigger read from its checkout: a GitHub Actions workflow that
    /// runs on `issue_comment` and matches a comment starting with `/review` (luma-core's
    /// claude-review.yaml). A local `.claude/commands/review.md` is not one — it runs in the
    /// agent, not as a bot on the PR. nil when the checkout has no such workflow.
    public static func detectedReviewCommand(repoRoot: String) -> String? {
        let dir = URL(fileURLWithPath: repoRoot).appendingPathComponent(".github/workflows")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for file in files where ["yml", "yaml"].contains(file.pathExtension) {
            guard let text = try? String(contentsOf: file, encoding: .utf8),
                  text.contains("issue_comment") else { continue }
            if text.contains("'/review'") || text.contains("\"/review\"") { return "/review" }
        }
        return nil
    }

    /// The step that posts `command`. `afterFixes` adds the conditions that only make sense
    /// when the agent was told to push fixes.
    static func triggerStep(_ command: String, number: Int, afterFixes: Bool) -> String {
        let quoted = command.replacingOccurrences(of: "'", with: "'\\''")
        return (afterFixes
            ? "Once every thread is answered and resolved, and only if you pushed at least one fix commit, "
            : "") + "trigger a new review by commenting `\(command)` on the PR, once: "
            + "`gh pr comment \(number) --body '\(quoted)'`."
    }

    /// The default prompt. Everything in `{braces}` is filled per PR; the user can edit
    /// the text in the sheet and the edited copy is what is remembered.
    public static let defaultTemplate = """
    Address the unresolved review comments on pull request #{number} "{title}" in {repo}: {url}
    The PR's branch is `{branch}`.

    1. Check the PR out in this worktree: `gh pr checkout {number}`. If that fails because \
    the branch is already checked out elsewhere, use `gh pr checkout {number} --detach` and \
    push with `git push origin HEAD:{branch}`.
    2. List the unresolved review threads (GraphQL `reviewThreads` where `isResolved == false`). \
    Many come from review bots, for example "[F001] BUG … confidence 80"; treat those exactly \
    like a human's.
    3. Verify every thread against the code. Fix the ones that are right. Decline the ones that \
    are wrong or out of scope, and say why.
    4. Run the tests relevant to what you changed. Commit and push to `{branch}`. Never merge \
    the PR, never force-push, and do not touch any other PR.
    5. Reply on every thread with the commit sha that fixed it, or your reason for declining, \
    then resolve it (`resolveReviewThread`).
    6. {review_step}
    7. If CI is failing and this PR caused it, fix that too.
    {stack_note}
    If anything is ambiguous, or a thread needs a decision that is not yours, stop and ask me \
    instead of guessing. When you are done, summarise what you did per thread.
    """

    /// The placeholders the template understands, for the sheet's hint line.
    public static let placeholders = [
        "{number}", "{title}", "{url}", "{repo}", "{branch}", "{review_step}", "{stack_note}",
    ]

    /// `template` filled in for one PR. `reviewCommand` is the comment that makes the
    /// repo's reviewer run again (`/review` in luma-core); blank means the repo has none.
    /// `stackSiblings` are the other PR numbers of the stack this PR sits in.
    /// `reviewStep`, when given, replaces the step derived from `reviewCommand`.
    public static func prompt(template: String, pr: PullRequest, repo: String,
                              reviewCommand: String?, stackSiblings: [Int],
                              reviewStep: String? = nil) -> String {
        let command = reviewCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let reviewStep = reviewStep ?? (command.isEmpty
            ? "" : triggerStep(command, number: pr.number, afterFixes: true))
        let stackNote = stackSiblings.isEmpty ? "" : """

            This PR is part of a stack with \(stackSiblings.map { "#\($0)" }.joined(separator: ", ")). \
            Do not rebase, merge into, or push to the sibling PRs' branches, and do not retarget \
            any PR. Fix only this one.

            """
        let values: [String: String] = [
            "{number}": String(pr.number), "{title}": pr.title, "{url}": pr.url,
            "{repo}": repo, "{branch}": pr.branch,
            "{review_step}": reviewStep, "{stack_note}": stackNote,
        ]
        // One pass over the template, so a value that happens to contain `{number}` (a PR
        // title can) is not expanded a second time.
        var out = ""
        var rest = Substring(template)
        while let open = rest.firstIndex(of: "{") {
            out += rest[..<open]
            let tail = rest[open...]
            if let close = tail.firstIndex(of: "}"),
               let value = values[String(tail[...close])] {
                out += value
                rest = tail[tail.index(after: close)...]
            } else {
                out += "{"
                rest = tail.dropFirst()
            }
        }
        return reviewStep.isEmpty ? dropEmptySteps(out + rest) : out + rest
    }

    /// Removes numbered steps left empty (`6. `) and renumbers the ones after them, so a
    /// prompt with no review step still reads 1…n.
    private static func dropEmptySteps(_ text: String) -> String {
        var next = 0
        var lines: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let dot = line.firstIndex(of: "."), let n = Int(line[..<dot]),
                  line[line.index(after: dot)...].first == " " else { lines.append(String(line)); continue }
            let body = line[line.index(after: dot)...].trimmingCharacters(in: .whitespaces)
            if body.isEmpty { if next == 0 { next = n }; continue }
            if next == 0 { lines.append(String(line)) } else { lines.append("\(next). " + body); next += 1 }
        }
        return lines.joined(separator: "\n")
    }

    /// The PRs tab's "Start session" (juancode-gxoe.17): one agent on one PR, told to fix
    /// the open review threads (the Address comments prompt), to ask for a fresh review,
    /// both, or neither (check it out and wait). A fresh review is the repo's configured
    /// trigger comment when it has one, else re-requesting the PR's earlier reviewers.
    public static func sessionPrompt(template: String, pr: PullRequest, repo: String,
                                     fixComments: Bool, requestReview: Bool,
                                     reviewCommand: String?, stackSiblings: [Int]) -> String {
        let command = reviewCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let review: String
        if !requestReview {
            review = ""
        } else if command.isEmpty {
            review = (fixComments ? "Once every thread is answered and your fixes are pushed, " : "")
                + "re-request review from the people who already reviewed it: list them with "
                + "`gh pr view \(pr.number) --json reviews --jq '[.reviews[].author.login] | unique | .[]'` "
                + "and add each with `gh pr edit \(pr.number) --add-reviewer <login>` (skip bots and yourself)."
        } else {
            review = triggerStep(command, number: pr.number, afterFixes: fixComments)
        }
        if fixComments {
            return prompt(template: template, pr: pr, repo: repo, reviewCommand: command,
                          stackSiblings: stackSiblings, reviewStep: review)
        }
        var lines = [
            "Work on pull request #\(pr.number) \"\(pr.title)\" in \(repo): \(pr.url)",
            "The PR's branch is `\(pr.branch)`.",
            "",
            "1. Check the PR out in this worktree: `gh pr checkout \(pr.number)`. If the branch is already "
                + "checked out elsewhere, use `gh pr checkout \(pr.number) --detach`.",
        ]
        if requestReview { lines.append("2. " + review.prefix(1).uppercased() + review.dropFirst()) }
        lines.append("Then summarise the PR's state (CI, unresolved review threads, review decision) "
            + "and wait for my instructions. Never merge the PR and never force-push.")
        return lines.joined(separator: "\n")
    }

    /// The New-session popover's Instructions box (juancode-q876): the owner's text goes
    /// after the PR context and the toggles, untouched but for surrounding blank space.
    public static func withInstructions(_ prompt: String, _ instructions: String) -> String {
        let text = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? prompt : prompt + "\n\n" + text
    }

    /// "Ask agent" on a tracked PR (juancode-q876 design 6): the watching agent already
    /// has the PR checked out, so the message is one line per toggle that is on, then the
    /// owner's text. Empty when there is nothing to send.
    public static func agentMessage(pr: PullRequest, fixComments: Bool, requestReview: Bool,
                                    reviewCommand: String?, instructions: String) -> String {
        let command = reviewCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var lines: [String] = []
        if fixComments {
            lines.append("Fix each unresolved review thread on PR #\(pr.number): reply to it, push the fix, "
                + "and resolve the threads you fixed.")
        }
        if requestReview {
            lines.append(command.isEmpty
                ? "Once the fix is pushed, re-request review from the people who already reviewed it "
                    + "(`gh pr edit \(pr.number) --add-reviewer <login>`)."
                : "Once the fix is pushed, trigger a new review by commenting `\(command)` on the PR.")
        }
        return withInstructions(lines.joined(separator: "\n"), instructions)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the agent should be sent at this PR: it has threads to answer, and it is
    /// the viewer's own, since the agent pushes to its branch. A fork PR is out too — its
    /// branch is not ours to push to.
    public static func isEligible(_ pr: PullRequest, viewer: String) -> Bool {
        guard pr.unresolvedComments > 0, pr.isCrossRepository != true else { return false }
        return !viewer.isEmpty && pr.author.caseInsensitiveCompare(viewer) == .orderedSame
    }

    /// The prefix every session this feature starts carries in its `dispatchId`. The
    /// daemon persists that id on the session, so "is there already an agent on this PR"
    /// is a lookup, not a registry that could drift from reality.
    public static func dispatchIdPrefix(repo: String, number: Int) -> String {
        "address-comments/\(repo.lowercased())#\(number)/"
    }

    public static func dispatchId(repo: String, number: Int, nonce: String) -> String {
        dispatchIdPrefix(repo: repo, number: number) + nonce
    }

    /// Why a PR was left out of a batch.
    public enum Skip: Equatable, Sendable {
        /// An agent from an earlier click is still alive on this PR.
        case alreadyAddressing
        /// A tracking agent already owns this PR's branch; a second writer would race it.
        case tracked
        /// Over the batch cap; one more click after these finish.
        case overCap

        public var label: String {
            switch self {
            case .alreadyAddressing: return "an agent is already on it"
            case .tracked: return "tracked — its agent owns the branch"
            case .overCap: return "over the batch limit"
            }
        }
    }

    public struct Plan: Equatable, Sendable {
        public var start: [Int]
        public var skipped: [(number: Int, why: Skip)]

        public static func == (a: Plan, b: Plan) -> Bool {
            a.start == b.start && a.skipped.map(\.number) == b.skipped.map(\.number)
                && a.skipped.map(\.why) == b.skipped.map(\.why)
        }
    }

    /// Split the chosen PRs into the ones to start now and the ones to leave, in the order
    /// given. Dedupe comes before the cap, so a PR that is already covered never uses up one
    /// of the batch's slots.
    public static func plan(numbers: [Int], cap: Int = batchCap,
                            isAddressing: (Int) -> Bool, isTracked: (Int) -> Bool) -> Plan {
        var plan = Plan(start: [], skipped: [])
        for number in numbers {
            if isAddressing(number) {
                plan.skipped.append((number, .alreadyAddressing))
            } else if isTracked(number) {
                plan.skipped.append((number, .tracked))
            } else if plan.start.count >= cap {
                plan.skipped.append((number, .overCap))
            } else {
                plan.start.append(number)
            }
        }
        return plan
    }
}
