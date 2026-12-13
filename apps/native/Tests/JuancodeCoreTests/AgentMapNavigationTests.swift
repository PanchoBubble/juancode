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

    /// Find (juancode-l4im.26): a request outranks a plain session, chains and PRs follow.
    @Test func findPutsRequestsFirstAndMatchesChainsAndPrs() {
        let rows = [meta("Relay lead", at: 1), meta("Retry limit", parent: "Relay lead", at: 2), meta("Relay solo", at: 3)]
        let chain = Chain(slug: "relay", members: ["Relay lead", "Retry limit"].map { ChainMember(kind: .session, ref: $0, role: nil) })
        let map = AgentMap.build(sessions: rows, activities: ["Relay lead": .busy, "Retry limit": .busy, "Relay solo": .waitingInput],
                                 chains: ChainBook([chain]), handoffs: [], trackedPrs: [], questionAskers: [])
        let prs = [(id: "o/r#418", number: 418, title: "Relay retries")]
        let hits = MapFind.hits("relay", map: map, prs: prs)
        #expect(hits.first == .session(id: "Relay solo", title: "Relay solo"))
        #expect(hits.contains(.session(id: "Relay lead", title: "Relay lead")))
        #expect(hits.contains(.chain(slug: "relay", name: "relay")) && hits.last == .pr(id: "o/r#418", number: 418, title: "Relay retries"))
        #expect(MapFind.hits("#418", map: map, prs: prs) == [.pr(id: "o/r#418", number: 418, title: "Relay retries")])
        #expect(MapFind.hits("  ", map: map, prs: prs).isEmpty)
    }

    /// Find (juancode-l4im.47): a finished session kept off the field is still found by title,
    /// after everything on the field, as a History hit (it has no pebble to travel to).
    @Test func findReachesSessionsKeptOffTheField() {
        let rows = [meta("Relay lead", at: 1), meta("Relay old", .exited, at: 2)]
        let map = AgentMap.build(sessions: rows, activities: ["Relay lead": .busy], chains: ChainBook([]), handoffs: [],
                                 trackedPrs: [], questionAskers: [])
        #expect(map.hidden.map(\.id) == ["Relay old"])
        #expect(MapFind.hits("relay", map: map, prs: []) == [.session(id: "Relay lead", title: "Relay lead"),
                                                             .offMap(id: "Relay old", title: "Relay old")])
    }

    /// ⌘K (juancode-l4im.63): on the map every hit kind is a row; elsewhere only chains and
    /// PRs join, since the palette already lists sessions.
    @Test func paletteListsEveryKindOnTheMapAndOnlyChainsAndPrsElsewhere() {
        let rows = [meta("Relay lead", at: 1), meta("Relay old", .exited, at: 2)]
        let chain = Chain(slug: "relay", members: [ChainMember(kind: .session, ref: "Relay lead", role: nil)])
        let map = AgentMap.build(sessions: rows, activities: ["Relay lead": .busy], chains: ChainBook([chain]), handoffs: [],
                                 trackedPrs: [], questionAskers: [])
        let prs = [(id: "o/r#418", number: 418, title: "Relay retries")]
        let onMap = MapFind.paletteHits("relay", map: map, prs: prs, onMap: true)
        #expect(onMap.map(\.kind) == ["Session", "Chain", "PR", "History"])
        #expect(Set(onMap.compactMap(\.sessionId)) == ["Relay lead", "Relay old"])
        #expect(Set(onMap.map(\.id)).count == onMap.count)
        #expect(MapFind.paletteHits("relay", map: map, prs: prs, onMap: false).map(\.kind) == ["Chain", "PR"])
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
