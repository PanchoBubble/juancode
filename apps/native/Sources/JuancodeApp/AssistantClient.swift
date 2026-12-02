import Foundation

struct AssistantSourceRef: Codable, Hashable {
    var sourceKind: String
    var accountId: String
    var externalId: String
    var revision: String
}

struct AssistantSource: Codable {
    var version = 1
    var sourceKind: String
    var accountId: String
    var externalId: String
    var revision: String
    var threadId: String
    var authorId: String
    var occurredAt: String
    var fetchedAt: String
    var uri: String
    var text: String
    var ownerAuthored: Bool
    var deleted: Bool?
    var ref: AssistantSourceRef {
        .init(sourceKind: sourceKind, accountId: accountId, externalId: externalId, revision: revision)
    }
}

struct AssistantCoverage: Codable, Identifiable {
    var id: String { "\(sourceKind):\(accountId)" }
    var version = 1
    var sourceKind: String
    var accountId: String
    var scope: String
    var status: String
    var lastSuccessAt: String?
    var coveredFrom: String?
    var coveredTo: String?
    var reason: String?
}

struct AssistantItem: Codable, Identifiable {
    var version = 1
    var id: String
    var assistantId: String
    var kind: String
    var state: String
    var sourceRefs: [AssistantSourceRef]
    var whyNow: String
    var dueAt: String?
    var dispatchId: String?
}

struct AssistantMemory: Codable, Identifiable {
    var version = 1
    var id: String
    var assistantId: String
    var kind: String
    var subject: String
    var predicate: String
    var value: String
    var scope: String
    var confidence: Double
    var sourceRefs: [AssistantSourceRef]
    var observedAt: String
    var state: String
    var ownerOverride: Bool
}

struct AssistantBrief: Codable {
    var version = 1
    var id: String
    var assistantId: String
    var localDate: String
    var timezone: String
    var generatedAt: String
    var coverage: [AssistantCoverage]
    var itemIds: [String]
}

struct AssistantMessage: Codable, Identifiable {
    var version = 1
    var id: String
    var conversationId: String
    var role: String
    var text: String
    var createdAt: String
}

struct AssistantSnapshot: Codable {
    var version = 1
    var assistantId: String
    var conversationId: String
    var brief: AssistantBrief?
    var items: [AssistantItem]
    var memories: [AssistantMemory]
    var sources: [AssistantSource]
    var messages: [AssistantMessage]
}

enum AssistantAction: Equatable {
    case open(itemId: String)
    case snooze(itemId: String, until: String)
    case dismiss(itemId: String)
    case done(itemId: String)
    case correct(memoryId: String, value: String)
    case forget(memoryId: String)
    case reviewDispatch(itemId: String)
    case message(conversationId: String, text: String)
}

@MainActor protocol AssistantService {
    func load() async throws -> AssistantSnapshot
    func perform(_ action: AssistantAction) async throws -> AssistantSnapshot
}

/// A separate local fixture namespace; never reaches Oracle execution or live accounts.
@MainActor final class FixtureAssistantClient: AssistantService {
    private let defaults: UserDefaults
    private let key = "assistant.fixture.v1"
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func load() async throws -> AssistantSnapshot {
        guard let data = defaults.data(forKey: key) else { return Self.seed }
        return try JSONDecoder().decode(AssistantSnapshot.self, from: data)
    }

