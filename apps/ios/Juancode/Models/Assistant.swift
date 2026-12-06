import Foundation
import Observation

// View projections; opaque wire revisions must survive retries without conversion.
struct AssistantItem: Identifiable, Equatable {
    let id: String
    var revision: String
    let title: String
    let whyNow: String
    let dueAt: Date?
    let sharedEvidence: [String]
    let proposal: String?
    var state: State = .pending
    var snoozedUntil: Date?
    var actions: [AssistantAction] = [.snooze, .done, .dismiss]
    var canReview = false

    enum State: String { case pending, snoozed, done, dismissed }
}

/// A trust-gate approval, minimized for the phone: tool and a short summary, never the args.
struct AssistantApproval: Identifiable, Equatable {
    let id: String
    let tool: String
    let summary: String
}

struct AssistantSnapshot {
    let macId: String
    let macName: String
    var updatedAt: Date
    let staleAt: Date
    let plan: String?
    let todayItemIds: [String]
    let sourceHealth: [String]
    var items: [AssistantItem]
    var approvals: [AssistantApproval] = []
    var availability: Availability = .available
    var synthetic = false

    enum Availability: String, CaseIterable {
        case available, offline, unavailable, unpaired, revoked
        var title: String {
            switch self {
            case .available: "Assistant"
            case .offline: "Mac unreachable"
            case .unavailable: "Assistant unavailable"
            case .unpaired: "No Mac paired"
            case .revoked: "Not authorized"
            }
        }
        var guidance: String {
            switch self {
            case .available: ""
            case .offline: "Reconnect to this Mac to update saved content or take actions."
            case .unavailable: "Set up Assistant and phone access on your Mac."
            case .unpaired: "Pair with your Mac to access Assistant."
            case .revoked: "Phone access was revoked. Authorize this phone again on your Mac."
            }
        }
    }

    func canAct(at now: Date) -> Bool { availability == .available && now < staleAt }
    var visibleItems: [AssistantItem] {
        items.filter { $0.state == .pending || $0.state == .snoozed }
    }
}

enum AssistantAction: String { case snooze, done, dismiss }

struct AssistantActionRequest: Equatable {
    let macId: String
    let itemId: String
    let revision: String
    let action: AssistantAction
    let idempotencyKey: UUID
}

@MainActor
protocol AssistantService {
    func load() async throws -> AssistantSnapshot
    func apply(_ request: AssistantActionRequest) async throws -> AssistantSnapshot
    func answer(_ approval: AssistantApproval, approve: Bool) async throws -> AssistantSnapshot
}

extension AssistantService {
    func answer(_ approval: AssistantApproval, approve: Bool) async throws -> AssistantSnapshot { throw AssistantError.unavailable }
}

enum AssistantError: LocalizedError {
    case unavailable, stale
    var errorDescription: String? {
        switch self {
        case .unavailable: "Assistant is unavailable. Reconnect and refresh before taking an action."
        case .stale: "This item is no longer current. Refresh and review it again."
        }
    }
}

@MainActor @Observable
final class AssistantModel {
    private(set) var snapshot: AssistantSnapshot?
    private(set) var busy = false
    private(set) var error: String?
    // Keep an uncertain request intact. The transport must reconcile/retry this same key, never dispatch.
    private(set) var pendingRequest: AssistantActionRequest?
    @ObservationIgnored private let service: any AssistantService

    init(service: any AssistantService = UnavailableAssistantService()) { self.service = service }

    private var generation = 0

    func invalidate() {
        generation += 1
        snapshot = nil
        pendingRequest = nil
        error = nil
    }

    func refresh() async {
        guard !busy else { return }
        let generation = self.generation
        busy = true
        defer { busy = false }
        do {
            let next = try await service.load()
            guard generation == self.generation else { return }
            // Authorization loss must also erase the cached item details.
            snapshot = Self.sanitized(next)
            if next.availability == .revoked || next.availability == .unpaired { pendingRequest = nil }
            error = nil
        } catch {
            guard generation == self.generation else { return }
            self.error = error.localizedDescription
            // Retain only the current Mac's in-memory snapshot, visibly offline and read-only.
            snapshot?.availability = .offline
        }
    }

    func act(_ action: AssistantAction, on item: AssistantItem, now: Date = .now) async {
        guard !busy, let snapshot, snapshot.canAct(at: now),
              snapshot.visibleItems.contains(where: { $0.id == item.id && $0.revision == item.revision && $0.actions.contains(action) }) else {
            error = AssistantError.stale.localizedDescription
            return
        }
        let request = AssistantActionRequest(macId: snapshot.macId, itemId: item.id,
                                             revision: item.revision, action: action, idempotencyKey: UUID())
        if let pendingRequest, pendingRequest.macId != request.macId || pendingRequest.itemId != request.itemId
            || pendingRequest.revision != request.revision || pendingRequest.action != request.action {
            error = "An earlier action is unresolved. Reconcile it with this Mac before taking another action."
            return
        }
        pendingRequest = pendingRequest ?? request
        await retryPending(now: now)
    }

    func retryPending(now: Date = .now) async {
        guard !busy, let request = pendingRequest, let snapshot,
              snapshot.macId == request.macId, snapshot.canAct(at: now) else { return }
        let generation = self.generation
        busy = true
        defer { busy = false }
        do {
            let next = try await service.apply(request)
            guard generation == self.generation else { return }
            guard next.macId == snapshot.macId else { throw AssistantError.stale }
            self.snapshot = Self.sanitized(next)
            pendingRequest = nil
            error = nil
        } catch {
            guard generation == self.generation else { return }
            self.error = error.localizedDescription
            if let failure = error as? AssistantError, case .stale = failure { pendingRequest = nil }
            self.snapshot?.availability = .offline
        }
    }

