import Testing
import JuancodeClient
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

    private func pr(additions: Int? = nil, deletions: Int? = nil, changedFiles: Int? = nil) -> PullRequest {
        PullRequest(number: 27868, title: "Add MCP tools", url: "https://github.com/lumalabs/luma-core/pull/27868",
                    branch: "mcp-board-tools", draft: false, checks: .passing, author: "juan",
                    additions: additions, deletions: deletions, changedFiles: changedFiles)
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
}
