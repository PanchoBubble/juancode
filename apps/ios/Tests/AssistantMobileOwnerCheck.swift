// Standalone synthetic transport check; compile with AssistantClient.swift. No real owner-token reads.
import Foundation

private final class OwnerStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var paths: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            assert(request.url!.host == "127.0.0.1" && request.url!.port == 4281)
            assert(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-owner")
            assert(request.value(forHTTPHeaderField: "X-Juancode-Assistant") == "1")
            assert(request.value(forHTTPHeaderField: "Origin") == nil)
            let path = request.url!.path
            Self.paths.append(path)
            var result: [String: Any] = ["version": 1, "macId": "11111111-1111-1111-1111-111111111111"]
            if request.httpMethod == "POST" {
                var data = request.httpBody ?? Data()
                if let stream = request.httpBodyStream {
                    stream.open(); defer { stream.close() }
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(contentsOf: buffer.prefix(n)) }
                }
                let body = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                assert(body["deviceId"] as? String == "synthetic-phone")
                if path.hasSuffix("grant") {
                    assert(body["consent"] as? String == "mobile-assistant-v1" && body.count == 2)
                    result["deviceId"] = "synthetic-phone"; result["token"] = "jca1.synthetic-phone." + String(repeating: "a", count: 64)
                } else { assert(body.count == 1); result["revoked"] = true }
            } else { result["devices"] = [["deviceId": "synthetic-phone", "revoked": false]] }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: result))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@main struct AssistantMobileOwnerCheck {
    @MainActor static func main() async throws {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [OwnerStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = NativeAssistantClient(session: session, token: { "synthetic-owner" })
        let devices = try await client.mobileDevices()
        assert(devices.devices.count == 1)
        let grant = try await client.grantMobileDevice("synthetic-phone")
        assert(grant.token.hasPrefix("jca1.synthetic-phone."))
        try await client.revokeMobileDevice("synthetic-phone")
        assert(OwnerStub.paths == ["/api/assistant/mobile-devices", "/api/assistant/mobile-devices/grant", "/api/assistant/mobile-devices/revoke"])
        let remote = NativeAssistantClient(baseURL: URL(string: "https://untrusted.test")!, session: session, token: { assertionFailure("Remote origin must fail before token access"); return "" })
        do { _ = try await remote.mobileDevices(); assertionFailure("Remote owner request accepted") } catch {}
        print("Native synthetic owner transport passed: direct-local origin, owner header, explicit consent, grant/revoke/list only")
    }
}
