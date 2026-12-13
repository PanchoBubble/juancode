import Testing
import JuancodeClient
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
}
