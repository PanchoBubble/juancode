import Foundation
import Testing
@testable import JuancodeApp

@Suite(.serialized) @MainActor struct AssistantTransportTests {
    private func client(_ log: AssistantRequestLog, defaults: UserDefaults) -> NativeAssistantClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AssistantHTTPStub.self]
        AssistantHTTPStub.log = log
        return NativeAssistantClient(session: URLSession(configuration: config), defaults: defaults, token: { "synthetic-owner-token" })
    }

    private func decodeBody(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func retriesUseSameDurableMutationKeyAndStrictOwnerHeaders() async throws {
        let suite = "AssistantTransportTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var snapshot = FixtureAssistantClient.seed
        snapshot.mode = "connected"
        snapshot.requestState = "done"
        let log = AssistantRequestLog(data: try JSONEncoder().encode(snapshot))
        log.failNext()
        let first = client(log, defaults: defaults)
        await #expect(throws: (any Error).self) { _ = try await first.perform(.message(conversationId: "synthetic-conversation", text: "Synthetic preference")) }
        // A newly constructed client uses persisted retry identity after lost response/restart.
        let second = client(log, defaults: defaults)
        _ = try await second.perform(.message(conversationId: "synthetic-conversation", text: "Synthetic preference"))
        let requests = log.requests()
        #expect(requests.count == 2)
        let bodies = try requests.map(decodeBody)
        #expect(bodies[0]["key"] as? String == bodies[1]["key"] as? String)
        #expect(bodies[1]["type"] as? String == "message")
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-owner-token" && $0.value(forHTTPHeaderField: "X-Juancode-Assistant") == "1" && $0.url?.path == "/api/assistant/mutate" })
        _ = try await second.perform(.message(conversationId: "synthetic-conversation", text: "Synthetic preference"))
        let last = try #require(log.requests().last)
        let next = try decodeBody(last)
        #expect(next["key"] as? String != bodies[1]["key"] as? String)
    }

    @Test func pollSendsItsETagAndAnUnchangedSnapshotIsNotRedecoded() async throws {
        let suite = "AssistantTransportTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = AssistantRequestLog(data: try JSONEncoder().encode(FixtureAssistantClient.seed))
        let transport = client(log, defaults: defaults)
        let first = try #require(try await transport.load(ifNoneMatch: nil))
        #expect(first.tag == AssistantRequestLog.etag)
        #expect(first.snapshot.assistantId == FixtureAssistantClient.seed.assistantId)
        #expect(try await transport.load(ifNoneMatch: first.tag) == nil)
        let requests = log.requests()
        #expect(requests.map { $0.value(forHTTPHeaderField: "If-None-Match") } == [nil, AssistantRequestLog.etag])
        #expect(requests.allSatisfy { $0.url?.path == "/api/assistant/snapshot" && $0.httpMethod == "GET" })
    }

    @Test func memoriesHaveTheirOwnRouteAndAnOlderSidecarFallsBackToTheSnapshot() async throws {
        let suite = "AssistantTransportTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let seed = FixtureAssistantClient.seed
        let listed = AssistantMemories(memories: seed.memories ?? [], sources: seed.sources)
        let current = AssistantRequestLog(data: try JSONEncoder().encode(listed))
        #expect(try await client(current, defaults: defaults).memories() == listed)
        #expect(current.requests().map { $0.url?.path } == ["/api/assistant/memories"])

        // An older sidecar 404s the route; its snapshot still carries the memories.
        let older = AssistantRequestLog(data: try JSONEncoder().encode(seed))
        older.missing = "/api/assistant/memories"
        #expect(try await client(older, defaults: defaults).memories() == listed)

        // A snapshot without the key still decodes.
        var body = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(seed)) as? [String: Any])
        body["memories"] = nil
        let bare = AssistantRequestLog(data: try JSONSerialization.data(withJSONObject: body))
        #expect(try await client(bare, defaults: defaults).load().memories == nil)
    }

    @Test func mapsLifecycleConsentAndFileSelectionWithoutExecution() async throws {
        let suite = "AssistantTransportTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = AssistantRequestLog(data: try JSONEncoder().encode(FixtureAssistantClient.seed))
        let transport = client(log, defaults: defaults)
        for action in [AssistantAction.snooze(itemId: "synthetic-item", until: "2026-12-03T12:00:00Z"),
                       .correct(memoryId: "synthetic-memory", value: "Owner exact edit"),
                       .source(kind: "chat", accountId: "owner", enabled: true, purge: false),
                       .schedule(timezone: "Europe/London", enabled: true, hour: 8, minute: 15),
                       .importCall(path: "/synthetic/selected.md", documentId: "synthetic-selected", format: "notes"),
                       .reviewDispatch(itemId: "synthetic-proposal"),
                       .notification(id: "synthetic-receipt", action: "snooze", until: "2026-12-03T12:00:00Z")] {
            _ = try await transport.perform(action)
        }
        let bodies = try log.requests().map(decodeBody)
        #expect(bodies[0]["until"] as? String == "2026-12-03T12:00:00Z")
        #expect(bodies[1]["value"] as? String == "Owner exact edit")
        #expect(bodies[2]["disclosure"] as? String == "analysis-v1")
        #expect((bodies[3]["schedule"] as? [String: Any])?["expression"] as? String == "15 8 * * *")
        #expect(bodies[4]["selectedPath"] as? String == "/synthetic/selected.md")
        #expect(bodies[5]["type"] as? String == "item")
        #expect(bodies[5]["action"] as? String == "review")
        #expect(bodies[6]["type"] as? String == "notification")
        #expect(bodies[6]["notificationId"] as? String == "synthetic-receipt")
        #expect(bodies[6]["until"] as? String == "2026-12-03T12:00:00Z")
        #expect(bodies.allSatisfy { $0["send"] == nil && $0["dispatch"] == nil })
    }

    @Test func projectReadsUseTypedGETRoutesWithExactEncodedSelection() async throws {
        let suite = "AssistantTransportTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let project = AssistantProject(name: "Synthetic encoded", path: "/synthetic/A & B?#", sessions: 1)
        let metadata = try JSONEncoder().encode([project])
        let metadataLog = AssistantRequestLog(data: Data("{\"version\":1,\"projects\":".utf8) + metadata + Data("}".utf8))
        let projects = try await client(metadataLog, defaults: defaults).projects()
        #expect(projects.projects == [project])
        let boardLog = AssistantRequestLog(data: try AssistantProjectBriefTests.data(project: project))
        let board = try await client(boardLog, defaults: defaults).projectBrief(project.path)
        try board.validate(project: project.path)
        let detailLog = AssistantRequestLog(data: try AssistantProjectBriefTests.data(project: project, ticket: "fixture-same"))
        let detail = try await client(detailLog, defaults: defaults).projectTicket(project.path, id: "fixture-same")
        try detail.validate(project: project.path, ticket: "fixture-same")
        let requests = metadataLog.requests() + boardLog.requests() + detailLog.requests()
        #expect(requests.map { $0.url!.path } == ["/api/assistant/projects", "/api/assistant/brief", "/api/assistant/ticket"])
        #expect(requests.allSatisfy { $0.httpMethod == "GET" && $0.httpBody == nil && $0.cachePolicy == .reloadIgnoringLocalCacheData &&
            $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-owner-token" && $0.value(forHTTPHeaderField: "X-Juancode-Assistant") == "1" })
        #expect(requests[0].url?.query == nil)
        #expect(requests.allSatisfy { $0.url?.port == NativeAssistantClient.ownerLocalURL.port })
        let query = URLComponents(url: requests[2].url!, resolvingAgainstBaseURL: false)!.queryItems
        #expect(query == [URLQueryItem(name: "project", value: project.path), URLQueryItem(name: "id", value: "fixture-same")])
        #expect(defaults.dictionaryRepresentation().keys.allSatisfy { !$0.hasPrefix("assistant.request.v1.") })
    }

    @Test func snapshotCarriesPendingApprovalsAndApproveRoutesTheDecision() async throws {
        let suite = "AssistantTransportTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var body = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(FixtureAssistantClient.seed)) as? [String: Any])
        body["approvals"] = [["id": "0b6c2f3e-1111-4a2b-9c3d-000000000001", "hash": "h", "tool": "Bash",
                              "summary": "Bash command: git push", "sessionId": NSNull(), "state": "pending",
                              "createdAt": "2026-12-06T10:00:00.000Z", "resolvedAt": NSNull()]]
        body["state"] = "approved" // the same stub body answers POST /approvals/:id
        let log = AssistantRequestLog(data: try JSONSerialization.data(withJSONObject: body))
        let transport = client(log, defaults: defaults)
        let approval = try #require(try await transport.load().approvals?.first)
        #expect(approval.tool == "Bash" && approval.summary == "Bash command: git push" && approval.sessionId == nil)
        try await transport.resolveApproval(id: approval.id, decision: "approve")
        let post = try #require(log.requests().last)
        #expect(post.httpMethod == "POST" && post.url?.path == "/api/assistant/approvals/\(approval.id)")
        #expect(try decodeBody(post)["decision"] as? String == "approve")
    }

    @Test func refusesNonlocalTransportBeforeAccessingOwnerToken() async throws {
        let transport = NativeAssistantClient(baseURL: URL(string: "https://example.test")!, token: { Issue.record("Must not read credentials for nonlocal URL"); return "synthetic" })
        await #expect(throws: AssistantFailure.self) { _ = try await transport.load() }
    }

    @Test func retryReusesTheMessageKeyUntilTheSidecarSaysItIsSpent() async throws {
        let suite = "AssistantTransportTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var snapshot = FixtureAssistantClient.seed
        snapshot.requestState = "done"
        let log = AssistantRequestLog(data: try JSONEncoder().encode(snapshot))
        let transport = client(log, defaults: defaults)

        func lastKey() throws -> String {
            let last = try #require(log.requests().last)
            return try #require(try decodeBody(last)["key"] as? String)
        }

        // A failed message keeps its key, so a retry cannot be processed twice.
        log.failNext()
        await #expect(throws: (any Error).self) {
            _ = try await transport.perform(.message(conversationId: snapshot.conversationId, text: "Check my calendar"))
        }
        let firstKey = try lastKey()
        log.failNext()
        await #expect(throws: (any Error).self) {
            _ = try await transport.perform(.message(conversationId: snapshot.conversationId, text: "Check my calendar"))
        }
        #expect(try lastKey() == firstKey)

        // A newer message followed: the sidecar answers "interrupted" and the text goes out once more as new.
        var interrupted = snapshot
        interrupted.requestState = "interrupted"
        log.setData(try JSONEncoder().encode(interrupted))
        _ = try await transport.perform(.message(conversationId: snapshot.conversationId, text: "Check my calendar"))
        let keys = try log.requests().map { try decodeBody($0)["key"] as? String }
        #expect(keys.count == 4)
        #expect(keys[2] == firstKey && keys[3] != firstKey)
        #expect(defaults.dictionaryRepresentation().keys.allSatisfy { !$0.hasPrefix("assistant.request.v1.") })
    }
}

