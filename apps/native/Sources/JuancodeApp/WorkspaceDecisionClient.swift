import Foundation

/// Owner-local decision API. Responses are receipts, never PTY delivery evidence.
@MainActor struct WorkspaceDecisionClient {
    struct Details: Decodable, Equatable {
        var question: String
        var options: [String]
        var recommended: String
        var blocked: String
    }
    enum Failure: LocalizedError {
        case unavailable
        var errorDescription: String? { "Decision receipt could not confirm an unanswered human decision." }
    }
    var base: URL = NativeAssistantClient.ownerLocalURL
    var session: URLSession = .shared

    func details(id: String, project: String) async throws -> Details {
        var url = URLComponents(url: base.appendingPathComponent("api/workspace/decisions/\(id)"), resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "project", value: project)]
        let (data, response) = try await session.data(from: url.url!)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.unavailable }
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
        let (data, response) = try await session.data(for: request)
        struct Receipt: Decodable { struct Result: Decodable { var recorded: Bool }; var ok: Bool; var result: Result? }
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              receipt.ok, receipt.result?.recorded == true else { throw Failure.unavailable }
    }

    func reply(id: String, project: String, answer: String) async throws {
        var request = URLRequest(url: base.appendingPathComponent("api/workspace/decisions/reply"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["id": id, "project": project, "actor": "human", "answer": answer])
        let (data, response) = try await session.data(for: request)
        struct Receipt: Decodable { struct Result: Decodable { var recorded: Bool }; var ok: Bool; var result: Result? }
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              receipt.ok, receipt.result?.recorded == true else { throw Failure.unavailable }
    }
}
