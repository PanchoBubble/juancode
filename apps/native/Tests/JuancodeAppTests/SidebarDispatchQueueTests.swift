import Foundation
import os
import Testing
@testable import JuancodeApp

@MainActor @Suite(.serialized) struct SidebarDispatchQueueTests {
    @Test func readOnlySnapshotReplacementAndDisconnectWithdrawStaleCounts() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SidebarDispatchHTTPStub.self]
        let queue = SidebarDispatchQueue()
        queue.client = SidebarDispatchClient(base: URL(string: "http://queue.test")!, session: URLSession(configuration: config))
        SidebarDispatchHTTPStub.response.withLock { $0 = (200, Data(#"[{"dispatchId":"d","request":{"project":"/p","ticket":"p-1","fromSessionId":"lead","outcome":"queued","sessionId":null,"at":1},"result":null,"session":null}]"#.utf8)) }
        await queue.refresh()
        #expect(queue.statuses.count == 1)
        #expect(!queue.unavailable)
        SidebarDispatchHTTPStub.response.withLock { $0 = (503, Data()) }
        await queue.refresh()
        #expect(queue.statuses.isEmpty)
        #expect(queue.unavailable)
        SidebarDispatchHTTPStub.response.withLock { $0 = (200, Data("[]".utf8)) }
        await queue.refresh()
        #expect(queue.statuses.isEmpty)
        #expect(!queue.unavailable)
        SidebarDispatchHTTPStub.response.withLock { $0 = (200, Data("malformed".utf8)) }
        await queue.refresh()
        #expect(queue.unavailable)
        // Older sidecars ignore unknown query parameters and return a capped list.
        // Do not advertise that response as an exhaustive pending count.
        SidebarDispatchHTTPStub.exhaustive.withLock { $0 = false }
        defer { SidebarDispatchHTTPStub.exhaustive.withLock { $0 = true } }
        SidebarDispatchHTTPStub.response.withLock { $0 = (200, Data("[]".utf8)) }
        await queue.refresh()
        #expect(queue.unavailable)
    }
}

private final class SidebarDispatchHTTPStub: URLProtocol, @unchecked Sendable {
    static let response = OSAllocatedUnfairLock(initialState: (200, Data()))
    static let exhaustive = OSAllocatedUnfairLock(initialState: true)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path == "/api/dispatches")
        #expect(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "scope", value: "workspace")])
        let (status, data) = Self.response.withLock { $0 }
        var headers = ["Content-Type": "application/json"]
        if Self.exhaustive.withLock({ $0 }) { headers["X-Juancode-Dispatch-Scope"] = "workspace" }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
