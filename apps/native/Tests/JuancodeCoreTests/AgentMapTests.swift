import Foundation
import Testing
@testable import JuancodeCore

/// The Agents at work map model (juancode-l4im.3): owner requests never hidden by process
/// state, failures told apart from sleep, and seats that survive a relaunch.
@Suite struct AgentMapTests {
    private func meta(_ id: String, _ status: SessionStatus = .running, exit: Int? = nil,
                      dormant: Bool = false, parent: String? = nil, successorOf: String? = nil,
                      delivery: String? = nil, at: Int = 1) -> SessionMeta {
        SessionMeta(id: id, provider: .claude, cwd: "/tmp", title: id, status: status, exitCode: exit,
                    createdAt: at, updatedAt: at, cliSessionId: nil, skipPermissions: false,
                    worktreePath: nil, usage: nil, dormant: dormant, parentSessionId: parent,
                    promptDelivery: delivery.flatMap { try? JSONDecoder().decode(PromptDelivery.self, from: Data(#"{"state":"\#($0)","at":1}"#.utf8)) },
                    successorOf: successorOf)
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

    @Test func aDaemonStuckFlagIsStalledEvenWhileBusyAndClearsOnProgress() {
        // "Busy" is what a stuck session claims, so the flag has to outrank it...
        #expect(MapStatus.of(meta("a"), activity: .busy, openQuestion: false, stuck: true).state == .stalled)
        // ...but never a question, and never a session that is not running.
        #expect(MapStatus.of(meta("a"), activity: .busy, openQuestion: true, stuck: true).state == .needsYou)
        #expect(MapStatus.of(meta("a", .exited, exit: 0), activity: nil, openQuestion: false, stuck: true).state == .exited)
        // Progress drops the flag from the set the map is given, and the pebble is working again.
        let rows = [meta("a")]
        let flagged = AgentMap.build(sessions: rows, activities: ["a": .busy], chains: ChainBook(), handoffs: [],
                                     trackedPrs: [], questionAskers: [], stuck: ["a"])
        #expect(flagged.sessions.first?.status.state == .stalled)
        let cleared = AgentMap.build(sessions: rows, activities: ["a": .busy], chains: ChainBook(), handoffs: [],
                                     trackedPrs: [], questionAskers: [], stuck: [])
        #expect(cleared.sessions.first?.status.state == .working)
    }

    @Test func failedIsARefusedPromptOrAnAbnormalExitNotSleep() {
        #expect(MapStatus.of(meta("a", .exited, exit: 137), activity: nil, openQuestion: false)
            == MapStatus(state: .failed, processGone: true))
        #expect(MapStatus.of(meta("a", delivery: "refused"), activity: .idle, openQuestion: false).state == .failed)
        #expect(MapStatus.of(meta("a", delivery: "failed"), activity: .busy, openQuestion: false).state == .failed)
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
        #expect(MapStatus.of(meta("a"), activity: .idle, openQuestion: false, stalledHandoff: true).state == .stalled)
        #expect(MapStatus.of(meta("a"), activity: .idle, openQuestion: false).state == .idle)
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
}
