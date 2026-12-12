import XCTest
@testable import JuancodeWire

/// Wire compatibility with the daemon's `stuck` frame (wire.rs `ServerMessage::Stuck`).
final class StuckAdvisoryTests: XCTestCase {
    private func decode(_ json: String) -> StuckAdvisory? {
        let body = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        return body.flatMap(StuckAdvisory.init(frame:))
    }

    func testTheDaemonsStuckFramesDecode() {
        let stall = decode(#"{"type":"stuck","sessionId":"s-1","kind":"stall","run":0,"quietMs":240000,"advice":"quiet"}"#)
        XCTAssertEqual(stall, StuckAdvisory(frame: ["sessionId": "s-1", "kind": "stall"]))
        XCTAssertEqual(stall?.agentIsStuck, true)
        let repeated = decode(#"{"type":"stuck","sessionId":"s-1","kind":"repeat","tool":"Read","run":5,"quietMs":0,"advice":"x","dispatchId":"d"}"#)
        XCTAssertEqual(repeated?.kind, .repeat)
        // A stuck delivery is not a stuck agent, and an unknown kind or no session is dropped.
        XCTAssertEqual(decode(#"{"sessionId":"s-1","kind":"undelivered"}"#)?.agentIsStuck, false)
        XCTAssertNil(decode(#"{"sessionId":"s-1","kind":"later"}"#))
        XCTAssertNil(decode(#"{"kind":"stall"}"#))
    }
}
