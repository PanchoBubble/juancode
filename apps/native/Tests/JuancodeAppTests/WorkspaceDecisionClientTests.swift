import Foundation
import os
import Testing
@testable import JuancodeApp

@MainActor @Suite(.serialized) struct WorkspaceDecisionClientTests {
    private func client(body: String, status: Int = 200) -> WorkspaceDecisionClient {
        DecisionHTTPStub.response.withLock { $0 = (status, Data(body.utf8)) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DecisionHTTPStub.self]
        return WorkspaceDecisionClient(base: URL(string: "http://decision.test")!, session: URLSession(configuration: config))
    }

    @Test func loadsOnlyMatchingUnansweredHumanReceipt() async throws {
        let details = #""details":{"question":"Keep the partial line?","options":["Keep","Discard"],"recommended":"Keep","blocked":"Flush"}"#
        let valid = #"{"decision":{"id":"q","project":"/project","target":"human",\#(details)},"answer":null}"#
        let loaded = try await client(body: valid).details(id: "q", project: "/project")
        #expect(loaded.options == ["Keep", "Discard"])
        for invalid in [valid.replacingOccurrences(of: "human", with: "orchestrator"),
                        valid.replacingOccurrences(of: "/project", with: "/other"),
                        valid.replacingOccurrences(of: #""id":"q""#, with: #""id":"other""#),
                        valid.replacingOccurrences(of: #""answer":null"#, with: #""answer":{"state":"submitting"}"#)] {
            await #expect(throws: (any Error).self) {
                try await client(body: invalid).details(id: "q", project: "/project")
            }
        }
    }

    @Test func refusalKeepsItsReasonAndOnlyAnUnsubmittedAnswerIsRetryable() async throws {
        for (submitted, retryable) in [(#","submitted":false"#, true), (#","submitted":true"#, false), ("", false)] {
            do {
                try await client(body: #"{"ok":false,"error":"owner changed"\#(submitted)}"#, status: 409)
                    .reply(id: "q", project: "/project", answer: "Keep")
                Issue.record("expected a refusal")
            } catch let failure as WorkspaceDecisionClient.Failure {
                #expect(failure.reason == "owner changed")
                #expect(failure.retryable == retryable)
            }
        }
    }

    @Test func fallbackRequiresConfirmedDecisionReceipt() async throws {
        try await client(body: #"{"ok":true,"result":{"recorded":true}}"#)
            .routeProse(sessionId: "worker", text: "Which origin?", since: 50, restored: false)
        for body in [#"{"ok":false,"error":"owner unavailable"}"#,
                     #"{"ok":true,"result":{"recorded":false}}"#] {
            await #expect(throws: (any Error).self) {
                try await client(body: body).routeProse(sessionId: "worker", text: "Which origin?", since: 50, restored: false)
            }
        }
    }

    @Test func acceptsRecordedReceiptAndRejectsErrorsOrDeliveryOnlyResponses() async throws {
        try await client(body: #"{"ok":true,"result":{"recorded":true}}"#)
            .reply(id: "q", project: "/project", answer: "Keep")
        for body in [#"{"ok":false,"error":"owner changed"}"#,
                     #"{"ok":true,"result":{"recorded":false}}"#,
                     #"{"ok":true,"result":{"delivered":true}}"#] {
            await #expect(throws: (any Error).self) {
                try await client(body: body).reply(id: "q", project: "/project", answer: "Keep")
            }
        }
        await #expect(throws: (any Error).self) {
            try await client(body: #"{"ok":true,"result":{"recorded":true}}"#, status: 409)
                .reply(id: "q", project: "/project", answer: "Keep")
        }
    }
}

private final class DecisionHTTPStub: URLProtocol, @unchecked Sendable {
    static let response = OSAllocatedUnfairLock(initialState: (200, Data()))
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, data) = Self.response.withLock { $0 }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
