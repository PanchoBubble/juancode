import Foundation
import Testing
import Hummingbird
import HummingbirdTesting
import JuancodeCore
@testable import JuancodeServer

@Suite struct ArtifactReviewRelayTests {
    private func source(opener: (@Sendable (String) async -> Bool)? = nil) -> CoreProxyServer.Source {
        .init(sessions: { [] }, session: { _ in nil }, searchSessions: { _, _ in [] },
              kill: { _ in }, deleteSession: { _ in }, backendName: "rust", openArtifactReview: opener)
    }

    @Test func openingActuallyCallsTheNativeHandlerWithTheRequestedIdentity() async throws {
        let id = "96e5a5be-59ec-4b7f-a20d-cf4ef44371af"
        let calls = Calls()
        let source = source { value in
            await calls.add(value)
            return true
        }
        let app = Application(router: CoreProxyServer.buildRouter(source: source, upstreamBaseURL: "http://127.0.0.1:1"))
        try await app.test(.router) { client in
            try await client.execute(uri: "/api/reviews/\(id)/open", method: .post) { response in
                #expect(response.status == .ok)
                let value = try JSONDecoder().decode(OpenResult.self, from: Data(buffer: response.body))
                #expect(value.opened)
                #expect(value.id == id)
            }
        }
        #expect(await calls.values == [id])
    }

    @Test func headlessAndFailedOpenersCannotClaimAnOpenedReview() async throws {
        let id = "96e5a5be-59ec-4b7f-a20d-cf4ef44371af"
        for source in [source(), source(opener: { _ in false })] {
            let app = Application(router: CoreProxyServer.buildRouter(source: source, upstreamBaseURL: "http://127.0.0.1:1"))
            try await app.test(.router) { client in
                try await client.execute(uri: "/api/reviews/\(id)/open", method: .post) { response in
                    let value = try JSONDecoder().decode(OpenResult.self, from: Data(buffer: response.body))
                    #expect(!value.opened)
                }
                try await client.execute(uri: "/api/reviews/not-a-uuid/open", method: .post) { response in
                    #expect(response.status == .badRequest)
                }
            }
        }
    }
}
private struct OpenResult: Decodable { var id: String; var opened: Bool }
private actor Calls {
    var values: [String] = []
    func add(_ value: String) { values.append(value) }
}
