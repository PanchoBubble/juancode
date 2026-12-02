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
    @ObservationIgnored private let service: any AssistantService

    init(service: any AssistantService = FixtureAssistantClient()) { self.service = service }
    var activeItems: [AssistantItem] {
        snapshot?.items.filter { !["dismissed", "completed"].contains($0.state) } ?? []
    }
    var orderedItems: [AssistantItem] {
        snapshot?.brief?.itemIds.compactMap { id in activeItems.first { $0.id == id } } ?? []
    }
    var stale: Bool {
        guard let value = snapshot?.brief?.generatedAt,
              let date = ISO8601DateFormatter().date(from: value) else { return false }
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
            case let .message(_, text): if draft == text { draft = "" }
            default: break
            }
            notice = "Fixture action saved locally."
        } catch { self.error = error.localizedDescription }
    }
    func send() async {
        guard let id = snapshot?.conversationId, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        await perform(.message(conversationId: id, text: draft))
    }
}
