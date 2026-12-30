import Foundation
import Network
import UIKit
import JuancodeWire

// RemoteCore's reconnect and resume-on-open against an in-process core. Run from apps/ios, as
// Mac Catalyst so UIKit links without a simulator (takes about half a minute):
//   F=(-target arm64-apple-ios17.0-macabi -sdk $(xcrun --show-sdk-path))
//   F+=(-Fsystem $(xcrun --show-sdk-path)/System/iOSSupport/System/Library/Frameworks)
//   swiftc $F -emit-library -static -emit-module -module-name JuancodeWire \
//     -emit-module-path /tmp/JuancodeWire.swiftmodule -o /tmp/libJuancodeWire.a ../native/Sources/JuancodeWire/*.swift
//   swiftc $F -I /tmp -L /tmp -lJuancodeWire Juancode/Connection/{RemoteCore,Pairing}.swift \
//     Juancode/Models/TrackedPrs.swift Tests/ReconnectCheck.swift -o /tmp/juancode-reconnect-check
//   /tmp/juancode-reconnect-check

/// Every mutable field is touched on the main queue only.
final class FakeCore: @unchecked Sendable {
    let listener: NWListener
    /// TCP accepts (the REST list read included) and completed WebSocket handshakes.
    var accepted = 0
    var sockets = 0
    var live: [ObjectIdentifier: NWConnection] = [:]
    var reactivates = 0
    var refuse = false

    init() throws {
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: params, on: .any)
        listener.newConnectionHandler = { [unowned self] c in MainActor.assumeIsolated { accept(c) } }
        listener.start(queue: .main)
    }

    func accept(_ c: NWConnection) {
        accepted += 1
        if refuse { c.cancel(); return }
        c.stateUpdateHandler = { [unowned self] state in
            switch state {
            case .ready:
                sockets += 1
                live[ObjectIdentifier(c)] = c
                send(c, ["type": "serverInfo", "protocolVersion": WireProtocol.version, "capabilities": [String]()])
                receive(c)
            case .failed, .cancelled: live[ObjectIdentifier(c)] = nil
            default: break
            }
        }
        c.start(queue: .main)
    }

    func receive(_ c: NWConnection) {
        c.receiveMessage { [unowned self] data, _, _, error in
            guard error == nil, let data,
                  let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                c.cancel()
                return
            }
            if body["type"] as? String == "attach", let id = body["sessionId"] as? String {
                send(c, ["type": "attached", "sessionId": id, "scrollback": "", "session": [
                    "id": id, "provider": "claude", "cwd": "/x", "title": "t", "status": "exited",
                    "createdAt": 1, "updatedAt": 1, "skipPermissions": false,
                ] as [String: Any]])
            }
            if body["type"] as? String == "reactivate" { reactivates += 1 }
            receive(c)
        }
    }

    func send(_ c: NWConnection, _ body: [String: Any]) {
        let context = NWConnection.ContentContext(identifier: "t", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        c.send(content: try! JSONSerialization.data(withJSONObject: body), contentContext: context, completion: .idempotent)
    }

    func drop() { live.values.forEach { $0.cancel() } }
}

@main
struct ReconnectCheck {
    @MainActor static func wait(_ seconds: Double) async {
        await withCheckedContinuation { done in
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.resume() }
        }
    }
    @MainActor static func check(_ ok: Bool, _ what: String) {
        guard ok else { print("FAIL: \(what)"); exit(1) }
        print("ok: \(what)")
    }
    @MainActor static func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: nil) }

    @MainActor static func main() async throws {
        let server = try FakeCore()
        await wait(0.5)
        let url = URL(string: "juancode://pair?server=http://127.0.0.1:\(server.listener.port!.rawValue)&token=t")!
        let core = RemoteCore(pairing: Pairing(url: url)!)

        core.start()
        core.open("s", cols: 40, rows: 20) // before the link is up
        await wait(1)
        check(core.connected && server.live.count == 1, "connects")
        check(server.reactivates == 1, "opening an exited session resumes it, once")

        server.drop()
        await wait(6) // past the wire's own 3 s retry
        check(core.connected && server.live.count == 1 && server.sockets == 2, "reconnects by itself, one connection")
        check(server.reactivates == 1, "a reconnect's re-attach does not resume again")

        server.refuse = true
        server.drop()
        var before = server.accepted
        await wait(8)
        // Not TCP accepts: URLSession makes several per attempt. The drop, then tries at +2 and +6 s.
        check(server.accepted > before && core.failedAttempts == 3, "backs off while the Mac is away (\(core.failedAttempts) failures in 8 s)")

        post(UIApplication.didEnterBackgroundNotification)
        before = server.accepted
        await wait(9)
        check(server.accepted == before, "no retries in the background")

        server.refuse = false
        post(UIApplication.willEnterForegroundNotification)
        await wait(1)
        check(core.connected && server.live.count == 1, "reconnects at once on return")

        core.stop()
        before = server.accepted
        post(UIApplication.willEnterForegroundNotification)
        await wait(4)
        check(server.accepted == before && server.live.isEmpty && !core.connected, "stays down after the owner disconnects")
        print("Reconnect checks passed")
        exit(0)
    }
}