    func perform(_ action: AssistantAction) async throws -> AssistantSnapshot {
        var snapshot = try await load()
        switch action {
        case let .message(conversationId, text):
            guard conversationId == snapshot.conversationId, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AssistantFailure.invalidAction
            }
            snapshot.messages.append(.init(id: UUID().uuidString, conversationId: conversationId,
                role: "user", text: text, createdAt: Self.instant()))
            snapshot.messages.append(.init(id: UUID().uuidString, conversationId: conversationId,
                role: "assistant", text: "Fixture: your message is saved locally. Live assistant generation is not connected.", createdAt: Self.instant()))
        case let .correct(id, value):
            guard let index = snapshot.memories.firstIndex(where: { $0.id == id && $0.state != "forgotten" }),
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AssistantFailure.invalidAction }
            snapshot.memories[index].value = value
            snapshot.memories[index].ownerOverride = true
        case let .forget(id):
            guard let index = snapshot.memories.firstIndex(where: { $0.id == id }) else { throw AssistantFailure.invalidAction }
            snapshot.memories[index].value = ""
            snapshot.memories[index].sourceRefs = []
            snapshot.memories[index].state = "forgotten"
        default:
            let id: String
            switch action {
            case let .open(itemId), let .dismiss(itemId), let .done(itemId), let .reviewDispatch(itemId): id = itemId
            case let .snooze(itemId, _): id = itemId
            default: throw AssistantFailure.invalidAction
            }
            guard let index = snapshot.items.firstIndex(where: { $0.id == id }) else { throw AssistantFailure.invalidAction }
            switch action {
            case .dismiss: snapshot.items[index].state = "dismissed"
            case .done: snapshot.items[index].state = "completed"
            case let .snooze(_, until):
                guard ISO8601DateFormatter().date(from: until) != nil else { throw AssistantFailure.invalidAction }
                snapshot.items[index].state = "snoozed"
                snapshot.items[index].dueAt = until
            case .open, .reviewDispatch: break
            default: throw AssistantFailure.invalidAction
            }
        }
        let data = try JSONEncoder().encode(snapshot)
        defaults.set(data, forKey: key)
        return snapshot
    }

    static func instant(_ date: Date = Date()) -> String { ISO8601DateFormatter().string(from: date) }

    static var seed: AssistantSnapshot {
        let assistant = "fixture-assistant"
        let conversation = "fixture-conversation"
        let ref = AssistantSourceRef(sourceKind: "chat", accountId: "fixture-chat-account", externalId: "owner-2", revision: "r2")
        let coverage = ["chat", "gmail", "slack", "call"].map { kind in
            AssistantCoverage(sourceKind: kind, accountId: "fixture-\(kind)-account",
                scope: "Project Lantern synthetic evidence only", status: "fixture",
                lastSuccessAt: "2026-12-02T07:55:00Z", coveredFrom: "2026-12-01T00:00:00Z",
                coveredTo: "2026-12-02T07:55:00Z", reason: "Synthetic fixture; no live account was scanned")
        }
        return .init(assistantId: assistant, conversationId: conversation,
            brief: .init(id: "fixture-brief", assistantId: assistant, localDate: "2026-12-02", timezone: "Europe/London",
                generatedAt: "2026-12-02T08:00:00Z", coverage: coverage, itemIds: ["fixture-review", "fixture-dispatch"]),
            items: [
                .init(id: "fixture-review", assistantId: assistant, kind: "reminder", state: "proposed", sourceRefs: [ref],
                    whyNow: "Review the Lantern draft today before offering to send anything. Launch moved to December 7.", dueAt: "2026-12-02T17:00:00Z"),
                .init(id: "fixture-dispatch", assistantId: assistant, kind: "dispatch", state: "proposed", sourceRefs: [ref],
                    whyNow: "Prepare a local proposal to review the launch checklist. Review does not start an agent.")],
            memories: [.init(id: "fixture-memory", assistantId: assistant, kind: "fact", subject: "Project Lantern",
                predicate: "launch date", value: "December 7", scope: "Project Lantern", confidence: 1,
                sourceRefs: [ref], observedAt: "2026-12-01T16:00:00Z", state: "active", ownerOverride: false)],
            sources: [.init(sourceKind: ref.sourceKind, accountId: ref.accountId, externalId: ref.externalId,
                revision: ref.revision, threadId: "chat-lantern-thread", authorId: "owner",
                occurredAt: "2026-12-01T16:00:00Z", fetchedAt: "2026-12-02T07:55:00Z", uri: "https://example.com/fixtures/chat/owner-2",
                text: "Correction: launch is December 7, not December 4. Review the draft on December 2 before offering to send anything.", ownerAuthored: true)],
            messages: [.init(id: "fixture-message", conversationId: conversation, role: "assistant",
                text: "Fixture: here is a source-backed Lantern plan. Messages in this conversation persist locally across app restarts.", createdAt: "2026-12-02T08:00:00Z")])
    }
}

enum AssistantFailure: LocalizedError {
    case invalidAction
    var errorDescription: String? { "This action is no longer valid. Refresh and try again." }
}
