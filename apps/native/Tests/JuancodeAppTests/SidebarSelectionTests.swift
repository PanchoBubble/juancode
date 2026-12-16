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

    @Test func highlightsNormalSelectionWhenMapIsClosed() {
        #expect(SidebarView.isRowSelected(
            "s-1", multiSelected: [], showingAgentMap: false,
            selection: "s-1", agentMapSelection: ["s-2"], agentMapTerminalHost: "s-2"))
        #expect(!SidebarView.isRowSelected(
            "s-2", multiSelected: [], showingAgentMap: false,
            selection: "s-1", agentMapSelection: ["s-2"], agentMapTerminalHost: "s-2"))
    }

    @Test func highlightsMapPanelSessionInsteadOfStaleSelectionWhenMapIsOpen() {
        // Clicking a sidebar row or map pebble opens the map panel without changing `selection`.
        #expect(SidebarView.isRowSelected(
            "s-map", multiSelected: [], showingAgentMap: true,
            selection: "s-stale", agentMapSelection: ["s-map", "s-prev"], agentMapTerminalHost: "s-map"))
        // A predecessor rolled into the selected pebble also highlights.
        #expect(SidebarView.isRowSelected(
            "s-prev", multiSelected: [], showingAgentMap: true,
            selection: "s-stale", agentMapSelection: ["s-map", "s-prev"], agentMapTerminalHost: "s-map"))
        // The stale hidden Sessions-view selection must not stay highlighted.
        #expect(!SidebarView.isRowSelected(
            "s-stale", multiSelected: [], showingAgentMap: true,
            selection: "s-stale", agentMapSelection: ["s-map", "s-prev"], agentMapTerminalHost: "s-map"))
        // Terminal host alone also counts when set.
        #expect(SidebarView.isRowSelected(
            "s-host", multiSelected: [], showingAgentMap: true,
            selection: "s-stale", agentMapSelection: [], agentMapTerminalHost: "s-host"))
    }

    @Test func clearsHighlightWhenMapPanelClosesAndUpdatesOnPebbleSwitch() {
        // Closing the map session panel clears both map selection and terminal host.
        #expect(!SidebarView.isRowSelected(
            "s-stale", multiSelected: [], showingAgentMap: true,
            selection: "s-stale", agentMapSelection: [], agentMapTerminalHost: nil))
        #expect(!SidebarView.isRowSelected(
            "s-map", multiSelected: [], showingAgentMap: true,
            selection: "s-stale", agentMapSelection: [], agentMapTerminalHost: nil))

        // Selecting another pebble on the map moves the sidebar highlight to it.
        #expect(!SidebarView.isRowSelected(
            "s-map", multiSelected: [], showingAgentMap: true,
            selection: "s-stale", agentMapSelection: ["s-other"], agentMapTerminalHost: "s-other"))
        #expect(SidebarView.isRowSelected(
            "s-other", multiSelected: [], showingAgentMap: true,
            selection: "s-stale", agentMapSelection: ["s-other"], agentMapTerminalHost: "s-other"))
    }

    @Test func bulkSelectionTakesPrecedenceOverMapAndNormalSelection() {
        #expect(SidebarView.isRowSelected(
            "s-bulk", multiSelected: ["s-bulk"], showingAgentMap: true,
            selection: "s-1", agentMapSelection: ["s-map"], agentMapTerminalHost: "s-map"))
        #expect(!SidebarView.isRowSelected(
            "s-map", multiSelected: ["s-bulk"], showingAgentMap: true,
            selection: "s-1", agentMapSelection: ["s-map"], agentMapTerminalHost: "s-map"))
        #expect(!SidebarView.isRowSelected(
            "s-1", multiSelected: ["s-bulk"], showingAgentMap: false,
            selection: "s-1", agentMapSelection: [], agentMapTerminalHost: nil))
    }
}