private final class AssistantRequestLog: @unchecked Sendable {
    private let lock = NSLock()
    static let etag = "\"synthetic-etag\""
    /// A path this sidecar does not serve.
    nonisolated(unsafe) var missing: String?
    private var values: [URLRequest] = []
    private var failure = false
    private var responseData: Data
    var data: Data { lock.lock(); defer { lock.unlock() }; return responseData }
    init(data: Data) { self.responseData = data }
    func setData(_ data: Data) { lock.lock(); defer { lock.unlock() }; responseData = data }
    func failNext() { lock.lock(); defer { lock.unlock() }; failure = true }
    func append(_ request: URLRequest) -> Bool {
        lock.lock(); defer { lock.unlock() }
        values.append(request)
        let result = failure; failure = false; return result
    }
    func requests() -> [URLRequest] { lock.lock(); defer { lock.unlock() }; return values }
}

private final class AssistantHTTPStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var log: AssistantRequestLog?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let log = Self.log else { return }
        var captured = request
        if captured.httpBody == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var data = Data()
            var bytes = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                guard count > 0 else { break }
                data.append(contentsOf: bytes.prefix(count))
            }
            captured.httpBody = data
        }
        if log.append(captured) { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return }
        let unchanged = request.value(forHTTPHeaderField: "If-None-Match") == AssistantRequestLog.etag
        let response = HTTPURLResponse(url: request.url!, statusCode: unchanged ? 304 : request.url?.path == log.missing ? 404 : 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json", "ETag": AssistantRequestLog.etag])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !unchanged { client?.urlProtocol(self, didLoad: log.data) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
