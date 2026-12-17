import Foundation

/// One card per top-level swarm, irrespective of the projects its sessions work in.
public enum DenseMapList {
    public struct Card: Identifiable, Equatable, Sendable {
        public var id: String
        public var title: String
        public var chain: String?
        public var sessions: [MapSession]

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
        return map.chains.map { Card(id: "swarm:\($0.slug)", title: $0.name, chain: $0.slug, sessions: flatten($0)) }
            + map.unchained.map { Card(id: "session:\($0.id)", title: $0.title, sessions: flatten($0)) }
    }

    /// Reserve the lead's 22pt circle and the progress chip before fitting 14pt children.
    public static func fits(sessionCount: Int, width: Double, progressWidth: Double) -> Bool {
        sessionCount <= 1 || 22 + Double(sessionCount - 1) * 17 + 6 + progressWidth <= width
    }
}
