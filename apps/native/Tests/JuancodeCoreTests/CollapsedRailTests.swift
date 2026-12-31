import Testing
@testable import JuancodeCore

/// juancode-jx9m.13: the collapsed rail's counts must match the expanded project headers.
@Suite struct CollapsedRailTests {
    @Test func countsMatchHeadersFoldIdleAndKeepSidebarOrder() {
        let layout = CollapsedRail.layout([
            ("/w/luma-core", true, true), ("/w/luma-core", true, false), ("/w/luma-core", false, false),
            ("/w/juancode", true, false), ("/w/juancode/apps/native", true, true),
            ("/w/zeta", false, false), ("/w/alpha", false, false),
        ], order: ["/w/luma-core"])
        #expect(layout.tiles.map(\.project) == ["/w/luma-core", "/w/juancode"])
        #expect(layout.tiles.map(\.open) == [2, 2])
        #expect(layout.tiles.map(\.working) == [1, 1])
        #expect((layout.open, layout.working) == (4, 2))
        #expect(layout.inactive.map(\.project) == ["/w/alpha", "/w/zeta"])
        #expect(layout.tiles.map(\.initials) == ["LC", "JU"])
    }
}
