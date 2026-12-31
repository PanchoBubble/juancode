import Foundation
import JuancodeCore
import Testing
import UserNotifications
@testable import JuancodeApp

@Suite @MainActor struct AgentNotifierTests {
    @MainActor final class Delivery {
        var permission: CheckedContinuation<Bool, Never>?
        var requested: CheckedContinuation<Void, Never>?
        var requests: [UNNotificationRequest] = []
        var removed: [String] = []
        var authorizationCount = 0

        func notifier() -> AgentNotifier {
            AgentNotifier(authorize: {
                self.authorizationCount += 1
                return await withCheckedContinuation { continuation in
                    self.permission = continuation
                    self.requested?.resume()
                    self.requested = nil
                }
            }, submit: { self.requests.append($0) }, remove: { self.removed.append($0) })
        }

        func waitForPermissionRequest() async {
            if permission != nil { return }
            await withCheckedContinuation { requested = $0 }
        }
    }

    @Test func firstQuestionWaitsForPermission() async throws {
        let delivery = Delivery()
        let notifier = delivery.notifier()
        let task = notifier.post(sessionId: "question", title: "Agent", subtitle: "repo",
                                 body: "Waiting for your input", critical: true)
        await delivery.waitForPermissionRequest()
        #expect(delivery.requests.isEmpty)
        delivery.permission?.resume(returning: true)
        await task.value
        let request = try #require(delivery.requests.first)
        #expect(request.identifier == "juancode.agent.question")
        #expect(request.content.userInfo["sessionId"] as? String == "question")
        #expect(request.content.interruptionLevel == .timeSensitive)
        #expect(request.content.sound == .default)
    }

    @Test func deniedPermissionDoesNotSubmit() async {
        let delivery = Delivery()
        let notifier = delivery.notifier()
        let task = notifier.post(sessionId: "a", title: "Agent", subtitle: "", body: "Question", critical: true)
        await delivery.waitForPermissionRequest()
        delivery.permission?.resume(returning: false)
        await task.value
        #expect(delivery.requests.isEmpty)
    }

    @Test func viewingSessionDuringPermissionDialogCancelsAlert() async {
        let delivery = Delivery()
        let notifier = delivery.notifier()
        let task = notifier.post(sessionId: "a", title: "Agent", subtitle: "", body: "Question", critical: true)
        await delivery.waitForPermissionRequest()
        notifier.clear(sessionId: "a")
        delivery.permission?.resume(returning: true)
        await task.value
        #expect(delivery.requests.isEmpty)
        #expect(delivery.removed == ["juancode.agent.a"])
    }

    @Test func newerQuestionReplacesPendingTurnEnd() async {
        let delivery = Delivery()
        let notifier = delivery.notifier()
        let old = notifier.post(sessionId: "a", title: "Agent", subtitle: "", body: "Done", critical: false)
        await delivery.waitForPermissionRequest()
        let new = notifier.post(sessionId: "a", title: "Agent", subtitle: "", body: "Question", critical: true)
        delivery.permission?.resume(returning: true)
        await old.value
        await new.value
        #expect(delivery.authorizationCount == 1)
        #expect(delivery.requests.map { $0.content.body } == ["Question"])
    }

    @Test func routerItemBannersOnceAcrossRestartsAndIsWithdrawnWhenClosed() async throws {
        let defaults = try #require(UserDefaults(suiteName: "router-\(UUID().uuidString)"))
        var submitted: [UNNotificationRequest] = []
        var removed: [String] = []
        func launch() -> AgentNotifier {
            AgentNotifier(authorize: { true }, submit: { submitted.append($0) },
                          remove: { removed.append($0) }, defaults: defaults)
        }
        let ask = RouterNotice(id: "q1", kind: "blocking", title: "Question for you", body: "slot-03 or main?",
                               sessionId: "s1", heldUntil: nil)
        let heading: (RouterNotice) -> (title: String, subtitle: String) = { ($0.title, "") }

        for task in launch().reconcileRouter([ask], heading: heading) { await task.value }
        let request = try #require(submitted.first)
        #expect(request.identifier == "juancode.agent.router.q1")
        #expect(request.content.interruptionLevel == .timeSensitive)

        let relaunched = launch() // same item still open after an app restart: no second banner
        for task in relaunched.reconcileRouter([ask], heading: heading) { await task.value }
        #expect(submitted.count == 1)
        #expect(relaunched.routerSession("juancode.agent.router.q1") == nil)
        #expect(relaunched.routerSession("router.q1") == "s1")

        relaunched.reconcileRouter([], heading: heading) // answered on the phone
        #expect(removed == ["juancode.agent.router.q1"])
        #expect(relaunched.routerSession("router.q1") == nil)
    }

