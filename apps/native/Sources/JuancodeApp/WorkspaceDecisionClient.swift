import Foundation

/// Owner-local decision API. Responses are receipts, never PTY delivery evidence.
@MainActor struct WorkspaceDecisionClient {
    struct Details: Decodable, Equatable {
        var question: String
        var options: [String]
        var recommended: String
        var blocked: String
    }
    struct Failure: LocalizedError {
        var reason: String
        /// The sidecar refused before reserving the answer, so sending again is safe.
        var retryable = false
        var errorDescription: String? { reason }
        static let unavailable = Failure(reason: "Decision receipt could not confirm an unanswered human decision.")
    }
    private struct Receipt: Decodable {
        struct Result: Decodable { var recorded: Bool }
        var ok: Bool; var result: Result?; var error: String?; var submitted: Bool?
    }
    var base: URL = NativeAssistantClient.ownerLocalURL
    var session: URLSession = .shared

    func details(id: String, project: String) async throws -> Details {
        var url = URLComponents(url: base.appendingPathComponent("api/workspace/decisions/\(id)"), resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "project", value: project)]
        let (data, response) = try await session.data(from: url.url!)
        let status = (response as? HTTPURLResponse)?.statusCode
        guard status == 200 else {
            throw Failure(reason: (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
                ?? "Decision receipt request failed (HTTP \(status ?? 0)).")
        }
        struct Receipt: Decodable {
            struct Decision: Decodable { var id: String; var project: String; var target: String; var details: Details? }
            struct Answer: Decodable { var state: String }
            var decision: Decision
            var answer: Answer?
        }
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        guard receipt.decision.id == id, receipt.decision.project == project,
              receipt.decision.target == "human", receipt.answer == nil,
              let details = receipt.decision.details else { throw Failure.unavailable }
        return details
    }

    func routeProse(sessionId: String, text: String, since: Int, restored: Bool) async throws {
        var request = URLRequest(url: base.appendingPathComponent("api/workspace/decisions/prose"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "sessionId": sessionId, "text": text, "since": since, "restored": restored,
        ])
        try await confirm(request)
    }

    func reply(id: String, project: String, answer: String) async throws {
        var request = URLRequest(url: base.appendingPathComponent("api/workspace/decisions/reply"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["id": id, "project": project, "actor": "human", "answer": answer])
        try await confirm(request)
    }

    private func confirm(_ request: URLRequest) async throws {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        guard status == 200, receipt.ok, receipt.result?.recorded == true else {
            throw Failure(reason: receipt.error ?? "The decision was not confirmed (HTTP \(status ?? 0)).",
                          retryable: !receipt.ok && receipt.submitted == false)
        }
    }
}
