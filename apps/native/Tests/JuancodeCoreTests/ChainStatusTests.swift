import Foundation
import Testing
@testable import JuancodeCore

/// The chain status model (juancode-jx9m.15): only what needs the owner or is stuck stays
/// loud; a failure nobody has to act on is Done, ended early.
@Suite struct ChainStatusTests {
    private func s(_ id: String, _ state: MapState, exit: Int? = nil, gone: Bool = true) -> MapSession {
        MapSession(id: id, seatKey: id, title: id, status: MapStatus(state: state, processGone: gone),
                   predecessors: [], children: [], subchains: [], exitCode: exit)
    }

    @Test func stalledIsBlockedWithAReason() {
        let status = ChainStatus.of(s("a", .stalled, gone: false))
        #expect(status.needsAttention)
        #expect(status.reason?.hasPrefix("Stalled") == true)
    }

    @Test func promptDeliveryFailureIsBlockedEvenWithSuccessors() {
        let status = ChainStatus.of(s("a", .failed, gone: false), superseded: true)
        #expect(status.reason?.hasPrefix("Never started") == true)
    }

    @Test func crashBlocksOnlyUntilTheChainMovesPast() {
        let crash = s("a", .failed, exit: 1)
        #expect(ChainStatus.of(crash).reason?.contains("exit 1") == true)
        #expect(WorkRow.of([crash])?.line == "Crashed and nothing took over")
        #expect(ChainStatus.of(siblings: [crash, s("b", .working, gone: false)]) == [.stopped, .working])
        #expect(ChainStatus.of(siblings: [s("b", .done), crash]).last?.needsAttention == true)
    }

    @Test func wholeMapJudgesSiblingsTogetherButNotUnchainedSessions() {
        var lead = s("lead", .working, gone: false)
        lead.children = [s("crashed", .failed, exit: 1), s("retry", .working, gone: false)]
        let chain = MapChain(slug: "c", name: "c", roots: [lead], subchains: [])
        let map = AgentMap(chains: [chain], unchained: [s("solo", .failed, exit: 3), s("other", .done)], links: [])
        let all = ChainStatus.all(in: map)
        #expect(all["crashed"] == .stopped)
        #expect(all["solo"]?.needsAttention == true)
        #expect(all.count == 5)
    }

    /// juancode-jx9m.17: a kill is not a crash, and a settled (Older) chain blocks nothing.
    @Test func killedAndSettledSessionsAreEndedEarlyNeverBlocked() {
        for code in [129, 137, 143] {
            #expect(ChainStatus.of(s("a", .failed, exit: code)) == .stopped)
        }
        #expect(ChainStatus.of(s("a", .failed, exit: 1)).needsAttention)
        for settled in [s("a", .failed, exit: 1), s("a", .failed), s("a", .stalled, gone: false)] {
            #expect(ChainStatus.of(settled, settled: true) == .stopped)
        }
        #expect(ChainStatus.of(s("a", .needsYou), settled: true) == .needsYou)
        #expect(ChainStatus.of(s("a", .done), settled: true) == .stopped)
    }

    @Test func acknowledgedCrashIsEndedEarlyNotFailed() {
        // AgentMap.build settles an acknowledged crash into exited, keeping its exit code.
        #expect(ChainStatus.of(s("a", .exited, exit: 2)) == .stopped)
        #expect(ChainStatus.of(s("a", .exited, exit: 0)) == .stopped)
    }

    @Test func everyOtherStateMaps() {
        #expect(ChainStatus.of(s("a", .needsYou)) == .needsYou)
        #expect(ChainStatus.of(s("a", .starting, gone: false)) == .working)
        #expect(ChainStatus.of(s("a", .idle, gone: false)) == .idle)
    }

    /// juancode-givn.18: an exited session is Done only with a saved result.
    @Test func exitedIsDoneOnlyWithASavedResult() {
        var saved = s("a", .exited, exit: 0)
        saved.result = "- Exported the logo"
        #expect(WorkRow.of([saved]) == WorkRow(status: .done, line: "Exported the logo", sessionId: "a"))
        #expect(WorkRow.of([s("b", .exited, exit: 143)])
            == WorkRow(status: .stopped, line: "Stopped without saving a result", sessionId: "b"))
    }

    @Test func aRunningChildMakesTheRowWorking() {
        let row = WorkRow.of([s("lead", .idle, gone: false), s("kid", .working, gone: false)])
        #expect(row == WorkRow(status: .working, line: "Waiting on kid", sessionId: "kid"))
    }
}
