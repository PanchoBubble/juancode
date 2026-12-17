import Foundation
import Testing
@testable import JuancodeCore
import JuancodeWire

@Suite struct DenseMapListTests {
    private func session(_ id: String, project: String = "/w/one", parent: String? = nil) -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: project, title: id, status: .running, exitCode: nil,
                    createdAt: 1, updatedAt: 1, cliSessionId: nil, skipPermissions: false,
                    worktreePath: nil, usage: nil, parentSessionId: parent)
    }

    @Test func crossProjectSwarmOpensOnlyItsOwnSessionsIncludingNestedWork() {
        let rows = [session("lead"), session("child", project: "/w/two", parent: "lead"),
                    session("nested", parent: "child"), session("other"), session("solo")]
        let chains = ChainBook([
            Chain(slug: "swarm", members: ["lead", "child"].map { ChainMember(kind: .session, ref: $0) }),
            Chain(slug: "nested", members: [ChainMember(kind: .session, ref: "nested")], parent: "swarm"),
            Chain(slug: "other", members: [ChainMember(kind: .session, ref: "other")]),
        ])
        let map = AgentMap.build(sessions: rows, activities: ["lead": .busy, "child": .busy, "nested": .busy, "other": .busy, "solo": .busy],
                                 chains: chains, handoffs: [], trackedPrs: [], questionAskers: [])
        let groups = MapProjects.groups(map) { id in rows.first { $0.id == id }?.cwd }
        let filtered = MapProjects.showing(map, groups: groups, project: "/w/two")
        let cards = DenseMapList.cards(filtered)
        #expect(cards.count == 1)
        #expect(cards.first?.id == "swarm:swarm")
        #expect(Set(cards.first?.sessions.map(\.id) ?? []) == ["lead", "child", "nested"])
        #expect(DenseMapList.cards(map).flatMap(\.sessions).map(\.id).count == Set(rows.map(\.id)).count)
    }

    @Test func cardTargetUsesOwnOrchestratorSuccessorBeforeLeadFallback() throws {
        let worker = session("worker")
        let old = session("lead", parent: "worker")
        var successor = session("successor", parent: "worker")
        successor.successorOf = old.id
        let nested = session("nested", parent: "worker")
        let chains = ChainBook([
            Chain(slug: "parent", members: [ChainMember(kind: .session, ref: worker.id),
                                           ChainMember(kind: .session, ref: old.id, role: "orchestrator")]),
            Chain(slug: "nested", members: [ChainMember(kind: .session, ref: nested.id, role: "orchestrator")], parent: "parent"),
        ])
        let map = AgentMap.build(sessions: [worker, old, successor, nested], activities: [:], chains: chains,
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        var chain = try #require(map.chains.first)
        #expect(DenseMapList.cards(map).first?.terminalSessionId == "successor")
        chain.roots = chain.roots.map { root in
            var root = root
            root.children = root.children.filter { $0.id != "successor" }
            return root
        }
        #expect(DenseMapList.cards(AgentMap(chains: [chain], unchained: [], links: [])).first?.terminalSessionId == "worker")
        chain.roots = []
        #expect(DenseMapList.cards(AgentMap(chains: [chain], unchained: [], links: [])).first?.terminalSessionId == nil)
    }

    @Test func cardsKeepStableMapOrderAcrossLiveStateFlips() {
        func pebble(_ id: String, _ state: MapState, gone: Bool = false) -> MapSession {
            MapSession(id: id, seatKey: id, title: id, status: MapStatus(state: state, processGone: gone),
                       predecessors: [], children: [], subchains: [])
        }
        let chainA = MapChain(slug: "a", name: "A", roots: [pebble("a-lead", .done)], subchains: [])
        let chainB = MapChain(slug: "b", name: "B", roots: [pebble("b-lead", .working)], subchains: [])
        let initial = AgentMap(
            chains: [chainA, chainB],
            unchained: [pebble("done", .done), pebble("idle", .idle), pebble("working", .working),
                        pebble("exited", .exited, gone: true), pebble("starting", .starting), pebble("idle2", .idle)],
            links: []
        )
        let expectedIds = ["swarm:a", "swarm:b", "session:done", "session:idle", "session:working",
                           "session:exited", "session:starting", "session:idle2"]
        #expect(DenseMapList.cards(initial).map(\.id) == expectedIds)

        // Flipping chains and solos across working/starting/idle/done must not reshuffle cards.
        let flipped = AgentMap(
            chains: [
                MapChain(slug: "a", name: "A", roots: [pebble("a-lead", .working)], subchains: []),
                MapChain(slug: "b", name: "B", roots: [pebble("b-lead", .idle)], subchains: []),
            ],
            unchained: [pebble("done", .working), pebble("idle", .starting), pebble("working", .done),
                        pebble("exited", .exited, gone: true), pebble("starting", .idle), pebble("idle2", .working)],
            links: []
        )
        #expect(DenseMapList.cards(flipped).map(\.id) == expectedIds)
    }

    @Test func openRequestsAndFailuresNeverCountAsFinished() {
        for state in MapState.allCases {
            let session = MapSession(id: "s", seatKey: "s", title: "s", status: MapStatus(state: state, processGone: true),
                                     predecessors: [], children: [], subchains: [])
            #expect(DenseMapList.isFinished(session) == (state == .done || state == .exited))
            #expect(DenseMapList.isWorking(session) == (state == .working || state == .starting))
        }
    }

    @Test func isCompletedRequiresExitedProcessesAndNoPendingQuestion() {
        func pebble(_ id: String, _ state: MapState, gone: Bool) -> MapSession {
            MapSession(id: id, seatKey: id, title: id, status: MapStatus(state: state, processGone: gone),
                       predecessors: [], children: [], subchains: [])
        }
        let liveDoneSolo = DenseMapList.Card(
            id: "session:live-done", title: "Live Solo",
            sessions: [pebble("live-solo", .done, gone: false)]
        )
        #expect(liveDoneSolo.finished.count == 1)
        #expect(!DenseMapList.isCompleted(liveDoneSolo))

        let liveDoneBetweenTurns = DenseMapList.Card(
            id: "swarm:live-done", title: "Live", chain: "live-done",
            sessions: [pebble("lead", .done, gone: false), pebble("worker", .done, gone: true)]
        )
        #expect(liveDoneBetweenTurns.finished.count == 2)
        #expect(!DenseMapList.isCompleted(liveDoneBetweenTurns))

        let genuinelyClosed = DenseMapList.Card(
            id: "swarm:closed", title: "Closed", chain: "closed",
            sessions: [pebble("lead", .done, gone: true), pebble("worker", .exited, gone: true)]
        )
        #expect(DenseMapList.isCompleted(genuinelyClosed))
        #expect(!DenseMapList.isCompleted(genuinelyClosed, hasPendingQuestion: true))

        let failedClosed = DenseMapList.Card(
            id: "swarm:failed", title: "Failed", chain: "failed",
            sessions: [pebble("lead", .failed, gone: true), pebble("worker", .done, gone: true)]
        )
        #expect(!DenseMapList.isCompleted(failedClosed))

        let needsYouClosed = DenseMapList.Card(
            id: "swarm:ask", title: "Ask", chain: "ask",
            sessions: [pebble("lead", .needsYou, gone: true)]
        )
        #expect(!DenseMapList.isCompleted(needsYouClosed))

        let empty = DenseMapList.Card(id: "swarm:empty", title: "Empty", chain: "empty", sessions: [])
        #expect(!DenseMapList.isCompleted(empty))
    }

    @Test func childrenKeepStableMapOrderWhileLeadStateTracksLiveWorkAndChildSlotsClamps() {
        func pebble(_ id: String, _ state: MapState) -> MapSession {
            MapSession(id: id, seatKey: id, title: id, status: MapStatus(state: state, processGone: state == .exited),
                       predecessors: [], children: [], subchains: [])
        }
        let workingSwarm = DenseMapList.Card(
            id: "swarm:w", title: "W", chain: "w",
            sessions: [pebble("lead", .idle), pebble("done", .done), pebble("w1", .working), pebble("idle", .idle), pebble("w2", .starting)]
        )
        #expect(workingSwarm.children.map(\.id) == ["done", "w1", "idle", "w2"])
        #expect(workingSwarm.leadState == .working)

        let flippedSwarm = DenseMapList.Card(
            id: "swarm:w", title: "W", chain: "w",
            sessions: [pebble("lead", .idle), pebble("done", .done), pebble("w1", .idle), pebble("idle", .working), pebble("w2", .done)]
        )
        #expect(flippedSwarm.children.map(\.id) == ["done", "w1", "idle", "w2"])
        #expect(flippedSwarm.leadState == .working)

        let idleSwarm = DenseMapList.Card(
            id: "swarm:i", title: "I", chain: "i",
            sessions: [pebble("lead", .needsYou), pebble("done", .done)]
        )
        #expect(idleSwarm.leadState == .needsYou)

        #expect(DenseMapList.childSlots(width: 100, progressWidth: 80) == 0)
        #expect(DenseMapList.childSlots(width: 22 + 6 + 50 + 3 * 17, progressWidth: 50) == 3)
    }

    private func closedSession(
        _ id: String,
        project: String = "/w/one",
        title: String? = nil,
        updatedAt: Int = 100,
        parent: String? = nil,
        archived: Bool = false,
        dormant: Bool = false,
        successorOf: String? = nil
    ) -> SessionMeta {
        var meta = SessionMeta(
            id: id, provider: .codex, cwd: project, title: title ?? id,
            status: .exited, exitCode: 0, createdAt: updatedAt, updatedAt: updatedAt,
            cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil,
            parentSessionId: parent
        )
        meta.archived = archived
        meta.dormant = dormant
        meta.successorOf = successorOf
        return meta
    }

    @Test func olderCardsGroupChainsWithOrchestratorLeadAndKeepUnchainedAsSolo() throws {
        let orch = closedSession("orch", title: "Lead task", updatedAt: 200)
        let worker = closedSession("worker", title: "Worker task", updatedAt: 400, parent: "orch")
        let nested = closedSession("nested", title: "Nested worker", updatedAt: 350, parent: "worker")
        let soloNew = closedSession("solo-new", title: "Standalone recent", updatedAt: 500)
        let soloOld = closedSession("solo-old", title: "Standalone old", updatedAt: 100)
        let archived = closedSession("archived", title: "Archived", updatedAt: 999, archived: true)
        let rows = [orch, worker, nested, soloNew, soloOld, archived]
        let chains = ChainBook([
            Chain(slug: "closed-swarm", name: "OAuth setup", state: .inactive, createdAt: 100, closedAt: 450,
                  members: [
                      ChainMember(kind: .session, ref: "worker"),
                      ChainMember(kind: .session, ref: "orch", role: "orchestrator"),
                  ]),
            Chain(slug: "nested-swarm", name: "Nested", state: .inactive, createdAt: 150, closedAt: 360,
                  members: [ChainMember(kind: .session, ref: "nested", role: "orchestrator")],
                  parent: "closed-swarm"),
        ])
        let map = AgentMap.build(sessions: rows, activities: [:], chains: chains,
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        let older = DenseMapList.olderCards(map: map, sessions: rows, chains: chains)
        // Recency descending: solo-new (500) > closed-swarm (450) > solo-old (100); archived excluded.
        #expect(older.map(\.id) == ["session:solo-new", "swarm:closed-swarm", "session:solo-old"])
        let swarm = try #require(older.first { $0.id == "swarm:closed-swarm" })
        #expect(swarm.title == "OAuth setup")
        #expect(swarm.chain == "closed-swarm")
        #expect(swarm.terminalSessionId == "orch")
        #expect(Set(swarm.sessions.map(\.id)) == ["orch", "worker", "nested"])
        #expect(swarm.updatedAt == 450)
    }

    @Test func olderCardsDeduplicateAgainstLiveMapAndFoldSuccessionLineages() {
        let liveLead = session("live-lead")
        let liveExitedWorker = closedSession("live-worker", updatedAt: 500, parent: "live-lead")
        let oldPrev = closedSession("old-prev", updatedAt: 100)
        let oldHead = closedSession("old-head", updatedAt: 300, successorOf: "old-prev")
        let dormant = closedSession("dormant", updatedAt: 200, dormant: true)
        let rows = [liveLead, liveExitedWorker, oldPrev, oldHead, dormant]
        let chains = ChainBook([
            Chain(slug: "live-chain", name: "Active chain", state: .active,
                  members: [
                      ChainMember(kind: .session, ref: "live-lead", role: "orchestrator"),
                      ChainMember(kind: .session, ref: "live-worker"),
                  ]),
        ])
        let map = AgentMap.build(sessions: rows, activities: ["live-lead": .busy], chains: chains,
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        let older = DenseMapList.olderCards(map: map, sessions: rows, chains: chains)
        // live-chain and its exited worker are already on the live map; old-prev folds into old-head.
        #expect(older.map(\.id) == ["session:old-head", "session:dormant"])
        #expect(older.first?.contains(sessionId: "old-prev") == true)
    }

    @Test func olderCardsRespectProjectAndOriginScopeWithoutSplittingChains() {
        let controlDir = "/tmp/oracle-control"
        let assistant = closedSession("oracle-1", project: controlDir, title: "Main chat", updatedAt: 600)
        let fromAssistant = closedSession("a-work", project: "/w/one", updatedAt: 500, parent: "oracle-1")
        let crossA = closedSession("cross-a", project: "/w/one", updatedAt: 400)
        let crossB = closedSession("cross-b", project: "/w/two", updatedAt: 410, parent: "cross-a")
        let byHandTwo = closedSession("hand-two", project: "/w/two", updatedAt: 300)
        let rows = [assistant, fromAssistant, crossA, crossB, byHandTwo]
        let chains = ChainBook([
            Chain(slug: "cross", name: "Cross repo", state: .inactive, createdAt: 350, closedAt: 420,
                  members: [ChainMember(kind: .session, ref: "cross-a"), ChainMember(kind: .session, ref: "cross-b")]),
        ])
        let map = AgentMap.build(sessions: rows, activities: [:], chains: chains,
                                 handoffs: [], trackedPrs: [], questionAskers: [], oracleControlDir: controlDir)

        let projTwo = DenseMapList.olderCards(map: map, sessions: rows, chains: chains,
                                              project: "/w/two", controlDir: controlDir, projectOf: \.cwd)
        #expect(projTwo.map(\.id) == ["swarm:cross", "session:hand-two"])
        #expect(Set(projTwo.first?.sessions.map(\.id) ?? []) == ["cross-a", "cross-b"])

        let fromChat = DenseMapList.olderCards(map: map, sessions: rows, chains: chains,
                                               origin: .assistant("oracle-1"), controlDir: controlDir, projectOf: \.cwd)
        #expect(fromChat.map(\.id) == ["session:a-work"])

        let byHand = DenseMapList.olderCards(map: map, sessions: rows, chains: chains,
                                             origin: .byHand, controlDir: controlDir, projectOf: \.cwd)
        #expect(byHand.map(\.id) == ["swarm:cross", "session:hand-two"])
    }

    @Test func layoutBoundsPagingAndAlwaysSurfacesSelectedSession() {
        let rows = (1...25).map { i in
            closedSession("s-\(i)", project: "/w/one", title: "Session \(i)", updatedAt: i * 10)
        } + [
            closedSession("other-proj", project: "/w/two", title: "Other project", updatedAt: 5),
            closedSession("archived-pick", project: "/w/one", title: "Archived pick", updatedAt: 1, archived: true),
        ]
        let chains = ChainBook([
            Chain(slug: "other-chain", name: "Other chain", state: .inactive, createdAt: 1, closedAt: 6,
                  members: [ChainMember(kind: .session, ref: "other-proj", role: "orchestrator")]),
        ])
        let map = AgentMap.build(sessions: rows, activities: [:], chains: chains,
                                 handoffs: [], trackedPrs: [], questionAskers: [])

        // Default page of 16, sorted descending: s-25 ... s-10.
        let paged = DenseMapList.layout(map: map, sessions: rows, chains: chains, project: "/w/one",
                                        olderLimit: 16, projectOf: \.cwd)
        #expect(paged.older.count == 16)
        #expect(paged.totalOlder == 25)
        #expect(paged.remainingOlder == 9)
        #expect(paged.older.first?.id == "session:s-25")

        // Selecting a session already inside the visible page keeps natural order without jumping.
        let inPage = DenseMapList.layout(map: map, sessions: rows, chains: chains, project: "/w/one",
                                         selected: "s-20", olderLimit: 16, projectOf: \.cwd)
        #expect(inPage.older.first?.id == "session:s-25")
        #expect(inPage.older.contains { $0.contains(sessionId: "s-20") })

        // Selecting a session past the page boundary promotes it so it is never hidden behind paging.
        let beyondPage = DenseMapList.layout(map: map, sessions: rows, chains: chains, project: "/w/one",
                                             selected: "s-1", olderLimit: 16, projectOf: \.cwd)
        #expect(beyondPage.older.count == 16)
        #expect(beyondPage.older.first?.id == "session:s-1")

        // Selecting a session outside the active project filter synthesizes its chain card.
        let filteredOut = DenseMapList.layout(map: map, sessions: rows, chains: chains, project: "/w/one",
                                              selected: "other-proj", olderLimit: 16, projectOf: \.cwd)
        #expect(filteredOut.older.first?.id == "swarm:other-chain")
        #expect(filteredOut.older.first?.contains(sessionId: "other-proj") == true)

        // Selecting an archived session still synthesizes a visible card for it.
        let archivedSelected = DenseMapList.layout(map: map, sessions: rows, chains: chains, project: "/w/one",
                                                   selected: "archived-pick", olderLimit: 16, projectOf: \.cwd)
        #expect(archivedSelected.older.first?.id == "session:archived-pick")
    }

    @Test func liveAndOlderOrderingStayStableWhenUpdatedAtTicksAndStatesFlip() {
        var liveA = session("live-a")
        liveA.createdAt = 100
        liveA.updatedAt = 100
        var liveB = session("live-b")
        liveB.createdAt = 100
        liveB.updatedAt = 200
        var soloA = session("solo-a")
        soloA.createdAt = 300
        soloA.updatedAt = 300
        var soloB = session("solo-b")
        soloB.createdAt = 300
        soloB.updatedAt = 400
        let oldNew = closedSession("old-new", updatedAt: 500)
        let oldOld = closedSession("old-old", updatedAt: 100)
        var otherLive = session("other-live", project: "/w/two")
        otherLive.createdAt = 350
        otherLive.updatedAt = 350

        var memberA = ChainMember(kind: .session, ref: "live-a", role: "orchestrator")
        memberA.done = true
        let chains = ChainBook([
            Chain(slug: "c1", name: "Chain 1", state: .active, createdAt: 100, members: [memberA]),
            Chain(slug: "c2", name: "Chain 2", state: .active, createdAt: 200,
                  members: [ChainMember(kind: .session, ref: "live-b", role: "orchestrator")]),
        ])
        let initialRows = [liveA, liveB, soloA, soloB, oldNew, oldOld, otherLive]
        let launchSnapshot = Dictionary(uniqueKeysWithValues: initialRows.map { ($0.id, $0.updatedAt) })
        let resting: (SessionMeta) -> Int = { launchSnapshot[$0.id] ?? $0.createdAt }

        let map1 = AgentMap.build(sessions: initialRows,
                                  activities: ["live-a": .busy, "live-b": .idle, "solo-a": .busy, "solo-b": .idle, "other-live": .busy],
                                  chains: chains, handoffs: [], trackedPrs: [], questionAskers: [])
        let layout1 = DenseMapList.layout(map: map1, sessions: initialRows, chains: chains,
                                          project: "/w/one", projectOf: \.cwd, recency: resting)

        // Tick updatedAt, reverse row input order, and flip live-a to .done (still running) & live-b to .busy.
        var tickedA = liveA; tickedA.updatedAt = 9_000
        var tickedB = liveB; tickedB.updatedAt = 10_000
        var tickedSoloA = soloA; tickedSoloA.updatedAt = 11_000
        var tickedOldOld = oldOld; tickedOldOld.updatedAt = 99_000
        var tickedOther = otherLive; tickedOther.updatedAt = 12_000
        let updatedRows = [tickedOldOld, oldNew, soloB, tickedSoloA, tickedB, tickedA, tickedOther]

        let map2 = AgentMap.build(sessions: updatedRows,
                                  activities: ["live-a": .idle, "live-b": .busy, "solo-a": .idle, "solo-b": .busy, "other-live": .idle],
                                  chains: chains, handoffs: [], trackedPrs: [], questionAskers: [])
        let layout2 = DenseMapList.layout(map: map2, sessions: updatedRows, chains: chains,
                                          project: "/w/one", projectOf: \.cwd, recency: resting)

        #expect(layout1.live.map(\.id) == ["swarm:c1", "swarm:c2", "session:solo-a", "session:solo-b", "session:other-live"])
        #expect(layout2.live.map(\.id) == layout1.live.map(\.id))
        #expect(layout1.older.map(\.id) == ["session:old-new", "session:old-old"])
        #expect(layout2.older.map(\.id) == layout1.older.map(\.id))

        // Live chain hitting .done (processGone == false) must remain in Active, not Completed.
        #expect(layout2.live.first?.sessions.first?.status == MapStatus(state: .done, processGone: false))
        #expect(!DenseMapList.isCompleted(layout2.live[0]))

        // A live selected fallback session outside the project filter stays in `live` even at .done.
        var doneOtherMember = ChainMember(kind: .session, ref: "other-live", role: "orchestrator")
        doneOtherMember.done = true
        let otherChains = ChainBook(chains.chains + [
            Chain(slug: "c-other", name: "Other", state: .active, createdAt: 250, members: [doneOtherMember]),
        ])
        let unfiltered = AgentMap.build(sessions: updatedRows, activities: ["other-live": .idle],
                                        chains: otherChains, handoffs: [], trackedPrs: [], questionAskers: [])
        let filtered = MapProjects.showing(unfiltered,
                                           groups: MapProjects.groups(unfiltered) { id in updatedRows.first { $0.id == id }?.cwd },
                                           project: "/w/one")
        let fallbackLayout = DenseMapList.layout(map: filtered, unfilteredMap: unfiltered, sessions: updatedRows,
                                                 chains: otherChains, project: "/w/one", selected: "other-live",
                                                 projectOf: \.cwd, recency: resting)
        #expect(fallbackLayout.live.contains { $0.id == "swarm:c-other" })
        #expect(!fallbackLayout.older.contains { $0.id == "swarm:c-other" })
    }
}
