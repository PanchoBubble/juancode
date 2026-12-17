import XCTest
import Darwin
import JuancodeCore
@testable import JuancodeDesktop

/// Test-only fixtures; never linked into an app or production executable.
final class GrantHarness: DesktopControlBackend, DesktopControlWindow, @unchecked Sendable {
    let label = "Fake selected window"
    private let lock = NSLock()
    var preparation: (@Sendable () async -> Void)?
    private var permitted = true
    private var inputs = 0
    var count: Int { lock.withLock { inputs } }
    func losePermission() { lock.withLock { permitted = false } }
    func validate() throws { try lock.withLock { if !permitted { throw DesktopControlError.denied } } }
    func validateForOperation() throws { try validate() }
    func cancel(connection: UUID) {}
    func prepare(_ operation: DesktopControlOperation, window: any DesktopControlWindow,
                 generation: UUID) async throws -> DesktopControlPrepared {
        if let preparation { await preparation() }
        return DesktopControlPrepared { [self] in
            lock.withLock { if operation.request.op == .press { inputs += 1 } }
            return DesktopControlResponse(id: operation.request.id)
        }
    }
    static func context(session: String = "fixture", connection: UUID = UUID()) -> DesktopAuthenticatedContext {
        let process = DesktopProcessIdentity(pid: 200, parent: 100, uid: geteuid(), birthSeconds: 1,
            birthMicroseconds: 2, executable: "/fixture", codeHash: Data([1]), isClaude: true, arguments: [])
        return DesktopAuthenticatedContext(connectionID: connection,
            peer: DesktopPeer(pid: 200, uid: geteuid(), auditToken: Data([1])), sessionID: session,
            daemon: process, cli: process, ancestry: [process])
    }
    static func operation(_ context: DesktopAuthenticatedContext,
                          validate: @escaping @Sendable () throws -> Void = {}) throws -> DesktopControlOperation {
        DesktopControlOperation(request: try DesktopControlRequest.decode(Data(#"{"v":1,"id":"press","op":"press","target":"test-only"}"#.utf8)),
                                context: context, revalidate: validate)
    }
}

private actor GrantBarrier {
    private var entered = false
    private var released = false
    private var waiting: CheckedContinuation<Void, Never>?
    func pause() async { entered = true; if !released { await withCheckedContinuation { waiting = $0 } } }
    func ready() -> Bool { entered }
    func release() { released = true; waiting?.resume(); waiting = nil }
}

final class DesktopControlGrantTests: XCTestCase {
    func testUngrantWrongSessionOneOwnerAndRevocation() async throws {
        let fake = GrantHarness(); let grant = DesktopControlGrant(backend: fake)
        let context = GrantHarness.context(); let operation = try GrantHarness.operation(context)
        let ungranted = await grant.handle(operation)
        XCTAssertEqual(ungranted.error?.code, .ungranted)
        try grant.approve(context, window: fake, revalidate: {})
        XCTAssertThrowsError(try grant.approve(context, window: fake, revalidate: {}))
        let wrong = await grant.handle(try GrantHarness.operation(GrantHarness.context(session: "other")))
        XCTAssertEqual(wrong.error?.code, .wrong_session)
        let denied = await grant.handle(try GrantHarness.operation(GrantHarness.context()))
        XCTAssertEqual(denied.error?.code, .denied)
        grant.revoke()
        let revoked = await grant.handle(operation)
        XCTAssertEqual(revoked.error?.code, .revoked)
        XCTAssertThrowsError(try grant.approve(context, window: fake, revalidate: {}))
        XCTAssertEqual(fake.count, 0)
    }

    func testRevokeDuringAwaitCannotCommit() async throws {
        let fake = GrantHarness(); let barrier = GrantBarrier()
        fake.preparation = { await barrier.pause() }
        let grant = DesktopControlGrant(backend: fake); let context = GrantHarness.context()
        try grant.approve(context, window: fake, revalidate: {})
        let operation = try GrantHarness.operation(context)
        let task = Task { await grant.handle(operation) }
        for _ in 0..<1000 {
            if await barrier.ready() { break }
            await Task.yield()
        }
        let ready = await barrier.ready(); XCTAssertTrue(ready)
        grant.revoke(); await barrier.release()
        let response = await task.value
        XCTAssertEqual(response.error?.code, .revoked)
        XCTAssertEqual(fake.count, 0)
    }

    func testPermissionLossAndLifetimeFailureBeforeCommit() async throws {
        for permission in [true, false] {
            let fake = GrantHarness(); let grant = DesktopControlGrant(backend: fake)
            let context = GrantHarness.context()
            try grant.approve(context, window: fake, revalidate: {})
            if permission { fake.losePermission(); grant.validateOwner() }
            let response = await grant.handle(try GrantHarness.operation(context, validate: {
                if !permission { throw DesktopControlError.denied }
            }))
            XCTAssertFalse(response.ok); XCTAssertEqual(fake.count, 0)
        }
    }

    func testDisconnectSessionAppAndWindowExitInvalidate() async throws {
        for reason: DesktopControlError in [.cancelled, .revoked, .denied, .wrong_session] {
            let fake = GrantHarness(); let grant = DesktopControlGrant(backend: fake)
            let context = GrantHarness.context()
            try grant.approve(context, window: fake, revalidate: {})
            grant.invalidate(context, reason: reason)
            let response = await grant.handle(try GrantHarness.operation(context))
            XCTAssertFalse(response.ok); XCTAssertNil(grant.ownerLabel); XCTAssertEqual(fake.count, 0)
        }
    }

    func testSuccessfulCommitAndImmediateRevokeBeforeInput() async throws {
        for revoke in [false, true] {
            let fake = GrantHarness(); let grant = DesktopControlGrant(backend: fake)
            let context = GrantHarness.context()
            try grant.approve(context, window: fake, revalidate: {})
            if revoke { fake.preparation = { grant.revoke() } }
            let response = await grant.handle(try GrantHarness.operation(context))
            XCTAssertEqual(response.ok, !revoke)
            XCTAssertEqual(fake.count, revoke ? 0 : 1)
        }
    }

    func testInvalidWindowCannotBeApproved() throws {
        let fake = GrantHarness(); fake.losePermission()
        let grant = DesktopControlGrant(backend: fake)
        XCTAssertThrowsError(try grant.approve(GrantHarness.context(), window: fake, revalidate: {}))
        XCTAssertNil(grant.ownerLabel); XCTAssertEqual(fake.count, 0)
    }

    func testUnavailableProductionBackend() async throws {
        let grant = DesktopControlGrant(); let fake = GrantHarness(); let context = GrantHarness.context()
        try grant.approve(context, window: fake, revalidate: {})
        let response = await grant.handle(try GrantHarness.operation(context))
        XCTAssertEqual(response.error?.code, .unavailable)
    }
}

private final class HarnessProcesses: DesktopProcessSource, @unchecked Sendable {
    static let pin = "2de6e27a-c417-4df4-9b8d-baf104bcf603"
    static let otherPin = "3de6e27a-c417-4df4-9b8d-baf104bcf603"
    private let lock = NSLock()
    private var peers: [Int32: Int32] = [:]
    private var failure = ""
    func change(_ value: String) { lock.withLock { failure = value } }
    func process(_ pid: Int32) throws -> DesktopProcessIdentity {
        try lock.withLock {
            if failure == "lifetime-unknown" { throw DesktopControlError.denied }
            return DesktopProcessIdentity(pid: pid,
                parent: pid == 100 ? 1 : ([200, 201].contains(pid) ? 100 : (peers[pid] ?? 200)), uid: geteuid(),
                birthSeconds: failure == "pid-reuse" && pid == 200 ? 2 : 1,
                birthMicroseconds: 2, executable: "/test-only", codeHash: Data([1]),
                isClaude: [200, 201].contains(pid), arguments: [200, 201].contains(pid)
                    ? ["claude", "--session-id", pid == 200 ? Self.pin : Self.otherPin] : [])
        }
    }
    func children(_ pid: Int32) throws -> [Int32] { [200, 201] }
    func validatePeer(_ peer: DesktopPeer) throws {
        lock.withLock { if peers[peer.pid] == nil { peers[peer.pid] = peers.isEmpty ? 200 : 201 } }
    }
    func sessions() -> [SessionMeta] {
        lock.withLock {
            if failure == "session-exit" { return [] }
            return [("fixture", Self.pin), ("other", Self.otherPin)].map { id, pin in
                SessionMeta(id: id, provider: .claude, cwd: "/", title: "test", status: .running,
                    exitCode: nil, createdAt: 0, updatedAt: 0, cliSessionId: pin,
                    skipPermissions: false, worktreePath: nil, usage: nil)
            }
        }
    }
}

/// Independent selected-window facts; changes never select a replacement window.
private final class HarnessWindow: DesktopControlAXWindow, DesktopControlCaptureWindow, @unchecked Sendable {
    let ax = AXFixture()
    let label = "Fake selected window"
    var axRoot: any DesktopControlAXNode { ax }
    let captureIdentity = DesktopCaptureIdentity(windowID: 42, pid: 200,
        bounds: CGRect(x: 10, y: 20, width: 4000, height: 2000))
    private let lock = NSLock()
    private var permission = true
    private var focused = true
    private var alive = true
    private var currentWindowID: UInt32 = 42
    func change(_ command: String) {
        lock.withLock {
            switch command {
            case "permission-loss": permission = false
            case "focus-loss": focused = false
            case "window-exit": alive = false
            case "window-replacement": currentWindowID = 43
            default: break
            }
        }
    }
    func validate() throws {
        try lock.withLock {
            guard permission, alive, currentWindowID == captureIdentity.windowID else {
                throw DesktopControlError.denied
            }
        }
    }
    func validateForOperation() throws {
        try validate()
        try lock.withLock { if !focused { throw DesktopControlError.denied } }
    }
}

private final class HarnessClock: @unchecked Sendable {
    private let lock = NSLock()
    private var offset: TimeInterval = 0
    func now() -> TimeInterval { lock.withLock { ProcessInfo.processInfo.systemUptime + offset } }
    func expire() { lock.withLock { offset += 30 } }
}

final class DesktopControlHarness: XCTestCase {
    /// Explicit opt-in, inherited pipes only. Normal test runs skip this entrypoint.
    func testPipeHarness() throws {
        let env = ProcessInfo.processInfo.environment
        guard let input = env["JUANCODE_TEST_CONTROL_FD"].flatMap(Int32.init),
              let output = env["JUANCODE_TEST_RESULT_FD"].flatMap(Int32.init) else {
            throw XCTSkip("test-only pipe harness requires inherited control/result descriptors")
        }
        // Use the account database, never a shadow HOME or writable temporary ancestor.
        guard let account = getpwuid(geteuid()), let directory = account.pointee.pw_dir else {
            throw DesktopControlError.unavailable
        }
        let realHome = URL(fileURLWithPath: String(cString: directory)).resolvingSymlinksInPath()
        var template = Array(realHome.appendingPathComponent(".jcd-XXXXXX").path.utf8CString)
        guard mkdtemp(&template) != nil else { throw DesktopControlError.unavailable }
        let home = URL(fileURLWithPath: String(cString: template))
        defer { try? FileManager.default.removeItem(at: home) }
        let source = HarnessProcesses()
        let identity = DesktopControlIdentity(root: try source.process(100), source: source,
            sessions: { source.sessions() })
        let fake = HarnessWindow(); let capture = CaptureFixture()
        let clock = HarnessClock()
        let grant = DesktopControlGrant(backend: DesktopControlCapture(ax: DesktopControlAX(now: { clock.now() }), source: capture))
        let ipc = DesktopControlIPC(identity: identity, handler: { await grant.handle($0) },
                                    invalidate: { grant.invalidate($0, reason: $1) })
        try ipc.start(home: home)
        defer { grant.revoke(); ipc.stop() }
        let result = FileHandle(fileDescriptor: output, closeOnDealloc: false)
        func reply(_ object: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]); data.append(10)
            try result.write(contentsOf: data)
        }
        try reply(["socket": home.appendingPathComponent(".juancode/desktop-control/native.sock").path])
        var buffer = Data()
        let deadline = Date().addingTimeInterval(60)
        var commands = 0
        while Date() < deadline && commands < 100 {
            var descriptor = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 250) >= 0 else { throw DesktopControlError.unavailable }
            if descriptor.revents & Int16(POLLHUP | POLLERR) != 0 { return }
            guard descriptor.revents & Int16(POLLIN) != 0 else { continue }
            var bytes = [UInt8](repeating: 0, count: 1024)
            let count = Darwin.read(input, &bytes, bytes.count)
            guard count > 0 else { return }
            buffer.append(contentsOf: bytes.prefix(count))
            guard buffer.count <= 4096 else { throw DesktopControlError.invalid_request }
            while let newline = buffer.firstIndex(of: 10) {
                let command = String(decoding: buffer[..<newline], as: UTF8.self)
                buffer.removeSubrange(...newline); commands += 1
                switch command {
                case "approve":
                    let contexts = ipc.consentContexts()
                    guard contexts.count == 1, let context = contexts.first else { try reply(["error": "ambiguous"]); continue }
                    try grant.approve(context, window: fake) { try ipc.revalidateConsent(context) }
                case "revoke": grant.revoke(); ipc.revoke()
                case "permission-loss", "window-exit", "focus-loss", "window-replacement": fake.change(command)
                case "pid-reuse", "lifetime-unknown", "session-exit": source.change(command)
                case "capture-permission-loss": capture.permission = false
                case "capture-hold": capture.hold = true
                case "capture-release": capture.complete()
                case "app-exit", "service-exit": grant.revoke(); ipc.stop()
                case "expire-targets": clock.expire()
                case "count": break
                case "quit": try reply(["count": fake.ax.inputs]); return
                default: throw DesktopControlError.invalid_request
                }
                try reply(["count": fake.ax.inputs, "captures": capture.count, "owner": grant.ownerLabel ?? ""])
            }
        }
    }
}
