import AppKit
import Testing
import JuancodeClient
import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

@Suite struct PrsPanelTests {
    private func check(_ name: String, _ outcome: PrCheckOutcome) -> PrCheckRow {
        PrCheckRow(name: name, state: outcome.rawValue, bucket: outcome.rawValue, link: "", outcome: outcome)
    }

    @Test func decisionCardChecksReturnsNilWhenUnloadedOrNoFailures() {
        #expect(decisionCardChecks(from: nil) == nil)
        #expect(decisionCardChecks(from: []) == nil)
        #expect(decisionCardChecks(from: [
            check("swift build", .pass),
            check("lint", .pending),
            check("docs", .skipped),
        ]) == nil)
    }

    @Test func decisionCardChecksExtractsFailingNamesAndCounts() {
        let runs = [
            check("swift build", .fail),
            check("unit tests", .pass),
            check("lint", .fail),
            check("typecheck", .pass),
            check("e2e", .pending),
        ]
        let detail = decisionCardChecks(from: runs)
        #expect(detail == DecisionCardChecks(
            failingNames: ["swift build", "lint"],
            moreFailing: 0,
            passed: 2,
            total: 5
        ))
    }

    @Test func decisionCardChecksDeduplicatesCapsAndHandlesBlankNames() {
        let runs = [
            check("  swift build  ", .fail),
            check("swift build", .fail),
            check("lint", .fail),
            check("unit", .fail),
            check("", .fail),
            check("typecheck", .pass),
        ]
        let detail = decisionCardChecks(from: runs, limit: 3)
        #expect(detail == DecisionCardChecks(
            failingNames: ["swift build", "lint", "unit"],
            moreFailing: 1,
            passed: 1,
            total: 6
        ))
        let unnamed = decisionCardChecks(from: [check("   ", .fail)])
        #expect(unnamed == DecisionCardChecks(
            failingNames: ["(unnamed check)"],
            moreFailing: 0,
            passed: 0,
            total: 1
        ))
    }

    private func pr(additions: Int? = nil, deletions: Int? = nil, changedFiles: Int? = nil,
                    unresolvedComments: Int = 0,
                    url: String = "https://github.com/lumalabs/luma-core/pull/27868") -> PullRequest {
        PullRequest(number: 27868, title: "Add MCP tools", url: url,
                    branch: "mcp-board-tools", draft: false, checks: .passing, author: "juan",
                    unresolvedComments: unresolvedComments,
                    additions: additions, deletions: deletions, changedFiles: changedFiles)
    }

    /// `folder(forRepo:)` is memoized for row bodies; a changed input must not serve a stale answer.
    @MainActor @Test func folderForRepoCacheFollowsItsInputs() {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        let savedHidden = app.hiddenProjects
        defer { app.hiddenProjects = savedHidden }
        #expect(app.folder(forRepo: "org/epsilon") == nil)
        app.prsByCwd = ["/work/epsilon": PrListResult(available: true, prs: [pr(url: "https://github.com/org/epsilon/pull/9")])]
        #expect(app.folder(forRepo: "org/epsilon") == "/work/epsilon")
        #expect(app.folder(forRepo: " ORG/Epsilon ") == "/work/epsilon")
        app.prsByCwd = [:]
        #expect(app.folder(forRepo: "org/epsilon") == nil)
        app.prsByCwd = [
            "/work/epsilon": PrListResult(available: true, prs: [pr(url: "https://github.com/org/epsilon/pull/9")]),
            "/work/epsilon-fork": PrListResult(available: true, prs: [pr(url: "https://github.com/org/epsilon/pull/9")]),
        ]
        #expect(app.folder(forRepo: "org/epsilon") == "/work/epsilon")
        app.hiddenProjects = ["/work/epsilon"]
        #expect(app.folder(forRepo: "org/epsilon") == "/work/epsilon-fork")
    }

    @Test func prSessionDiffStatFormatsCountsAndHidesWhenAbsent() {
        #expect(prSessionDiffStat(pr()) == nil)
        #expect(prSessionDiffStat(pr(additions: 412, deletions: 38)) == PrDiffStat(
            added: "+412",
            removed: "−38",
            help: "+412 additions, −38 deletions"
        ))
        #expect(prSessionDiffStat(pr(additions: 1260, deletions: 40, changedFiles: 12)) == PrDiffStat(
            added: "+1.3k",
            removed: "−40",
            help: "12 files · +1260 additions, −40 deletions"
        ))
        #expect(prSessionDiffStat(pr(additions: 0, deletions: 0, changedFiles: 1)) == PrDiffStat(
            added: "+0",
            removed: "−0",
            help: "1 file · +0 additions, −0 deletions"
        ))
        #expect(prSessionDiffStat(pr(additions: 7, deletions: nil)) == PrDiffStat(
            added: "+7",
            removed: "−0",
            help: "+7 additions, −0 deletions"
        ))
    }

    @Test func matchCheckoutRepoValidatesCaseInsensitivelyAndExplainsMismatches() {
        #expect(matchCheckoutRepo(actual: "lumalabs/luma-core", expected: "lumalabs/luma-core")
            == .matched(nwo: "lumalabs/luma-core"))
        #expect(matchCheckoutRepo(actual: " LumaLabs/Luma-Core\n", expected: "lumalabs/luma-core")
            == .matched(nwo: "LumaLabs/Luma-Core"))
        let wrong = matchCheckoutRepo(actual: "lumalabs/other", expected: "lumalabs/luma-core")
        #expect(wrong == .wrongRepo(actual: "lumalabs/other", expected: "lumalabs/luma-core"))
        #expect(wrong.errorMessage == "That folder is lumalabs/other, not lumalabs/luma-core.")
        let missing = matchCheckoutRepo(actual: nil, expected: "lumalabs/luma-core")
        #expect(missing == .notARepo(expected: "lumalabs/luma-core"))
        #expect(missing.errorMessage == "That folder is not a GitHub checkout of lumalabs/luma-core.")
        #expect(matchCheckoutRepo(actual: "   ", expected: "lumalabs/luma-core")
            == .notARepo(expected: "lumalabs/luma-core"))
    }

    @Test func collectKnownRepoFoldersFoldsWorktreesAndExcludesControlDir() {
        let folders = collectKnownRepoFolders(
            rawFolders: [
                "/work/alpha-worktrees/slot-1",
                "/work/alpha/",
                "/tmp/custom-wt",
                "/other/dormant-project",
                "",
                "   ",
                "/control/oracle",
            ],
            worktreeRepoRoots: ["/tmp/custom-wt": "/work/beta"],
            excluding: ["/control/oracle"]
        )
        #expect(folders == ["/other/dormant-project", "/work/alpha", "/work/beta"])
    }

    @Test func resolveRepoFolderMatchesKnownProjectsTrackedPrsAndCachedPrLists() {
        let resolved = resolveRepoFolder(
            forRepo: "LumaLabs/Luma-Core",
            repoNwoByCwd: [
                "/work/luma-core-hidden": "lumalabs/luma-core",
                "/work/luma-core/apps/web": "lumalabs/luma-core",
                "/tmp/wt-luma": "lumalabs/luma-core",
            ],
            tracked: [],
            prsByCwd: [:],
            worktreeRepoRoots: ["/tmp/wt-luma": "/work/luma-core"],
            hiddenProjects: ["/work/luma-core-hidden"]
        )
        #expect(resolved == "/work/luma-core")

        // Falls back to tracked PRs (both explicit repoNwo and PR URL) before prsByCwd.
        let trackedByNwo = TrackedPr(
            number: 42, title: "Fix", branch: "fix", url: "https://example.invalid/42",
            cwd: "/work/gamma-worktrees/slot-3", sessionId: "s1",
            repoNwo: "org/gamma"
        )
        let trackedByUrl = TrackedPr(
            number: 7, title: "Feat", branch: "feat", url: "https://github.com/org/delta/pull/7",
            cwd: "/work/delta", sessionId: "s2"
        )
        #expect(resolveRepoFolder(
            forRepo: "org/gamma",
            repoNwoByCwd: [:],
            tracked: [trackedByNwo, trackedByUrl],
            prsByCwd: [:],
            worktreeRepoRoots: [:],
            hiddenProjects: []
        ) == "/work/gamma")
        #expect(resolveRepoFolder(
            forRepo: "ORG/DELTA",
            repoNwoByCwd: [:],
            tracked: [trackedByNwo, trackedByUrl],
            prsByCwd: [:],
            worktreeRepoRoots: [:],
            hiddenProjects: []
        ) == "/work/delta")

        // Falls back to available prsByCwd entries, ignoring unavailable ones.
        let prList = PrListResult(available: true, prs: [pr(url: "https://github.com/org/epsilon/pull/9")])
        let unavailable = PrListResult(available: false, prs: [pr(url: "https://github.com/org/zeta/pull/1")])
        #expect(resolveRepoFolder(
            forRepo: "org/epsilon",
            repoNwoByCwd: [:],
            tracked: [],
            prsByCwd: ["/work/epsilon-worktrees/slot-2": prList, "/work/zeta": unavailable],
            worktreeRepoRoots: [:],
            hiddenProjects: []
        ) == "/work/epsilon")
        #expect(resolveRepoFolder(
            forRepo: "org/zeta",
            repoNwoByCwd: [:],
            tracked: [],
            prsByCwd: ["/work/zeta": unavailable],
            worktreeRepoRoots: [:],
            hiddenProjects: []
        ) == nil)
        #expect(resolveRepoFolder(
            forRepo: "   ",
            repoNwoByCwd: ["/work/alpha": "org/alpha"],
            tracked: [],
            prsByCwd: [:],
            worktreeRepoRoots: [:],
            hiddenProjects: []
        ) == nil)
    }

    @Test func prSessionInitialFixCommentsHonorsExplicitPresetAndClampsZeroThreads() {
        let withComments = pr(unresolvedComments: 3)
        let noComments = pr(unresolvedComments: 0)
        #expect(prSessionInitialFixComments(withComments, preset: nil) == true)
        #expect(prSessionInitialFixComments(withComments, preset: true) == true)
        #expect(prSessionInitialFixComments(withComments, preset: false) == false)
        #expect(prSessionInitialFixComments(noComments, preset: nil) == false)
        #expect(prSessionInitialFixComments(noComments, preset: true) == false)
        #expect(prSessionInitialFixComments(noComments, preset: false) == false)
    }
}
