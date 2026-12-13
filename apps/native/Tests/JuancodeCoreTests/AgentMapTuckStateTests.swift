import Testing
@testable import JuancodeCore

/// Tucked sessions on the map's edge: tuck/resume keep the panel's tab and width, only an
/// explicit close removes one, at most three stack, and a pull opens past 40%.
@Suite struct AgentMapTuckStateTests {
    private struct Panel: Equatable, Sendable {
        var tab: String
        var width: String
    }

    @Test func resumeRestoresTabAndWidthAndLeavesTheEdge() {
        var s = AgentMapTuckState<Panel>()
        s.tuck("a", panel: Panel(tab: "transcript", width: "focus"))
        #expect(s.ids == ["a"])
        #expect(s.resume("a") == Panel(tab: "transcript", width: "focus"))
        #expect(s.ids.isEmpty)
        #expect(s.resume("a") == nil)
    }

    @Test func onlyExplicitCloseOrReconcileRemoves() {
        var s = AgentMapTuckState<Panel>()
        s.tuck("a", panel: Panel(tab: "terminal", width: "work"))
        s.tuck("b", panel: Panel(tab: "details", width: "work"))
        s.close("a")
        #expect(s.ids == ["b"])
        s.tuck("c", panel: Panel(tab: "terminal", width: "work"))
        s.reconcile(liveIds: ["c"])
        #expect(s.ids == ["c"])
    }

    @Test func stackCapsAtThreeNewestFirst() {
        var s = AgentMapTuckState<Panel>()
        for id in ["a", "b", "c", "d"] { s.tuck(id, panel: Panel(tab: id, width: "work")) }
        #expect(s.ids == ["d", "c", "b"])
        // Tucking one already there moves it on top with its new panel, no duplicate.
        s.tuck("b", panel: Panel(tab: "details", width: "focus"))
        #expect(s.ids == ["b", "d", "c"])
        #expect(s.entries[0].panel == Panel(tab: "details", width: "focus"))
    }

    @Test func pullOpensAtFortyPercent() {
        typealias S = AgentMapTuckState<Panel>
        #expect(S.dragShouldOpen(dragDistance: 400, panelWidth: 1000))
        #expect(!S.dragShouldOpen(dragDistance: 399, panelWidth: 1000))
        #expect(!S.dragShouldOpen(dragDistance: -500, panelWidth: 1000))
        #expect(!S.dragShouldOpen(dragDistance: 10, panelWidth: 0))
    }
}
