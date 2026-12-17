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

    /// Find: matching chains come before matching individual sessions, then History and PRs.
    @Test func findPutsChainsBeforeSessionsAndMatchesPrs() {
        let rows = [meta("Relay lead", at: 100), meta("Retry limit", parent: "Relay lead", at: 200), meta("Relay solo", at: 300)]
        let chain = Chain(slug: "relay", createdAt: 50,
                          members: ["Relay lead", "Retry limit"].map { ChainMember(kind: .session, ref: $0, role: nil) })
        let book = ChainBook([chain])
        let map = AgentMap.build(sessions: rows, activities: ["Relay lead": .busy, "Retry limit": .busy, "Relay solo": .waitingInput],
                                 chains: book, handoffs: [], trackedPrs: [], questionAskers: [])
        let updatedAt = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.updatedAt) })
        let prs = [(id: "o/r#418", number: 418, title: "Relay retries")]
        let hits = MapFind.hits("relay", map: map, prs: prs, chains: book, sessionUpdatedAt: updatedAt)
        #expect(hits == [
            .chain(slug: "relay", name: "relay"),
            .session(id: "Relay solo", title: "Relay solo"),
            .session(id: "Relay lead", title: "Relay lead"),
            .pr(id: "o/r#418", number: 418, title: "Relay retries"),
        ])
        #expect(MapFind.hits("#418", map: map, prs: prs, chains: book, sessionUpdatedAt: updatedAt)
            == [.pr(id: "o/r#418", number: 418, title: "Relay retries")])
        // Empty / whitespace query still surfaces recent chains before sessions.
        let emptyHits = MapFind.hits("  ", map: map, prs: prs, chains: book, sessionUpdatedAt: updatedAt)
        #expect(emptyHits.first == .chain(slug: "relay", name: "relay"))
        #expect(emptyHits.dropFirst().prefix(3).map(\.id) == ["session:Relay solo", "session:Retry limit", "session:Relay lead"])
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

    /// ⌘K: chains precede sessions on-map, and elsewhere chains precede PRs (without sessions
    /// eating the limit budget).
    @Test func paletteListsChainsFirstOnMapAndElsewhere() {
        let rows = [meta("Relay lead", at: 1), meta("Relay old", .exited, at: 2)]
        let chain = Chain(slug: "relay", members: [ChainMember(kind: .session, ref: "Relay lead", role: nil)])
        let book = ChainBook([chain])
        let map = AgentMap.build(sessions: rows, activities: ["Relay lead": .busy], chains: book, handoffs: [],
                                 trackedPrs: [], questionAskers: [])
        let prs = [(id: "o/r#418", number: 418, title: "Relay retries")]
        let onMap = MapFind.paletteHits("relay", map: map, prs: prs, chains: book, onMap: true)
        #expect(onMap.map(\.kind) == ["Chain", "Session", "History", "PR"])
        #expect(Set(onMap.compactMap(\.sessionId)) == ["Relay lead", "Relay old"])
        #expect(Set(onMap.map(\.id)).count == onMap.count)
        #expect(MapFind.paletteHits("relay", map: map, prs: prs, chains: book, onMap: false).map(\.kind) == ["Chain", "PR"])
    }

    /// Chain last-use recency combines member session updatedAt across nested subchains and
    /// falls back cleanly to member addedAt, chain closedAt, and chain createdAt.
    @Test func chainLastUsedAtUsesMemberUpdatedAtSubchainsAndFallbacks() {
        let activeParent = Chain(
            slug: "parent", name: "Parent", createdAt: 100,
            members: [ChainMember(kind: .session, ref: "p-lead", addedAt: 120)]
        )
        let nestedChild = Chain(
            slug: "child", name: "Child", createdAt: 130,
            members: [ChainMember(kind: .session, ref: "c-worker", addedAt: 140)],
            parent: "parent"
        )
        let closedChain = Chain(
            slug: "closed", name: "Closed", state: .inactive, createdAt: 100, closedAt: 400,
            members: [ChainMember(kind: .session, ref: "gone-session", addedAt: 200)]
        )
        let addedOnly = Chain(
            slug: "added", name: "Added", createdAt: 100,
            members: [ChainMember(kind: .beads, ref: "jc-1", addedAt: 250)]
        )
        let createdOnly = Chain(slug: "created", name: "Created", createdAt: 180)
        // Parent cycle must still terminate.
        let cycA = Chain(slug: "cyc-a", name: "Cycle A", createdAt: 50, parent: "cyc-b")
        let cycB = Chain(slug: "cyc-b", name: "Cycle B", createdAt: 75, parent: "cyc-a")
        let book = ChainBook([activeParent, nestedChild, closedChain, addedOnly, createdOnly, cycA, cycB])
        let updatedAt = ["p-lead": 300, "c-worker": 900]

        #expect(MapFind.chainLastUsedAt(slug: "parent", chains: book, sessionUpdatedAt: updatedAt) == 900)
        #expect(MapFind.chainLastUsedAt(slug: "child", chains: book, sessionUpdatedAt: updatedAt) == 900)
        #expect(MapFind.chainLastUsedAt(slug: "closed", chains: book, sessionUpdatedAt: updatedAt) == 400)
        #expect(MapFind.chainLastUsedAt(slug: "added", chains: book, sessionUpdatedAt: updatedAt) == 250)
        #expect(MapFind.chainLastUsedAt(slug: "created", chains: book, sessionUpdatedAt: updatedAt) == 180)
        #expect(MapFind.chainLastUsedAt(slug: "cyc-a", chains: book, sessionUpdatedAt: updatedAt) == 75)
    }

    /// Chains on the map and off-map chains from ChainBook are deduped by slug and ordered
    /// by last use with deterministic tie-breaking, both for empty and filtered queries.
    @Test func chainsOrderByLastUseAndIncludeOffMapChainsDedupedBySlug() {
        let rows = [meta("lead-old", at: 200), meta("lead-new", at: 500)]
        let onMapOld = Chain(slug: "c-old", name: "Alpha old", createdAt: 100,
                             members: [ChainMember(kind: .session, ref: "lead-old", addedAt: 110)])
        let onMapNew = Chain(slug: "c-new", name: "Alpha new", createdAt: 100,
                             members: [ChainMember(kind: .session, ref: "lead-new", addedAt: 110)])
        let offMapMostRecent = Chain(slug: "c-closed", name: "Alpha closed", state: .inactive,
                                     createdAt: 100, closedAt: 800, members: [])
        // Deterministic tie-break: same lastUsedAt (300) and createdAt (300) -> slug order.
        let tieB = Chain(slug: "c-tie-b", name: "Alpha tie B", state: .inactive, createdAt: 300)
        let tieA = Chain(slug: "c-tie-a", name: "Alpha tie A", state: .inactive, createdAt: 300)
        let book = ChainBook([onMapOld, onMapNew, offMapMostRecent, tieB, tieA])
        let map = AgentMap.build(sessions: rows, activities: ["lead-old": .busy, "lead-new": .busy],
                                 chains: book, handoffs: [], trackedPrs: [], questionAskers: [])
        let updatedAt = ["lead-old": 200, "lead-new": 500]

        let empty = MapFind.paletteHits("", map: map, prs: [], chains: book, sessionUpdatedAt: updatedAt, onMap: false)
        #expect(empty == [
            .chain(slug: "c-closed", name: "Alpha closed"),
            .chain(slug: "c-new", name: "Alpha new"),
            .chain(slug: "c-tie-a", name: "Alpha tie A"),
            .chain(slug: "c-tie-b", name: "Alpha tie B"),
            .chain(slug: "c-old", name: "Alpha old"),
        ])

        let filtered = MapFind.paletteHits("alpha", map: map, prs: [], chains: book, sessionUpdatedAt: updatedAt, onMap: true)
        let chainSlugs = filtered.compactMap { hit -> String? in
            if case let .chain(slug, _) = hit { return slug }
            return nil
        }
        #expect(chainSlugs == ["c-closed", "c-new", "c-tie-a", "c-tie-b", "c-old"])
        // Off-map chain displayName closure applies only to chains not already named by the map.
        let renamed = MapFind.paletteHits("renamed", map: map, prs: [], chains: book, sessionUpdatedAt: updatedAt,
                                          chainDisplayName: { $0.slug == "c-closed" ? "Renamed closed" : $0.name },
                                          onMap: false)
        #expect(renamed == [.chain(slug: "c-closed", name: "Renamed closed")])
    }

    /// Individual sessions in ⌘K order by last use (not attention-first), preserving fuzzy
    /// filtering, while sidebar ordering functions remain attention/manual-order driven.
    @Test func jumpResultsOrderByLastUseWhileSidebarOrderIsUnchanged() {
        let candidates = [
            JumpCandidate(id: "old-waiting", title: "Auth waiting", subtitle: "repo",
                          key: SessionSortKey(attention: .waitingInput, updatedAt: 100, createdAt: 100)),
            JumpCandidate(id: "new-idle", title: "Auth idle", subtitle: "repo",
                          key: SessionSortKey(attention: .idle, updatedAt: 500, createdAt: 100)),
            JumpCandidate(id: "mid-exited", title: "Other task", subtitle: "auth-branch",
                          key: SessionSortKey(attention: .exited, updatedAt: 300, createdAt: 100)),
        ]
        #expect(jumpResults(candidates, query: "").map(\.id) == ["new-idle", "mid-exited", "old-waiting"])
        #expect(jumpResults(candidates, query: "auth").map(\.id) == ["new-idle", "mid-exited", "old-waiting"])

        // Sidebar ordering stays unchanged: waitingInput still bubbles above manual order.
        let waiting = ManualSortKey(key: SessionSortKey(attention: .waitingInput, updatedAt: 100, createdAt: 100),
                                    manualIndex: 2, id: "w")
        let idleFirst = ManualSortKey(key: SessionSortKey(attention: .idle, updatedAt: 500, createdAt: 100),
                                      manualIndex: 0, id: "i")
        #expect(manualWithBubblePrecedes(waiting, idleFirst))
        #expect(manualRestingPrecedes(idleFirst, waiting))
        #expect(sidebarOrderAttention(live: true, activity: .busy, unseenDone: false, crashOrphan: false) == .idle)
        #expect(sidebarOrderAttention(live: true, activity: .waitingInput, unseenDone: false, crashOrphan: false) == .waitingInput)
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
