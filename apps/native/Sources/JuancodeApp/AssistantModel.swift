import Foundation
import Observation

@MainActor @Observable final class AssistantModel {
    enum Surface: String, CaseIterable { case today = "Today", chat = "Chat", inbox = "Inbox", terminal = "Terminal" }
    var surface: Surface = .terminal
    private(set) var snapshot: AssistantSnapshot?
    private(set) var busy = false
    var error: String?
    var notice: String?
    var draft = ""
    var openedItemId: String?
    var reviewingItemId: String?
    @ObservationIgnored private var service: any AssistantService

    @ObservationIgnored var enableNotifications: (() -> Void)?

    /// Called on launch/reconnect and periodically while the native surface is mounted.
    /// Reads and receipt actions only: never refreshes a plan or invokes a model.
    func reconcileNotifications(using notifier: AgentNotifier, reveal: () -> Void) async {
        guard !fixtureMode, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            snapshot = try await service.load()
            for response in notifier.assistantResponses {
                let receipt = snapshot?.notifications?.first { $0.id == response.id }
                snapshot = try await service.perform(.notification(id: response.id, action: response.action, until: response.until))
                notifier.acknowledgeAssistant(response)
                notifier.clearAssistant(id: response.id)
                if response.action == "open" || response.action == "review" {
                    surface = .inbox
                    openedItemId = nil
                    reviewingItemId = nil
                    if snapshot?.notifications?.contains(where: { $0.id == response.id }) == true,
                       let id = receipt?.itemId, activeItems.contains(where: { $0.id == id }) {
                        openedItemId = id
                        if response.action == "review", activeItems.contains(where: { $0.id == id && $0.kind == "dispatch" }) { reviewingItemId = id }
                    }
                    reveal()
                }
            }
            notifier.reconcileAssistant(validIds: Set(snapshot?.notifications?.map(\.id) ?? []))
            for receipt in snapshot?.notifications ?? [] where receipt.state == "pending" && receipt.deliverable != false {
                let outcome = try await notifier.postAssistant(receipt)
                snapshot = try await service.perform(.notification(id: receipt.id, action: outcome, until: nil))
            }
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    init(service: any AssistantService = NativeAssistantClient()) { self.service = service }
    var fixtureMode = false
    func selectFixture(_ fixture: Bool) async {
        guard !busy else { return }
        fixtureMode = fixture
        service = fixture ? FixtureAssistantClient() : NativeAssistantClient()
        snapshot = nil; notice = nil; error = nil; draft = ""
        await load()
    }
    func refresh() async {
        if fixtureMode { await load() }
        else { await perform(.refresh(timezone: TimeZone.current.identifier)) }
    }
    func importCall() async {
        guard !fixtureMode, !busy else { return }
        do {
            guard let selection = try AssistantCallImport.select(modelProvider: "the configured constrained Claude CLI/model provider") else { return }
            let scoped = selection.url.startAccessingSecurityScopedResource()
            defer { if scoped { selection.url.stopAccessingSecurityScopedResource() } }
            UserDefaults.standard.set(selection.bookmark, forKey: "assistant.call.bookmark.\(selection.documentId)")
            await perform(.importCall(path: selection.url.path, documentId: selection.documentId, format: selection.url.pathExtension == "json" ? "transcript" : "notes"))
        } catch { self.error = error.localizedDescription }
    }
    func openEvidence(_ url: URL, documentId: String) {
        do {
            guard let bookmark = UserDefaults.standard.data(forKey: "assistant.call.bookmark.\(documentId)") else { throw AssistantFailure.invalidAction }
            try AssistantCallImport.openEvidence(url, bookmark: bookmark)
        } catch { self.error = error.localizedDescription }
    }
    var activeItems: [AssistantItem] {
        snapshot?.items.filter { !["dismissed", "completed"].contains($0.state) } ?? []
    }
    var orderedItems: [AssistantItem] {
        snapshot?.brief?.itemIds.compactMap { id in activeItems.first { $0.id == id } } ?? []
    }
    var stale: Bool {
        if snapshot?.brief?.coverage.contains(where: { $0.status == "stale" || $0.reason?.hasPrefix("Brief refresh failed") == true }) == true { return true }
        guard let value = snapshot?.brief?.generatedAt else { return false }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value) else { return false }
        return Date().timeIntervalSince(date) > 86400
    }
    func load() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do { snapshot = try await service.load(); error = nil }
        catch { self.error = error.localizedDescription }
    }
    func perform(_ action: AssistantAction) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let updated = try await service.perform(action)
            snapshot = updated
            error = nil
            switch action {
            case let .open(id): openedItemId = id
            case let .reviewDispatch(id): reviewingItemId = id
            case let .message(_, text): if draft == text && (updated.requestState == nil || updated.requestState == "done") { draft = "" }
            case let .source(kind, _, enabled, _):
                if kind == "call" && !enabled {
                    for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("assistant.call.bookmark.") { UserDefaults.standard.removeObject(forKey: key) }
                }
            default: break
            }
            notice = fixtureMode ? "Fixture action saved locally." : (updated.requestState == "interrupted" || updated.requestState == "pending" ? "Request interrupted. Reload saved state and reconcile any interrupted generation. No action was dispatched." : "Assistant state saved locally.")
        } catch { self.error = error.localizedDescription }
    }
    func send() async {
        guard let id = snapshot?.conversationId, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        await perform(.message(conversationId: id, text: draft))
    }
}
