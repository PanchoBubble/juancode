import Foundation

// This executable never reads Keychain or starts the app. HTTPS is intercepted with synthetic data.
private final class Stub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (URLRequest) throws -> (Int, [String: Any]) = { _ in (500, [:]) }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, body) = try Self.handler(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: body))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
private final class MemoryAccess: AssistantAccessStorage {
    var pairs: [Pairing] = []
    var grants: [AssistantGrantStore.Binding] = []
    var locked = false
    func pairings() throws -> [Pairing] { if locked { throw AssistantError.unavailable }; return pairs }
    func load() throws -> [AssistantGrantStore.Binding] { if locked { throw AssistantError.unavailable }; return grants }
    func save(_ bindings: [AssistantGrantStore.Binding]) throws { grants = bindings }
}

@main struct AssistantMobileCheck {
    @MainActor static func main() async throws {
        if CommandLine.arguments.count == 4 {
            try await loopback()
            return
        }
        let macA = UUID().uuidString, macB = UUID().uuidString
        let revision = String(repeating: "a", count: 64)
        let nextRevision = String(repeating: "b", count: 64)
        func link(_ mac: String, revision: String = String(repeating: "a", count: 64)) -> URL {
            URL(string: "juancode://assistant/receipt?macId=\(mac)&receiptId=receipt&revision=\(revision)")!
        }
        assert(AssistantReceiptLink(url: link(macA))?.macId == macA)
        for bad in ["&url=https://evil.test", "&token=secret", "&macId=\(macB)", "#fragment"] {
            assert(AssistantReceiptLink(url: URL(string: link(macA).absoluteString + bad)!) == nil)
        }
        assert(AssistantReceiptLink(url: URL(string: "juancode://assistant/receipt?macId=\(macA)&receiptId=..&revision=\(revision)")!) == nil)
        assert(!AssistantReceiptLink.identifier("receipt\n") && !AssistantReceiptLink.revision(revision + "\n"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let storage = MemoryAccess()
        let pairA = Pairing(url: URL(string: "juancode://pair?server=https://mac-a.test&oracle=https://mac-a.test:8443&token=synthetic-pair-a")!)!
        let pairB = Pairing(url: URL(string: "juancode://pair?server=https://mac-b.test&oracle=https://mac-b.test:8443&token=synthetic-pair-b")!)!
        storage.pairs = [pairA, pairB]
        func grant(_ mac: String, _ pair: Pairing) -> AssistantGrant {
            AssistantGrant(version: 1, macId: mac, deviceId: "synthetic-phone", token: "jca1.synthetic-phone." + String(repeating: "c", count: 64), origin: pair.oracle!)
        }
        func encoded(_ g: AssistantGrant) throws -> String { String(data: try JSONEncoder().encode(g), encoding: .utf8)! }
        let access = AssistantAccess(storage: storage, session: session)
        do { try access.install(encoded(grant(macA, pairB)), pairing: pairA); assertionFailure("Wrong paired origin accepted") } catch {}
        try access.install(encoded(grant(macA, pairA)), pairing: pairA)
        try access.install(encoded(grant(macB, pairB)), pairing: pairB)
        assert(storage.grants.count == 2 && access.selectedMac == macB)
        var offline = false, revoked = false, stale = false, lostAck = false
        var failInbox = false
        var malformedAction = false
        var effectCount = 0
        var keys: [String] = []
        var requestedHosts: [String] = []
        Stub.handler = { req in
            if offline { throw URLError(.notConnectedToInternet) }
            let url = req.url!, host = url.host!
            requestedHosts.append(host)
            let mac = host == "mac-a.test" ? macA : macB
            assert(url.path.hasPrefix("/api/mobile-assistant/v1/macs/\(mac)/"))
            assert(req.value(forHTTPHeaderField: "Authorization") == "Bearer \(grant(mac, host == "mac-a.test" ? pairA : pairB).token)")
            var result: [String: Any] = ["version": 1, "macId": mac]
            if revoked && mac == macA { return (401, [:]) }
            func item() -> [String: Any] {
                ["id": "item", "kind": "dispatch", "state": effectCount == 0 ? "proposed" : "completed", "revision": effectCount == 0 ? revision : nextRevision,
                 "actions": effectCount == 0 ? ["open", "review", "snooze", "done", "dismiss"] : ["open", "review"]]
            }
            if url.path.hasSuffix("/actions") {
                var data = req.httpBody ?? Data()
                if let stream = req.httpBodyStream {
                    stream.open(); defer { stream.close() }
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(contentsOf: buffer.prefix(n)) }
                }
                let body = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                let key = body["key"] as! String
                assert(body["revision"] as? String == revision && body["action"] as? String == "done")
                if !keys.contains(key) { effectCount += 1 }
                keys.append(key)
                if lostAck { lostAck = false; throw URLError(.networkConnectionLost) }
                result["key"] = key; result["requestState"] = "done"; result["item"] = item()
                if malformedAction { result["macId"] = UUID().uuidString }
            } else if url.path.hasSuffix("/today") {
                result["brief"] = ["itemIds": ["item"]]; result["items"] = [item()]
                result["coverage"] = [["sourceKind": "chat", "status": "partial"]]
            } else if url.path.hasSuffix("/inbox") {
                if failInbox { throw URLError(.networkConnectionLost) }
                result["items"] = [item()]; result["receipts"] = []
            } else if url.path.hasSuffix("/approvals") {
                result["approvals"] = [["id": "approval", "tool": "Bash", "summary": "Bash command: git push"]]
            }
            else {
                assert(url.path.hasSuffix("/receipts/receipt"))
                assert(URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems == [URLQueryItem(name: "revision", value: revision)])
                if stale { return (409, [:]) }
                result["receipt"] = ["id": "receipt", "revision": revision, "itemId": "item"]
                result["item"] = item()
            }
            return (200, result)
        }
        // Cold start: no cached model/snapshot; originating Mac selection does not touch a terminal core.
        let cold = AssistantAccess(storage: storage, session: session)
        await cold.open(link(macA))
        assert(cold.selectedMac == macA && cold.itemId == "item" && cold.pendingLink == nil)
        assert(cold.model.snapshot!.items[0].revision == revision && cold.model.snapshot!.plan == nil)
        assert(cold.model.snapshot!.items[0].whyNow.isEmpty && cold.model.snapshot!.items[0].proposal == nil)
        assert(Set(requestedHosts) == ["mac-a.test"])
        let modelA = cold.model
        await cold.open(link(macB))
        assert(cold.selectedMac == macB && cold.model !== modelA)
        // Lock/offline holds exact link in memory until unlock/reconnect, with no URL-provided host.
        storage.locked = true; offline = true
        await cold.open(link(macA))
        assert(cold.pendingLink?.macId == macA && cold.itemId == nil)
        storage.locked = false; offline = false
        await cold.resumeLink()
        assert(cold.model === modelA && cold.itemId == "item" && cold.pendingLink == nil)
        failInbox = true
        await cold.open(link(macA))
        assert(cold.pendingLink?.macId == macA && cold.itemId == nil)
        failInbox = false
        await cold.resumeLink()
        assert(cold.pendingLink == nil && cold.itemId == "item")
        stale = true
        await cold.open(link(macA))
        assert(cold.itemId == nil && cold.pendingLink == nil && cold.error != nil)
        stale = false
        await cold.model.refresh()
        let item = cold.model.snapshot!.items[0]
        offline = true
        await cold.model.refresh()
        await cold.model.act(.done, on: item)
        assert(keys.isEmpty && cold.model.snapshot!.availability == .offline)
        offline = false
        await cold.model.refresh()
        lostAck = true
        await cold.model.act(.done, on: item)
        assert(cold.model.pendingRequest != nil && effectCount == 1)
        await cold.model.refresh()
        await cold.model.retryPending()
        assert(keys.count == 2 && keys[0] == keys[1] && effectCount == 1 && cold.model.pendingRequest == nil)
        // An unexpected mutation envelope is uncertain, even if the server already applied it.
        effectCount = 0
        await cold.model.refresh()
        malformedAction = true
        await cold.model.act(.done, on: cold.model.snapshot!.items[0])
        let uncertainKey = cold.model.pendingRequest!.idempotencyKey
        malformedAction = false
        await cold.model.refresh()
        await cold.model.retryPending()
        assert(cold.model.pendingRequest == nil && effectCount == 1 && keys.suffix(2).allSatisfy { $0 == uncertainKey.uuidString })
        revoked = true
        await cold.model.refresh()
        assert(modelA.snapshot == nil && storage.grants.count == 1 && storage.grants[0].grant.macId == macB)
        // Removing a pairing clears only its grant/models and invalidates retained models.
        cold.select(macB)
        let modelB = cold.model
        await modelB.refresh()
        storage.pairs = [pairA]
        cold.synchronize()
        assert(storage.grants.isEmpty && modelB.snapshot == nil && cold.pendingLink == nil)
        print("Mobile synthetic checks passed: strict links, origin/import, cold/warm multi-Mac, lock/reconnect/stale, offline, exact-key reconciliation, revocation/unpair")
    }

    @MainActor private static func loopback() async throws {
        let base = URL(string: CommandLine.arguments[1])!
        let mac = CommandLine.arguments[2], token = CommandLine.arguments[3]
        let grant = AssistantGrant(version: 1, macId: mac, deviceId: "synthetic-phone", token: token, origin: base)
        let client = MobileAssistantClient(grant: grant, macName: "Synthetic loopback Mac", syntheticLoopback: true, authorized: { true }, revoked: {})
        let model = AssistantModel(service: client)
        await model.refresh()
        assert(model.snapshot?.availability == .available && model.snapshot?.items.count == 1)
        let item = model.snapshot!.items[0]
        assert(item.revision.count == 64 && item.whyNow.isEmpty && item.sharedEvidence.isEmpty && item.proposal == nil)
        await model.act(.done, on: item)
        assert(model.pendingRequest == nil && model.snapshot!.items[0].state == .done)
        let action = AssistantActionRequest(macId: mac, itemId: item.id, revision: item.revision, action: .done, idempotencyKey: UUID())
        do { _ = try await client.apply(action); assertionFailure("Old revision accepted") } catch {}
        let redirect = MobileAssistantClient(grant: AssistantGrant(version: 1, macId: mac, deviceId: "synthetic-phone",
            token: "synthetic-redirect", origin: base), macName: "Redirect fixture", syntheticLoopback: true, authorized: { true }, revoked: {})
        do { _ = try await redirect.load(); assertionFailure("Redirect accepted") } catch {}
        print("Mobile Swift → synthetic production Express/SQLite API passed: minimized reads, opaque revision, action, conflict")
    }
}
