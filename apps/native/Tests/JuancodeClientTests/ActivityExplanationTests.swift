import XCTest
@testable import JuancodeClient

final class ActivityExplanationTests: XCTestCase {
    /// The daemon's shape, extra fields included: program metadata stays apart from the evidence.
    func testDecodesTheDaemonAnswerAndKeepsProgramStatusSeparate() throws {
        let json = #"{"sessionId":"s1","activity":"idle","snapshotAtMs":5000,"ageMs":4000,"evidence":{"source":"screen","rule":"quiet-screen","reason":"Quiet.","observedAtMs":1000},"programStatus":{"records":[{"id":"","state":"blocked","msg":"needs keys"}]}}"#
        let text = try JSONDecoder().decode(ActivityExplanation.self, from: Data(json.utf8)).text
        XCTAssertTrue(text.contains("Activity: idle\nSource: screen (quiet-screen)"), text)
        XCTAssertTrue(text.contains("never changes activity):\nblocked · needs keys"), text)
    }
}
