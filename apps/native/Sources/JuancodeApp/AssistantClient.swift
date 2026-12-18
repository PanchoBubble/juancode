import Foundation
import CryptoKit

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
    /// notify_owner cards carry these; older rows have only whyNow.
    var title: String?
    var body: String?
    var link: String?
    /// Set once the owner turned it into a task; nil = still in the Today inbox.
    var triagedAt: String?
    /// A brief suggestion: the open beads ticket it is (`match`, with `id`) or a proposed
    /// new one (`new`, with `title` and maybe `project`) (juancode-a4u7.9).
    var ticket: Ticket?
    struct Ticket: Codable, Equatable { var kind: String; var id: String?; var title: String?; var project: String? }
    var headline: String { title ?? whyNow }
    /// Untriaged: a proposal waiting for '→ Task' or 'Ignore'. Agent tasks go to Needs you instead.
    var inInbox: Bool { triagedAt == nil && state == "proposed" && kind != "dispatch" }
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

struct AssistantScheduleStatus: Codable {
    struct Schedule: Codable {
        var id: String
        var enabled: Bool
        var expression: String
        var timezone: String
    }
    var schedule: Schedule
    var nextRun: String?
}

struct AssistantNotificationReceipt: Codable, Identifiable {
    var id: String
    var itemId: String?
    var revision: String
    var state: String
    var deliverable: Bool?
    var read: Bool?
    /// Set for notify_owner nudges; brief banners stay generic.
    var title: String?
    var body: String?
}

/// The global quiet hours (notify_owner pings and banners wait them out). "HH:mm" local to timezone.
struct AssistantQuietHours: Codable, Equatable {
    var start: String
    var end: String
    var timezone: String
}

/// A tool call the trust gate is holding for the owner (pending only in the snapshot).
struct AssistantApproval: Codable, Identifiable, Equatable {
    var id: String
    var tool: String
    var summary: String
    var sessionId: String?
    var state: String
    var createdAt: String
}

/// One row of the gate's activity log: what the Assistant called and why it was allowed or denied.
struct AssistantActivityEntry: Codable, Hashable {
    var at: String
    var sessionId: String?
    var tool: String
    var summary: String
    var decision: String
    var why: String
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
    var coverage: [AssistantCoverage]?
    var mode: String?
    var disclosure: String?
    var recovery: String?
    var requestState: String?
    var schedules: [AssistantScheduleStatus]?
    var notifications: [AssistantNotificationReceipt]?
    var quietHours: AssistantQuietHours?
    var approvals: [AssistantApproval]?
    /// Triage fyi lines (and the dropped-backlog line) since the last brief.
    var fyi: [String]?
}

enum AssistantAction: Equatable {
    case markRead(ids: [String])
    case notification(id: String, action: String, until: String?)
    case refresh(timezone: String)
    case source(kind: String, accountId: String, enabled: Bool, purge: Bool)
    case schedule(timezone: String, enabled: Bool, hour: Int, minute: Int)
    /// nil turns the global quiet hours off.
    case quietHours(AssistantQuietHours?)
    case importCall(path: String, documentId: String, format: String)
    case reconcile(conversationId: String, turnId: String)
    case open(itemId: String)
    case snooze(itemId: String, until: String)
    case dismiss(itemId: String)
    case done(itemId: String)
    /// 'Do it': the card was handed to the Assistant chat, so it is in progress.
    case start(itemId: String)
    /// Triage '→ Task': the inbox card becomes one of the owner's tasks; its state is kept.
    case task(itemId: String)
    case correct(memoryId: String, value: String)
    case forget(memoryId: String)
    case reviewDispatch(itemId: String)
    case message(conversationId: String, text: String)
}

