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
