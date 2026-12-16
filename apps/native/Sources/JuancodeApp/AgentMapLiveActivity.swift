import SwiftUI
import JuancodeCore
import JuancodeWire

/// The latest tool of each session the map shows. The daemon pushes a session's recent rows as
/// they move (`toolRecords`, juancode-m3mt.21); a session nothing was pushed for yet is read once.
@MainActor @Observable final class AgentMapLiveActions {
    /// Each session's recent rows, as the last push or read gave them.
    private(set) var records: [String: [MapCurrentAction.Record]] = [:]
    /// When the rows last moved.
    private(set) var readAt = Date()

    /// The session's latest tool; `live`: it is working right now.
    func action(_ id: String, live: Bool) -> MapCurrentAction? {
        records[id].flatMap { MapCurrentAction.from($0, live: live) }
    }

    /// A push or a read answered: keep it only when it moved, so an equal push redraws nothing.
    func apply(_ id: String, _ rows: [MapCurrentAction.Record]) {
        guard records[id] != rows else { return }
        records[id] = rows
        readAt = Date()
    }

    /// Forget every row: a map that stops following pushes must not trust what it kept.
    func reset() { if !records.isEmpty { records = [:] } }
}

enum AgentMapLiveStrip {
    nonisolated static let height: CGFloat = 34
}