@MainActor protocol AssistantService {
    func load() async throws -> AssistantSnapshot
    /// A conditional load: nil when the snapshot still matches `tag` (HTTP 304), else the
    /// snapshot and its new tag.
    func load(ifNoneMatch tag: String?) async throws -> (snapshot: AssistantSnapshot, tag: String?)?
    func perform(_ action: AssistantAction) async throws -> AssistantSnapshot
    /// decision: approve | always | deny. Throws when the approval is no longer pending.
    func resolveApproval(id: String, decision: String) async throws
    /// The exact call an approval holds (pretty JSON when it parses).
    func approvalArgs(id: String) async throws -> String
    func activity() async throws -> [AssistantActivityEntry]
    /// Calls `onEvent` once per trust-gate approval opened or resolved, and once per Today card a
    /// notification wrote, until the stream ends.
    func followGateEvents(_ onEvent: @MainActor () async -> Void) async throws
    /// Drops any stored idempotency keys after a recovery that does not retry the previous message.
    func clearPendingReceipts()
}

/// The fixture has no trust gate.
extension AssistantService {
    func load(ifNoneMatch tag: String?) async throws -> (snapshot: AssistantSnapshot, tag: String?)? {
        (try await load(), nil)
    }
    func resolveApproval(id: String, decision: String) async throws { throw AssistantFailure.invalidAction }
    func approvalArgs(id: String) async throws -> String { throw AssistantFailure.invalidAction }
    func activity() async throws -> [AssistantActivityEntry] { [] }
    func followGateEvents(_ onEvent: @MainActor () async -> Void) async throws {}
    func clearPendingReceipts() {}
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
        case .refresh: return snapshot
        case .markRead, .notification, .source, .schedule, .quietHours, .importCall, .reconcile: throw AssistantFailure.invalidAction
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
            case let .open(itemId), let .dismiss(itemId), let .done(itemId), let .start(itemId), let .task(itemId), let .reviewDispatch(itemId): id = itemId
            case let .snooze(itemId, _): id = itemId
            default: throw AssistantFailure.invalidAction
            }
            guard let index = snapshot.items.firstIndex(where: { $0.id == id }) else { throw AssistantFailure.invalidAction }
            switch action {
            case .dismiss: snapshot.items[index].state = "dismissed"
            case .done: snapshot.items[index].state = "completed"
            case .start: snapshot.items[index].state = "accepted"
            case .task: snapshot.items[index].triagedAt = FixtureAssistantClient.instant(Date())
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
        var snapshot = AssistantSnapshot(assistantId: assistant, conversationId: conversation,
            brief: .init(id: "fixture-brief", assistantId: assistant, localDate: "2026-12-02", timezone: "Europe/London",
                generatedAt: "2026-12-02T08:00:00Z", coverage: coverage, itemIds: ["fixture-mail", "fixture-review", "fixture-dispatch", "fixture-done"]),
            items: [
                .init(id: "fixture-review", assistantId: assistant, kind: "reminder", state: "proposed", sourceRefs: [ref],
                    whyNow: "Review the Lantern draft today before offering to send anything. Launch moved to December 7.", dueAt: "2026-12-02T17:00:00Z",
                    title: "Review the Lantern draft", body: "Before offering to send anything. Launch moved to December 7."),
                .init(id: "fixture-dispatch", assistantId: assistant, kind: "dispatch", state: "proposed", sourceRefs: [ref],
                    whyNow: "Prepare a local proposal to review the launch checklist. Review does not start an agent.",
                    title: "Review the launch checklist", body: "A local proposal. Review does not start an agent."),
                // Shaped like a triage nudge from an older sidecar: generic title, raw snippet, action last.
                .init(id: "fixture-mail", assistantId: assistant, kind: "suggestion", state: "proposed", sourceRefs: [],
                    whyNow: "Mail needs you", title: "Mail needs you",
                    body: "dana.reyes@example.test: Lantern venue ______________________ Can you confirm the hall by Friday? ...\nConfirm the Lantern venue with Dana by Friday",
                    link: "https://mail.google.com/mail/u/0/#all/fixture-thread"),
                .init(id: "fixture-done", assistantId: assistant, kind: "suggestion", state: "completed", sourceRefs: [],
                    whyNow: "Reply to Sam about the press kit", title: "Reply to Sam about the press kit",
                    body: "sam.ortiz@example.test: Press kit draft attached")],
            memories: [.init(id: "fixture-memory", assistantId: assistant, kind: "fact", subject: "Project Lantern",
                predicate: "launch date", value: "December 7", scope: "Project Lantern", confidence: 1,
                sourceRefs: [ref], observedAt: "2026-12-01T16:00:00Z", state: "active", ownerOverride: false)],
            sources: [.init(sourceKind: ref.sourceKind, accountId: ref.accountId, externalId: ref.externalId,
                revision: ref.revision, threadId: "chat-lantern-thread", authorId: "owner",
                occurredAt: "2026-12-01T16:00:00Z", fetchedAt: "2026-12-02T07:55:00Z", uri: "https://example.com/fixtures/chat/owner-2",
                text: "Correction: launch is December 7, not December 4. Review the draft on December 2 before offering to send anything.", ownerAuthored: true)],
            messages: [.init(id: "fixture-message", conversationId: conversation, role: "assistant",
                text: "Fixture: here is a source-backed Lantern plan. Messages in this conversation persist locally across app restarts.", createdAt: "2026-12-02T08:00:00Z")])
        snapshot.fyi = ["calendar 2026-12-03T15:00:00Z: Lantern sync moved",
                        "gmail 2026-12-02T07:10:00Z: Gemini notes ready: Lantern kickoff"]
        return snapshot
    }
}

