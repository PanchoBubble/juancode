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

    /// A stand-in relay: the daemon's handshake behind the relay's own auth, bound as if
    /// off loopback so every request counts as remote.
    private func withRelay(token: String,
                           _ body: @escaping @Sendable (Int, String) async throws -> Void) async throws {
        let mirror = NSTemporaryDirectory() + "juancode-remote-\(UUID().uuidString).db"
        defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: mirror + s) } }
        let router = Router(context: BasicWebSocketRequestContext.self)
        router.add(middleware: RemoteAuth.Middleware(token: token, bindHost: "0.0.0.0"))
        router.ws("/ws") { inbound, outbound, _ in
            let info: [String: Any] = ["type": "serverInfo", "protocolVersion": WireProtocol.version,
                                       "clientId": "c", "capabilities": ["queue", "changes", "github", "editor"]]
            let data = try JSONSerialization.data(withJSONObject: info)
            try await outbound.writeTextMessage(String(decoding: data, as: UTF8.self))
            for try await _ in inbound.messages(maxSize: 1 << 20) {}
        }
        let app = Application(router: Router(), server: .http1WebSocketUpgrade(webSocketRouter: router),
                              configuration: .init(address: .hostname("127.0.0.1", port: 0)))
        try await app.test(.live) { client in
            let port = try XCTUnwrap(client.port)
            try await Task.detached { try await body(port, mirror) }.value
        }
    }
}
