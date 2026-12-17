import Foundation

/// One card per top-level swarm, irrespective of the projects its sessions work in.
public enum DenseMapList {
    public struct Card: Identifiable, Equatable, Sendable {
        public var id: String
        public var title: String
        public var chain: String?
        public var sessions: [MapSession]
        public var terminalSessionId: String?

        public var finished: [MapSession] { sessions.filter { DenseMapList.isFinished($0) } }
        public var active: [MapSession] { sessions.filter { !DenseMapList.isFinished($0) } }
    }

    public static func isFinished(_ session: MapSession) -> Bool {
        session.status.state == .done || session.status.state == .exited
    }

    public static func cards(_ map: AgentMap) -> [Card] {
        func flatten(_ session: MapSession) -> [MapSession] {
            [session] + session.children.flatMap(flatten) + session.subchains.flatMap(flatten)
        }
        func flatten(_ chain: MapChain) -> [MapSession] {
            chain.roots.flatMap(flatten) + chain.subchains.flatMap(flatten)
        }
        // Search only this chain's sessions; nested chains have their own orchestrators.
        func ownSessions(_ session: MapSession) -> [MapSession] {
            [session] + session.children.flatMap(ownSessions)
        }
        let cards = map.chains.map { chain in
            let lead = chain.roots.flatMap(ownSessions).first { $0.role == "orchestrator" } ?? chain.roots.first
            return Card(id: "swarm:\(chain.slug)", title: chain.name, chain: chain.slug,
                        sessions: flatten(chain), terminalSessionId: lead?.id)
        } + map.unchained.map { Card(id: "session:\($0.id)", title: $0.title, sessions: flatten($0), terminalSessionId: $0.id) }
        // Working cards first, then the rest of the active ones, then finished; map order within a tier.
        func tier(_ card: Card) -> Int {
            if card.sessions.contains(where: { $0.status.state == .working || $0.status.state == .starting }) { return 0 }
            return card.active.isEmpty ? 2 : 1
        }
        return cards.enumerated().sorted { (tier($0.element), $0.offset) < (tier($1.element), $1.offset) }.map(\.element)
    }

    /// Reserve the lead's 22pt circle and the progress chip before fitting 14pt children.
    public static func fits(sessionCount: Int, width: Double, progressWidth: Double) -> Bool {
        sessionCount <= 1 || 22 + Double(sessionCount - 1) * 17 + 6 + progressWidth <= width
    }
}
