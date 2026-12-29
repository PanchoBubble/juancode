import AppKit
import JuancodeCore
import JuancodeWire
import SwiftUI
import Testing
@testable import JuancodeApp

@MainActor @Suite(.serialized) struct SessionHistoryNavigationTests {
    private func meta(_ id: String, cwd: String = "/tmp/nav-project") -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: cwd, title: id,
                    status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                    cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
    }

    @Test func sessionPrOpensItsWorktreeBranchAndClosesBackToTheMap() {
        _ = NSApplication.shared
        let session = meta("work", cwd: "/tmp/nav-worktree")
        let app = AppModel(core: FakeOracleCore([session]))
        app.sessions = [session]
        app.agentMapLastSession = session.id
        let root = "/tmp/nav-project"
        app.worktreeRepoRoots[session.cwd] = root
        let pr = PullRequest(number: 42, title: "Fix", url: "https://github.com/test/repo/pull/42",
                             branch: "fix", draft: false, checks: .pending, author: "owner")
        app.prsByCwd[root] = PrListResult(available: true, prs: [pr])
        #expect(app.openPr(forSession: session) == nil)
        app.gitStateByCwd[session.cwd] = .unknown
        app.gitStateByCwd[session.cwd]?.branch = pr.branch
        #expect(app.openPr(forSession: session) == pr)
        app.openGitHubForSession(session)
        #expect(app.showingGitHub && app.githubScope == root)
        #expect(app.selectedGitHubPr?.1 == pr && !app.github.detailWantsDiff)
        app.openAgentMap()
        #expect(app.showingAgentMap && !app.showingGitHub && app.agentMapLastSession == session.id)
    }

    @Test func openingASessionOnAgentsAtWorkMakesItTheFirstToReviveAtLaunch() {
        _ = NSApplication.shared
        let key = "juancode.lastFocusedSession"
        let previous = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        let rows = [meta("first"), meta("on-map")]
        let app = AppModel(core: FakeOracleCore(rows, liveIds: Set(rows.map(\.id))))
        app.sessions = rows
        app.agentMapLastSession = "first"
        #expect(UserDefaults.standard.string(forKey: key) == "first")
        app.agentMapLastSession = "on-map"
        #expect(UserDefaults.standard.string(forKey: key) == "on-map")
        app.agentMapLastSession = nil // tucked: still the last one used
        #expect(UserDefaults.standard.string(forKey: key) == "on-map")
    }

    @Test func mapSessionVisitsStepBackAndForwardThroughMountedMap() async {
        _ = NSApplication.shared
        let a = meta("map-a"), b = meta("map-b"), c = meta("map-c")
        let rows = [a, b, c]
        let core = FakeOracleCore(rows, liveIds: Set(rows.map(\.id)))
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        let previousProject = app.agentMapProject
        defer { app.agentMapProject = previousProject }
        app.sessions = rows
        app.agentMapProject = nil
        app.mapStore.rebuild()

        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1000, height: 680),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        app.workspaceWidth = 1000
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            AgentMapToolbar()
            AgentMapView()
        }.environment(app).environment(oracle).environment(\.colorScheme, .dark))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(120)

        #expect(!app.canGoBack)
        #expect(!app.canGoForward)

        app.agentMap(.terminal(a.id))
        await Nap.ms(180)
        #expect(app.agentMapLastSession == a.id)
        #expect(app.agentMapTerminalHost == a.id)
        #expect(!app.canGoBack)

        app.agentMap(.terminal(b.id))
        await Nap.ms(180)
        #expect(app.agentMapLastSession == b.id)
        #expect(app.agentMapTerminalHost == b.id)
        #expect(app.canGoBack)
        #expect(!app.canGoForward)

        app.agentMap(.terminal(c.id))
        await Nap.ms(180)
        #expect(app.agentMapLastSession == c.id)
        #expect(app.agentMapTerminalHost == c.id)

        // Back via shared shortcut path: C -> B -> A.
        performShortcut(.navigateBack, model: app, oracle: oracle)
        await Nap.ms(180)
        #expect(app.showingAgentMap)
        #expect(app.agentMapLastSession == b.id)
        #expect(app.agentMapTerminalHost == b.id)
        #expect(app.canGoBack)
        #expect(app.canGoForward)

        // Re-selecting B is a no-op and preserves Forward -> C.
        app.agentMap(.terminal(b.id))
        await Nap.ms(80)
        #expect(app.canGoForward)

        performShortcut(.navigateBack, model: app, oracle: oracle)
        await Nap.ms(180)
        #expect(app.agentMapLastSession == a.id)
        #expect(app.agentMapTerminalHost == a.id)
        #expect(!app.canGoBack)
        #expect(app.canGoForward)

        // Forward via shared shortcut path: A -> B -> C.
        performShortcut(.navigateForward, model: app, oracle: oracle)
        await Nap.ms(180)
        #expect(app.agentMapLastSession == b.id)
        #expect(app.agentMapTerminalHost == b.id)

        performShortcut(.navigateForward, model: app, oracle: oracle)
        await Nap.ms(180)
        #expect(app.agentMapLastSession == c.id)
        #expect(app.agentMapTerminalHost == c.id)
        #expect(app.canGoBack)
        #expect(!app.canGoForward)
    }

    /// The window's whole detail area with more live sessions than the pane pool keeps: every
    /// switch, and every cover opened and closed, ends on the asked-for session's terminal,
    /// and no session is killed or started.
    @Test func manyLiveSessionsSurviveSwitchingAndCoversInTheDetailArea() async throws {
        _ = NSApplication.shared
        let rows = (1...7).map { meta("many-\($0)") }
        let core = FakeOracleCore(rows, liveIds: Set(rows.map(\.id)))
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        let previousProject = app.agentMapProject
        defer { app.agentMapProject = previousProject }
        app.sessions = rows
        app.agentMapProject = nil
        app.mapStore.rebuild()
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1300, height: 760),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        app.workspaceWidth = 1300
        let root = NSHostingView(rootView: DetailView().environment(app).environment(oracle)
            .environment(Shortcuts()).environment(\.colorScheme, .dark))
        window.contentView = root
        window.orderBack(nil)
        defer { window.close() }

        func drawn(_ view: NSView) -> [String] {
            if let host = view as? GhosttyHostView { return host.isHidden ? [] : [host.agentSessionID ?? "?"] }
            return view.subviews.flatMap(drawn)
        }
        func shows(_ ids: [String]) async -> Bool {
            for _ in 0..<100 where drawn(root) != ids { await Nap.ms(30) }
            return drawn(root) == ids
        }
        for row in rows + [rows[0]] {
            app.openOnAgentMap(row.id)
            #expect(await shows([row.id]))
        }
        app.beadsBoard.openProject("/tmp/nav-project") // with no project Tickets goes straight back
        for cover in [\AppModel.showingGitHub, \.showingBeads, \.showingBrief] {
            app[keyPath: cover] = true
            #expect(await shows([]))
            app[keyPath: cover] = false
            #expect(await shows([rows[0].id]))
        }
        #expect(app.livePanes.entries.count <= app.livePanes.cap)
        #expect(core.liveKillIds.withLock { $0 }.isEmpty && core.created.withLock { $0 }.isEmpty)
        #expect(rows.allSatisfy { core.liveSession($0.id) != nil })
    }

    @Test func transientEmptyMapStatesAndCrossSurfaceNavigationRoundTrip() {
        _ = NSApplication.shared
        let a = meta("map-a"), b = meta("map-b")
        let rows = [a, b]
        let app = AppModel(core: FakeOracleCore(rows, liveIds: Set(rows.map(\.id))))
        let oracle = OracleModel(app: app)
        app.sessions = rows
        app.mapStore.rebuild()

        // GitHub -> Map -> A -> close to overview -> B.
        app.openGitHub()
        #expect(!app.showingAgentMap)

        app.openAgentMap()
        #expect(app.showingAgentMap)
        #expect(app.canGoBack)

        app.agentMapLastSession = a.id
        app.agentMapLastSession = nil // tuck/close to empty map overview
        app.agentMapLastSession = b.id // transient overview skipped between A and B

        // Back steps B -> A -> GitHub (no empty overview trap).
        app.goBack()
        #expect(app.showingAgentMap && app.agentMapLastSession == a.id)
        app.goBack()
        #expect(!app.showingAgentMap && app.showingGitHub)

        // Forward steps GitHub -> A -> B.
        app.goForward()
        #expect(app.showingAgentMap && app.agentMapLastSession == a.id)
        app.goForward()
        #expect(app.showingAgentMap && app.agentMapLastSession == b.id)

        // Closing B and reopening B does not leave a duplicate B on the back stack.
        app.agentMapLastSession = nil
        app.agentMapLastSession = b.id
        app.goBack()
        #expect(app.showingAgentMap && app.agentMapLastSession == a.id)

        // Find bar still consumes Back before popping navigation history.
        app.showFindBar()
        performShortcut(.navigateBack, model: app, oracle: oracle)
        #expect(!app.showingFindBar)
        #expect(app.showingAgentMap && app.agentMapLastSession == a.id)
    }

    @Test func deletingBackgroundOrMapSessionKeepsValidHistoryIntact() {
        _ = NSApplication.shared
        let bg = meta("bg-covered"), a = meta("map-a"), b = meta("map-b"), c = meta("map-c")
        let rows = [bg, a, b, c]
        let app = AppModel(core: FakeOracleCore(rows, liveIds: Set(rows.map(\.id))))
        app.sessions = rows
        app.mapStore.rebuild()

        app.agentMapLastSession = a.id
        app.agentMapLastSession = b.id
        app.agentMapLastSession = c.id

        // Deleting an unrelated background session must not prune map history.
        app.delete(bg.id)
        app.sessions.removeAll { $0.id == bg.id }
        app.mapStore.rebuild()
        #expect(app.canGoBack)

        // Deleting visited map session B skips it, so Back goes C -> A.
        app.delete(b.id)
        app.sessions.removeAll { $0.id == b.id }
        app.mapStore.rebuild()
        app.goBack()
        #expect(app.showingAgentMap && app.agentMapLastSession == a.id)
        #expect(!app.canGoBack)
    }

    @Test func aSidebarClickAndClosingAnOverlayLandOnAgentsAtWork() {
        _ = NSApplication.shared
        let a = meta("land-a"), b = meta("land-b")
        let app = AppModel(core: FakeOracleCore([a, b], liveIds: [a.id, b.id]))
        app.sessions = [a, b]
        app.mapStore.rebuild()
        app.showingGitHub = true
        app.selectSidebarSession(b.id)
        #expect(app.showingAgentMap && !app.showingGitHub && app.agentMapFocusRequest == b.id)
        // Closing any cover, however it closes, uncovers the map: never an empty window.
        app.showingBeads = true
        #expect(!app.showingAgentMap)
        app.beadsBack()
        #expect(app.showingAgentMap && !app.showingBeads)
        for cover in [\AppModel.showingGitHub, \.showingBeads, \.showingBrief] {
            app[keyPath: cover] = true
            app[keyPath: cover] = false
            #expect(app.showingAgentMap)
        }
        app.revealSession(a.id)
        #expect(app.agentMapFocusRequest == a.id)
    }

    @Test func mapToolbarWidthLeavesRoomForHistoryButtonsAcrossWidths() {
        // With sidebar open: Back/Forward + ToolsMenu + margins (~168pt) fit within workspaceWidth.
        let normal = AgentMapToolbar.width(workspaceWidth: 1120, sidebarVisible: true)
        #expect(normal == 952)
        #expect(normal + 168 <= 1120)

        let compact = AgentMapToolbar.width(workspaceWidth: 540, sidebarVisible: true)
        #expect(compact == 372)
        #expect(compact + 168 <= 540)

        // With sidebar collapsed at min window width (900pt), toolbar accounts for sidebar controls too.
        let collapsed = AgentMapToolbar.width(workspaceWidth: 900, sidebarVisible: false)
        #expect(collapsed == 520)
        #expect(collapsed + 380 <= 900)
    }
}
