import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import JuancodeDesktop

final class CaptureWindowFixture: DesktopControlAXWindow, DesktopControlCaptureWindow, @unchecked Sendable {
    let ax = AXFixture()
    var label: String { ax.label }
    var axRoot: any DesktopControlAXNode { ax }
    var captureIdentity = DesktopCaptureIdentity(windowID: 42, pid: 200, bounds: CGRect(x: 10, y: 20, width: 4000, height: 2000))
    func validate() throws { try ax.validate() }
    func validateForOperation() throws { try ax.validateForOperation() }
}

final class CaptureFixture: DesktopCaptureSource, @unchecked Sendable {
    private let lock = NSLock()
    var permission = true
    var data = png()
    var beforeStart: (() -> Void)?
    var hold = false
    private var callback: (@Sendable (Result<Data, Error>) -> Void)?
    private(set) var selections: [(DesktopCaptureIdentity, Int, Int)] = []
    func permitted() -> Bool { permission }
    var count: Int { lock.withLock { selections.count } }
    var started: Bool { lock.withLock { !selections.isEmpty } }
    func capture(_ identity: DesktopCaptureIdentity, width: Int, height: Int,
                 start: @escaping @Sendable (@Sendable () throws -> Void) throws -> Void,
                 check: @escaping @Sendable () throws -> Void,
                 completion: @escaping @Sendable (Result<Data, Error>) -> Void) {
        do {
            try check()
            beforeStart?()
            try start {
                lock.withLock { selections.append((identity, width, height)); callback = completion }
            }
        } catch { completion(.failure(error)); return }
        if !hold { complete() }
    }
    func complete() {
        let completion = lock.withLock { let result = callback; callback = nil; return result }
        completion?(.success(data))
    }
    static func png(width: Int = 1, height: Int = 1) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }
}

private final class CaptureRegistrationFixture: DesktopControlCaptureBackend, @unchecked Sendable {
    let capture: DesktopControlCapture
    var beforePrepare: (() -> Void)?
    init(source: CaptureFixture) { capture = DesktopControlCapture(source: source) }
    func cancel(connection: UUID) { capture.cancel(connection: connection) }
    func prepare(_ operation: DesktopControlOperation, window: any DesktopControlWindow,
                 generation: UUID) async throws -> DesktopControlPrepared {
        try await capture.prepare(operation, window: window, generation: generation)
    }
    func prepare(_ operation: DesktopControlOperation, window: any DesktopControlWindow,
                 generation: UUID,
                 authorize: @escaping @Sendable (@Sendable () throws -> Void) throws -> Void) async throws -> DesktopControlPrepared {
        beforePrepare?()
        return try await capture.prepare(operation, window: window, generation: generation, authorize: authorize)
    }
}