    /// Counts writes: every real UserDefaults write posts didChange and re-renders each @AppStorage view.
    final class CountingDefaults: UserDefaults {
        var writes = 0
        override func set(_ value: Any?, forKey key: String) { writes += 1; super.set(value, forKey: key) }
    }

    @Test func unchangedRouterPollDoesNotWriteDefaults() async throws {
        let defaults = try #require(CountingDefaults(suiteName: "router-\(UUID().uuidString)"))
        let notifier = AgentNotifier(authorize: { true }, submit: { _ in }, remove: { _ in }, defaults: defaults)
        let ask = RouterNotice(id: "q1", kind: "blocking", title: "Question", body: "?",
                               sessionId: "s1", heldUntil: nil)
        let heading: (RouterNotice) -> (title: String, subtitle: String) = { ($0.title, "") }

        notifier.reconcileRouter([], heading: heading) // empty router: nothing to record
        #expect(defaults.writes == 0)
        for task in notifier.reconcileRouter([ask], heading: heading) { await task.value }
        let afterPost = defaults.writes
        #expect(afterPost >= 1)
        notifier.reconcileRouter([ask], heading: heading) // the 10 s poll, nothing changed
        #expect(defaults.writes == afterPost)
        notifier.reconcileRouter([], heading: heading) // answered: one write
        #expect(defaults.writes == afterPost + 1)
    }

    /// juancode-q5kn.4: active is not the same as visible. Frames are OmniWM's, as observed.
    @Test func inViewNeedsAnActiveAppAndAWindowOnAScreen() {
        let screens = [CGRect(x: 0, y: 0, width: 1728, height: 1117), CGRect(x: -2560, y: -323, width: 2560, height: 1440)]
        let shown = CGRect(x: -2544, y: 0, width: 2540, height: 1398)
        let parked = CGRect(x: -5099, y: 0, width: 2540, height: 1398) // 1 pt sliver left on screen
        #expect(isAppInView(appActive: true, windows: [parked, shown], screens: screens))
        #expect(!isAppInView(appActive: true, windows: [parked], screens: screens))
        #expect(!isAppInView(appActive: true, windows: [], screens: screens))
        #expect(!isAppInView(appActive: false, windows: [shown], screens: screens))
    }

    /// juancode-jx9m.6: a question while the app is frontmost is our toast, never also a banner.
    @Test func frontmostQuestionToastsInsteadOfBanner() async {
        var frontmost = true
        var requests: [UNNotificationRequest] = []
        let notifier = AgentNotifier(authorize: { true }, submit: { requests.append($0) }, remove: { _ in },
                                     isInView: { frontmost })
        await notifier.post(sessionId: "a", title: "Agent", subtitle: "repo", body: "Which branch?", critical: true).value
        #expect(requests.isEmpty)
        #expect(notifier.toasts.items.map(\.id) == ["a"])
        notifier.clear(sessionId: "a") // answered elsewhere: the toast goes too
        #expect(notifier.toasts.items.isEmpty)

        frontmost = false // in the background: today's banner
        await notifier.post(sessionId: "b", title: "Agent", subtitle: "", body: "Q", critical: true).value
        #expect(requests.map(\.identifier) == ["juancode.agent.b"])
        #expect(notifier.toasts.items.isEmpty)
    }
}
