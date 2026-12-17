import XCTest
@testable import JuancodeDesktop

final class AXFixture: DesktopControlAXWindow, DesktopControlAXNode, @unchecked Sendable {
    let label = "fixture"
    var axRoot: any DesktopControlAXNode { self }
    var enabled = true
    var valid = true
    var nodeValid = true
    var inputs = 0
    var failed = false
    var recursive = false
    var beforeRead: (() -> Void)?
    func validate() throws { if !valid { throw DesktopControlError.denied } }
    func validateForOperation() throws { try validate() }
    func children(check: () throws -> Void) throws -> [any DesktopControlAXNode] { recursive ? [self] : [] }
    func button(check: () throws -> Void) throws -> String? { beforeRead?(); return enabled ? "Save" : nil }
    func validate(in root: any DesktopControlAXNode, check: () throws -> Void) throws {
        if !nodeValid { throw DesktopControlError.stale_target }; try validate()
    }
    func press() throws { inputs += 1; if failed { throw DesktopControlError.unavailable } }
}

final class AXClock: @unchecked Sendable {
    var time: TimeInterval = 0
}

final class DesktopControlAXTests: XCTestCase {
    func operation(_ context: DesktopAuthenticatedContext, target: String? = nil) throws -> DesktopControlOperation {
        let object: [String: Any] = target.map { ["v": 1, "id": UUID().uuidString, "op": "press", "target": $0] }
            ?? ["v": 1, "id": UUID().uuidString, "op": "observe"]
        return DesktopControlOperation(request: try .decode(JSONSerialization.data(withJSONObject: object)), context: context, revalidate: {})
    }
    func testOpaqueOneUseAndAmbiguousFailure() async throws {
        for failed in [false, true] {
            let fake = AXFixture(); fake.failed = failed
            let grant = DesktopControlGrant(backend: DesktopControlAX()); let context = GrantHarness.context()
            try grant.approve(context, window: fake, revalidate: {})
            let observation = await grant.handle(try operation(context))
            let token = try XCTUnwrap(observation.observation?.targets.first?.target)
            XCTAssertNotEqual(token, "Save")
            let pressed = await grant.handle(try operation(context, target: token))
            XCTAssertEqual(pressed.ok, !failed); XCTAssertEqual(fake.inputs, 1)
            let replay = await grant.handle(try operation(context, target: token))
            XCTAssertFalse(replay.ok); XCTAssertEqual(fake.inputs, 1)
        }
    }
    func testReplacementDisabledChangedWindowAndCancellationFailClosed() async throws {
        for mutation in ["observe", "disabled", "control-replaced", "window", "cancel", "session"] {
            let backend = DesktopControlAX(); let fake = AXFixture()
            let grant = DesktopControlGrant(backend: backend); let context = GrantHarness.context()
            try grant.approve(context, window: fake, revalidate: {})
            let observation = await grant.handle(try operation(context))
            let token = try XCTUnwrap(observation.observation?.targets.first?.target)
            switch mutation {
            case "observe": _ = await grant.handle(try operation(context))
            case "disabled": fake.enabled = false
            case "control-replaced": fake.nodeValid = false
            case "window": fake.valid = false
            case "cancel": backend.cancel(connection: context.connectionID)
            default: grant.invalidate(context, reason: .wrong_session)
            }
            let result = await grant.handle(try operation(context, target: token))
            XCTAssertFalse(result.ok, mutation); XCTAssertEqual(fake.inputs, 0)
        }
    }
    func testBoundedTraversalAndDeadline() async throws {
        let fake = AXFixture(); fake.recursive = true
        let clock = AXClock(); let backend = DesktopControlAX(now: { clock.time })
        let context = GrantHarness.context(); let grant = DesktopControlGrant(backend: backend)
        try grant.approve(context, window: fake, revalidate: {})
        let bounded = await grant.handle(try operation(context))
        XCTAssertEqual(bounded.observation?.truncated, true)
        XCTAssertEqual(bounded.observation?.targets.count, 17)
        fake.beforeRead = { clock.time += 3 }
        let timedOut = await grant.handle(try operation(context))
        XCTAssertEqual(timedOut.error?.code, .unavailable); XCTAssertNil(timedOut.observation)
        XCTAssertEqual(fake.inputs, 0)
    }
    func testExpiredTokenCannotInput() async throws {
        let clock = AXClock(); let backend = DesktopControlAX(now: { clock.time })
        let fake = AXFixture(); let context = GrantHarness.context()
        let grant = DesktopControlGrant(backend: backend)
        try grant.approve(context, window: fake, revalidate: {})
        let result = await grant.handle(try operation(context))
        let token = try XCTUnwrap(result.observation?.targets.first?.target)
        clock.time = 30
        let expired = await grant.handle(try operation(context, target: token))
        XCTAssertEqual(expired.error?.code, .stale_target); XCTAssertEqual(fake.inputs, 0)
    }
    func testCancellationDuringReadCannotPublishTargets() async throws {
        let backend = DesktopControlAX(); let fake = AXFixture(); let context = GrantHarness.context()
        let grant = DesktopControlGrant(backend: backend)
        try grant.approve(context, window: fake, revalidate: {})
        fake.beforeRead = { backend.cancel(connection: context.connectionID) }
        let result = await grant.handle(try operation(context))
        XCTAssertFalse(result.ok); XCTAssertNil(result.observation); XCTAssertEqual(fake.inputs, 0)
    }
}