enum AssistantFailure: LocalizedError {
    case invalidAction
    /// The sidecar refused with a reason meant for the owner (HTTP 413: message too long).
    case refused(String)
    var errorDescription: String? {
        if case let .refused(reason) = self { return reason }
        return "That didn't work. Try again."
    }
}


/// Direct owner-local transport; fixture data is selected explicitly and never impersonates connected coverage.
@MainActor final class NativeAssistantClient: AssistantService {
    private let baseURL: URL
    private let session: URLSession
    private let defaults: UserDefaults
    private let token: () throws -> String
    static var ownerLocalURL: URL {
        let raw = ProcessInfo.processInfo.environment["ORACLE_MCP_PORT"] ?? "4281"
        guard let port = Int(raw), (1...65535).contains(port) else { return URL(fileURLWithPath: "/invalid-assistant-port") }
        return URL(string: "http://127.0.0.1:\(port)")!
    }
    init(baseURL: URL = NativeAssistantClient.ownerLocalURL, session: URLSession = .shared,
         defaults: UserDefaults = .standard, token: @escaping () throws -> String = {
             try String(contentsOf: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".juancode/remote-token"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
         }) {
        self.baseURL = baseURL; self.session = session; self.defaults = defaults; self.token = token
    }
    func load() async throws -> AssistantSnapshot { try await load(ifNoneMatch: nil)!.snapshot }
    func load(ifNoneMatch tag: String?) async throws -> (snapshot: AssistantSnapshot, tag: String?)? {
        var request = try ownerRequest(path: "snapshot")
        request.timeoutInterval = 180
        if let tag { request.setValue(tag, forHTTPHeaderField: "If-None-Match") }
        let (data, response) = try await send(request)
        if tag != nil, response.statusCode == 304 { return nil }
        guard response.statusCode == 200 else { throw AssistantFailure.invalidAction }
        return (try await Self.decodeSnapshot(data), response.value(forHTTPHeaderField: "ETag"))
    }
    /// Snapshots run to megabytes: decoding one on the main actor stalls the UI.
    private nonisolated static func decodeSnapshot(_ data: Data) async throws -> AssistantSnapshot {
        try await Task.detached(priority: .utility) { try JSONDecoder().decode(AssistantSnapshot.self, from: data) }.value
    }
    func perform(_ action: AssistantAction) async throws -> AssistantSnapshot {
        var payload: [String: Any] = ["version": 1]
        switch action {
        case let .markRead(ids):
            payload["type"] = "markRead"
            payload["ids"] = ids
        case let .notification(id, action, until):
            payload.merge(["type": "notification", "notificationId": id, "action": action]) { _, new in new }; payload["until"] = until
        case let .message(id, text): payload.merge(["type": "message", "conversationId": id, "text": text]) { _, new in new }
        case let .refresh(zone): payload.merge(["type": "refresh", "timezone": zone]) { _, new in new }
        case let .correct(id, value): payload.merge(["type": "correct", "memoryId": id, "value": value]) { _, new in new }
        case let .forget(id): payload.merge(["type": "forget", "memoryId": id]) { _, new in new }
        case let .source(kind, account, enabled, purge):
            payload.merge(["type": "source", "sourceKind": kind, "accountId": account, "enabled": enabled, "purge": purge, "disclosure": "analysis-v1"]) { _, new in new }
        case let .schedule(zone, enabled, hour, minute):
            guard (0...23).contains(hour), (0...59).contains(minute) else { throw AssistantFailure.invalidAction }
            payload.merge(["type": "schedule", "disclosure": "analysis-v1", "schedule": ["version": 1, "id": "owner-morning-brief", "assistantId": "owner", "kind": "brief", "timezone": zone, "expression": "\(minute) \(hour) * * *", "enabled": enabled]]) { _, new in new }
        case let .quietHours(hours):
            payload.merge(["type": "quietHours", "quietHours": hours.map { ["start": $0.start, "end": $0.end, "timezone": $0.timezone] as Any } ?? NSNull()]) { _, new in new }
        case let .importCall(path, id, format): payload.merge(["type": "importCall", "selectedPath": path, "documentId": id, "format": format, "disclosure": "analysis-v1"]) { _, new in new }
        case let .reconcile(id, turn): payload.merge(["type": "reconcile", "conversationId": id, "turnId": turn]) { _, new in new }
        default:
            let id: String
            let verb: String
            switch action {
            case let .open(value): id = value; verb = "open"
            case let .reviewDispatch(value): id = value; verb = "review"
            case let .snooze(value, until): id = value; verb = "snooze"; payload["until"] = until
            case let .dismiss(value): id = value; verb = "dismiss"
            case let .done(value): id = value; verb = "done"
            case let .start(value): id = value; verb = "start"
            case let .task(value): id = value; verb = "task"
            default: throw AssistantFailure.invalidAction
            }
            payload.merge(["type": "item", "itemId": id, "action": verb]) { _, new in new }
        }
        let canonical = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let fingerprint = SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
        let receipt = "assistant.request.v1.\(fingerprint)"
        let key = defaults.string(forKey: receipt) ?? UUID().uuidString
        defaults.set(key, forKey: receipt)
        payload["key"] = key
        let result = try await Self.decodeSnapshot(try await requestData(path: "mutate", body: JSONSerialization.data(withJSONObject: payload)))
        if result.requestState == "done" {
            defaults.removeObject(forKey: receipt)
            if case let .reconcile(conversationId, _) = action {
                // Keep only the receipt matching an unanswered last user message so an immediate retry
                // reuses its server idempotency key without duplicating the bubble.
                let lastUserId = result.messages.last(where: { $0.conversationId == conversationId })
                    .flatMap { $0.role == "user" ? $0.id : nil }
                for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("assistant.request.v1.") {
                    if let lastUserId, let stored = defaults.string(forKey: key),
                       Self.messageReceiptId(for: stored) == lastUserId {
                        continue
                    }
                    defaults.removeObject(forKey: key)
                }
            }
        } else if result.requestState == "interrupted", result.recovery == nil {
            // Unfenced interrupted receipt can never succeed again; drop it to prevent a dead-end loop.
            defaults.removeObject(forKey: receipt)
        }
        return result
    }
    func clearPendingReceipts() {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("assistant.request.v1.") {
            defaults.removeObject(forKey: key)
        }
    }
    /// Matches the sidecar's `chat-${sha256(JSON.stringify(key))}` message id for a UUID receipt key.
    static func messageReceiptId(for key: String) -> String {
        let digest = SHA256.hash(data: Data("\"\(key)\"".utf8)).map { String(format: "%02x", $0) }.joined()
        return "chat-\(digest)"
    }
    func resolveApproval(id: String, decision: String) async throws {
        struct Resolved: Decodable { let state: String }
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { throw AssistantFailure.invalidAction }
        let _: Resolved = try await request(path: "approvals/\(id)", body: JSONSerialization.data(withJSONObject: ["decision": decision]))
    }
    func approvalArgs(id: String) async throws -> String {
        struct Detail: Decodable { let args: String }
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { throw AssistantFailure.invalidAction }
        let detail: Detail = try await request(path: "approvals/\(id)")
        guard let object = try? JSONSerialization.jsonObject(with: Data(detail.args.utf8)),
              let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return detail.args }
        return String(decoding: pretty, as: UTF8.self)
    }
    func activity() async throws -> [AssistantActivityEntry] {
        struct Log: Decodable { let activity: [AssistantActivityEntry] }
        let log: Log = try await request(path: "activity", query: [URLQueryItem(name: "limit", value: "50")])
        return log.activity
    }
    struct MobileDevices: Decodable {
        struct Device: Decodable, Identifiable {
            let deviceId: String
            let revoked: Bool
            var id: String { deviceId }
        }
        let version: Int
        let macId: String
        let devices: [Device]
    }
    struct MobileGrant: Codable {
        let version: Int
        let macId: String
        let deviceId: String
        let token: String
    }
    func mobileDevices() async throws -> MobileDevices { try await request(path: "mobile-devices") }
    func grantMobileDevice(_ deviceId: String) async throws -> MobileGrant {
        try await request(path: "mobile-devices/grant", body: JSONSerialization.data(withJSONObject: [
            "deviceId": deviceId, "consent": "mobile-assistant-v1"
        ]))
    }
    func revokeMobileDevice(_ deviceId: String) async throws {
        struct Revoked: Decodable { let revoked: Bool }
        let result: Revoked = try await request(path: "mobile-devices/revoke", body: JSONSerialization.data(withJSONObject: ["deviceId": deviceId]))
        guard result.revoked else { throw AssistantFailure.invalidAction }
    }
    func followGateEvents(_ onEvent: @MainActor () async -> Void) async throws {
        var request = try ownerRequest(path: "gate-events")
        request.timeoutInterval = 60 // the sidecar pings every 25 s
        let (bytes, response) = try await session.bytes(for: request, delegate: AssistantNoRedirect())
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.url?.host == request.url?.host, response.url?.port == request.url?.port else { throw AssistantFailure.invalidAction }
        // `today`: a notification wrote a Today card (oracle-20h).
        for try await line in bytes.lines where line == "event: gate" || line == "event: today" { await onEvent() }
    }
    func request<T: Decodable>(path: String, body: Data? = nil, query: [URLQueryItem] = []) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await requestData(path: path, body: body, query: query))
    }
    private func requestData(path: String, body: Data? = nil, query: [URLQueryItem] = []) async throws -> Data {
        var request = try ownerRequest(path: path, body: body, query: query)
        request.timeoutInterval = 180
        let (data, response) = try await send(request)
        if response.statusCode == 413,
           let body = try? JSONDecoder().decode([String: String].self, from: data), let reason = body["error"] {
            throw AssistantFailure.refused(reason)
        }
        guard response.statusCode == 200 else { throw AssistantFailure.invalidAction }
        return data
    }
    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request, delegate: AssistantNoRedirect())
        guard let response = response as? HTTPURLResponse,
              response.url?.host == request.url?.host, response.url?.port == request.url?.port else { throw AssistantFailure.invalidAction }
        return (data, response)
    }
    private func ownerRequest(path: String, body: Data? = nil, query: [URLQueryItem] = []) throws -> URLRequest {
        guard baseURL.scheme == "http", ["127.0.0.1", "localhost", "[::1]"].contains(baseURL.host),
              baseURL.user == nil, baseURL.password == nil, baseURL.query == nil, baseURL.fragment == nil else { throw AssistantFailure.invalidAction }
        var components = URLComponents(url: baseURL.appendingPathComponent("api/assistant/\(path)"), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw AssistantFailure.invalidAction }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "X-Juancode-Assistant")
        let ownerToken = try token()
        guard !ownerToken.isEmpty else { throw AssistantFailure.invalidAction }
        request.setValue("Bearer \(ownerToken)", forHTTPHeaderField: "Authorization")
        return request
    }
}


private final class AssistantNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
