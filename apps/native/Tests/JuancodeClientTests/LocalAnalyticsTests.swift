import Foundation
import Testing
import JuancodeCore
@testable import JuancodeClient

/// The batching client a click handler calls: bounded memory, a POST per batch in the
/// daemon's shape, nothing at all when analytics is off.
@Suite struct LocalAnalyticsTests {
    actor Posts {
        var requests: [URLRequest] = []
        func add(_ r: URLRequest) { requests.append(r) }
    }

    private func names(_ request: URLRequest) throws -> [String] {
        let body = try #require(request.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let events = try #require(json["events"] as? [[String: Any]])
        return events.compactMap { $0["name"] as? String }
    }

    @Test func overflowDropsOldestWithoutFlushing() {
        let client = LocalAnalytics(baseURL: "http://x", enabled: true, interval: nil) { _ in }
        client.lockFlushForTesting()
        for i in 0..<300 { client.record(kind: "ui", name: "e\(i)") }
        let left = client.buffered().map(\.name)
        #expect(left.count == 256)
        #expect(left.first == "e44")
        #expect(left.last == "e299")
    }

    @Test func the32ndEventTriggersAFlush() async throws {
        let posts = Posts()
        let client = LocalAnalytics(baseURL: "http://127.0.0.1:4290/", enabled: true, interval: nil) {
            await posts.add($0)
        }
        for i in 0..<31 { client.record(kind: "ui", name: "e\(i)") }
        await Nap.ms(50)
        #expect(await posts.requests.isEmpty)
        client.record(kind: "shortcut", name: "e31", source: "shortcut")
        for _ in 0..<100 where await posts.requests.isEmpty { await Nap.ms(10) }
        let request = try #require(await posts.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "http://127.0.0.1:4290/api/analytics/events")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(try names(request) == (0..<32).map { "e\($0)" })
        #expect(client.buffered().isEmpty)
    }

    @Test func disabledRecordsNothing() async {
        let posts = Posts()
        let client = LocalAnalytics(baseURL: "http://x", enabled: false, interval: nil) { await posts.add($0) }
        for i in 0..<64 { client.record(kind: "ui", name: "e\(i)") }
        await client.flush()
        #expect(client.buffered().isEmpty)
        #expect(await posts.requests.isEmpty)
    }

    @Test func requestBodyIsCamelCase() throws {
        let event = LocalAnalytics.Event(ts: 5, kind: "ui", name: "panel.github", source: "toolbar",
                                         provider: "claude", model: "opus", sessionId: "s1",
                                         meta: ["k": "v"])
        let request = try #require(LocalAnalytics.eventsRequest(baseURL: "http://x", events: [event]))
        let json = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        let first = try #require((json["events"] as? [[String: Any]])?.first)
        #expect(first["sessionId"] as? String == "s1")
        #expect(first["ts"] as? Int == 5)
        #expect((first["meta"] as? [String: String]) == ["k": "v"])
        #expect(first["kind"] as? String == "ui")
    }

    @Test func summaryDecodesTheDaemonsShape() throws {
        let json = """
        {"window":{"fromMs":1,"toMs":null},
         "sessions":{"total":3,"agent":2,"editor":1,"worktree":1,"mainCheckout":2,"dispatched":0,
                     "promptFailures":1,"totalTokens":1200,"costUsd":0.5,"medianDurationMs":null},
         "lifecycle":{"created":3,"createFailed":0,"resumed":1,"restartedFresh":0,"slept":0,
                      "exited":2,"deleted":1,"promptFailed":1},
         "providers":[{"provider":"claude","sessions":2,"worktree":1,"totalTokens":1200,"costUsd":0.5,
                       "avgDurationMs":10.0,"promptFailures":1,"createFailures":0}],
         "models":[{"model":"opus","sessions":2,"totalTokens":1200,"costUsd":0.5}],
         "ui":{"topActions":[{"name":"panel.github","kind":"ui","source":null,"count":4}],
               "byCategory":[{"category":"panel","count":4}]},
         "daily":[{"date":"2026-12-17","sessions":3,"uiEvents":4,"costUsd":0.5}]}
        """
        let summary = try JSONDecoder().decode(AnalyticsSummary.self, from: Data(json.utf8))
        #expect(summary.sessions.mainCheckout == 2)
        #expect(summary.lifecycle.restartedFresh == 0)
        #expect(summary.providers.first?.createFailures == 0)
        #expect(summary.ui.topActions.first?.name == "panel.github")
        #expect(summary.daily.first?.uiEvents == 4)
        #expect(summary.window.toMs == nil)
        // Copy JSON must remain a complete, decodable summary, including nullable fields.
        let copied = try JSONEncoder().encode(summary)
        #expect(try JSONDecoder().decode(AnalyticsSummary.self, from: copied) == summary)

    }
}
