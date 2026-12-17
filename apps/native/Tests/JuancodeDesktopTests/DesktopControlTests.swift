import XCTest
import Darwin
import JuancodeCore
@testable import JuancodeDesktop

private let desktopPin = "2de6e27a-c417-4df4-9b8d-baf104bcf603"

private final class DesktopFixture: DesktopProcessSource, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [Int32: DesktopProcessIdentity] = [:]
    private var metas: [SessionMeta] = []
    private var online = true
    private var peerLive = true
    let root: DesktopProcessIdentity
    let peer: DesktopPeer

    init(peerPID: Int32 = 300) {
        root = Self.row(100, parent: 1)
        peer = DesktopPeer(pid: peerPID, uid: geteuid(), auditToken: Data([1]))
        rows = [100: root, 200: Self.row(200, parent: 100, claude: true,
                                        args: ["claude", "--session-id", desktopPin]),
                peerPID: Self.row(peerPID, parent: 200)]
        metas = [SessionMeta(id: "native-session", provider: .claude, cwd: "/", title: "test", status: .running,
                             exitCode: nil, createdAt: 0, updatedAt: 0, cliSessionId: desktopPin,
                             skipPermissions: false, worktreePath: nil, usage: nil)]
    }
    static func row(_ pid: Int32, parent: Int32, birth: UInt64 = 1, hash: UInt8 = 1,
                    claude: Bool = false, args: [String] = ["helper"]) -> DesktopProcessIdentity {
        DesktopProcessIdentity(pid: pid, parent: parent, uid: geteuid(), birthSeconds: birth,
                               birthMicroseconds: 2, executable: claude ? "/claude" : "/helper",
                               codeHash: Data([hash]), isClaude: claude, arguments: args)
    }
    func process(_ pid: Int32) throws -> DesktopProcessIdentity {
        try lock.withLock { guard let row = rows[pid] else { throw DesktopControlError.denied }; return row }
    }
    func children(_ pid: Int32) throws -> [Int32] { lock.withLock { rows.values.filter { $0.parent == pid }.map(\.pid) } }
    func validatePeer(_ peer: DesktopPeer) throws {
        try lock.withLock { if !peerLive { throw DesktopControlError.denied } }
    }
    func set(_ row: DesktopProcessIdentity) { lock.withLock { rows[row.pid] = row } }
    func remove(_ pid: Int32) { _ = lock.withLock { rows.removeValue(forKey: pid) } }
    func changeSessions(_ update: (inout [SessionMeta]) -> Void) { lock.withLock { update(&metas) } }
    func disconnect() { lock.withLock { online = false } }
    func losePeer() { lock.withLock { peerLive = false } }
    func verifier() -> DesktopControlIdentity {
        DesktopControlIdentity(root: root, source: self, connected: { self.lock.withLock { self.online } },
                               sessions: { self.lock.withLock { self.metas } })
    }
}

