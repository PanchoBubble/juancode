import AppKit
import SwiftUI
import Testing
import JuancodeWire
import JuancodeCore
@testable import JuancodeApp

/// juancode-jx9m.13: the collapsed rail counts what the expanded headers count, and the
/// collapse survives a relaunch. Set JUANCODE_RAIL_SNAPSHOT=<dir> to write the rail's PNG.
@MainActor @Suite(.serialized) struct CollapsedSidebarRailTests {
    private func meta(_ id: String, _ project: String, sub: String = "") -> SessionMeta {
        SessionMeta(id: id, provider: .claude, cwd: Config.workspaceRoot + "/" + project + sub, title: id,
                    status: .running, exitCode: nil, createdAt: nowMs(), updatedAt: nowMs(), cliSessionId: nil,
                    skipPermissions: false, worktreePath: nil, usage: nil)
    }

    @Test func mapProjectsFollowLiveSessionsEvenWhenAttentionDiffers() {
        _ = NSApplication.shared
        let rows = [meta("quiet", "alpha"), meta("closed", "beta"), meta("removed", "gamma")]
        let app = AppModel(core: FakeOracleCore(rows, liveIds: ["quiet", "removed"]))
        app.sessions = rows
        let saved = app.hiddenProjects
        defer { app.hiddenProjects = saved }
        app.hiddenProjects = [rows[2].cwd]
        let tiles = [rows[1].cwd: AgentMapDenseList.ProjectTile(id: rows[1].cwd, needsYou: 1)]
        let rail = app.collapsedRailLayout()
        #expect(rail.inactive.map(\.project) == [rows[1].cwd])
        let projects = AgentMapDenseList.openProjects(tiles, rail: rail)
        #expect(projects.map(\.id) == [rows[0].cwd])
        #expect(projects.first?.open == 1)
        app.sessions = [rows[1]]
        #expect(AgentMapDenseList.openProjects(tiles, rail: app.collapsedRailLayout()).isEmpty)
    }

    @Test func railCountsMatchHeadersAndRender() async throws {
        _ = NSApplication.shared
        let sessions = [meta("a1", "luma-core"), meta("a2", "luma-core"), meta("a3", "luma-core"),
                        meta("b1", "rail-test-juancode"), meta("b2", "rail-test-juancode", sub: "/apps/native"),
                        meta("c1", "sachi-and-sachi")]
        let app = AppModel(core: FakeOracleCore(sessions, liveIds: ["a1", "a2", "b1", "b2"]))
        app.sessions = sessions
        for id in ["a1", "b2"] { app.activities[id] = .busy }
        let layout = app.collapsedRailLayout()
        // What each expanded header shows: its project's sessions, the subfolder one included.
        let headers = [Array(sessions[0...2]), Array(sessions[3...4])].map {
            SidebarProjectLayout.counts($0, live: { app.isLive($0.id) }, busy: { app.activity($0.id) == .busy })
        }
        #expect(layout.tiles.map(\.open) == headers.map(\.open))
        #expect(layout.tiles.map(\.working) == headers.map(\.working))
        #expect(layout.tiles.map(\.name) == ["luma-core", "rail-test-juancode"])
        #expect((layout.open, layout.working, layout.inactive.count) == (4, 2, 1))

        guard ProcessInfo.processInfo.environment["JUANCODE_RAIL_SNAPSHOT"] != nil else { return }
        let oracle = OracleModel(app: app)
        let host = NSHostingView(rootView: CollapsedSidebarRail().environment(app).environment(oracle)
            .frame(width: 56, height: 640).preferredColorScheme(.dark))
        host.frame = CGRect(x: 0, y: 0, width: 56, height: 640)
        host.appearance = NSAppearance(named: .darkAqua)
        await Nap.ms(200)
        host.layoutSubtreeIfNeeded()
        try snapshot(host, "collapsed-rail")
    }

    private func snapshot(_ host: NSView, _ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["JUANCODE_RAIL_SNAPSHOT"] else { return }
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }

    private struct FilteredList: View {
        let app: AppModel
        let countChanged: (Int) -> Void

        var body: some View {
            let groups = app.mapStore.groups
            let map = MapProjects.showing(app.agentMap, groups: groups, project: app.agentMapProject)
            AgentMapDenseList(map: map, groups: groups, selected: nil, openSession: { _ in },
                              activeCountChanged: countChanged)
        }
    }

    @Test func filtersActiveWithoutExpanding() async throws {
        _ = NSApplication.shared
        let rows = [meta("Building", "luma-core"), meta("Waiting", "luma-core"),
                    meta("Reviewing", "sachi-and-sachi"), meta("Detached", "sachi-and-sachi")]
        let app = AppModel(core: FakeOracleCore(rows, liveIds: ["Building", "Waiting", "Reviewing"]))
        let project = app.agentMapProject
        let visible = app.projectsSidebarVisible
        defer { app.agentMapProject = project; app.projectsSidebarVisible = visible }
        app.sessions = rows
        app.activities = ["Building": .busy, "Waiting": .waitingInput, "Reviewing": .busy, "Detached": .busy]
        app.mapStore.rebuild()
        app.projectsSidebarVisible = false
        app.agentMapProject = nil
        app.workspaceWidth = 1250
        app.openBrief()
        let oracle = OracleModel(app: app)
        var count = 0
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 1250, height: 540),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: HStack(spacing: 0) {
            CollapsedSidebarRail()
            VStack {
                AgentMapToolbar()
                FilteredList(app: app) { count = $0 }
            }
        }.background(SidebarStyle.surface).environment(app).environment(oracle).preferredColorScheme(.dark))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(200)
        func click(_ x: CGFloat, _ y: CGFloat) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: host.bounds.height - y),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
                window.sendEvent(event)
                await Nap.ms(30)
            }
            await Nap.ms(150)
            #expect(!app.projectsSidebarVisible)
        }
        try await click(28, 98)
        #expect(app.showingAgentMap && app.agentMapProject == rows[0].cwd)
        #expect(count == 2)
        try snapshot(host, "project")
        try await click(28, 98)
        #expect(app.agentMapProject == nil)
        try await click(14, 49)
        #expect(app.agentMapTotal == .open && count == 3)
        try snapshot(host, "open")
        try await click(14, 49)
        #expect(app.agentMapTotal == nil)
        try await click(41, 49)
        #expect(app.agentMapTotal == .working && count == 2)
        try snapshot(host, "working")
        try await click(41, 49)
        #expect(app.agentMapTotal == nil)
    }

    @Test func collapseSurvivesRelaunch() {
        let key = "sidebar.projectsVisible"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        let first = AppModel(core: FakeOracleCore([]))
        first.projectsSidebarVisible = true
        first.toggleProjectsSidebar()
        #expect(AppModel(core: FakeOracleCore([])).projectsSidebarVisible == false)
        first.toggleProjectsSidebar()
        #expect(AppModel(core: FakeOracleCore([])).projectsSidebarVisible == true)
    }
}
