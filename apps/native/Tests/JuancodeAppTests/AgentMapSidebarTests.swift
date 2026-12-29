import AppKit
import Testing
import JuancodeClient
import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

@MainActor @Suite struct AgentMapSidebarTests {
    @Test func splitUsesVisibleMapSessionAndRoutesFocusToEachPanesOwnShell() {
        guard TerminalBackend.shared.useGhostty else { return }
        let sessions = ["left", "right", "covered"].map { id in
            SessionMeta(id: id, provider: .codex, cwd: "/repo", title: id,
                status: .running, exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil,
                skipPermissions: false, worktreePath: nil, usage: nil)
        }
        let app = AppModel(core: FakeOracleCore(sessions))
        app.sessions = sessions
        app.selection = "covered"
        app.showingAgentMap = true
        app.agentMapLastSession = "left"
        app.agentMapTerminalHost = "left"
        app.openInSplit("right")
        // The split stays on the map: the covered Sessions view keeps its own selection.
        #expect(app.showingAgentMap && app.selection == "covered")
        #expect(app.sessionPair(for: "left")?.second == "right")
        #expect(app.agentMapTerminalPartner == "right")
        #expect(app.sessionPopOuts.owner(of: "right", mapPanelHost: "left", mapPanelPartner: "right") == .mapPanel)
        app.showingAgentMap = false
        app.selection = "left"
        app.editorTabs.openedTerminal("a", for: "left")
        app.editorTabs.openedTerminal("b", for: "right")
        app.showSessionTab(.terminal("b"), for: "right")
        #expect(app.selection == "right")
        #expect(app.sessionTerminalFocusTokens["b"] == 1)
        app.activatePairedPane("left")
        app.focusTerminal()
        #expect(app.sessionTerminalFocusTokens["a"] == 1)
        #expect(app.sessionTerminalFocusTokens["b"] == 1)
        app.closeSessionTerminal("a", for: "left")
        #expect(app.sessionPair(for: "left")?.second == "right")
        #expect(app.editorTabs.activeTab(for: "left") == .agent)
        #expect(app.editorTabs.activeTab(for: "right") == .terminal("b"))
    }

    @Test func editorTargetsMountedWorktreeAndNeverTheCoveredSelection() {
        let session = SessionMeta(id: "visible", provider: .codex, cwd: "/repo", title: "Work",
            status: .running, exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil,
            skipPermissions: false, worktreePath: "/checkout", usage: nil)
        _ = NSApplication.shared
        let core = FakeOracleCore([session], liveIds: [session.id], capabilities: ["editor"])
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        app.selection = "covered"
        app.showingAgentMap = true
        performShortcut(.openEditor, model: app, oracle: oracle)
        #expect(core.editorRoots.withLock { $0 }.isEmpty)
        app.agentMapLastSession = session.id
        performShortcut(.openEditor, model: app, oracle: oracle)
        #expect(core.editorRoots.withLock { $0 } == ["/checkout"])
        #expect(app.selection == "covered")
    }

    @Test func reselectingTheMountedMapSessionRefocusesOnlyItsTerminal() {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        app.selection = "covered-session"
        app.showingAgentMap = true
        app.agentMapSelection = ["restored-alpha"]
        app.agentMapLastSession = "restored-alpha"
        app.agentMapTerminalHost = "restored-alpha"
        var keys: [AgentMapPanelKey] = []
        app.agentMapPanelKeys = ("restored-alpha", { keys.append($0) })
        let token = app.terminalFocusToken
        app.suppressTerminalAutoFocus = true
        app.refocusMapSession("restored-alpha")
        app.refocusMapSession("restored-alpha")
        #expect(keys == [.focusTerminal, .focusTerminal])
        #expect(!app.suppressTerminalAutoFocus)
        #expect(app.selection == "covered-session")
        #expect(app.agentMapSelection == ["restored-alpha"])
        #expect(app.agentMapLastSession == "restored-alpha")
        #expect(app.terminalFocusToken == token)
        app.refocusMapSession("beta")
        app.showingAgentMap = false
        app.refocusMapSession("restored-alpha")
        #expect(keys == [.focusTerminal, .focusTerminal])
        #expect(app.terminalFocusToken == token)
    }

    @Test func historyRowOpensInMapWithoutPinningOrActivating() {
        _ = NSApplication.shared
        let core = FakeOracleCore([])
        let app = AppModel(core: core)
        let id = UUID().uuidString
        app.sessions = [SessionMeta(id: id, provider: .claude, cwd: "/p", title: "old", status: .exited,
                                    exitCode: 0, createdAt: 1, updatedAt: 1, cliSessionId: nil,
                                    skipPermissions: false, worktreePath: nil, usage: nil)]
        app.showingAgentMap = true
        app.mapStore.rebuild()
        #expect(app.agentMap.hidden.contains { $0.id == id })
        app.attachRunningMapSession(id)
        #expect(core.attachedIds.withLock { $0 }.isEmpty)
        app.sessions[0].status = .running
        app.attachRunningMapSession(id)
        #expect(core.attachedIds.withLock { $0 } == [id])
        app.sessions[0].status = .exited
        let before = app.selection
        #expect(app.pickOnAgentMap(.session(id)))
        #expect(app.agentMapSidebarRequest == .session(id))
        #expect(app.showingAgentMap && app.selection == before)
        #expect(!app.mapPinned.contains(id))
        let project = app.agentMapProject
        defer { app.agentMapProject = project }
        app.agentMapProject = "/unrelated-project"
        #expect(app.sessionOnAgentMap(id)?.id == id)
        app.hoverOnAgentMap(id)
        #expect(app.agentMapHoveredSession == id)
        #expect(app.agentMapSidebarRequest == .session(id))
        #expect(app.selection == before)
        var successor = app.sessions[0]
        successor.id = UUID().uuidString
        successor.successorOf = id
        app.sessions.append(successor)
        app.mapStore.rebuild()
        #expect(app.sessionOnAgentMap(id)?.id == successor.id)
        app.hoverOnAgentMap(id)
        #expect(app.agentMapHoveredSession == successor.id)
        app.hoverOnAgentMap(nil, leaving: id)
        #expect(app.agentMapHoveredSession == nil)
    }

