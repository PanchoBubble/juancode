import Foundation
import Testing
@testable import JuancodeCore

/// The Agents at work map model (juancode-l4im.3): owner requests never hidden by process
/// state, failures told apart from sleep, and seats that survive a relaunch.
@Suite struct AgentMapTests {
    private func meta(_ id: String, _ status: SessionStatus = .running, exit: Int? = nil,
                      dormant: Bool = false, parent: String? = nil, successorOf: String? = nil,
                      delivery: String? = nil, at: Int = 1, provider: ProviderId = .claude) -> SessionMeta {
        SessionMeta(id: id, provider: provider, cwd: "/tmp", title: id, status: status, exitCode: exit,
                    createdAt: at, updatedAt: at, cliSessionId: nil, skipPermissions: false,
                    worktreePath: nil, usage: nil, dormant: dormant, parentSessionId: parent,
                    promptDelivery: delivery.flatMap { try? JSONDecoder().decode(PromptDelivery.self, from: Data(#"{"state":"\#($0)","at":1}"#.utf8)) },
                    successorOf: successorOf)
    }

    @Test func aPebbleNeverShowsAUuidAsItsTitle() {
        let id = "b5767f1f-86f4-42d3-9ec3-b6e5cd8a1f00"
        #expect(MapSession.shownTitle([id, "Fix the sidebar"], role: nil, cwd: nil) == "Fix the sidebar")
        #expect(MapSession.shownTitle([" ", id], role: "implementer", cwd: "/x/juancode") == "implementer session")
        #expect(MapSession.shownTitle([nil, nil], role: nil, cwd: "/x/juancode") == "juancode")
        #expect(MapSession.shownTitle([id], role: nil, cwd: nil) == "Session")
    }

    @Test func anOpenQuestionIsNeedsYouWhateverTheProcessState() {
        let exited = MapStatus.of(meta("a", .exited, exit: 0), activity: nil, openQuestion: true)
        #expect(exited == MapStatus(state: .needsYou, processGone: true))
        let crashed = MapStatus.of(meta("a", .exited, exit: 1), activity: nil, openQuestion: true)
        #expect(crashed.state == .needsYou)
        let gone = MapStatus.of(nil, activity: nil, openQuestion: true)
        #expect(gone == MapStatus(state: .needsYou, processGone: true))
        let busy = MapStatus.of(meta("a"), activity: .busy, openQuestion: true)
        #expect(busy == MapStatus(state: .needsYou, processGone: false))
        // A terminal prompt with no question is the terminal form of Needs you.
        let prompt = MapStatus.of(meta("a"), activity: .waitingInput, openQuestion: false)
        #expect(prompt == MapStatus(state: .needsYou, processGone: false, terminal: true))
    }

    @Test func aBusySessionIsNeverStalledAndAStuckFlagCountsOnceTheTurnEnds() {
        // juancode-l4im.35: an orchestrator waiting on its children is quiet and busy; the daemon
        // may flag it stuck, and it may own a stalled handoff, but it is still working.
        #expect(MapStatus.of(meta("a"), activity: .busy, openQuestion: false, stuck: true).state == .working)
        #expect(MapStatus.of(meta("a"), activity: .busy, openQuestion: false, stalledHandoff: true, stuck: true).state == .working)
        // Once the turn ends, the flag (or an idle owner of a stalled handoff) is Stalled.
        #expect(MapStatus.of(meta("a"), activity: .idle, openQuestion: false, stuck: true).state == .stalled)
        #expect(MapStatus.of(meta("a"), activity: .idle, openQuestion: false, stalledHandoff: true).state == .stalled)
        // Never over a question, and never a session that is not running.
        #expect(MapStatus.of(meta("a"), activity: .idle, openQuestion: true, stuck: true).state == .needsYou)
        #expect(MapStatus.of(meta("a", .exited, exit: 0), activity: nil, openQuestion: false, stuck: true).state == .exited)
        // Through the map build too: a busy dispatcher owning a stalled handoff stays Working.
        let rows = [meta("a")]
        let busy = AgentMap.build(sessions: rows, activities: ["a": .busy], chains: ChainBook(), handoffs: [],
                                  trackedPrs: [], questionAskers: [], stuck: ["a"])
        #expect(busy.sessions.first?.status.state == .working)
        let idle = AgentMap.build(sessions: rows, activities: ["a": .idle], chains: ChainBook(), handoffs: [],
                                  trackedPrs: [], questionAskers: [], stuck: ["a"])
        #expect(idle.sessions.first?.status.state == .stalled)
    }

    @Test func failedIsARefusedPromptOrAnAbnormalExitNotSleep() {
        #expect(MapStatus.of(meta("a", .exited, exit: 1), activity: nil, openQuestion: false)
            == MapStatus(state: .failed, processGone: true))
        // Killed on purpose (SIGKILL/SIGTERM/SIGHUP) is ended early, not a crash (juancode-jx9m.17).
        for code in [137, 143, 129] {
            #expect(MapStatus.of(meta("a", .exited, exit: code), activity: nil, openQuestion: false)
                == MapStatus(state: .exited, processGone: true))
        }
        #expect(MapStatus.of(meta("a", delivery: "refused"), activity: .idle, openQuestion: false).state == .failed)
        #expect(MapStatus.of(meta("a", delivery: "failed"), activity: .busy, openQuestion: false).state == .failed)
        // Billed turns prove it started, so an unconfirmed paste is not a failure (juancode-8x61).
        var ran = meta("a", delivery: "failed")
        ran.usage = SessionUsage(inputTokens: 1, outputTokens: 1, cacheReadTokens: 0, cacheWriteTokens: 0, totalTokens: 2, costUsd: nil)
        #expect(MapStatus.of(ran, activity: .busy, openQuestion: false).state == .working)
        #expect(MapStatus.of(ran, activity: .idle, openQuestion: false).state == .idle)
        // Put to sleep by the reaper: the process is gone, nothing failed.
        let reaped = MapStatus.of(meta("a", .exited, exit: 143, dormant: true), activity: nil, openQuestion: false)
        #expect(reaped == MapStatus(state: .exited, processGone: true))
        // A clean exit proves nothing about the task.
        #expect(MapStatus.of(meta("a", .exited, exit: 0), activity: nil, openQuestion: false).state == .exited)
        #expect(MapStatus.of(meta("a", .exited, exit: 0), activity: nil, openQuestion: false, memberDone: true)
            == MapStatus(state: .done, processGone: true))
    }

