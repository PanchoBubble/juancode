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