    /// juancode-wqwy: a running session the map's filters and lens hide still opens from the
    /// sidebar, and clicking its row again re-sends the pick.
    @Test func sidebarPickOpensSessionHiddenByFiltersAndLensEveryClick() {
        _ = NSApplication.shared
        let id = UUID().uuidString
        let meta = SessionMeta(id: id, provider: .codex, cwd: "/luma-desktop", title: "running",
                               status: .running, exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil,
                               skipPermissions: false, worktreePath: nil, usage: nil)
        let app = AppModel(core: FakeOracleCore([meta]))
        app.sessions = [meta]
        app.showingAgentMap = true
        app.mapStore.rebuild()
        let project = app.agentMapProject
        defer { app.agentMapProject = project; app.agentMapFocusScope = nil }
        app.agentMapProject = "/unrelated-project"
        app.agentMapFocusScope = .chains(["other-chain"])
        #expect(!MapProjects.showing(app.agentMap, groups: app.mapStore.groups, project: app.agentMapProject).sessions.contains { $0.id == id })
        #expect(app.canOpenMapTerminal(id))
        for _ in 0..<2 {
            #expect(app.pickOnAgentMap(.session(id)))
            #expect(app.agentMapSidebarRequest == .session(id))
            app.agentMapSidebarRequest = nil // the map consumes it
        }
    }

    @Test func hoverAndFocusKeepTheMapTypingTargetAndSelectionSeparate() {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        #expect(app.showingAgentMap)
        app.selection = "covered-session"
        app.showingAgentMap = true
        app.agentMapSelection = ["selected-pebble"]
        app.agentMapTerminalHost = "selected-pebble"
        var keys: [AgentMapPanelKey] = []
        app.agentMapPanelKeys = ("selected-pebble", { keys.append($0) })
        let token = app.terminalFocusToken

        app.hoverOnAgentMap("preview")
        app.hoverOnAgentMap(nil, leaving: "previous-preview")
        #expect(app.agentMapHoveredSession == "preview")
        app.focusTerminal()
        #expect(keys == [.focusTerminal])
        #expect(app.terminalFocusToken == token)
        #expect(app.selection == "covered-session")
        #expect(app.agentMapSelection == ["selected-pebble"])
        #expect(app.agentMapTerminalHost == "selected-pebble")
        app.hoverOnAgentMap(nil, leaving: "preview")
        #expect(app.agentMapHoveredSession == nil)
        app.hoverOnAgentMap("preview")
        app.showingAgentMap = false
        #expect(app.agentMapHoveredSession == nil)
        app.focusTerminal()
        #expect(app.terminalFocusToken == token + 1)
        #expect(keys == [.focusTerminal])
        app.showingAgentMap = true
        app.selectSidebarSession("selected-pebble")
        app.focusTerminal()
        #expect(!app.showingAgentMap)
        #expect(app.selection == "selected-pebble")
        #expect(app.terminalFocusToken == token + 2)
        #expect(keys == [.focusTerminal])
    }

    /// Clicking a closed/dormant sidebar session without saved output routes on-map through
    /// `agentMap.hidden`, and off-map bumps `paneOpenToken` even when already selected so
    /// `SessionContainer` re-runs `openPersistedPane`.
    @Test func closedDormantSidebarSessionReopensOnMapAndOffMapIncludingRepeatedSelection() {
        _ = NSApplication.shared
        let id = UUID().uuidString
        let dormant = SessionMeta(id: id, provider: .codex, cwd: "/luma-desktop",
                                  title: "Fix desktop chat entry", status: .exited, exitCode: 0,
                                  createdAt: 1, updatedAt: 2, cliSessionId: "cli-slot-18",
                                  skipPermissions: false, worktreePath: "/worktrees/slot-18",
                                  usage: nil, dormant: true)
        let app = AppModel(core: FakeOracleCore([dormant]))
        app.sessions = [dormant]
        app.mapStore.rebuild()

        // On-map: dormant session sits in agentMap.hidden and sidebar click targets it.
        app.showingAgentMap = true
        #expect(app.agentMap.hidden.contains { $0.id == id })
        #expect(app.pickOnAgentMap(.session(id)))
        #expect(app.agentMapSidebarRequest == .session(id))

        // Off-map: first selection and repeated selection both mark opening and bump paneOpenToken.
        app.showingAgentMap = false
        let t0 = app.paneOpenToken
        app.selectSidebarSession(id)
        #expect(app.selection == id)
        #expect(app.isActivating(id))
        #expect(app.paneOpenToken == t0 + 1)

        // Re-selecting the same dormant session (e.g. after returning from map) re-triggers open.
        app.showingAgentMap = true
        app.selectSidebarSession(id)
        #expect(!app.showingAgentMap)
        #expect(app.selection == id)
        #expect(app.isActivating(id))
        #expect(app.paneOpenToken == t0 + 2)
    }
}
