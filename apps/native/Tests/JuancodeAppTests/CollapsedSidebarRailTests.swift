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
                    status: .running, exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil,
                    skipPermissions: false, worktreePath: nil, usage: nil)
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
        #expect((layout.open, layout.working, layout.idle) == (4, 2, 1))

        guard let dir = ProcessInfo.processInfo.environment["JUANCODE_RAIL_SNAPSHOT"] else { return }
        let oracle = OracleModel(app: app)
        let host = NSHostingView(rootView: CollapsedSidebarRail().environment(app).environment(oracle)
            .frame(width: 56, height: 640).preferredColorScheme(.dark))
        host.frame = CGRect(x: 0, y: 0, width: 56, height: 640)
        host.appearance = NSAppearance(named: .darkAqua)
        await Nap.ms(200)
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("collapsed-rail.png"))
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
