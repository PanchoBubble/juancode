import Testing
@testable import JuancodeApp

@Suite @MainActor struct SidebarSelectionTests {
    @Test func projectCollapseHonorsManualChoicesDuringDiscoveryAndRefresh() {
        for discovering in [false, true] {
            #expect(SidebarView.projectIsCollapsed(
                "/project", defaults: [], choices: ["/project": true], discovering: discovering))
            #expect(!SidebarView.projectIsCollapsed(
                "/project", defaults: ["/project"], choices: ["/project": false], discovering: discovering))
        }
        // Filters and history reveal default-folded matches until the user makes a choice.
        #expect(!SidebarView.projectIsCollapsed(
            "/project", defaults: ["/project"], choices: [:], discovering: true))
        #expect(SidebarView.projectIsCollapsed(
            "/project", defaults: ["/project"], choices: [:], discovering: false))
        // Discovering another project does not alter this project's explicit collapse.
        #expect(SidebarView.projectIsCollapsed(
            "/project", defaults: ["/new"], choices: ["/project": true], discovering: true))
    }

    @Test func highlightsTheOpenSessionAndItsRolledUpPredecessor() {
        let shown: (String, Set<String>, String?) -> Bool = {
            SidebarView.isRowSelected($0, multiSelected: [], agentMapSelection: $1, agentMapTerminalHost: $2)
        }
        #expect(shown("s-map", ["s-map", "s-prev"], "s-map"))
        #expect(shown("s-prev", ["s-map", "s-prev"], "s-map"))
        #expect(!shown("s-other", ["s-map", "s-prev"], "s-map"))
        #expect(shown("s-host", [], "s-host"))
        #expect(!shown("s-map", [], nil)) // the panel closed
    }

    @Test func bulkSelectionTakesPrecedence() {
        #expect(SidebarView.isRowSelected("s-bulk", multiSelected: ["s-bulk"],
                                          agentMapSelection: ["s-map"], agentMapTerminalHost: "s-map"))
        #expect(!SidebarView.isRowSelected("s-map", multiSelected: ["s-bulk"],
                                           agentMapSelection: ["s-map"], agentMapTerminalHost: "s-map"))
    }
}
