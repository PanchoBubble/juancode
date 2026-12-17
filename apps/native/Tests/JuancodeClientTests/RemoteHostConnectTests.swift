import Hummingbird
import HummingbirdTesting
import HummingbirdWebSocket
import JuancodeCore
import XCTest

@testable import JuancodeClient
@testable import JuancodeServer

/// Connecting to a paired Mac's relay (juancode-5gf0): the token goes out on the
/// upgrade, the relay's real auth middleware accepts it, and nothing that reads this
/// Mac's disk is offered for that host.
final class RemoteHostConnectTests: XCTestCase {
    func testThePairingTokenIsPresentedOnConnect() async throws {
        try await withRelay(token: "s3cret") { port, mirror in
            let core = try RustCoreClient.connect(baseURL: "http://localhost:\(port)", mirrorPath: mirror,
                                                  timeout: 5, token: "s3cret", remoteHost: "mac-b")
            defer { core.shutdown() }
            XCTAssertTrue(core.isConnected)
        }
    }

    func testAMissingOrWrongTokenIsRefusedAndNotEchoedInTheError() async throws {
        for token in [nil, "wrong"] as [String?] {
            try await withRelay(token: "s3cret") { port, mirror in
                XCTAssertThrowsError(try RustCoreClient.connect(
                    baseURL: "http://localhost:\(port)", mirrorPath: mirror, timeout: 2,
                    token: token, remoteHost: "mac-b")) { error in
                    XCTAssertFalse(error.localizedDescription.contains("wrong"),
                                   "the token must not reach error text or logs")
                }
            }
        }
    }

    func testARemoteHostOffersNothingThatReadsThisMacsDisk() async throws {
        try await withRelay(token: "s3cret") { port, mirror in
            let core = try RustCoreClient.connect(baseURL: "http://localhost:\(port)", mirrorPath: mirror,
                                                  timeout: 5, token: "s3cret", remoteHost: "mac-b")
            defer { core.shutdown() }
            XCTAssertTrue(core.supports(.queue), "what runs in the remote daemon stays")
            for cap in CoreCapability.readsHostDisk {
                XCTAssertFalse(core.supports(cap))
                XCTAssertEqual(core.unavailableReason(cap), CoreCapability.remoteHostReason("mac-b"))
            }
            XCTAssertNil(core.github, "REST reads would go out without the token")
        }
    }

    /// juancode-5gf0.6: a create naming a path that is not the remote's own never goes
    /// out on the wire, and the remote's home is not confused with this Mac's paths.
    func testARemoteSpawnCarriesNoLocalPath() async throws {
        let frames = FrameLog()
        try await withRelay(token: "s3cret", frames: frames) { port, mirror in
            let core = try RustCoreClient.connect(baseURL: "http://localhost:\(port)", mirrorPath: mirror,
                                                  timeout: 5, token: "s3cret", remoteHost: "mac-b")
            defer { core.shutdown() }
            let local = NSHomeDirectory() + "/work/only-here"
            XCTAssertThrowsError(try core.create(
                provider: .claude, cwd: local, cols: 80, rows: 24, opts: SpawnOptions(),
                worktree: nil, dispatchId: nil, initialInput: nil, onSeedFailure: nil)) { error in
                XCTAssertTrue(error is RemoteSpawnRefused, "\(error)")
            }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertFalse(frames.types.contains("create"), "a local path reached the remote daemon")
        }
        let refusal = { (cwd: String, checkout: String?) in
            RemoteHostInfo.remoteSpawnRefusal(host: "mac-b", cwd: cwd, checkoutPath: checkout,
                                              roots: ["/Users/b/proj"], home: "/Users/b")
        }
        XCTAssertNil(refusal("/Users/b/proj", nil))
        XCTAssertNil(refusal("/Users/b/proj/sub", "/Users/b/proj/.worktrees/x"))
        XCTAssertNil(refusal("/Users/b", nil))
        XCTAssertNotNil(refusal("/Users/b/projector", nil), "a sibling sharing a prefix is not inside")
        XCTAssertNotNil(refusal("/Users/b/proj", "/Users/a/checkout"), "an existing checkout is a path too")
    }