    /// Approve/Deny is single-use on the Mac; a lost reply is not retried, a refresh shows the outcome.
    func answer(_ approval: AssistantApproval, approve: Bool) async {
        guard !busy, let snapshot, snapshot.canAct(at: .now) else { return }
        let generation = self.generation
        busy = true
        defer { busy = false }
        do {
            let next = try await service.answer(approval, approve: approve)
            guard generation == self.generation, next.macId == snapshot.macId else { return }
            self.snapshot = Self.sanitized(next)
            error = nil
        } catch {
            guard generation == self.generation else { return }
            self.error = error.localizedDescription
        }
    }

    private static func sanitized(_ snapshot: AssistantSnapshot) -> AssistantSnapshot {
        guard snapshot.availability == .revoked || snapshot.availability == .unpaired else { return snapshot }
        return AssistantSnapshot(macId: snapshot.macId, macName: snapshot.macName,
                                 updatedAt: snapshot.updatedAt, staleAt: snapshot.staleAt,
                                 plan: nil, todayItemIds: [], sourceHealth: [], items: [],
                                 availability: snapshot.availability, synthetic: snapshot.synthetic)
    }
}

@MainActor
struct UnavailableAssistantService: AssistantService {
    var availability: AssistantSnapshot.Availability = .unavailable
    func load() async throws -> AssistantSnapshot {
        AssistantSnapshot(macId: "", macName: "No Assistant connection", updatedAt: .now,
                          staleAt: .distantPast, plan: nil, todayItemIds: [], sourceHealth: [],
                          items: [], availability: availability)
    }
    func apply(_ request: AssistantActionRequest) async throws -> AssistantSnapshot { throw AssistantError.unavailable }
}

/// Synthetic, in-memory only: no credentials, networking, URLs, terminal or agent operations.
@MainActor
final class FixtureAssistantService: AssistantService {
    private var snapshot: AssistantSnapshot
    private var applied: [UUID: AssistantActionRequest] = [:]
    private let now: () -> Date

    init(availability: AssistantSnapshot.Availability = .available, empty: Bool = false,
         stale: Bool = false, now: @escaping () -> Date = { .now }) {
        self.now = now
        let date = now()
        snapshot = AssistantSnapshot(
            macId: "fixture-mac", macName: "Example Mac", updatedAt: date.addingTimeInterval(-300),
            staleAt: stale ? date.addingTimeInterval(-1) : date.addingTimeInterval(3600),
            plan: empty ? nil : "Start with the launch checklist, then review the proposed test run. Calendar coverage is incomplete.",
            todayItemIds: empty ? [] : ["checklist", "proposal"],
            sourceHealth: ["Calendar unavailable — today's coverage is incomplete.", "Example project notes updated 5 minutes ago."],
            items: empty ? [] : [
                AssistantItem(id: "checklist", revision: "1", title: "Review the launch checklist",
                              whyNow: "The example launch review is due this afternoon.", dueAt: date.addingTimeInterval(1800),
                              sharedEvidence: ["Synthetic project note: verify the release checklist."], proposal: nil),
                AssistantItem(id: "proposal", revision: "1", title: "Review a proposed test run",
                              whyNow: "A test plan is ready for review on your Mac.", dueAt: nil,
                              sharedEvidence: [], proposal: "Ask an agent to inspect the example project's failing tests. No agent will start from this phone."),
                AssistantItem(id: "later", revision: "2", title: "Read the example handoff",
                              whyNow: "Saved for later.", dueAt: nil, sharedEvidence: [], proposal: nil,
                              state: .snoozed, snoozedUntil: date.addingTimeInterval(3600))
            ], approvals: empty ? [] : [
                AssistantApproval(id: "fixture-approval", tool: "Bash", summary: "Bash command: git push origin main")
            ], availability: availability, synthetic: true)
    }

    func load() async throws -> AssistantSnapshot { snapshot }

    func answer(_ approval: AssistantApproval, approve: Bool) async throws -> AssistantSnapshot {
        guard snapshot.canAct(at: now()), snapshot.approvals.contains(approval) else { throw AssistantError.stale }
        snapshot.approvals.removeAll { $0 == approval }
        return snapshot
    }

    func apply(_ request: AssistantActionRequest) async throws -> AssistantSnapshot {
        if let previous = applied[request.idempotencyKey] {
            guard previous == request else { throw AssistantError.stale }
            return snapshot
        }
        guard snapshot.canAct(at: now()), request.macId == snapshot.macId,
              let index = snapshot.items.firstIndex(where: { $0.id == request.itemId && $0.revision == request.revision }),
              snapshot.items[index].state == .pending || snapshot.items[index].state == .snoozed else {
            throw AssistantError.stale
        }
        switch request.action {
        case .snooze:
            snapshot.items[index].state = .snoozed
            snapshot.items[index].snoozedUntil = now().addingTimeInterval(3600)
        case .done: snapshot.items[index].state = .done; snapshot.items[index].snoozedUntil = nil
        case .dismiss: snapshot.items[index].state = .dismissed; snapshot.items[index].snoozedUntil = nil
        }
        snapshot.items[index].revision = UUID().uuidString
        snapshot.updatedAt = now()
        applied[request.idempotencyKey] = request
        return snapshot
    }
}
