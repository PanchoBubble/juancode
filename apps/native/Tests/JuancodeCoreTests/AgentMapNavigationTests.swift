import Foundation
import Testing
@testable import JuancodeCore

/// Map selection and navigation (juancode-l4im.6): an open owner request is never filtered
/// out of what the map keeps reachable by spotlight, scope or zoom.
@Suite struct AgentMapNavigationTests {
    private func meta(_ id: String, _ status: SessionStatus = .running, parent: String? = nil,
                      successorOf: String? = nil, at: Int) -> SessionMeta {
        SessionMeta(id: id, provider: .claude, cwd: "/tmp", title: id, status: status, exitCode: status == .exited ? 0 : nil,
                    createdAt: at, updatedAt: at, cliSessionId: nil, skipPermissions: false,
                    worktreePath: nil, usage: nil, dormant: false, parentSessionId: parent,
                    successorOf: successorOf)
    }

    @Test func anOpenRequestIsNeverFilteredOutBySpotlightScopeOrZoom() {
        // A chain with a lead, a nested dispatcher and a handed-over asker, plus an
        // unchained terminal prompt: a question asked by `old` before `new` took its seat.
        let rows = [meta("lead", at: 1), meta("sub", parent: "lead", at: 2), meta("old", .exited, parent: "sub", at: 3),
                    meta("new", parent: "sub", successorOf: "old", at: 4), meta("kid", parent: "lead", at: 5),
                    meta("solo", at: 6)]
        let chain = Chain(slug: "c", members: ["lead", "sub", "old", "new", "kid"].map {
            ChainMember(kind: .session, ref: $0, role: $0 == "lead" ? "orchestrator" : nil)
        })
        let map = AgentMap.build(sessions: rows, activities: ["lead": .busy, "sub": .busy, "new": .busy, "kid": .idle,
                                                              "solo": .waitingInput],
                                 chains: ChainBook([chain]), handoffs: [], trackedPrs: [], questionAskers: ["old"])
        let asks = MapAttention.requests(map).map(\.id)
        #expect(Set(asks) == ["new", "solo"])

        // Scope: from wherever the selection is, every request stays the same set.
        let nav = MapNavigation(map)
        #expect(nav.crumb("new") == ["c", "sub", "new"])
        #expect(nav.dispatcher(of: "new") == "sub" && nav.sibling(of: "sub", step: 1) == "kid")

        // Keyboard (juancode-l4im.15): Tab reaches every request before any other pebble,
        // visits each pebble once, and leaves the map past either end.
        let order = MapAttention.tabOrder(map)
        #expect(Set(order.prefix(asks.count)) == Set(asks) && Set(order) == Set(map.sessions.map(\.id)) && order.count == Set(order).count)
        var walked: [String] = []
        var at = MapAttention.tab(from: nil, in: order, back: false)
        while let id = at { walked.append(id); at = MapAttention.tab(from: id, in: order, back: false) }
        #expect(walked == order)
        #expect(MapAttention.tab(from: nil, in: order, back: true) == order.last)
        #expect(MapAttention.tab(from: order.first, in: order, back: true) == nil)

        // Spotlight and zoom: every request is either on screen and unfaded, or has an edge chip.
        let ids = map.sessions.map(\.id)
        let viewports: [Set<String>] = [[], Set(ids), ["lead"], ["new"], ["solo", "kid"]]
        for spotlight in [nil] + MapState.allCases {
            for shown in viewports {
                let chips = Set(MapAttention.offscreen(map, onScreen: shown.contains).map(\.id))
                for id in asks {
                    let status = map.sessions.first { $0.id == id }!.status.state
                    let seen = shown.contains(id) && !MapAttention.faded(status, spotlight: spotlight)
                    #expect(seen || chips.contains(id), "request \(id) unreachable: spotlight \(String(describing: spotlight)), shown \(shown)")
                }
            }
        }
    }
}
