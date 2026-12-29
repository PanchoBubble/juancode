import XCTest
@testable import JuancodeCore

/// Where the chat's start/resume CTA sends the Oracle chat: the Oracle on screen wins
/// over adopting some other live one.
final class OracleChatRoutingTests: XCTestCase {

    // MARK: - start / resume CTA

    func testCtaRevivesTheOracleTheUserIsLookingAt() {
        // Even with another Oracle running: the CTA sits under THIS conversation, so
        // adopting the other one would swap the chat out from under the user.
        XCTAssertEqual(
            OracleChatRouting.start(active: "a", activeIsResumable: true,
                                    otherLive: "b", mostRecent: "c"),
            .revive("a"))
    }

    func testCtaAdoptsALiveOracleWhenTheActiveOneIsGoneForGood() {
        // Active id no longer has a persisted row (deleted / pruned) — nothing to resume.
        XCTAssertEqual(
            OracleChatRouting.start(active: "a", activeIsResumable: false,
                                    otherLive: "b", mostRecent: "c"),
            .adopt("b"))
    }

    func testCtaFallsBackToTheMostRecentPastOracle() {
        XCTAssertEqual(
            OracleChatRouting.start(active: nil, activeIsResumable: false,
                                    otherLive: nil, mostRecent: "c"),
            .revive("c"))
    }

    func testCtaSpawnsFreshWithNoOracleToContinue() {
        XCTAssertEqual(
            OracleChatRouting.start(active: nil, activeIsResumable: false,
                                    otherLive: nil, mostRecent: nil),
            .spawnFresh)
    }

    func testCtaIgnoresAnUnresumableActiveIdRatherThanDeadEnding() {
        XCTAssertEqual(
            OracleChatRouting.start(active: "a", activeIsResumable: false,
                                    otherLive: nil, mostRecent: nil),
            .spawnFresh)
    }
}
