import Foundation

@MainActor
private final class UncertainService: AssistantService {
    let fixture: FixtureAssistantService
    var requests: [AssistantActionRequest] = []
    var loseResponse = true
    var revoked = false
    var failLoad = false
    init(now: Date) { fixture = FixtureAssistantService(now: { now }) }
    func load() async throws -> AssistantSnapshot {
        if failLoad { throw AssistantError.unavailable }
        var snapshot = try await fixture.load()
        if revoked { snapshot.availability = .revoked }
        return snapshot
    }
    func apply(_ request: AssistantActionRequest) async throws -> AssistantSnapshot {
        requests.append(request)
        let result = try await fixture.apply(request)
        if loseResponse { loseResponse = false; throw AssistantError.unavailable }
        return result
    }
}

@MainActor
private final class SuspendedService: AssistantService {
    var continuation: CheckedContinuation<AssistantSnapshot, Never>?
    var started: CheckedContinuation<Void, Never>?
    func waitUntilLoading() async {
        if continuation != nil { return }
        await withCheckedContinuation { started = $0 }
    }
    func load() async throws -> AssistantSnapshot {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            started?.resume(); started = nil
        }
    }
    func apply(_ request: AssistantActionRequest) async throws -> AssistantSnapshot { throw AssistantError.unavailable }
}

@main
struct AssistantCheck {
    @MainActor static func main() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let fixture = FixtureAssistantService(now: { now })
        let initial = try await fixture.load()
        assert(initial.synthetic && initial.todayItemIds == ["checklist", "proposal"])
        assert(initial.visibleItems.count == 3 && !initial.sourceHealth.isEmpty)
        assert(initial.items[0].dueAt == now.addingTimeInterval(1800))
        assert(initial.items[1].proposal != nil && initial.items[1].dueAt == nil)
        let model = AssistantModel(service: fixture)
        await model.refresh()
        await model.act(.snooze, on: initial.items[0], now: now)
        let snoozed = model.snapshot!.items[0]
        assert(snoozed.state == .snoozed && snoozed.snoozedUntil == now.addingTimeInterval(3600))
        assert(snoozed.revision != "1" && model.error == nil)
        await model.act(.done, on: initial.items[0], now: now)
        assert(model.error != nil && model.snapshot!.items[0] == snoozed)
        await model.act(.done, on: snoozed, now: now)
        assert(model.snapshot!.items[0].state == .done && model.snapshot!.visibleItems.count == 2)
        await model.act(.dismiss, on: initial.items[1], now: now)
        assert(model.snapshot!.items[1].state == .dismissed && model.snapshot!.visibleItems.count == 1)

        for availability in AssistantSnapshot.Availability.allCases where availability != .available {
            let unavailable = AssistantModel(service: FixtureAssistantService(availability: availability, now: { now }))
            await unavailable.refresh()
            await unavailable.act(.done, on: initial.items[0], now: now)
            assert(unavailable.error != nil && unavailable.pendingRequest == nil)
            if availability == .revoked || availability == .unpaired {
                assert(unavailable.snapshot!.items.isEmpty && unavailable.snapshot!.plan == nil)
            }
        }
        let stale = AssistantModel(service: FixtureAssistantService(stale: true, now: { now }))
        await stale.refresh()
        await stale.act(.done, on: initial.items[0], now: now)
        assert(stale.error != nil && stale.snapshot!.items[0].state == .pending)
        let empty = try await FixtureAssistantService(empty: true, now: { now }).load()
        assert(empty.visibleItems.isEmpty && empty.plan == nil && empty.todayItemIds.isEmpty)

        let idempotent = FixtureAssistantService(now: { now })
        let request = AssistantActionRequest(macId: initial.macId, itemId: initial.items[0].id,
                                             revision: "1", action: .done, idempotencyKey: UUID())
        let first = try await idempotent.apply(request)
        let retry = try await idempotent.apply(request)
        assert(first.items == retry.items && retry.items[0].revision != "1")
        let invalid = [
            AssistantActionRequest(macId: "other-mac", itemId: "proposal", revision: "1", action: .done, idempotencyKey: UUID()),
            AssistantActionRequest(macId: initial.macId, itemId: "proposal", revision: "99", action: .done, idempotencyKey: UUID()),
            AssistantActionRequest(macId: initial.macId, itemId: "proposal", revision: "1", action: .done, idempotencyKey: request.idempotencyKey)
        ]
        for bad in invalid {
            do { _ = try await idempotent.apply(bad); assertionFailure("Accepted wrong Mac/revision/reused key") }
            catch { assert(error is AssistantError) }
        }

        // Lost ACK: preserve the exact key and do not accept a different action while uncertain.
        let uncertain = UncertainService(now: now)
        let retryModel = AssistantModel(service: uncertain)
        await retryModel.refresh()
        await retryModel.act(.done, on: initial.items[0], now: now)
        let key = retryModel.pendingRequest!.idempotencyKey
        assert(retryModel.snapshot!.availability == .offline)
        // Reconnection can still return the pre-action snapshot (a stale cache).
        uncertain.failLoad = true
        await retryModel.refresh()
        assert(retryModel.snapshot!.availability == .offline && retryModel.pendingRequest?.idempotencyKey == key)
        uncertain.failLoad = false
        // Reconcile the same key even when the authoritative item has already changed.
        await retryModel.refresh()
        assert(retryModel.snapshot!.items[0].state == .done && retryModel.pendingRequest?.idempotencyKey == key)
        await retryModel.act(.dismiss, on: initial.items[1], now: now)
        assert(uncertain.requests.count == 1)
        await retryModel.retryPending(now: now)
        assert(uncertain.requests.count == 2 && uncertain.requests[0] == uncertain.requests[1])
        assert(retryModel.pendingRequest == nil && retryModel.snapshot!.items[0].revision != "1")
        uncertain.loseResponse = true
        await retryModel.act(.done, on: initial.items[1], now: now)
        assert(retryModel.pendingRequest != nil)
        uncertain.revoked = true
        await retryModel.refresh()
        assert(retryModel.snapshot!.items.isEmpty && retryModel.snapshot!.plan == nil && retryModel.pendingRequest == nil)

        // Revocation/unpair while a read is in flight must never restore private cached data.
        let suspended = SuspendedService()
        let invalidated = AssistantModel(service: suspended)
        let loading = Task { await invalidated.refresh() }
        await suspended.waitUntilLoading()
        invalidated.invalidate()
        suspended.continuation!.resume(returning: initial)
        await loading.value
        assert(invalidated.snapshot == nil && invalidated.pendingRequest == nil)

        let unavailable = AssistantModel()
        await unavailable.refresh()
        assert(unavailable.snapshot!.availability == .unavailable && unavailable.snapshot!.items.isEmpty)
        print("Assistant fixture checks passed: safe actions, revisions, Mac identity, retries, stale/offline/revoked/empty")
    }
}
