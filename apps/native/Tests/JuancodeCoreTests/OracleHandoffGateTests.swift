import XCTest
@testable import JuancodeCore
import JuancodeWire

/// A brief hand-off must not be typed into a CLI that is still booting (juancode-6jy2).
final class OracleHandoffGateTests: XCTestCase {
    private func ready(
        running: Bool = true, activity: SessionActivity = .idle,
        age: Int = 60_000, sinceOutput: Int? = nil
    ) -> Bool {
        OracleHandoffGate.isReady(
            isRunning: running, activity: activity, createdAtMs: 1_000_000,
            lastOutputMs: sinceOutput.map { 1_000_000 + age - $0 }, nowMs: 1_000_000 + age)
    }

    func testAnEstablishedQuietIdleSessionTakesTheText() {
        XCTAssertTrue(ready())
        XCTAssertTrue(ready(activity: .waitingInput, sinceOutput: 10_000))
    }

    func testAJustSpawnedSessionWaitsOutItsBoot() {
        XCTAssertFalse(ready(age: 1_000))
    }

    func testABusyOrDeadSessionIsNotTypedInto() {
        XCTAssertFalse(ready(activity: .busy))
        XCTAssertFalse(ready(running: false))
    }

    func testStillPaintingOutputHoldsItBack() {
        XCTAssertFalse(ready(age: 10_000, sinceOutput: 300))
        XCTAssertTrue(ready(age: 10_000, sinceOutput: OracleHandoffGate.quietMs))
    }

    /// juancode-2cx1: a CLI that never stops repainting still gets its brief once it is old enough.
    func testAContinuouslyRepaintingSessionIsTypedIntoAfterTheCap() {
        XCTAssertFalse(ready(age: OracleHandoffGate.maxQuietWaitMs - 1, sinceOutput: 10))
        XCTAssertTrue(ready(age: OracleHandoffGate.maxQuietWaitMs, sinceOutput: 10))
        XCTAssertFalse(ready(activity: .busy, age: OracleHandoffGate.maxQuietWaitMs, sinceOutput: 10))
    }
}
