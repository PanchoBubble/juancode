import Foundation

/// Only daemon-persisted completion results enter the output inbox. Questions have
/// their own lifecycle and cannot be acknowledged by an output action.
public enum OutputInbox {
    public static func scoped(_ savedResults: [AttentionItem], project: String?) -> [AttentionItem] {
        guard let project else { return savedResults }
        return savedResults.filter { $0.result?.session.cwd == project }
    }

    public static func page(_ items: [AttentionItem], index: Int, size: Int = 3) -> [AttentionItem] {
        let size = max(1, size)
        let start = min(max(0, index), max(0, (items.count - 1) / size)) * size
        return Array(items.dropFirst(start).prefix(size))
    }
}

/// A bounded Undo window reserves exact result versions before acknowledging them.
/// Persist this transaction before showing rows as read. A new result (even on the
/// same session) cannot be consumed by the original Mark all snapshot.
public struct OutputReadTransaction: Codable, Equatable, Sendable {
    public struct Version: Codable, Hashable, Sendable {
        public let id: String
        public let updatedAt: Int64
        public init(_ item: AttentionItem) {
            id = item.id
            updatedAt = item.updatedAt
        }
    }
    public let id: UUID
    public let versions: [Version]
    public let expires: Date

    public init(items: [AttentionItem], now: Date = Date(), extending previous: OutputReadTransaction? = nil) {
        id = UUID()
        let additions = items.filter(\.isUnreadResult)
        let ids = Set(additions.map(\.id))
        versions = (previous?.versions ?? []).filter { !ids.contains($0.id) }
            + additions.map(Version.init)
        expires = now.addingTimeInterval(8)
    }
    public func contains(_ item: AttentionItem) -> Bool {
        item.result != nil && versions.contains(Version(item))
    }
    public func pending(in items: [AttentionItem]) -> [AttentionItem] {
        items.filter { $0.isUnreadResult && contains($0) }
    }
}
