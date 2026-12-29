import AppKit
import SwiftUI
import Testing
import JuancodeClient
import JuancodeCore
import JuancodeDesktop
import JuancodeWire
@testable import JuancodeApp

/// Shell terminals and project Run on Agents at work: the processes outlive every way of hiding
/// them, stay reachable, and only the terminal asked for has the keyboard.
@MainActor @Suite(.serialized) struct AgentMapShellTests {
    private func meta(_ id: String, cwd: String) -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: cwd, title: id, status: .running, exitCode: nil,
                    createdAt: 1, updatedAt: 1, cliSessionId: "cli-\(id)", skipPermissions: false,
                    worktreePath: nil, usage: nil)
    }

    private func make(open: String?) -> (AppModel, FakeOracleCore) {
        _ = NSApplication.shared
        let rows = [meta("a", cwd: "/tmp/givn10-a"), meta("b", cwd: "/tmp/givn10-b")]
        let core = FakeOracleCore(rows, liveIds: ["a", "b"])
        core.shells.withLock { $0 = [] }
        let app = AppModel(core: core)
        app.sessions = rows
        app.agentMapProject = nil
        app.mapStore.rebuild()
        app.bottomTerminalShown = false
        app.showingAgentMap = true
        app.agentMapLastSession = open
        return (app, core)
    }

    private func shells(_ core: FakeOracleCore) -> [FakeShell] { core.shells.withLock { $0 ?? [] } }

    private func eventually(_ met: () -> Bool) async -> Bool {
        for _ in 0..<100 where !met() { await Nap.ms(50) }
        return met()
    }

    @Test(arguments: [nil, "a", "b"] as [String?])
    func runShowsItsOutputAndKeepsRunning(open: String?) async throws {
        let project = "/tmp/givn10-b"
        let (app, core) = make(open: open)
        app.runCommandsByProject[project] = .init(main: "echo up", worktree: nil)
        defer { app.runCommandsByProject[project] = nil; app.bottomTerminalShown = false }
        app.agentMapActivePanel = .tickets // covers the panel: Run uncovers it
        app.runProject(project)
        #expect(await eventually { !shells(core).isEmpty })
        #expect(app.showingAgentMap && app.bottomTerminalShown && app.agentMapCommand == .showShell)
        #expect(app.mapShellCwd == project && app.agentMapLastSession == open)
        #expect(app.terminalPanel(project).activeTab?.title == "Run")
        let run = try #require(shells(core).first)
        #expect(run.cwd == project && run.typed == "echo up\n")

        // Hidden, shown again, and left for another session: the same process, still listed.
        app.agentMapActivePanel = nil
        app.toggleBottomTerminal()
        #expect(!app.bottomTerminalShown)
        app.toggleBottomTerminal()
        #expect(app.bottomTerminalShown && app.mapShellCwd == project)
        app.agentMapLastSession = open == "a" ? "b" : "a"
        #expect(app.mapShellFolders.contains(project))
        app.agentMapLastSession = nil
        #expect(app.mapShellCwd == nil && app.mapShellFolders == [project])
        app.showMapShell(folder: project)
        #expect(app.mapShellCwd == project)
        #expect(!run.killed.withLock { $0 } && shells(core).count == 1)

        app.closeTerminalTab(cwd: project, tab: try #require(app.terminalPanel(project).activeTabID))
        #expect(run.killed.withLock { $0 } && app.mapShellFolders.isEmpty)
    }

    @Test func theDrawnPanelKeepsOneKeyboardOwnerAndResizesTheAgentOnce() async throws {
        guard TerminalBackend.shared.useGhostty else { return }
        let (app, core) = make(open: nil)
        defer { app.bottomTerminalShown = false }
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 1300, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentMapView().environment(app).environment(OracleModel(app: app)))
        app.hostWindow = window
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        func hosts(_ view: NSView) -> [GhosttyHostView] {
            (view as? GhosttyHostView).map { [$0] } ?? view.subviews.flatMap(hosts)
        }
        // Top to bottom: the agent, then the shell.
        func drawn() -> [GhosttyHostView] {
            hosts(host).filter { !$0.isHidden }
                .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
        }
        func owns(_ view: GhosttyHostView?) -> Bool { view != nil && window.firstResponder === view?.terminal }

        await Nap.ms(100)
        app.agentMapLastSession = "a"
        #expect(await eventually { drawn().count == 1 && owns(drawn().first) })
        let agent = try #require(drawn().first)
        await Nap.ms(700)
        let tall = agent.terminal.frame.height

        app.toggleBottomTerminal()
        var heights = [tall]
        for _ in 0..<60 {
            await Nap.ms(20)
            let h = agent.terminal.frame.height
            if h != heights.last { heights.append(h) }
        }
        #expect(heights.count == 2 && heights.last! < tall, "\(heights)")
        #expect(drawn().count == 2 && drawn().first === agent)
        #expect(owns(drawn().last))
        #expect(shells(core).map(\.cwd) == ["/tmp/givn10-a"])
        capture(host, "shell-under-agent")

        // ⌘T adds a tab with the keyboard.
        app.newMapShellTab()
        #expect(await eventually { shells(core).count == 2 && drawn().count == 2 && owns(drawn().last) })

        // Another session gets its own folder's shell, and the keyboard goes to its agent.
        app.agentMapLastSession = "b"
        #expect(await eventually { shells(core).count == 3 && drawn().count == 2 && owns(drawn().first) })
        await Nap.ms(300)
        #expect(owns(drawn().first))
        #expect(shells(core).last?.cwd == "/tmp/givn10-b")

        // Back: the same two shells, none restarted; hiding hands the keyboard to the agent.
        app.agentMapLastSession = "a"
        #expect(await eventually { drawn().count == 2 && owns(drawn().first) })
        app.toggleBottomTerminal()
        #expect(await eventually { drawn().count == 1 && owns(drawn().first) })
        #expect(await eventually { drawn().first?.terminal.frame.height == tall })
        #expect(shells(core).count == 3 && !shells(core).contains { $0.killed.withLock { $0 } })

        // Opened from under a review, the shell keeps the keyboard the closing review gives back.
        app.showingDiffReview = true
        await Nap.ms(100)
        app.showMapShell(folder: "/tmp/givn10-a")
        #expect(await eventually { drawn().count == 2 && owns(drawn().last) })
        await Nap.ms(300)
        #expect(owns(drawn().last) && !app.showingDiffReview)

        // No session open: a project's shell on its own under the list.
        app.agentMapLastSession = nil
        #expect(await eventually { drawn().isEmpty })
        app.showMapShell(folder: "/tmp/givn10-b")
        #expect(await eventually { drawn().count == 1 && owns(drawn().first) })
        capture(host, "shell-alone")
        #expect(shells(core).count == 3)
    }

    /// Written only when asked for, to look at the layout.
    private func capture(_ view: NSView, _ name: String) {
        guard let path = ProcessInfo.processInfo.environment["JUANCODE_MAP_SNAPSHOTS"],
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }
}