final class DesktopControlTests: XCTestCase {
    func testStrictProtocolFixtures() throws {
        for json in [
            #"{"v":1,"id":"o","op":"observe"}"#,
            #"{"v":1,"id":"o","op":"observe","includeScreenshot":true}"#,
            #"{"v":1,"id":"p","op":"press","target":"opaque"}"#,
            #"{"v":1,"id":"c","op":"cancel","cancelId":"o"}"#,
        ] { XCTAssertNoThrow(try DesktopControlRequest.decode(Data(json.utf8))) }
        for json in [
            #"{"v":2,"id":"o","op":"observe"}"#,
            #"{"v":true,"id":"o","op":"observe"}"#,
            #"{"v":1,"id":"o","op":"observe","sessionId":"spoof"}"#,
            #"{"v":1,"id":"o","op":"observe","target":"opaque"}"#,
            #"{"v":1,"id":"o","op":"observe","includeScreenshot":null}"#,
            #"{"v":1,"id":"o","op":"press","target":"opaque","includeScreenshot":false}"#,
            #"{"v":1,"id":"o","op":"press"}"#,
            #"{"v":1,"id":"o","op":"cancel"}"#,
            #"{"v":1,"id":"","op":"observe"}"#,
            "{", "[]",
        ] { XCTAssertThrowsError(try DesktopControlRequest.decode(Data(json.utf8)), json) }
        XCTAssertThrowsError(try DesktopControlRequest.decode(Data(repeating: 32, count: DesktopControlProtocol.requestLimit + 1)))
        let response = DesktopControlResponse(id: "o", error: .ungranted)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(response)) as? [String: Any])
        XCTAssertEqual(object["ok"] as? Bool, false)
        XCTAssertEqual((object["error"] as? [String: String])?["code"], "ungranted")
        XCTAssertNil(object["observation"])
        XCTAssertEqual(DesktopControlProtocol.targetTTL, 30)
    }

    func testBindingMatchesOnlyUniqueLiveClaudePin() throws {
        let f = DesktopFixture(); let verifier = f.verifier()
        XCTAssertEqual(try verifier.authenticate(peer: f.peer).sessionID, "native-session")
        XCTAssertThrowsError(try verifier.authenticate(peer: DesktopPeer(pid: f.peer.pid, uid: geteuid() + 1,
                                                                       auditToken: Data([1]))))
        f.changeSessions { $0[0].cliSessionId = UUID().uuidString }
        XCTAssertThrowsError(try verifier.authenticate(peer: f.peer))
        f.changeSessions { $0[0].cliSessionId = desktopPin; $0.append($0[0]) }
        XCTAssertThrowsError(try verifier.authenticate(peer: f.peer))
        f.changeSessions { $0.removeLast(); $0[0].provider = .codex }
        XCTAssertThrowsError(try verifier.authenticate(peer: f.peer))
        f.changeSessions { $0[0].provider = .claude; $0[0].cliSessionId = nil }
        XCTAssertThrowsError(try verifier.authenticate(peer: f.peer))
        XCTAssertNil(DesktopControlIdentity.pin(["codex"]))
        XCTAssertNil(DesktopControlIdentity.pin(["claude", "--resume"]))
        XCTAssertNil(DesktopControlIdentity.pin(["claude", "--session-id", desktopPin, "--resume=" + desktopPin]))
        XCTAssertNil(DesktopControlIdentity.pin(["claude", "--session-id", desktopPin, "--fork-session"]))
        XCTAssertNil(DesktopControlIdentity.pin(["claude", "--session-id", desktopPin, "--resume", desktopPin]))
        XCTAssertEqual(DesktopControlIdentity.pin(["claude", "--resume", desktopPin]), desktopPin)
    }

    func testDuplicateProcessPinAndUntrustedExecutableDeny() throws {
        let f = DesktopFixture(); let verifier = f.verifier()
        f.set(DesktopFixture.row(201, parent: 100, claude: true, args: ["claude", "--resume", desktopPin]))
        XCTAssertThrowsError(try verifier.authenticate(peer: f.peer))
        f.remove(201)
        f.set(DesktopFixture.row(200, parent: 100, args: ["claude", "--session-id", desktopPin]))
        XCTAssertThrowsError(try verifier.authenticate(peer: f.peer))
    }

    func testPIDReuseReparentExecAndEveryAncestorAreRevalidated() throws {
        for changedPID: Int32 in [100, 200, 300] {
            for mutation in 0..<3 {
                let f = DesktopFixture(); let verifier = f.verifier()
                let context = try verifier.authenticate(peer: f.peer)
                let old = try f.process(changedPID)
                f.set(DesktopFixture.row(changedPID, parent: mutation == 0 ? 999 : old.parent,
                                         birth: mutation == 1 ? 10 : old.birthSeconds,
                                         hash: mutation == 2 ? 2 : 1, claude: old.isClaude, args: old.arguments))
                XCTAssertThrowsError(try verifier.revalidate(context))
            }
        }
        let f = DesktopFixture(); let verifier = f.verifier()
        let context = try verifier.authenticate(peer: f.peer)
        f.losePeer()
        XCTAssertThrowsError(try verifier.revalidate(context))
    }

    func testSessionDaemonAndConnectionExitFailClosed() throws {
        for failure in 0..<5 {
            let f = DesktopFixture(); let verifier = f.verifier()
            let context = try verifier.authenticate(peer: f.peer)
            switch failure {
            case 0: f.remove(100)
            case 1: f.disconnect()
            case 2: f.changeSessions { $0[0].status = .exited }
            case 3: f.changeSessions { $0[0].dormant = true }
            default: f.changeSessions { $0 = [] }
            }
            XCTAssertThrowsError(try verifier.revalidate(context))
        }
    }

    func testBoundedAncestryAndWrapperFailClosed() throws {
        let f = DesktopFixture(); let verifier = f.verifier()
        f.set(DesktopFixture.row(200, parent: 301, claude: true, args: ["claude", "--resume", desktopPin]))
        f.set(DesktopFixture.row(301, parent: 100))
        XCTAssertThrowsError(try verifier.authenticate(peer: f.peer))
        f.set(DesktopFixture.row(301, parent: 300))
        XCTAssertThrowsError(try verifier.authenticate(peer: f.peer))
    }

    private func home() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("dc-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testUnsafePathsSymlinksPermissionsAndLength() throws {
        let h = try home(); let directory = h.appendingPathComponent(".juancode/desktop-control")
        try DesktopControlIPC.prepareDirectory(directory, home: h)
        XCTAssertEqual(chmod(directory.path, 0o755), 0)
        XCTAssertThrowsError(try DesktopControlIPC.prepareDirectory(directory, home: h))
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: h)
        XCTAssertThrowsError(try DesktopControlIPC.prepareDirectory(directory, home: h))
        XCTAssertThrowsError(try DesktopControlIPC.address("/" + String(repeating: "a", count: 104)))
        XCTAssertThrowsError(try DesktopControlIPC.address("/a\0b"))
    }

    private func connect(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        var address = try DesktopControlIPC.address(path)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { close(fd); throw DesktopControlError.unavailable }
        return fd
    }
    private func write(_ string: String, _ fd: Int32) throws {
        let bytes = Array(string.utf8)
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!.advanced(by: offset), bytes.count - offset, 0) }
            guard count > 0 else { throw DesktopControlError.unavailable }
            offset += count
        }
    }
    private func response(_ fd: Int32) throws -> DesktopControlResponse {
        var data = Data(); var byte: UInt8 = 0
        while recv(fd, &byte, 1, 0) == 1 {
            if byte == 10 { return try JSONDecoder().decode(DesktopControlResponse.self, from: data) }
            data.append(byte)
            if data.count > DesktopControlProtocol.responseLimit { break }
        }
        throw DesktopControlError.unavailable
    }

    func testListenerDefaultUngrantAndCleanStop() throws {
        let f = DesktopFixture(peerPID: getpid()); let ipc = DesktopControlIPC(identity: f.verifier())
        let h = try home(); try ipc.start(home: h); defer { ipc.stop() }
        let path = h.appendingPathComponent(".juancode/desktop-control/native.sock").path
        var info = stat(); XCTAssertEqual(lstat(path, &info), 0); XCTAssertEqual(info.st_mode & 0o777, 0o600)
        let fd = try connect(path); defer { close(fd) }
        try write("{\"v\":1,\"id\":\"o\",\"op\":\"observe\"}\n", fd)
        XCTAssertEqual(try response(fd).error?.code, .ungranted)
        try write("{\"v\":1,\"id\":\"p\",\"op\":\"press\",\"target\":\"opaque\"}\n", fd)
        XCTAssertEqual(try response(fd).error?.code, .ungranted)
        XCTAssertThrowsError(try ipc.start(home: h))
        ipc.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        var byte: UInt8 = 0; XCTAssertEqual(recv(fd, &byte, 1, 0), 0)
    }

    func testCancellationDisconnectAndExitInvalidatePendingHandler() throws {
        for failure in 0..<5 {
            let f = DesktopFixture(peerPID: getpid())
            let started = expectation(description: "handler started")
            let cancelled = expectation(description: "lifecycle invalidation")
            cancelled.assertForOverFulfill = false
            let finished = expectation(description: "handler exits")
            let ipc = DesktopControlIPC(identity: f.verifier(), handler: { operation in
                started.fulfill()
                await Nap.ms(2_000)
                do { try operation.revalidate(); XCTFail("cancelled operation remained valid") } catch {}
                let detachedValid = await Task.detached {
                    do { try operation.revalidate(); return true } catch { return false }
                }.value
                XCTAssertFalse(detachedValid)
                finished.fulfill()
                return DesktopControlResponse(id: operation.request.id)
            }, invalidate: { _, _ in cancelled.fulfill() })
            let h = try home(); try ipc.start(home: h)
            let fd = try connect(h.appendingPathComponent(".juancode/desktop-control/native.sock").path)
            try write("{\"v\":1,\"id\":\"o\",\"op\":\"observe\"}\n", fd)
            wait(for: [started], timeout: 3)
            switch failure {
            case 0:
                try write("{\"v\":1,\"id\":\"c\",\"op\":\"cancel\",\"cancelId\":\"o\"}\n", fd)
                XCTAssertEqual(try response(fd).error?.code, .cancelled)
                XCTAssertTrue(try response(fd).ok)
            case 1: shutdown(fd, SHUT_RDWR)
            case 2: f.changeSessions { $0[0].status = .exited }
            case 3: f.remove(100)
            default: ipc.revoke()
            }
            wait(for: [cancelled, finished], timeout: 3)
            close(fd); ipc.stop()
        }
    }

    func testMalformedOversizedAndConcurrentRequestCloseConnection() throws {
        for payload in ["{bad}\n", String(repeating: "x", count: DesktopControlProtocol.requestLimit + 1),
                        "{\"v\":1,\"id\":\"o\",\"op\":\"observe\"}\n{\"v\":1,\"id\":\"p\",\"op\":\"press\",\"target\":\"x\"}\n"] {
            let f = DesktopFixture(peerPID: getpid())
            let ipc = DesktopControlIPC(identity: f.verifier(), handler: { operation in
                await Nap.ms(20)
                return DesktopControlResponse(id: operation.request.id)
            })
            let h = try home(); try ipc.start(home: h); defer { ipc.stop() }
            let fd = try connect(h.appendingPathComponent(".juancode/desktop-control/native.sock").path)
            defer { close(fd) }
            try? write(payload, fd)
            var byte: UInt8 = 0
            XCTAssertLessThanOrEqual(recv(fd, &byte, 1, 0), 0)
        }
    }

    func testRemoteTCPDaemonSocketCannotSupplyLocalPeerIdentity() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0); defer { close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0); XCTAssertEqual(listen(listener, 1), 0)
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &size) }
        }, 0)
        let client = socket(AF_INET, SOCK_STREAM, 0); defer { close(client) }
        XCTAssertEqual(withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }, 0)
        let server = accept(listener, nil, nil); defer { close(server) }
        XCTAssertThrowsError(try DesktopPeer.read(socket: client))
        XCTAssertThrowsError(try DesktopPeer.read(socket: server))
    }

    func testExistingSocketPathIsNeverStolen() throws {
        let f = DesktopFixture(peerPID: getpid()); let ipc = DesktopControlIPC(identity: f.verifier())
        let h = try home(); let directory = h.appendingPathComponent(".juancode/desktop-control")
        try DesktopControlIPC.prepareDirectory(directory, home: h)
        let path = directory.appendingPathComponent("native.sock")
        let marker = Data("owned by someone else".utf8)
        try marker.write(to: path)
        XCTAssertThrowsError(try ipc.start(home: h))
        ipc.stop()
        XCTAssertEqual(try Data(contentsOf: path), marker)
    }

    func testRealUnixPeerCredentialsWithBoundedHarmlessHelper() throws {
        let h = try home(); let path = h.appendingPathComponent("peer.sock").path
        let listener = socket(AF_UNIX, SOCK_STREAM, 0); defer { close(listener); unlink(path) }
        var address = try DesktopControlIPC.address(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0); XCTAssertEqual(listen(listener, 1), 0)
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        process.arguments = ["-U", path]
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { try? input.fileHandleForWriting.close(); if process.isRunning { process.terminate() }; process.waitUntilExit() }
        var event = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&event, 1, 3_000), 1)
        guard event.revents & Int16(POLLIN) != 0 else { return XCTFail("helper did not connect") }
        let fd = accept(listener, nil, nil); defer { close(fd) }
        let peer = try DesktopPeer.read(socket: fd)
        XCTAssertEqual(peer.pid, process.processIdentifier); XCTAssertEqual(peer.uid, geteuid())
        let source = DesktopSystemProcesses()
        try source.validatePeer(peer)
        let row = try source.process(peer.pid)
        XCTAssertEqual(row.parent, getpid()); XCTAssertGreaterThan(row.birthSeconds, 0)
        XCTAssertFalse(row.codeHash.isEmpty); XCTAssertFalse(row.isClaude)
        // Missing daemon metadata, wrong expected executable and nonlocal descriptors are rejected.
        let metadata = DaemonIdentity(pid: Int(peer.pid), startedAt: nil, exePath: nil, buildStamp: nil,
                                      version: nil, buildId: nil, dataDir: nil, sessionsPerProject: nil)
        XCTAssertThrowsError(try DesktopControlIdentity(daemonSocket: fd, metadata: metadata,
                                                       expectedExecutable: row.executable, connected: { true }, sessions: { [] }))
        let wrong = DaemonIdentity(pid: Int(peer.pid), startedAt: Date(), exePath: row.executable, buildStamp: nil,
                                   version: nil, buildId: nil, dataDir: nil, sessionsPerProject: nil)
        XCTAssertThrowsError(try DesktopControlIdentity(daemonSocket: fd, metadata: wrong,
                                                       expectedExecutable: "/wrong", connected: { true }, sessions: { [] }))
        XCTAssertThrowsError(try DesktopPeer.read(socket: -1))
        shutdown(fd, SHUT_RDWR)
        try input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        XCTAssertFalse(process.isRunning)
        XCTAssertThrowsError(try source.validatePeer(peer))
    }
}