    @Test func liveStatesFollowActivity() {
        #expect(MapStatus.of(meta("a"), activity: .busy, openQuestion: false, memberDone: true).state == .working)
        #expect(MapStatus.of(meta("a"), activity: nil, openQuestion: false).state == .starting)
        #expect(MapStatus.of(meta("a"), activity: nil, openQuestion: false, memberDone: true).state == .done)
        #expect(MapStatus.of(meta("a", delivery: "pending"), activity: nil, openQuestion: false, memberDone: true).state == .starting)
        #expect(MapStatus.of(meta("a"), activity: .idle, openQuestion: false, stalledHandoff: true).state == .stalled)
        #expect(MapStatus.of(meta("a"), activity: .idle, openQuestion: false).state == .idle)
    }

    private func savedResult(_ session: SessionMeta, role: String? = nil, resolved: Bool = true,
                             id: String = "r") -> AttentionItem {
        let saved = SavedSessionResult(session: session, chainId: nil, chainName: nil, role: role,
                                       ticket: nil, epic: nil, chainParent: nil, chainMembers: nil,
                                       messages: [], output: "Saved \(session.id)", closedAt: nil)
        return AttentionItem(id: id, sessionId: session.id, kind: "completion", createdAt: 1,
                             updatedAt: 2, acknowledged: resolved, resolved: resolved, source: nil, result: saved)
    }