final class DesktopControlCaptureTests: XCTestCase {
    func operation(_ context: DesktopAuthenticatedContext,
                   validate: @escaping @Sendable () throws -> Void = {}) throws -> DesktopControlOperation {
        DesktopControlOperation(request: try .decode(Data(#"{"v":1,"id":"capture","op":"observe","includeScreenshot":true}"#.utf8)),
                                context: context, revalidate: validate)
    }
    func testRevokeBeforeBackendRegistersCancellationWaiter() async throws {
        let window = CaptureWindowFixture(); let source = CaptureFixture()
        let backend = CaptureRegistrationFixture(source: source)
        let grant = DesktopControlGrant(backend: backend); let context = GrantHarness.context()
        try grant.approve(context, window: window, revalidate: {})
        backend.beforePrepare = { grant.revoke() }
        let result = await grant.handle(try operation(context))
        XCTAssertFalse(result.ok); XCTAssertNil(result.image); XCTAssertFalse(source.started)
        XCTAssertEqual(window.ax.inputs, 0)
    }
    func testRevokeAfterSourceValidationBeforeCaptureStart() async throws {
        let window = CaptureWindowFixture(); let source = CaptureFixture()
        let grant = DesktopControlGrant(backend: DesktopControlCapture(source: source))
        let context = GrantHarness.context()
        try grant.approve(context, window: window, revalidate: {})
        // Deterministic scheduling gap: source passed check, then revoke wins before start.
        source.beforeStart = { grant.revoke() }
        let result = await grant.handle(try operation(context))
        XCTAssertFalse(result.ok); XCTAssertNil(result.image)
        XCTAssertFalse(source.started); XCTAssertEqual(window.ax.inputs, 0)
    }
    func testExactUniqueWindowMapping() throws {
        let selected = DesktopCaptureIdentity(windowID: 42, pid: 200, bounds: CGRect(x: 1, y: 2, width: 100, height: 100))
        let other = DesktopCaptureIdentity(windowID: 43, pid: 200, bounds: selected.bounds)
        XCTAssertEqual(try selected.uniqueIndex(in: [other, selected]), 1)
        for candidates in [[], [other], [selected, selected],
                           [.init(windowID: 42, pid: 201, bounds: selected.bounds)],
                           [.init(windowID: 42, pid: 200, bounds: .zero)]] as [[DesktopCaptureIdentity]] {
            XCTAssertThrowsError(try selected.uniqueIndex(in: candidates))
        }
    }
    func testSelectedWindowBoundedPNGAndNoInput() async throws {
        let window = CaptureWindowFixture(); let source = CaptureFixture()
        let grant = DesktopControlGrant(backend: DesktopControlCapture(source: source))
        let context = GrantHarness.context()
        try grant.approve(context, window: window, revalidate: {})
        let result = await grant.handle(try operation(context))
        XCTAssertTrue(result.ok); XCTAssertEqual(result.image?.mimeType, "image/png")
        XCTAssertEqual(result.image?.base64, source.data.base64EncodedString())
        XCTAssertEqual(result.observation?.targets.count, 1)
        XCTAssertEqual(source.selections.count, 1)
        XCTAssertEqual(source.selections.first?.0, window.captureIdentity)
        XCTAssertEqual(source.selections.first?.1, 1024); XCTAssertEqual(source.selections.first?.2, 512)
        XCTAssertEqual(window.ax.inputs, 0)
    }
    func testDenialUngrantWrongSessionAndUnknownWindowNeverCapture() async throws {
        for state in ["ungranted", "wrong_session", "denied", "window", "identity"] {
            let window = CaptureWindowFixture(); let source = CaptureFixture()
            let grant = DesktopControlGrant(backend: DesktopControlCapture(source: source))
            let context = GrantHarness.context()
            if state != "ungranted" { try grant.approve(context, window: window, revalidate: {}) }
            if state == "denied" { source.permission = false }
            if state == "window" { window.ax.valid = false }
            if state == "identity" { window.captureIdentity = .init(windowID: 0, pid: 0, bounds: .zero) }
            let result = await grant.handle(try operation(state == "wrong_session" ? GrantHarness.context(session: "other") : context))
            XCTAssertFalse(result.ok, state); XCTAssertNil(result.image); XCTAssertFalse(source.started, state)
            if ["denied", "ungranted", "wrong_session"].contains(state) { XCTAssertEqual(result.error?.code.rawValue, state) }
        }
    }
    func testAsyncInvalidationSuppressesLateImage() async throws {
        for state in ["revoke", "cancel", "window-replacement", "pid-reuse", "focus", "ax-permission", "capture-permission", "session-exit", "peer-exit", "app-exit"] {
            let window = CaptureWindowFixture(); let source = CaptureFixture(); source.hold = true
            let grant = DesktopControlGrant(backend: DesktopControlCapture(source: source))
            let context = GrantHarness.context(); let lifetime = GrantHarness()
            try grant.approve(context, window: window, revalidate: {})
            let operation = try operation(context, validate: { try lifetime.validate() })
            let task = Task { await grant.handle(operation) }
            for _ in 0..<10000 { if source.started { break }; await Task.yield() }
            XCTAssertTrue(source.started, state)
            switch state {
            case "revoke": grant.revoke()
            case "cancel": task.cancel()
            case "window-replacement": window.captureIdentity = .init(windowID: 43, pid: 200, bounds: window.captureIdentity.bounds)
            case "pid-reuse", "focus", "ax-permission": window.ax.valid = false
            case "capture-permission": source.permission = false
            case "session-exit", "peer-exit": lifetime.losePermission()
            default: grant.invalidate(context, reason: .revoked)
            }
            source.complete()
            let result = await task.value
            XCTAssertFalse(result.ok, state); XCTAssertNil(result.image, state); XCTAssertNil(result.observation, state)
            XCTAssertEqual(window.ax.inputs, 0)
        }
    }
    func testTimeoutAndCancellationReleaseWithoutCallback() async throws {
        for cancel in [false, true] {
            let window = CaptureWindowFixture(); let source = CaptureFixture(); source.hold = true
            let grant = DesktopControlGrant(backend: DesktopControlCapture(source: source, timeout: 0.05))
            let context = GrantHarness.context()
            try grant.approve(context, window: window, revalidate: {})
            let operation = try operation(context)
            let start = Date()
            let task = Task { await grant.handle(operation) }
            for _ in 0..<10000 { if source.started { break }; await Task.yield() }
            XCTAssertTrue(source.started)
            if cancel { task.cancel() }
            let result = await task.value
            XCTAssertEqual(result.error?.code, cancel ? .cancelled : .unavailable)
            XCTAssertLessThan(Date().timeIntervalSince(start), 1)
            source.complete() // Late callbacks must be harmless and never resume twice.
            XCTAssertNil(result.image)
        }
    }
    func testImageCapsAndMalformedPNG() async throws {
        for data in [Data(repeating: 0, count: DesktopControlCapture.maxPNGBytes + 1), Data("not png".utf8), CaptureFixture.png(width: 1025)] {
            let window = CaptureWindowFixture(); let source = CaptureFixture(); source.data = data
            let grant = DesktopControlGrant(backend: DesktopControlCapture(source: source)); let context = GrantHarness.context()
            try grant.approve(context, window: window, revalidate: {})
            let result = await grant.handle(try operation(context))
            XCTAssertEqual(result.error?.code, .unavailable); XCTAssertNil(result.image)
        }
    }
    func testPermissionAndWindowRecheckedImmediatelyBeforeCapture() async throws {
        let window = CaptureWindowFixture(); let source = CaptureFixture()
        window.ax.beforeRead = { source.permission = false }
        let grant = DesktopControlGrant(backend: DesktopControlCapture(source: source)); let context = GrantHarness.context()
        try grant.approve(context, window: window, revalidate: {})
        let result = await grant.handle(try operation(context))
        XCTAssertFalse(result.ok); XCTAssertFalse(source.started)
    }
}
