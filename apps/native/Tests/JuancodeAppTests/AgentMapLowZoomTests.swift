@testable import JuancodeCore
import JuancodeWire

/// Shared map fixture used by DenseAgentMap tests.
enum AgentMapLowZoomTests {
    static let providers: [ProviderId] = [.claude, .codex, .opencode]

    static func session(_ id: String, _ state: MapState, children: [MapSession] = [], subchains: [MapChain] = [],
                        role: String? = nil) -> MapSession {
        var s = MapSession(id: id, seatKey: id, title: id, role: role, status: MapStatus(state: state, processGone: false),
                           predecessors: [], children: children, subchains: subchains)
        s.provider = providers[abs(id.hashValue) % providers.count]
        return s
    }

    static func chain(_ slug: String, _ name: String, workers: Int, subchains: [MapChain] = []) -> MapChain {
        let states: [MapState] = [.working, .needsYou, .idle, .working, .done]
        let ws = (1...workers).map { session("\(slug).w\($0)", states[$0 % states.count]) }
        return MapChain(slug: slug, name: name, project: "juancode",
                        roots: [session(slug, .working, children: ws, subchains: subchains, role: "orchestrator")], subchains: [])
    }

    static let map = AgentMap(chains: [
        chain("fable", "Fable Pebbles v2", workers: 4, subchains: [chain("mapfix", "Map & sidebar fixes", workers: 2)]),
        chain("epic", "Epic Coordinator", workers: 3),
        chain("drive", "Drive Redesign Followups", workers: 2),
        chain("pr29495", "PR 29495 review fixes", workers: 2),
        chain("checkout", "Checkout flow v2", workers: 3),
    ], unchained: [session("solo1", .working), session("solo2", .idle)], links: [])
}
