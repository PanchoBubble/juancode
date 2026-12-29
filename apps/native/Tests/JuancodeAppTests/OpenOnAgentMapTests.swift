import AppKit
import Testing
import JuancodeClient
import JuancodeCore
@testable import JuancodeApp

/// juancode-givn.3: any session id opens in the Agents at work session panel, or says why not.
@MainActor @Suite struct OpenOnAgentMapTests {
    private func meta(_ id: String, kind: SessionKind = .agent, archived: Bool = false) -> SessionMeta {
        var m = SessionMeta(id: id, provider: .codex, cwd: "/repo", title: id, status: .running,
                            exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: "cli-\(id)",
                            skipPermissions: false, worktreePath: nil, usage: nil)
        m.kind = kind
        m.archived = archived
        return m
    }

    @Test func opensIdsWithoutACardAndSaysWhyWhenItCannot() {
        _ = NSApplication.shared
        let rows = [meta("archived", archived: true), meta("editor", kind: .editor)]
        let app = AppModel(core: FakeOracleCore(rows, liveIds: ["archived"]))
        app.sessions = rows
        app.mapStore.rebuild()
        #expect(app.sessionOnAgentMap("archived") == nil)

        app.openOnAgentMap("archived")
        #expect(app.agentMapFocusRequest == "archived")
        #expect(app.panelSession("archived")?.title == "archived")
        #expect(app.errorMessage == nil)

        // A discovered conversation we already own opens that row instead of a second one.
        var external = meta("cli-archived")
        external.cliSessionId = "cli-archived"
        app.externalSessions = [external]
        app.agentMapFocusRequest = nil
        app.openOnAgentMap("cli-archived")
        #expect(app.agentMapFocusRequest == "archived")

        for id in ["editor", "nowhere"] {
            app.agentMapFocusRequest = nil
            app.errorMessage = nil
            app.openOnAgentMap(id)
            #expect(app.agentMapFocusRequest == nil)
            #expect(app.errorMessage != nil)
        }
    }

    /// Opening the panel is what counts as seeing finished work, and a relaunch remembers it.
    @Test func openingASessionMarksItsWorkSeen() throws {
        _ = NSApplication.shared
        let suite = "opened-on-map-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        OpenedSessions(since: 0).save(to: defaults)
        let core = FakeOracleCore([meta("a"), meta("b")], liveIds: [])
        let app = AppModel(core: core, dismissalsDefaults: defaults)
        app.showingAgentMap = true
        app.agentMapActivePanel = nil
        #expect(app.openedSessions.isUnseen("a", lastActivity: 5))
        app.agentMapLastSession = "a"
        let relaunched = AppModel(core: core, dismissalsDefaults: defaults)
        #expect(!relaunched.openedSessions.isUnseen("a", lastActivity: 5))
        #expect(relaunched.openedSessions.isUnseen("b", lastActivity: 5))
    }

    @Test func clearsTheProjectFilterThatHidesTheSession() {
        _ = NSApplication.shared
        let rows = [meta("filtered")]
        let app = AppModel(core: FakeOracleCore(rows, liveIds: ["filtered"]))
        app.sessions = rows
        app.mapStore.rebuild()
        let filter = app.agentMapProject
        defer { app.agentMapProject = filter }
        app.agentMapProject = "/elsewhere"
        #expect(app.agentMapHiddenProject("filtered") != nil)
        app.openOnAgentMap("filtered")
        #expect(app.agentMapProject == nil)
        #expect(app.agentMapFocusRequest == "filtered")
    }
}
