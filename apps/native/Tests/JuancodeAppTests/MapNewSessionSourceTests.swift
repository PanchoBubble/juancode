import AppKit
import Testing
import JuancodeClient
@testable import JuancodeApp

/// Map ⌘N clones the open side terminal's session, else the open Assistant's, else nothing
/// (the work composer) — juancode-m3mt.44.
@Suite struct MapNewSessionSourceTests {
    @MainActor @Test func terminalBeatsAssistantAndNothingOpenMeansComposer() {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        #expect(app.mapNewSessionSource == nil)
        app.agentMapAssistantSession = "assistant-scope"
        #expect(app.mapNewSessionSource == "assistant-scope")
        app.agentMapTerminalHost = "terminal"
        #expect(app.mapNewSessionSource == "terminal")
        app.agentMapAssistantSession = nil
        #expect(app.mapNewSessionSource == "terminal")
        // A source that is not a live session clones nothing rather than the selection.
        app.selection = "other"
        #expect(app.newSessionTarget(sessionId: "terminal") == nil)
    }
}
