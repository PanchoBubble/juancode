import Foundation

/// Who a chat about a note goes to (designs/chain-notes-modal.fig, "Where the chat goes").
public enum ChainNoteTarget: Equatable, Sendable {
    case writer(String)
    /// The newest session left in the writer's context-handover line.
    case successor(String)
    /// You wrote the note: the chain's orchestrator, or its newest session without one.
    case orchestrator(String)
    case newestMember(String)
    /// Nobody is left to ask.
    case newSession

    public var sessionId: String? {
        switch self {
        case let .writer(id), let .successor(id), let .orchestrator(id), let .newestMember(id): id
        case .newSession: nil
        }
    }

    /// `session` is nil for a deleted session; `successor` is the one a session handed over to.
    public static func resolve(_ note: ChainNote, chain: Chain, session: (String) -> SessionMeta?,
                               successor: (String) -> String?) -> ChainNoteTarget {
        func newest(from id: String) -> String? {
            var current = id
            var found = session(id) == nil ? nil : id
            var seen: Set<String> = [id]
            while let next = successor(current), seen.insert(next).inserted {
                if session(next) != nil { found = next }
                current = next
            }
            return found
        }
        if note.byYou {
            let members = chain.members.filter { $0.kind == .session }
            if let id = members.filter({ $0.role == "orchestrator" }).compactMap({ newest(from: $0.ref) }).first {
                return .orchestrator(id)
            }
            let latest = members.compactMap { session($0.ref) }.max { $0.createdAt < $1.createdAt }
            return latest.map { .newestMember($0.id) } ?? .newSession
        }
        guard let id = newest(from: note.author) else { return .newSession }
        return id == note.author ? .writer(id) : .successor(id)
    }
}
