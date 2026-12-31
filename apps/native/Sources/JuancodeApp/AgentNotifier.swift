import AppKit
import JuancodeCore
import OSLog
import UserNotifications

/// Owns permission, per-session coalescing, and click-through for native alerts.
/// All delivery state is confined to the main actor; delegate callbacks hop here.
@MainActor
final class AgentNotifier: NSObject, UNUserNotificationCenterDelegate {
    var onSelect: (@MainActor @Sendable (String) -> Void)?
    /// An approval banner's Approve/Deny button: (approval id, "approve" | "deny").
    var onApprovalAnswer: (@MainActor @Sendable (String, String) -> Void)?

    private let assistantAllowed: @MainActor () async -> Bool
    private let assistantSubmit: @MainActor (UNNotificationRequest) async throws -> Void
    private let defaults: UserDefaults
    private let responseKey = "assistant.notification.responses.v1"
    private let authorize: @MainActor () async throws -> Bool
    private let submit: @MainActor (UNNotificationRequest) -> Void
    private let remove: @MainActor (String) -> Void
    private let isInView: @MainActor () -> Bool
    /// Needs-you alerts raised while the app is in view show here instead of as a banner (juancode-jx9m.6).
    let toasts = NeedsYouToasts()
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
         isInView: @escaping @MainActor () -> Bool = { AgentNotifier.appInView() },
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
        self.isInView = isInView
        self.assistantAllowed = assistantAllowed
        self.assistantSubmit = assistantSubmit
        self.authorize = authorize
        self.submit = submit
        self.remove = remove
        super.init()
    }

    static func appInView() -> Bool {
        guard let app = NSApp else { return false }
        // canBecomeKey leaves out status-item and other chrome windows.
        let windows = app.windows.filter { $0.canBecomeKey && $0.isVisible && $0.occlusionState.contains(.visible) }
        return isAppInView(appActive: app.isActive, windows: windows.map(\.frame), screens: NSScreen.screens.map(\.frame))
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
            // Answered in the background, so the app keeps whatever view it was on.
            UNNotificationCategory(identifier: Self.approvalCategory, actions: [
                UNNotificationAction(identifier: "approve", title: "Approve", options: []),
                UNNotificationAction(identifier: "deny", title: "Deny", options: [.destructive]),
            ], intentIdentifiers: []),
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
              critical: Bool, category: String? = nil) -> Task<Void, Never> {
        // A question while the owner can see the app: our own toast, no system banner for it.
        if critical, isInView() {
            pending.removeValue(forKey: sessionId)
            remove(identifier(sessionId))
            toasts.show(.init(id: sessionId, title: title.isEmpty ? "Agent" : title, subtitle: subtitle, body: body))
            return Task {}
        }
        toasts.dismiss(sessionId) // one alert per item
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
                if let category { content.categoryIdentifier = category }
                submit(UNNotificationRequest(identifier: identifier(sessionId), content: content, trigger: nil))
            } catch {
                Self.logger.error("Notification authorization failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func clear(sessionId: String) {
        // Also invalidate an alert still waiting for the permission dialog, so
        // answering/visiting a session cannot produce a stale banner afterward.
        pending.removeValue(forKey: sessionId)
        remove(identifier(sessionId))
        toasts.dismiss(sessionId)
    }

    private func identifier(_ sessionId: String) -> String { "juancode.agent.\(sessionId)" }

    // MARK: - Router items (juancode-spvz.4)

    static let routerPrefix = "router."
    static let approvalCategory = "juancode.approval"
    private let routerKey = "router.notification.posted.v1"
    /// Item id → its session ("" for none) for every router banner up. Persisted, so a
    /// restart neither posts one twice nor forgets where its click leads.
    private var routerPosted: [String: String] {
        get { defaults.dictionary(forKey: routerKey) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: routerKey) }
    }

    /// One banner per open router item; withdrawn once the router stops listing it.
    /// `heading` gives title and subtitle, since the app knows the session titles.
    @discardableResult
    func reconcileRouter(_ items: [RouterNotice],
                         heading: (RouterNotice) -> (title: String, subtitle: String)) -> [Task<Void, Never>] {
        let before = routerPosted
        var posted = before
        let open = Set(items.map(\.id))
        for id in posted.keys where !open.contains(id) {
            clear(sessionId: Self.routerPrefix + id)
            posted[id] = nil
        }
        var tasks: [Task<Void, Never>] = []
        for item in items where posted[item.id] == nil {
            posted[item.id] = item.sessionId ?? ""
            let (title, subtitle) = heading(item)
            tasks.append(post(sessionId: Self.routerPrefix + item.id, title: title, subtitle: subtitle,
                              body: item.body, critical: item.kind != "info"))
        }
        // The 10 s poll calls this; any UserDefaults write posts didChange and re-renders every @AppStorage view.
        if posted != before { routerPosted = posted }
        return tasks
    }

    /// The session a clicked router banner is about; nil for none or another banner.
    func routerSession(_ bannerId: String) -> String? {
        guard bannerId.hasPrefix(Self.routerPrefix),
              let session = routerPosted[String(bannerId.dropFirst(Self.routerPrefix.count))],
              !session.isEmpty else { return nil }
        return session
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        if let id = response.notification.request.content.userInfo["assistantReceiptId"] as? String {
            let action = response.actionIdentifier
            await MainActor.run { receiveAssistant(id: id, action: action) }
        } else if let id = response.notification.request.content.userInfo["sessionId"] as? String {
            let action = response.actionIdentifier
            await MainActor.run {
                if ["approve", "deny"].contains(action), id.hasPrefix(AssistantModel.approvalToastPrefix) {
                    onApprovalAnswer?(String(id.dropFirst(AssistantModel.approvalToastPrefix.count)), action)
                } else { onSelect?(id) }
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }
}

/// One open item of the sidecar's notify router (`GET /api/notifications`): something
/// with no Mac banner of its own (stuck, usage, dispatch, Oracle notes).
struct RouterNotice: Decodable, Equatable, Sendable {
    let id: String
    let kind: String
    let title: String
    let body: String
    let sessionId: String?
    /// When a held item goes to Telegram (ms since epoch); for the notification center.
    let heldUntil: Double?
    enum CodingKeys: String, CodingKey { case id, kind = "class", title, body, sessionId, heldUntil }
}
