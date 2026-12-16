import Foundation
import os
import Testing
import JuancodeCore
import JuancodeWire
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
    @Test func largeQueueReusesSnapshotAndInvalidatesEveryJoinInput() async throws {
        var sessions = (0..<400).map { n in
            SessionMeta(id: "s\(n)", provider: .codex, cwd: "/p", title: "Session", status: .running,
                exitCode: nil, createdAt: 1, updatedAt: 2, cliSessionId: "cli-\(n)",
                skipPermissions: false, worktreePath: nil, usage: nil)
        }
        let chains = (0..<40).map { n in
            Chain(slug: "c\(n)", members: [.init(kind: .session, ref: "s\(n)")])
        }
        var book = ChainBook(chains)
        let receipts = (0..<200).map { n in
            ["dispatchId": "d\(n)", "request": ["project": "/p", "ticket": "t\(n)",
                "fromSessionId": "cli-\(n % 40)", "outcome": "queued", "at": n]] as [String: Any]
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SidebarDispatchHTTPStub.self]
        let queue = SidebarDispatchQueue()
        queue.client = SidebarDispatchClient(base: URL(string: "http://queue.test")!, session: URLSession(configuration: config))
        let data = try JSONSerialization.data(withJSONObject: receipts)
        SidebarDispatchHTTPStub.response.withLock { $0 = (200, data) }
        await queue.refresh()
        let start = ContinuousClock.now
        var before: [WorkspaceQueuedTicket] = []
        for _ in 0..<40 {
            before = WorkspaceDispatchQueue.rows(queue.statuses, book: book, sessions: sessions)
        }
        let baseline = start.duration(to: .now)
        let cachedStart = ContinuousClock.now
        var after: [WorkspaceQueuedTicket] = []
        for _ in 0..<40 { after = queue.rows(book: book, sessions: sessions) }
        print("Queue fixture: 40 groups, 200 receipts, 400 sessions: repeated joins \(baseline), cached \(cachedStart.duration(to: .now))")
        #expect(after == before)
        #expect(after.count == 200)
        sessions[100].dispatchId = "d0"
        #expect(queue.rows(book: book, sessions: sessions).first { $0.id == "d0" }?.state == .assigned("s100"))
        book = ChainBook(Array(chains.dropFirst()))
        #expect(!queue.rows(book: book, sessions: sessions).contains { $0.chain == "c0" })
        SidebarDispatchHTTPStub.response.withLock { $0 = (200, Data("[]".utf8)) }
        await queue.refresh()
        #expect(queue.rows(book: book, sessions: sessions).isEmpty)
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
