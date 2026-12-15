import Foundation

/// Read-only shape of GET /api/dispatches?scope=workspace: request truth joined to durable native
/// results. Never infer queued tickets from session activity or prompt text.
public struct WorkspaceDispatchStatus: Decodable, Equatable, Sendable {
    public struct Request: Decodable, Equatable, Sendable {
        public var project: String
        public var ticket: String?
        public var fromSessionId: String?
        public var outcome: String
        public var sessionId: String?
        public var at: Int
    }
    public struct Result: Decodable, Equatable, Sendable {
        public var ok: Bool
        public var sessionId: String?
        public var error: String?
        public var project: String? = nil
    }
    public struct Session: Decodable, Equatable, Sendable {
        public var id: String
        public var cwd: String
    }
    public var dispatchId: String
    public var request: Request?
    public var result: Result?
    public var session: Session?
}

public struct WorkspaceQueuedTicket: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case queued, assigned(String), failed(String), started
    }
    public var id: String { dispatchId }
    public var dispatchId: String
    public var key: WorkspaceTicketKey
    public var chain: String
    public var state: State
    public var at: Int
}

public enum WorkspaceDispatchQueue {
    /// Exact origin membership is authoritative, including CLI session IDs. Ambiguous
    /// membership fails closed; a matching ticket prefix never establishes a chain.
    public static func rows(_ statuses: [WorkspaceDispatchStatus], book: ChainBook,
                            sessions: [SessionMeta]) -> [WorkspaceQueuedTicket] {
        var seen: Set<String> = []
        return statuses.compactMap { status -> WorkspaceQueuedTicket? in
            guard !status.dispatchId.isEmpty, seen.insert(status.dispatchId).inserted,
                  let request = status.request, request.project.hasPrefix("/"),
                  let ticket = request.ticket, !ticket.isEmpty,
                  let origin = request.fromSessionId, !origin.isEmpty else { return nil }
            let owners = sessions.filter { $0.id == origin || $0.cliSessionId == origin }
            guard owners.allSatisfy({ $0.cwd == request.project }) else { return nil }
            let ownerIDs = Set(owners.map(\.id)).union([origin])
            let chains = book.chains.filter { chain in
                chain.isActive && chain.members.contains { $0.kind == .session && ownerIDs.contains($0.ref) }
            }
            guard chains.count == 1, let chain = chains.first else { return nil }
            let result = status.result.flatMap { $0.project == nil || $0.project == request.project ? $0 : nil }
            let assigned = sessions.first {
                $0.cwd == request.project && ($0.dispatchId == status.dispatchId
                    || $0.id == result?.sessionId || $0.id == request.sessionId)
            }?.id ?? (status.session?.cwd == request.project ? status.session?.id : nil)
            let state: WorkspaceQueuedTicket.State
            if let assigned { state = .assigned(assigned) }
            else if let result {
                if result.ok, let id = result.sessionId { state = .assigned(id) }
                else { state = result.ok ? .started : .failed(result.error ?? "Dispatch failed") }
            } else if request.outcome == "queued", request.sessionId == nil { state = .queued }
            else if request.outcome == "rejected" { state = .failed("Dispatch rejected") }
            else if let id = request.sessionId { state = .assigned(id) }
            else { state = .started }
            return WorkspaceQueuedTicket(dispatchId: status.dispatchId,
                key: WorkspaceTicketKey(project: request.project, ticket: ticket),
                chain: chain.slug, state: state, at: request.at)
        }.sorted { ($0.at, $0.dispatchId) < ($1.at, $1.dispatchId) }
    }
}
