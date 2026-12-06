import Foundation

struct AssistantReceiptLink: Equatable {
    let macId: String
    let receiptId: String
    let revision: String

    init?(url: URL) {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme == "juancode", c.host == "assistant", c.path == "/receipt",
              c.user == nil, c.password == nil, c.port == nil, c.fragment == nil,
              let query = c.queryItems, query.count == 3,
              Set(query.map(\.name)) == Set(["macId", "receiptId", "revision"]),
              let mac = query.first(where: { $0.name == "macId" })?.value, UUID(uuidString: mac) != nil,
              let receipt = query.first(where: { $0.name == "receiptId" })?.value, Self.identifier(receipt),
              let revision = query.first(where: { $0.name == "revision" })?.value, Self.revision(revision)
        else { return nil }
        macId = mac; receiptId = receipt; self.revision = revision
    }

    static func identifier(_ s: String) -> Bool { s.range(of: "^[A-Za-z0-9_-]{1,128}\\z", options: .regularExpression) != nil }
    static func revision(_ s: String) -> Bool { s.range(of: "^[a-f0-9]{64}\\z", options: .regularExpression) != nil }
}

/// A credential is never taken from a deep link. The access screen imports this optical payload.
struct AssistantGrant: Codable, Equatable {
    let version: Int
    let macId: String
    let deviceId: String
    let token: String
    let origin: URL

    func validate(origin expected: URL) throws {
        guard version == 1, UUID(uuidString: macId) != nil, AssistantReceiptLink.identifier(deviceId),
              token.range(of: "^jca1\\.\(deviceId)\\.[a-f0-9]{64}\\z", options: .regularExpression) != nil,
              Self.secureOrigin(origin), origin == expected else { throw AssistantError.unavailable }
    }

    static func secureOrigin(_ url: URL) -> Bool {
        url.scheme == "https" && url.host != nil && url.user == nil && url.password == nil
            && url.query == nil && url.fragment == nil && (url.path.isEmpty || url.path == "/")
    }
}

@MainActor
final class MobileAssistantClient: AssistantService {
    private let grant: AssistantGrant
    private let macName: String
    private let session: URLSession
    private let authorized: () -> Bool
    private let revoked: () -> Void
    private let syntheticLoopback: Bool
    private let ownsSession: Bool
    private var invalidated = false

    init(grant: AssistantGrant, macName: String, session: URLSession? = nil,
         syntheticLoopback: Bool = false, authorized: @escaping () -> Bool, revoked: @escaping () -> Void) {
        self.grant = grant; self.macName = macName
        self.ownsSession = session == nil
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        self.session = session ?? URLSession(configuration: config)
        self.authorized = authorized; self.revoked = revoked; self.syntheticLoopback = syntheticLoopback
    }

    func invalidate() {
        invalidated = true
        if ownsSession { session.invalidateAndCancel() }
    }
    deinit { if ownsSession { session.invalidateAndCancel() } }

    private struct Item: Decodable {
        let id: String, kind: String, state: String, revision: String
        let dueAt: String?
        let actions: [String]
        func projection() throws -> AssistantItem {
            guard AssistantReceiptLink.identifier(id), AssistantReceiptLink.revision(revision) else { throw AssistantError.unavailable }
            let state: AssistantItem.State
            switch self.state {
            case "proposed", "accepted": state = .pending
            case "snoozed": state = .snoozed
            case "completed", "dispatched": state = .done
            case "dismissed", "failed": state = .dismissed
            default: throw AssistantError.unavailable
            }
            let title = switch kind {
            case "dispatch": "Review proposed work"
            case "reminder": "Reminder"
            default: "Assistant item"
            }
            return AssistantItem(id: id, revision: revision, title: title, whyNow: "", dueAt: dueAt.flatMap(Self.date),
                sharedEvidence: [], proposal: nil, state: state, actions: actions.compactMap(AssistantAction.init(rawValue:)), canReview: actions.contains("review"))
        }
        static func date(_ value: String) -> Date? {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
        }
    }
    private struct Envelope: Decodable {
        struct Brief: Decodable { let itemIds: [String] }
        struct Coverage: Decodable { let sourceKind: String; let status: String }
        struct Receipt: Decodable { let id: String; let revision: String; let itemId: String? }
        let version: Int
        let macId: String
        let items: [Item]?
        let brief: Brief?
        let coverage: [Coverage]?
        let item: Item?
        let receipt: Receipt?
        let key: String?
        let requestState: String?
        struct Approval: Decodable { let id: String; let tool: String; let summary: String }
        let approvals: [Approval]?
        let id: String?
        let state: String?
    }

