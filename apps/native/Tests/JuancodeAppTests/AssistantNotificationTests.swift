import Foundation
import Testing
import UserNotifications
@testable import JuancodeApp

@Suite @MainActor struct AssistantNotificationTests {
    @MainActor final class Sink {
        var requests: [UNNotificationRequest] = []
        var removed: [String] = []
        var allowed = true
        var fail = false
        func notifier(_ defaults: UserDefaults) -> AgentNotifier {
            AgentNotifier(authorize: { Issue.record("Background assistant delivery must never ask permission"); return false },
                          submit: { _ in Issue.record("Must use acknowledged assistant sink") },
                          remove: { self.removed.append($0) }, defaults: defaults,
                          assistantAllowed: { self.allowed }, assistantSubmit: {
                              if self.fail { throw AssistantFailure.invalidAction }
                              self.requests.append($0)
                          })
        }
    }
    @MainActor final class Service: AssistantService {
        var value = FixtureAssistantClient.seed
        var actions: [AssistantAction] = []
        var fail = false
        init() {
            value.notifications = [.init(id: "synthetic-receipt", itemId: "fixture-review", revision: "synthetic-revision", state: "pending", deliverable: true)]
        }
        func load() async throws -> AssistantSnapshot { value }
        func perform(_ action: AssistantAction) async throws -> AssistantSnapshot {
            if fail { throw AssistantFailure.invalidAction }
            actions.append(action)
            if case let .markRead(ids) = action {
                if ids.contains("synthetic-receipt") { value.notifications?[0].read = true }
            } else if case let .notification(_, verb, _) = action {
                if verb == "submitted" || verb == "inbox" { value.notifications?[0].state = verb }
                if verb == "read" || verb == "unread" { value.notifications?[0].read = verb == "read" }
            } else { Issue.record("Reconciliation may only read or send receipt actions") }
            value.requestState = "done"
            return value
        }
    }
    private func isolated() throws -> (String, UserDefaults) {
        let suite = "AssistantNotificationTests.\(UUID().uuidString)"
        return (suite, try #require(UserDefaults(suiteName: suite)))
    }

    @Test func historicalDesignFeedIsSeparateFromAssistant() {
        for title in ["Design canvas was updated", "Design canvas has a question for you", "Design canvas needs your review"] {
            let design = NotifyFeedEntry(id: "design", kind: "blocking", title: "Assistant", body: title + "\nReply", key: "owner:matter:old", sessionId: nil, at: 0, resolved: false)
            #expect(design.isDesignNotification)
        }
        let genuine = NotifyFeedEntry(id: "assistant", kind: "blocking", title: "Assistant", body: "Review the release\nDesign canvas was updated", key: "owner:matter:real", sessionId: nil, at: 0, resolved: false)
        #expect(!genuine.isDesignNotification)
        let session = NotifyFeedEntry(id: "session", kind: "blocking", title: "Session", body: "Design canvas was updated", key: "session:real", sessionId: "real", at: 0, resolved: false)
        #expect(!session.isDesignNotification)
    }

    @Test func unreadCountsFollowDurableReceiptsAndReadActions() async {
        let service = Service()
        let model = AssistantModel(service: service)
        await model.load()
        #expect(model.unreadNotificationCount == 1)
        service.value.notifications?[0].state = "submitted"
        await model.load()
        #expect(model.unreadNotificationCount == 1)
        await model.markAllNotificationsRead()
        #expect(service.actions == [.markRead(ids: ["synthetic-receipt"])])
        #expect(model.unreadNotificationCount == 0)
        #expect(service.value.notifications?[0].read == true)
        await model.markNotification("synthetic-receipt", read: false)
        #expect(model.unreadNotificationCount == 1)
        #expect(service.value.items.map(\.state) == FixtureAssistantClient.seed.items.map(\.state))
    }

    @Test func genericStableDeliverySurvivesLostAckAndRestartWithoutFocus() async throws {
        let (suite, defaults) = try isolated()
        defer { defaults.removePersistentDomain(forName: suite) }
        let sink = Sink(), service = Service()
        service.fail = true
        let model = AssistantModel(service: service)
        model.draft = "Owner typing"
        await model.reconcileNotifications(using: sink.notifier(defaults)) { Issue.record("Delivery stole focus") }
        let request = try #require(sink.requests.first)
        #expect(request.identifier == "juancode.assistant.synthetic-receipt")
        #expect(request.content.body == "You have an update in your assistant inbox.")
        #expect(request.content.subtitle.isEmpty)
        #expect(request.content.userInfo.count == 1)
        #expect(request.content.userInfo["assistantReceiptId"] as? String == "synthetic-receipt")
        #expect(request.content.interruptionLevel == .active)
        #expect(request.content.sound == nil)
        let restored = AssistantModel(service: service)
        service.fail = false
        await restored.reconcileNotifications(using: sink.notifier(defaults)) { Issue.record("Retry stole focus") }
        #expect(sink.requests.count == 1)
        #expect(service.value.notifications?.first?.state == "submitted")
        #expect(model.draft == "Owner typing")
    }

    @Test func deniedAndSuppressedDeliveryKeepInboxAndErrorsRetry() async throws {
        let (suite, defaults) = try isolated()
        defer { defaults.removePersistentDomain(forName: suite) }
        let sink = Sink(), service = Service()
        let model = AssistantModel(service: service)
        sink.allowed = false
        await model.reconcileNotifications(using: sink.notifier(defaults)) { Issue.record("Denied delivery stole focus") }
        #expect(sink.requests.isEmpty)
        #expect(model.activeItems.count == 3)
        #expect(service.value.notifications?.first?.state == "inbox")
        service.value.notifications?[0].state = "pending"
        sink.allowed = true; sink.fail = true
        await model.reconcileNotifications(using: sink.notifier(defaults)) { Issue.record("Failure stole focus") }
        #expect(model.error != nil)
        #expect(service.value.notifications?.first?.state == "pending")
        sink.fail = false
        await model.reconcileNotifications(using: sink.notifier(defaults)) { Issue.record("Retry stole focus") }
        #expect(sink.requests.count == 1)
        service.value.notifications = []
        await model.reconcileNotifications(using: sink.notifier(defaults)) {}
        #expect(sink.removed.contains("juancode.assistant.synthetic-receipt"))
    }

    @Test func coldClickPersistsUntilServiceAckAndOpensExactItem() async throws {
        let (suite, defaults) = try isolated()
        defer { defaults.removePersistentDomain(forName: suite) }
        let sink = Sink(), service = Service()
        let notifier = sink.notifier(defaults)
        notifier.receiveAssistant(id: "synthetic-receipt", action: UNNotificationDefaultActionIdentifier)
        service.fail = true
        await AssistantModel(service: service).reconcileNotifications(using: notifier) { Issue.record("Unacknowledged click") }
        #expect(notifier.assistantResponses.count == 1)
        let restored = sink.notifier(defaults), model = AssistantModel(service: service)
        service.fail = false
        var reveals = 0
        await model.reconcileNotifications(using: restored) { reveals += 1 }
        #expect(restored.assistantResponses.isEmpty)
        #expect(model.openedItemId == "fixture-review")
        #expect(reveals == 1)
        #expect(model.reviewingItemId == nil)
    }

    @Test func snoozeIdentitySurvivesRestartAndReviewOnlyOpensUI() async throws {
        let (suite, defaults) = try isolated()
        defer { defaults.removePersistentDomain(forName: suite) }
        let sink = Sink(), service = Service()
        let notifier = sink.notifier(defaults)
        notifier.receiveAssistant(id: "synthetic-receipt", action: "snooze")
        let first = try #require(notifier.assistantResponses.first)
        let restored = sink.notifier(defaults)
        restored.receiveAssistant(id: "synthetic-receipt", action: "snooze")
        #expect(restored.assistantResponses == [first])
        restored.acknowledgeAssistant(first)
        service.value.notifications?[0].itemId = "fixture-dispatch"
        restored.receiveAssistant(id: "synthetic-receipt", action: "review")
        let model = AssistantModel(service: service)
        await model.reconcileNotifications(using: restored) {}
        #expect(model.reviewingItemId == "fixture-dispatch")
        #expect(model.snapshot?.items.first { $0.id == "fixture-dispatch" }?.dispatchId == nil)
        #expect(service.actions.first == .notification(id: "synthetic-receipt", action: "review", until: nil))
    }

    @Test func briefToastOffersInboxLinkWithoutItemMutationButtons() async throws {
        let (suite, defaults) = try isolated()
        defer { defaults.removePersistentDomain(forName: suite) }
        let sink = Sink(), service = Service()
        service.value.notifications?[0].itemId = nil
        let notifier = sink.notifier(defaults), model = AssistantModel(service: service)
        await model.reconcileNotifications(using: notifier) {}
        #expect(sink.requests.first?.content.categoryIdentifier == "juancode.assistant.brief")
        notifier.receiveAssistant(id: "synthetic-receipt", action: UNNotificationDefaultActionIdentifier)
        var reveals = 0
        await model.reconcileNotifications(using: notifier) { reveals += 1 }
        #expect(reveals == 1)
        #expect(model.openedItemId == nil)
    }

    @Test func bellListsBriefReceiptsButNotItemOrNudgeReceipts() async throws {
        let service = Service()
        service.value.notifications = [
            .init(id: "item", itemId: "fixture-review", revision: "r", state: "pending", deliverable: true),
            .init(id: "nudge", itemId: nil, revision: "r", state: "pending", deliverable: true, title: "Ping"),
            .init(id: "brief", itemId: nil, revision: "r", state: "submitted", deliverable: true),
        ]
        let model = AssistantModel(service: service)
        await model.load()
        #expect(model.briefReceipts.map(\.id) == ["brief"])
    }

    @Test func staleClickFallsBackToInboxWithoutOpeningDismissedWork() async throws {
        let (suite, defaults) = try isolated()
        defer { defaults.removePersistentDomain(forName: suite) }
        let sink = Sink(), service = Service()
        service.value.items[0].state = "dismissed"
        service.value.notifications = []
        let notifier = sink.notifier(defaults)
        notifier.receiveAssistant(id: "synthetic-receipt", action: "open")
        let model = AssistantModel(service: service)
        var reveals = 0
        await model.reconcileNotifications(using: notifier) { reveals += 1 }
        #expect(reveals == 1)
        #expect(model.openedItemId == nil)
        #expect(model.reviewingItemId == nil)
        #expect(model.activeItems.count == 2)
    }
}

/// juancode-7xnr: a poll that began before a card action must not undo it.
@Suite @MainActor struct AssistantStaleLoadTests {
    @MainActor final class Service: AssistantService {
        var value = FixtureAssistantClient.seed
        var gate: CheckedContinuation<Void, Never>?
        var holdNextLoad = false
        func load() async throws -> AssistantSnapshot {
            let before = value
            if holdNextLoad { holdNextLoad = false; await withCheckedContinuation { gate = $0 } }
            return before
        }
        func perform(_ action: AssistantAction) async throws -> AssistantSnapshot {
            if case let .done(id) = action, let i = value.items.firstIndex(where: { $0.id == id }) { value.items[i].state = "completed" }
            return value
        }
        func resolveApproval(id: String, decision: String) async throws {}
        func approvalArgs(id: String) async throws -> String { "" }
        func activity() async throws -> [AssistantActivityEntry] { [] }
        func followGateEvents(_ onEvent: @MainActor () async -> Void) async throws {}
    }

    @Test func slowLoadStartedBeforeDoneDoesNotRestoreTheCard() async throws {
        let service = Service()
        let model = AssistantModel(service: service)
        await model.load()
        let item = try #require(model.snapshot?.items.first { $0.state != "completed" })
        service.holdNextLoad = true
        let slow = Task { await model.load() }
        while service.gate == nil { await Task.yield() }
        await model.done(item)
        service.gate?.resume()
        await slow.value
        #expect(model.snapshot?.items.first { $0.id == item.id }?.state == "completed")
    }
}