    @Test func workerTurnEndAttentionLeavesLiveWorkIdle() {
        let completion = AttentionItem(id: "c", sessionId: "kid", kind: "completion", createdAt: 1,
                                       updatedAt: 1, acknowledged: false, resolved: false, source: nil, result: nil)
        func map(_ activity: SessionActivity, done: Bool = false, asks: Bool = false,
                 row: SessionMeta? = nil) -> AgentMap {
            var member = ChainMember(kind: .session, ref: "kid")
            member.done = done
            return AgentMap.build(sessions: [row ?? meta("kid", provider: .cursor)],
                                  activities: ["kid": activity], chains: ChainBook([Chain(slug: "c", members: [member])]),
                                  handoffs: [], trackedPrs: [], questionAskers: asks ? ["kid"] : [], results: [completion])
        }
        let idle = map(.idle)
        #expect(idle.sessions.first?.status == MapStatus(state: .idle, processGone: false))
        #expect(idle.tally[.done, default: 0] == 0)
        #expect(map(.busy).sessions.first?.status.state == .working)
        #expect(map(.waitingInput).sessions.first?.status.state == .needsYou)
        #expect(map(.idle, done: true).sessions.first?.status.state == .done)
        #expect(map(.busy, done: true).sessions.first?.status.state == .working)
        #expect(map(.idle, done: true, asks: true).sessions.first?.status.state == .needsYou)
        #expect(map(.idle, row: meta("kid", delivery: "failed")).sessions.first?.status.state == .failed)
        let exited = map(.idle, row: meta("kid", .exited, exit: 0))
        #expect((exited.sessions + exited.hidden).first?.status == MapStatus(state: .done, processGone: true))
        #expect(!completion.acknowledged && !completion.resolved)
    }

    @Test func liveSessionOrOrchestratorWithHistoricalSavedResultsIsNeverDone() {
        let orch = meta("orch", at: 1)
        let solo = meta("solo", at: 2)
        let chain = Chain(slug: "c", members: [ChainMember(kind: .session, ref: "orch", role: "orchestrator")])
        let history = [savedResult(orch, role: "orchestrator", resolved: true, id: "r1"),
                       savedResult(solo, role: "solo", resolved: true, id: "r2")]

        let waking = AgentMap.build(sessions: [orch, solo], activities: [:], chains: ChainBook([chain]),
                                    handoffs: [], trackedPrs: [], questionAskers: [], results: history)
        #expect(waking.sessions.first { $0.id == "orch" }?.status == MapStatus(state: .starting, processGone: false))
        #expect(waking.sessions.first { $0.id == "solo" }?.status == MapStatus(state: .starting, processGone: false))

        let betweenTurns = AgentMap.build(sessions: [orch, solo], activities: ["orch": .idle, "solo": .idle],
                                          chains: ChainBook([chain]), handoffs: [], trackedPrs: [],
                                          questionAskers: [], results: history)
        #expect(betweenTurns.sessions.first { $0.id == "orch" }?.status == MapStatus(state: .idle, processGone: false))
        #expect(betweenTurns.sessions.first { $0.id == "solo" }?.status == MapStatus(state: .idle, processGone: false))
    }