    func testTheProviderListComesFromTheRemote() async throws {
        let answer: [String: Any] = ["type": "hostInfo", "home": "/Users/b", "providers": ["codex", "kimi", "bogus"]]
        try await withRelay(token: "s3cret", capabilities: ["queue", "hostInfo"], hostInfo: answer) { port, mirror in
            let core = try RustCoreClient.connect(baseURL: "http://localhost:\(port)", mirrorPath: mirror,
                                                  timeout: 5, token: "s3cret", remoteHost: "mac-b")
            defer { core.shutdown() }
            let info = await core.hostInfo(timeout: 5)
            XCTAssertEqual(info, RemoteHostInfo(home: "/Users/b", providers: [.codex, .kimi]))
            XCTAssertEqual(RemoteHostInfo.offered(info), [.codex, .kimi])
        }
    }

    func testAnOlderRemoteWithoutHostInfoDegrades() async throws {
        let frames = FrameLog()
        try await withRelay(token: "s3cret", frames: frames) { port, mirror in
            let core = try RustCoreClient.connect(baseURL: "http://localhost:\(port)", mirrorPath: mirror,
                                                  timeout: 5, token: "s3cret", remoteHost: "mac-b")
            defer { core.shutdown() }
            let info = await core.hostInfo(timeout: 5)
            XCTAssertNil(info)
            XCTAssertEqual(RemoteHostInfo.offered(info), ProviderId.pickable, "every provider is offered")
            XCTAssertFalse(frames.types.contains("hostInfo"), "an older daemon is not sent a frame it does not know")
        }
    }

    /// A stand-in relay: the daemon's handshake behind the relay's own auth, bound as if
    /// off loopback so every request counts as remote. `hostInfo` answers that frame.
    private func withRelay(token: String,
                           capabilities: [String] = ["queue", "changes", "github", "editor"],
                           hostInfo: [String: Any]? = nil, frames: FrameLog = FrameLog(),
                           _ body: @escaping @Sendable (Int, String) async throws -> Void) async throws {
        let hostInfoData = try hostInfo.map { try JSONSerialization.data(withJSONObject: $0) }
        let mirror = NSTemporaryDirectory() + "juancode-remote-\(UUID().uuidString).db"
        defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: mirror + s) } }
        let router = Router(context: BasicWebSocketRequestContext.self)
        router.add(middleware: RemoteAuth.Middleware(token: token, bindHost: "0.0.0.0"))
        router.ws("/ws") { inbound, outbound, _ in
            let info: [String: Any] = ["type": "serverInfo", "protocolVersion": WireProtocol.version,
                                       "clientId": "c", "capabilities": capabilities]
            let data = try JSONSerialization.data(withJSONObject: info)
            try await outbound.writeTextMessage(String(decoding: data, as: UTF8.self))
            for try await message in inbound.messages(maxSize: 1 << 20) {
                guard case let .text(text) = message,
                      let frame = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                      let type = frame["type"] as? String else { continue }
                frames.append(type)
                if type == "hostInfo", let hostInfoData,
                   var reply = try JSONSerialization.jsonObject(with: hostInfoData) as? [String: Any] {
                    reply["requestId"] = frame["requestId"]
                    let out = try JSONSerialization.data(withJSONObject: reply)
                    try await outbound.writeTextMessage(String(decoding: out, as: UTF8.self))
                }
            }
        }
        let app = Application(router: Router(), server: .http1WebSocketUpgrade(webSocketRouter: router),
                              configuration: .init(address: .hostname("127.0.0.1", port: 0)))
        try await app.test(.live) { client in
            let port = try XCTUnwrap(client.port)
            try await Task.detached { try await body(port, mirror) }.value
        }
    }
}

/// The frame types a stand-in relay received.
private final class FrameLog: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []
    func append(_ type: String) { lock.withLock { seen.append(type) } }
    var types: [String] { lock.withLock { seen } }
}
