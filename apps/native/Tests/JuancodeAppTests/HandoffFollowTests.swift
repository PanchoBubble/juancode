import Testing
import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

/// juancode-m3mt.25 (the open session follows its handoff successor).
@Suite struct HandoffFollowTests {
    private func meta(_ id: String, cwd: String = "/p") -> SessionMeta {
        SessionMeta(id: id, provider: .claude, cwd: cwd, title: id, status: .running,
                    exitCode: nil, createdAt: 0, updatedAt: 0, cliSessionId: nil,
                    skipPermissions: false, worktreePath: nil, usage: nil)
    }

    private func handoff(_ id: String, _ from: String, _ to: String) -> ChainHandoff {
        ChainHandoff(id: id, chainSlug: "c", source: .session(from), target: .session(to), summary: "")
    }

    @Test func selectedSourceMovesToItsSuccessorOnce() {
        var f = HandoffFollow()
        f.observe([])
        f.observe([handoff("h1", "a", "b")])
        let all = [meta("a"), meta("b")]
        #expect(f.successorToSelect(selection: "a", sessions: all) == "b")
        #expect(f.successorToSelect(selection: "a", sessions: all) == nil)
    }

    @Test func waitsForTheSuccessorToExist() {
        var f = HandoffFollow()
        f.observe([])
        f.observe([handoff("h1", "a", "b")])
        #expect(f.successorToSelect(selection: "a", sessions: [meta("a")]) == nil)
        #expect(f.successorToSelect(selection: "a", sessions: [meta("a"), meta("b")]) == "b")
    }

    @Test func unselectedSourceNeverMovesSelection() {
        var f = HandoffFollow()
        f.observe([])
        f.observe([handoff("h1", "a", "b")])
        let all = [meta("a"), meta("b")]
        #expect(f.successorToSelect(selection: "other", sessions: all) == nil)
        // Navigating back to the source later does not replay the handoff.
        #expect(f.successorToSelect(selection: "a", sessions: all) == nil)
    }

    @Test func handoffsRecordedBeforeConnectingAreHistory() {
        var f = HandoffFollow()
        f.observe([handoff("h1", "a", "b")])
        #expect(f.successorToSelect(selection: "a", sessions: [meta("a"), meta("b")]) == nil)
    }

    @Test func workHandedToADifferentCheckoutIsNotARollover() {
        var f = HandoffFollow()
        f.observe([])
        f.observe([handoff("h1", "a", "b")])
        #expect(f.successorToSelect(selection: "a", sessions: [meta("a"), meta("b", cwd: "/q")]) == nil)
    }

    @Test func ownOutcomeAndTheRecordedHandoffFireOnce() {
        var f = HandoffFollow()
        f.observe([])
        let all = [meta("a"), meta("b")]
        f.watch(source: "a", target: "b")
        #expect(f.successorToSelect(selection: "a", sessions: all) == "b")
        f.observe([handoff("h1", "a", "b")])
        #expect(f.successorToSelect(selection: "a", sessions: all) == nil)
    }
}