    @Test func liveOrchestratorOrDispatcherWithUnresolvedCompletionAndLiveChildrenStaysActive() {
        let orch = meta("orch", at: 1)
        let kid = meta("kid", parent: "orch", at: 2)
        let unroled = meta("disp", at: 3)
        let subLead = meta("subLead", parent: "disp", at: 4)
        let mainChain = Chain(slug: "main", members: [
            ChainMember(kind: .session, ref: "orch", role: "orchestrator"),
            ChainMember(kind: .session, ref: "kid"),
            ChainMember(kind: .session, ref: "disp"),
        ])
        let subChain = Chain(slug: "sub", members: [ChainMember(kind: .session, ref: "subLead")], parent: "main")
        let results = [
            savedResult(orch, role: "orchestrator", resolved: false, id: "orch-saved"),
            AttentionItem(id: "orch-turn", sessionId: "orch", kind: "completion", createdAt: 2,
                          updatedAt: 2, acknowledged: false, resolved: false, source: nil, result: nil),
            AttentionItem(id: "disp-turn", sessionId: "disp", kind: "completion", createdAt: 2,
                          updatedAt: 2, acknowledged: false, resolved: false, source: nil, result: nil),
            AttentionItem(id: "kid-turn", sessionId: "kid", kind: "completion", createdAt: 2,
                          updatedAt: 2, acknowledged: true, resolved: false, source: nil, result: nil),
        ]

        let idle = AgentMap.build(sessions: [orch, kid, unroled, subLead],
                                  activities: ["orch": .idle, "kid": .idle, "disp": .idle, "subLead": .busy],
                                  chains: ChainBook([mainChain, subChain]), handoffs: [], trackedPrs: [],
                                  questionAskers: [], results: results)
        #expect(idle.sessions.first { $0.id == "orch" }?.status == MapStatus(state: .idle, processGone: false))
        #expect(idle.sessions.first { $0.id == "disp" }?.status == MapStatus(state: .idle, processGone: false))
        // A worker turn ending does not assert task completion.
        #expect(idle.sessions.first { $0.id == "kid" }?.status == MapStatus(state: .idle, processGone: false))

        let starting = AgentMap.build(sessions: [orch, kid, unroled, subLead],
                                      activities: ["kid": .busy, "subLead": .busy],
                                      chains: ChainBook([mainChain, subChain]), handoffs: [], trackedPrs: [],
                                      questionAskers: [], results: results)
        #expect(starting.sessions.first { $0.id == "orch" }?.status == MapStatus(state: .starting, processGone: false))
        #expect(starting.sessions.first { $0.id == "disp" }?.status == MapStatus(state: .starting, processGone: false))
    }

    @Test func exitedDormantAndSavedOnlyOrchestratorsWithSavedResultsReportDone() {
        let exited = meta("exited-orch", .exited, exit: 0, at: 1)
        let dormant = meta("dormant-orch", .running, dormant: true, at: 2)
        let savedOnly = meta("saved-only", .exited, exit: 0, at: 3)
        let chain = Chain(slug: "c", members: [
            ChainMember(kind: .session, ref: "exited-orch", role: "orchestrator"),
            ChainMember(kind: .session, ref: "dormant-orch", role: "orchestrator"),
            ChainMember(kind: .session, ref: "saved-only", role: "orchestrator"),
        ])
        let results = [
            savedResult(exited, role: "orchestrator", resolved: true, id: "r-exited"),
            savedResult(dormant, role: "orchestrator", resolved: true, id: "r-dormant"),
            savedResult(savedOnly, role: "orchestrator", resolved: true, id: "r-saved-only"),
        ]

        let map = AgentMap.build(sessions: [exited, dormant], activities: [:], chains: ChainBook([chain]),
                                 handoffs: [], trackedPrs: [], questionAskers: [],
                                 pinned: ["exited-orch", "dormant-orch", "saved-only"], results: results)
        #expect(map.sessions.first { $0.id == "exited-orch" }?.status == MapStatus(state: .done, processGone: true))
        #expect(map.sessions.first { $0.id == "dormant-orch" }?.status == MapStatus(state: .done, processGone: true))
        #expect(map.sessions.first { $0.id == "saved-only" }?.status == MapStatus(state: .done, processGone: true))
    }

