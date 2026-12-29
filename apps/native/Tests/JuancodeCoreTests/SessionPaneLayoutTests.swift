import Testing
@testable import JuancodeCore

@Suite struct SessionPaneLayoutTests {
    @Test func theFractionIsClampedSoNeitherPaneCollapses() {
        #expect(SessionPaneLayout.clamp(0.01) == 0.2)
        #expect(SessionPaneLayout.clamp(0.99) == 0.8)
        #expect(SessionPaneLayout.clamp(.nan) == 0.5)
        #expect(SessionPair(first: "a", second: "b", fraction: 2).fraction == 0.8)
    }
}
