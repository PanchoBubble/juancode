import AppKit
import Testing
import JuancodeClient
@testable import JuancodeApp

/// Map ⌘N: from the Assistant a new Assistant chat, never a session in the scoped project;
/// from the open side terminal a clone of it; else the work composer (juancode-m3mt.44).
@Suite struct MapNewSessionSourceTests {
    @MainActor @Test func assistantStartsAChatTerminalClonesAndNothingOpenMeansComposer() {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        #expect(app.mapNewSession == .composer)
        app.agentMapTerminalHost = "terminal"
        #expect(app.mapNewSession == .clone("terminal"))
        app.agentMapActivePanel = .assistant
        #expect(app.mapNewSession == .assistantChat)
        app.agentMapActivePanel = .prs
        app.agentMapTerminalHost = nil
        #expect(app.mapNewSession == .composer)
        // A source that is not a live session clones nothing rather than the selection.
        app.selection = "other"
        #expect(app.newSessionTarget(sessionId: "terminal") == nil)
    }
}