    @Test func aSuccessorTakesItsPredecessorsSeatAndChildrenNestByDispatcher() {
        let rows = [meta("lead", .exited, exit: 0, at: 1), meta("kid", parent: "lead", at: 2),
                    meta("lead2", successorOf: "lead", at: 3), meta("loose", at: 4), meta("solo", at: 5)]
        let chain = Chain(slug: "c", members: ["lead", "kid", "lead2", "loose"].map {
            ChainMember(kind: .session, ref: $0, role: $0 == "lead" ? "orchestrator" : nil)
        })
        let map = AgentMap.build(sessions: rows, activities: ["kid": .busy, "lead2": .idle], chains: ChainBook([chain]),
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        let roots = map.chains.first?.roots ?? []
        #expect(roots.map(\.id) == ["lead2", "loose"])
        #expect(roots.first?.seatKey == "lead")
        #expect(roots.first?.predecessors == ["lead"])
        #expect(roots.first?.children.map(\.id) == ["kid"])
        #expect(map.unchained.map(\.id) == ["solo"])
        #expect(map.sessions.count == 4)
        #expect(map.links == [MapLink(from: "lead", to: "lead2", kind: .successor)])
    }

    @Test func exitedSuccessorStillOwnsRunningPredecessorsSeat() {
        let rows = [meta("original", at: 1),
                    meta("successor", .exited, exit: 0, successorOf: "original", at: 2)]
        let map = AgentMap.build(sessions: rows, activities: [:], chains: ChainBook(),
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        #expect(map.sessions.isEmpty)
        #expect(map.hidden.map(\.id) == ["successor"])
        #expect(map.hidden.first?.seatKey == "original")
        #expect(map.hidden.first?.predecessors == ["original"])
        let before = AgentMap.build(sessions: [rows[0]], activities: [:], chains: ChainBook(),
                                    handoffs: [], trackedPrs: [], questionAskers: [])
        var running = rows[1]
        running.status = .running
        running.exitCode = nil
        let live = AgentMap.build(sessions: [rows[0], running], activities: [:], chains: ChainBook(),
                                  handoffs: [], trackedPrs: [], questionAskers: [])
        #expect(live.sessions.map(\.id) == ["successor"])
        #expect(live.replacementSelection(for: "original", previous: before.sessions) == "successor")
        #expect(map.replacementSelection(for: "original", previous: before.sessions) == "successor")
        #expect(map.replacementSelection(for: "original", previous: map.sessions) == nil)
        #expect(before.replacementSelection(for: "original", previous: before.sessions) == nil)
    }

    @Test func aSuccessorWithNoParentOfItsOwnStaysUnderItsPredecessorsDispatcher() {
        let rows = [meta("lead", at: 1), meta("w1", .exited, exit: 0, parent: "lead", at: 2),
                    meta("w2", successorOf: "w1", at: 3)]
        let map = AgentMap.build(sessions: rows, activities: [:], chains: ChainBook(), handoffs: [],
                                 trackedPrs: [], questionAskers: [])
        #expect(map.unchained.map(\.id) == ["lead"])
        #expect(map.unchained.first?.children.map(\.id) == ["w2"])
        #expect(map.unchained.first?.children.first?.seatKey == "w1")
    }

    @Test func seatsSurviveAReloadAndNeverMove() throws {
        let suite = "AgentMapTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MapSeatStore(defaults: defaults)
        store.save([MapSeats.origin: ["chain-a": 1, "solo": 2], "lead": ["kid": 1]])
        // A later engine output that tries to move a seat only adds the new member.
        store.save([MapSeats.origin: ["chain-a": 5], "lead": ["kid2": 2]])

        let relaunched = MapSeatStore(defaults: defaults)
        #expect(relaunched.seats == [MapSeats.origin: ["chain-a": 1, "solo": 2], "lead": ["kid": 1, "kid2": 2]])

        // Only Tidy moves or drops a seat (juancode-l4im.18).
        relaunched.replace([MapSeats.origin: ["chain-a": 1]])
        #expect(MapSeatStore(defaults: defaults).seats == [MapSeats.origin: ["chain-a": 1]])
    }

    @Test func pebbleNumbersSurviveAnEarlierDispatchAndARelaunch() throws {
        // juancode-l4im.54: a number is given once; a session dispatched earlier in the
        // map's order takes the next number instead of renumbering everything after it.
        let suite = "AgentMapTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func order(_ rows: [SessionMeta]) -> [String] {
            AgentMap.build(sessions: rows, activities: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, .busy) }),
                           chains: ChainBook(), handoffs: [], trackedPrs: [], questionAskers: []).sessions.map(\.id)
        }
        var rows = [meta("a", at: 1), meta("a1", parent: "a", at: 2), meta("b", at: 3), meta("b1", parent: "b", at: 4)]
        let first = MapSeatStore(defaults: defaults).numbers(for: order(rows))
        #expect(first == ["a": 1, "a1": 2, "b": 3, "b1": 4])

        rows.append(meta("a2", parent: "a", at: 5))
        let ids = order(rows)
        #expect(try #require(ids.firstIndex(of: "a2")) < #require(ids.firstIndex(of: "b")))
        let relaunched = MapSeatStore(defaults: defaults)
        #expect(relaunched.numbers(for: ids) == ["a": 1, "a1": 2, "b": 3, "b1": 4, "a2": 5])

        // Tidy repacks seats, never numbers; a relaunch reads the same ones back.
        relaunched.replace([MapSeats.origin: ["a": 1]])
        #expect(MapSeatStore(defaults: defaults).numbers(for: ids) == ["a": 1, "a1": 2, "b": 3, "b1": 4, "a2": 5])
    }

    /// A pebble carries its row's provider (its mark) and exit code; a member whose row is gone
    /// falls back to Claude rather than drawing no mark.
    @Test func aPebbleCarriesItsProviderAndExitCode() {
        let rows = [meta("cx", provider: .codex), meta("crash", .exited, exit: 3, provider: .kimi)]
        let chain = Chain(slug: "c", members: ["cx", "crash", "gone"].map { ChainMember(kind: .session, ref: $0) })
        let map = AgentMap.build(sessions: rows, activities: ["cx": .busy], chains: ChainBook([chain]),
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        let all = Dictionary((map.sessions + map.hidden).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        #expect(all["cx"]?.provider == .codex)
        #expect(all["cx"]?.exitCode == nil)
        #expect(all["crash"]?.provider == .kimi)
        #expect(all["crash"]?.exitCode == 3)
        #expect(all["gone"]?.provider == .claude)
    }

    @Test func liveSoloDescendantDoesNotResurrectExitedDispatchers() {
        let rows = [meta("root", .exited, exit: 143, dormant: true),
                    meta("failed", .exited, exit: -1, parent: "root", delivery: "failed"),
                    meta("live", parent: "failed"), meta("child", parent: "live"),
                    meta("asks", .exited, parent: "root"), meta("pin", .exited, parent: "root")]
        let map = AgentMap.build(sessions: rows, activities: ["live": .idle], chains: ChainBook(),
                                 handoffs: [], trackedPrs: [], questionAskers: ["asks"], pinned: ["pin"])
        #expect(Set(map.unchained.map(\.id)) == ["live", "asks", "pin"])
        #expect(map.unchained.first { $0.id == "live" }?.children.map(\.id) == ["child"])
        let history = MapHistory(hollow: "", map: map, nav: MapNavigation(map), sessions: rows, chains: ChainBook())
        #expect(history.offMap == ["root", "failed"])
        #expect(history.needsYou.contains { $0.id == "failed" })
    }

    @Test func theDefaultFieldIsLiveWorkAndHistoryKeepsTheRest() {
        // juancode-l4im.28: a finished chain and finished loose sessions leave the field; a live
        // chain keeps its finished members; an open question on an exited session never leaves.
        let rows = [meta("old", .exited, exit: 0), meta("crash", .exited, exit: 1), meta("asks", .exited, exit: 0),
                    meta("run"), meta("done1", .exited, exit: 0), meta("done2", .exited, exit: 0, dormant: true),
                    meta("liveLead"), meta("liveDone", .exited, exit: 0), meta("pin", .exited, exit: 0)]
        let finished = Chain(slug: "f", name: "juancode",
                             members: ["done1", "done2"].map { ChainMember(kind: .session, ref: $0) })
        let live = Chain(slug: "l", members: ["liveLead", "liveDone"].map { ChainMember(kind: .session, ref: $0) })
        let map = AgentMap.build(sessions: rows, activities: ["run": .busy, "liveLead": .idle],
                                 chains: ChainBook([finished, live]), handoffs: [], trackedPrs: [],
                                 questionAskers: ["asks"], pinned: ["pin"])
        #expect(Set(map.sessions.map(\.id)) == ["asks", "run", "liveLead", "liveDone", "pin"])
        #expect(map.chains.map(\.slug) == ["l"])
        #expect(Set(map.hidden.map(\.id)) == ["old", "crash", "done1", "done2"])
        #expect(map.tally[.exited] == 2)
    }

    @Test func aNestedChainRecordsItsParentAndDispatchingMember() {
        // juancode-l4im.53: the sidebar nests chain cards where the map hangs them, hidden ones too.
        let rows = [meta("lead", .exited, exit: 0, at: 1), meta("w", .exited, exit: 0, parent: "lead", at: 2), meta("subLead", .exited, exit: 0, parent: "w", at: 3),
                    meta("orphanLead", .exited, exit: 0, at: 4)]
        let member = { (r: String) in ChainMember(kind: .session, ref: r) }
        let book = ChainBook([Chain(slug: "p", members: [member("lead"), member("w")]),
                              Chain(slug: "sub", members: [member("subLead")], parent: "p"),
                              Chain(slug: "loose", members: [member("orphanLead")], parent: "p")])
        let map = AgentMap.build(sessions: rows, activities: [:], chains: book, handoffs: [], trackedPrs: [],
                                 questionAskers: [])
        #expect(map.chainHosts == ["sub": MapChainHost(chain: "p", session: "w"), "loose": MapChainHost(chain: "p")])
        #expect(map.chains.isEmpty)
    }

    @Test func aChainNamedAfterAnIdShowsItsLeadsTitle() {
        let rows = [meta("lead"), meta("kid", parent: "lead")]
        let chain = Chain(slug: "c", name: "239316c0-4b57-4239-a587-84b103a87cca",
                          members: ["lead", "kid"].map { ChainMember(kind: .session, ref: $0) })
        let map = AgentMap.build(sessions: rows, activities: ["lead": .busy], chains: ChainBook([chain]),
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        #expect(map.chains.first?.name == "lead")
        // juancode-l4im.50: the chain also says which project it belongs to; a worktree counts as its repo.
        var wt = rows
        for i in wt.indices { wt[i].cwd = "/w/juancode-worktrees/slot-\(i)" }
        let named = AgentMap.build(sessions: wt, activities: ["lead": .busy], chains: ChainBook([chain]),
                                   handoffs: [], trackedPrs: [], questionAskers: [])
        #expect(named.chains.first?.project == "juancode")
    }

    @Test func activeRetainsQuietLeadWhenOnlyLooseWorkerIsBusy() {
        func session(_ id: String, _ state: MapState = .working, children: [MapSession] = []) -> MapSession {
            MapSession(id: id, seatKey: id, title: id, role: id == "lead" ? "orchestrator" : nil,
                       status: MapStatus(state: state, processGone: false), predecessors: [], children: children,
                       subchains: [])
        }
        var input = AgentMap(chains: [MapChain(slug: "triage", name: "Triage", project: "juancode",
                                               roots: [session("lead", .idle), session("worker")], subchains: [])],
                             unchained: [], links: [])
        let active = AgentMapGeometry.active(input)
        #expect(active.chains[0].roots.map(\.id) == ["lead", "worker"])
        input.chains[0].roots = [session("lead", .idle)]
        #expect(AgentMapGeometry.active(input).chains.isEmpty)
        #expect(AgentMapGeometry.active(input, keeping: ["lead"]).chains.count == 1)
    }

    @Test func activeMatchesSidebarAndRetainsExplicitExceptions() {
        func session(_ id: String, _ state: MapState = .working, children: [MapSession] = []) -> MapSession {
            MapSession(id: id, seatKey: id, title: id, role: id == "lead" ? "orchestrator" : nil,
                       status: MapStatus(state: state, processGone: false), predecessors: [], children: children,
                       subchains: [])
        }
        var input = AgentMap(chains: [MapChain(slug: "triage", name: "Triage", project: "juancode",
                                               roots: [session("lead", .idle, children: [session("failure", .failed)])],
                                               subchains: [])],
                             unchained: [], links: [])
        #expect(AgentMapGeometry.active(input).chains.isEmpty)
        let selected = AgentMapGeometry.active(input, keeping: ["failure"])
        #expect(selected.chains[0].roots[0].children.map(\.id) == ["failure"])
        input.chains[0].roots = [session("lead", .failed, children: [session("worker")])]
        #expect(AgentMapGeometry.active(input).chains[0].roots[0].id == "lead")
    }
}
