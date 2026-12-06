import AppKit
import OSLog
import UserNotifications

/// Owns permission, per-session coalescing, and click-through for native alerts.
/// All delivery state is confined to the main actor; delegate callbacks hop here.
@MainActor
final class AgentNotifier: NSObject, UNUserNotificationCenterDelegate {
    var onSelect: (@MainActor @Sendable (String) -> Void)?

    private let assistantAllowed: @MainActor () async -> Bool
    private let assistantSubmit: @MainActor (UNNotificationRequest) async throws -> Void
    private let defaults: UserDefaults
    private let responseKey = "assistant.notification.responses.v1"
    private let authorize: @MainActor () async throws -> Bool
    private let submit: @MainActor (UNNotificationRequest) -> Void
    private let remove: @MainActor (String) -> Void
    private var authorizationTask: Task<Bool, Error>?
    private var pending: [String: UUID] = [:]
    nonisolated private static let logger = Logger(subsystem: "dev.juancode.app", category: "notifications")

    /// A bare `swift run` executable cannot use UserNotifications: current() traps
    /// without a bundle identifier. Keep the Dock bounce available in that case.
    private var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleIdentifier != nil else { return nil }
        return UNUserNotificationCenter.current()
    }

    override convenience init() {
        self.init(authorize: {
            guard Bundle.main.bundleIdentifier != nil else { return false }
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .notDetermined:
                return try await center.requestAuthorization(options: [.alert, .sound])
            case .authorized, .provisional: return true
            default: return false
            }
        }, submit: { request in
            guard Bundle.main.bundleIdentifier != nil else { return }
            UNUserNotificationCenter.current().add(request) { error in
                if let error { AgentNotifier.logger.error("Notification delivery failed: \(error.localizedDescription)") }
            }
        }, remove: { id in
            guard Bundle.main.bundleIdentifier != nil else { return }
            let center = UNUserNotificationCenter.current()
            center.removeDeliveredNotifications(withIdentifiers: [id])
            center.removePendingNotificationRequests(withIdentifiers: [id])
        })
    }

    /// Injectable delivery boundary for authorization and stale-alert regressions.
    init(authorize: @escaping @MainActor () async throws -> Bool,
         submit: @escaping @MainActor (UNNotificationRequest) -> Void,
         remove: @escaping @MainActor (String) -> Void,
         defaults: UserDefaults = .standard,
         assistantAllowed: @escaping @MainActor () async -> Bool = {
             guard Bundle.main.bundleIdentifier != nil else { return false }
             let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
             return status == .authorized || status == .provisional
         },
         assistantSubmit: @escaping @MainActor (UNNotificationRequest) async throws -> Void = { request in
             guard Bundle.main.bundleIdentifier != nil else { throw AssistantFailure.invalidAction }
             try await UNUserNotificationCenter.current().add(request)
         }) {
        self.defaults = defaults
        self.assistantAllowed = assistantAllowed
        self.assistantSubmit = assistantSubmit
        self.authorize = authorize
        self.submit = submit
        self.remove = remove
        super.init()
    }

    func start() {
        center?.delegate = self
        // Clicking the banner opens the item; buttons perform the other actions.
        let actions = [
            UNNotificationAction(identifier: "snooze", title: "Snooze 1 hour", options: []),
            UNNotificationAction(identifier: "done", title: "Done", options: []),
            UNNotificationAction(identifier: "dismiss", title: "Dismiss", options: []),
            UNNotificationAction(identifier: "review", title: "Review dispatch", options: [.foreground]),
        ]
        center?.setNotificationCategories([
            UNNotificationCategory(identifier: "juancode.assistant", actions: actions, intentIdentifiers: []),
            UNNotificationCategory(identifier: "juancode.assistant.brief", actions: [], intentIdentifiers: []),
        ])
    }

    /// Never asks permission or activates the app during background delivery.
    func postAssistant(_ receipt: AssistantNotificationReceipt) async throws -> String {
        let key = "assistant.notification.submitted.\(receipt.id)"
        if defaults.bool(forKey: key) { return "submitted" }
        guard await assistantAllowed() else { return "inbox" }
        let content = UNMutableNotificationContent()
        content.title = "Juancode assistant"
        // A notify_owner nudge shows its agent-written headline; briefs stay generic.
        content.body = receipt.title ?? "You have an update in your assistant inbox."
        content.categoryIdentifier = receipt.itemId == nil ? "juancode.assistant.brief" : "juancode.assistant"
        content.interruptionLevel = .active
        content.userInfo = ["assistantReceiptId": receipt.id]
        try await assistantSubmit(UNNotificationRequest(identifier: "juancode.assistant.\(receipt.id)", content: content, trigger: nil))
        defaults.set(true, forKey: key)
        return "submitted"
    }

    struct AssistantResponse: Codable, Equatable {
        var id: String
        var action: String
        var until: String?
    }
    var assistantResponses: [AssistantResponse] {
        guard let data = defaults.data(forKey: responseKey) else { return [] }
        return (try? JSONDecoder().decode([AssistantResponse].self, from: data)) ?? []
    }
    func receiveAssistant(id: String, action: String) {
        let verb = action == UNNotificationDefaultActionIdentifier ? "open" : action
        guard ["open", "review", "snooze", "done", "dismiss"].contains(verb) else { return }
        var responses = assistantResponses
        guard !responses.contains(where: { $0.id == id && $0.action == verb }) else { return }
        responses.append(.init(id: id, action: verb, until: verb == "snooze" ? FixtureAssistantClient.instant(Date().addingTimeInterval(3600)) : nil))
        defaults.set(try? JSONEncoder().encode(responses), forKey: responseKey)
        defaults.synchronize() // Flush the click queue before returning the OS response callback.
    }
    func acknowledgeAssistant(_ response: AssistantResponse) {
        defaults.set(try? JSONEncoder().encode(assistantResponses.filter { $0 != response }), forKey: responseKey)
    }
    func reconcileAssistant(validIds: Set<String>) {
        let prefix = "assistant.notification.submitted."
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            let id = String(key.dropFirst(prefix.count))
            if !validIds.contains(id) {
                clearAssistant(id: id)
                defaults.removeObject(forKey: key)
            }
        }
    }
    func clearAssistant(id: String) { remove("juancode.assistant.\(id)") }

    private func authorizationGranted() async throws -> Bool {
        if let authorizationTask { return try await authorizationTask.value }
        let task = Task { try await authorize() }
        authorizationTask = task
        defer { authorizationTask = nil }
        return try await task.value
    }

    /// Let the user grant permission before the first background question. If they
    /// previously declined, take them to macOS notification settings to enable it.
    func enableNotifications() {
        Task {
            do {
                if try await !authorizationGranted(),
                   let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings") {
                    NSWorkspace.shared.open(url)
                }
            } catch {
                Self.logger.error("Notification authorization failed: \(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    func post(sessionId: String, title: String, subtitle: String, body: String,
              critical: Bool) -> Task<Void, Never> {
        let token = UUID()
        pending[sessionId] = token
        return Task {
            defer { if pending[sessionId] == token { pending.removeValue(forKey: sessionId) } }
            do {
                // Wait for the permission dialog; never lose the first question by
                // submitting it while authorization is still undetermined.
                guard try await authorizationGranted(), pending[sessionId] == token else { return }
                let content = UNMutableNotificationContent()
                content.title = title.isEmpty ? "Agent" : title
                if !subtitle.isEmpty { content.subtitle = subtitle }
                content.body = body
                // Critical sounds need an Apple-issued entitlement. A normal sound
                // works with ordinary user permission; questions get time sensitivity.
                content.sound = .default
                content.interruptionLevel = critical ? .timeSensitive : .active
                content.userInfo = ["sessionId": sessionId]
                submit(UNNotificationRequest(identifier: identifier(sessionId), content: content, trigger: nil))
            } catch {
                Self.logger.error("Notification authorization failed: \(error.localizedDescription)")
            }
        }
    }

    func clear(sessionId: String) {
        // Also invalidate an alert still waiting for the permission dialog, so
        // answering/visiting a session cannot produce a stale banner afterward.
        pending.removeValue(forKey: sessionId)
        remove(identifier(sessionId))
    }

    private func identifier(_ sessionId: String) -> String { "juancode.agent.\(sessionId)" }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        if let id = response.notification.request.content.userInfo["assistantReceiptId"] as? String {
            let action = response.actionIdentifier
            await MainActor.run { receiveAssistant(id: id, action: action) }
        } else if let id = response.notification.request.content.userInfo["sessionId"] as? String {
            await MainActor.run { onSelect?(id) }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }
}