    func load() async throws -> AssistantSnapshot {
        do {
            let today = try await request("today")
            let inbox = try await request("inbox")
            guard let items = inbox.items else { throw AssistantError.stale }
            // A Mac without the trust gate has no approvals route; that is not an error.
            let approvals = (try? await request("approvals"))?.approvals ?? []
            return AssistantSnapshot(macId: grant.macId, macName: macName, updatedAt: .now,
                staleAt: Date().addingTimeInterval(60), plan: nil, todayItemIds: today.brief?.itemIds ?? [],
                sourceHealth: today.coverage?.map { "\($0.sourceKind): \($0.status)" } ?? [],
                items: try items.map { try $0.projection() },
                approvals: approvals.filter { AssistantReceiptLink.identifier($0.id) }
                    .map { AssistantApproval(id: $0.id, tool: String($0.tool.prefix(80)), summary: String($0.summary.prefix(140))) })
        } catch AccessError.revoked { return revokedSnapshot() }
    }

    func apply(_ action: AssistantActionRequest) async throws -> AssistantSnapshot {
        guard action.macId == grant.macId, AssistantReceiptLink.identifier(action.itemId),
              AssistantReceiptLink.revision(action.revision) else { throw AssistantError.stale }
        do {
            let body = try JSONSerialization.data(withJSONObject: ["version": 1, "key": action.idempotencyKey.uuidString,
                "revision": action.revision, "action": action.action.rawValue])
            let result = try await request("items/\(action.itemId)/actions", body: body)
            guard result.key == action.idempotencyKey.uuidString, result.requestState == "done",
                  result.item?.id == action.itemId else { throw AssistantError.unavailable }
            // If the refresh fails, the model keeps the exact request; replay is idempotent.
            return try await load()
        } catch AccessError.revoked { return revokedSnapshot() }
    }

    func answer(_ approval: AssistantApproval, approve: Bool) async throws -> AssistantSnapshot {
        guard AssistantReceiptLink.identifier(approval.id) else { throw AssistantError.stale }
        do {
            let body = try JSONSerialization.data(withJSONObject: ["version": 1, "decision": approve ? "approve" : "deny"])
            let result = try await request("approvals/\(approval.id)", body: body)
            guard result.id == approval.id, result.state == (approve ? "approved" : "denied") else { throw AssistantError.unavailable }
            return try await load()
        } catch AccessError.revoked { return revokedSnapshot() }
    }

    func resolve(_ link: AssistantReceiptLink) async throws -> AssistantItem {
        guard link.macId == grant.macId else { throw AssistantError.stale }
        let result = try await request("receipts/\(link.receiptId)", revision: link.revision)
        guard result.receipt?.id == link.receiptId, result.receipt?.revision == link.revision,
              let item = result.item, result.receipt?.itemId == item.id else { throw AssistantError.stale }
        return try item.projection()
    }

    private enum AccessError: Error { case revoked }
    private func revokedSnapshot() -> AssistantSnapshot {
        AssistantSnapshot(macId: grant.macId, macName: macName, updatedAt: .now, staleAt: .distantPast,
            plan: nil, todayItemIds: [], sourceHealth: [], items: [], availability: .revoked)
    }
    private func request(_ path: String, revision: String? = nil, body: Data? = nil) async throws -> Envelope {
        guard !invalidated, authorized(), (AssistantGrant.secureOrigin(grant.origin)
                || (syntheticLoopback && grant.origin.scheme == "http" && grant.origin.host == "127.0.0.1"))
        else { throw AccessError.revoked }
        var c = URLComponents(url: grant.origin.appendingPathComponent("api/mobile-assistant/v1/macs/\(grant.macId)/\(path)"), resolvingAgainstBaseURL: false)!
        c.queryItems = revision.map { [URLQueryItem(name: "revision", value: $0)] }
        var req = URLRequest(url: c.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = body == nil ? "GET" : "POST"; req.httpBody = body
        req.setValue("Bearer \(grant.token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.data(for: req, delegate: MobileAssistantNoRedirect())
        guard !invalidated, authorized() else { throw AccessError.revoked }
        guard let http = response as? HTTPURLResponse, http.url == req.url else { throw AssistantError.unavailable }
        if http.statusCode == 401 { revoked(); throw AccessError.revoked }
        if http.statusCode == 404 || http.statusCode == 409 { throw AssistantError.stale }
        guard http.statusCode == 200 else { throw AssistantError.unavailable }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.version == 1, envelope.macId == grant.macId else { throw AssistantError.unavailable }
        return envelope
    }
}

private final class MobileAssistantNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
