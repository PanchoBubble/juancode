import Foundation

struct AssistantProject: Codable, Sendable, Identifiable, Equatable {
    let name: String
    let path: String
    let sessions: Int
    var id: String { path }
}

struct AssistantProjects: Decodable, Sendable {
    let version: Int
    let projects: [AssistantProject]
}

struct AssistantTicket: Codable, Sendable, Identifiable {
    struct Edge: Codable, Sendable, Hashable {
        let id: String
        let status: String
    }
    let id: String
    let title: String
    let status: String
    let priority: Int
    let updatedAt: String?
    let closedAt: String?
    let ready: Bool?
    let blocked: Bool?
    let blockingEdges: [Edge]?
    let description: String?
    let design: String?
    let acceptanceCriteria: String?
    let notes: String?
    let issueType: String?
    let createdAt: String?
    let closeReason: String?
}

struct AssistantProjectCoverage: Codable, Sendable {
    enum Completeness: String, Codable { case complete, partial }
    struct Limits: Codable, Sendable {
        let issues: Int
        let ready: Int
        let recentCompleted: Int
    }
    let issues: Completeness
    let ready: Completeness
    let recentCompleted: Completeness
    let limits: Limits
    let scope: String
    var partial: Bool { issues == .partial || ready == .partial || recentCompleted == .partial }
}

struct AssistantProjectRead<Result: Decodable & Sendable>: Decodable, Sendable {
    struct Binding: Decodable, Sendable {
        let project: String
        let store: String
    }
    let version: Int
    let requestId: String
    let requestedAt: String
    let fetchedAt: String
    let project: AssistantProject
    let ticketId: String?
    let binding: Binding?
    let result: Result

    func validate(project path: String, ticket id: String? = nil) throws {
        guard version == 1, !requestId.isEmpty, project.path == path,
              binding == nil || binding?.project == path, ticketId == id else {
            throw AssistantFailure.invalidAction
        }
    }
}

// Decode the reader's unions without turning missing evidence into empty lists or false flags.
enum AssistantProjectBoard: Decodable, Sendable {
    case board(empty: Bool, issues: [AssistantTicket], completed: [AssistantTicket], coverage: AssistantProjectCoverage)
    case unavailable(String)

    private enum Keys: String, CodingKey { case state, issues, recentCompleted, coverage, reason }
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        switch try values.decode(String.self, forKey: .state) {
        case "available", "empty":
            self = .board(empty: try values.decode(String.self, forKey: .state) == "empty",
                          issues: try values.decode([AssistantTicket].self, forKey: .issues),
                          completed: try values.decode([AssistantTicket].self, forKey: .recentCompleted),
                          coverage: try values.decode(AssistantProjectCoverage.self, forKey: .coverage))
        case "unavailable": self = .unavailable(try values.decode(String.self, forKey: .reason))
        default: throw AssistantFailure.invalidAction
        }
    }
}

enum AssistantProjectDetail: Decodable, Sendable {
    case ticket(AssistantTicket, AssistantProjectCoverage)
    case notFound(String)
    case unavailable(String)

    private enum Keys: String, CodingKey { case state, ticket, coverage, id, reason }
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        switch try values.decode(String.self, forKey: .state) {
        case "available": self = .ticket(try values.decode(AssistantTicket.self, forKey: .ticket),
                                         try values.decode(AssistantProjectCoverage.self, forKey: .coverage))
        case "not_found": self = .notFound(try values.decode(String.self, forKey: .id))
        case "unavailable": self = .unavailable(try values.decode(String.self, forKey: .reason))
        default: throw AssistantFailure.invalidAction
        }
    }
}

@MainActor protocol AssistantProjectService {
    func projects() async throws -> AssistantProjects
    func projectBrief(_ project: String) async throws -> AssistantProjectRead<AssistantProjectBoard>
    func projectTicket(_ project: String, id: String) async throws -> AssistantProjectRead<AssistantProjectDetail>
}

extension NativeAssistantClient: AssistantProjectService {
    func projects() async throws -> AssistantProjects { try await request(path: "projects") }
    func projectBrief(_ project: String) async throws -> AssistantProjectRead<AssistantProjectBoard> {
        try await request(path: "brief", query: [URLQueryItem(name: "project", value: project)])
    }
    func projectTicket(_ project: String, id: String) async throws -> AssistantProjectRead<AssistantProjectDetail> {
        try await request(path: "ticket", query: [URLQueryItem(name: "project", value: project), URLQueryItem(name: "id", value: id)])
    }
}
