import AppKit
import SwiftUI
import Testing
import JuancodeWire
import Observation
@testable import JuancodeCore
@testable import JuancodeClient
@testable import JuancodeApp

/// Exercises the actual mounted map entry and terminal surface in an isolated window.
/// JUANCODE_MAP_SNAPSHOTS optionally captures visual evidence without touching the live app.
@MainActor @Suite(.serialized) struct DenseAgentMapTests {
    private func window<V: View>(_ view: V, size: CGSize) -> (NSWindow, NSHostingView<V>) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10000, y: -10000), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func capture(_ view: NSView, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["JUANCODE_MAP_SNAPSHOTS"] else { return }
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }

    @Test func mapEntryShowsOverviewAndExplicitSessionRequestHostsTerminal() async throws {
        let meta = SessionMeta(id: "dense-map-live", provider: .codex, cwd: "/tmp", title: "Reconnect PTY",
                               status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                               cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let core = FakeOracleCore([meta], liveIds: [meta.id])
        let app = AppModel(core: core)
        app.agentMapProject = nil
        app.sessions = [meta]
        app.activities[meta.id] = .waitingInput
        app.mapStore.rebuild()
        #expect(WorkspaceNeedsYou(app, project: nil).sessions.map(\.id) == [meta.id])
        #expect(WorkspaceNeedsYou(app, project: "/elsewhere").count == 0)
        app.activities[meta.id] = .busy
        app.mapStore.rebuild()
        let mapped = try #require(app.mapStore.map.unchained.first { $0.id == meta.id })
        #expect(mapped.status.state == .working)
        #expect(WorkspaceNeedsYou(app, project: nil).count == 0)
        app.selection = meta.id
        app.openAgentMap()
        let (window, host) = self.window(AgentMapView().environment(app), size: CGSize(width: 1000, height: 680))
        defer { window.close() }
        await Nap.ms(150)
        #expect(app.showingAgentMap)
        #expect(app.agentMapTerminalHost == nil)
        try capture(host, name: "map-entry")
        app.agentMap(.terminal(meta.id))
        await Nap.ms(250)
        host.layoutSubtreeIfNeeded()
        #expect(app.agentMapTerminalHost == meta.id)
        try capture(host, name: "map-focus-terminal")
        window.setContentSize(CGSize(width: 540, height: 440))
        await Nap.ms(200)
        host.layoutSubtreeIfNeeded()
        #expect(app.agentMapTerminalHost == meta.id)
        try capture(host, name: "map-small-terminal")
        app.agentMapPanelKeys?.handle(.close)
        await Nap.ms(150)
        #expect(app.agentMapTerminalHost == nil)
        #expect(core.liveKillIds.withLock { $0 }.isEmpty)
    }

    private func captureOverviewInSmallWindow() async throws {
        guard ProcessInfo.processInfo.environment["JUANCODE_MAP_SNAPSHOTS"] != nil else { return }
        let app = AppModel(core: FakeOracleCore([]))
        let map = AgentMapLowZoomTests.map
        let view = DenseAgentMap(map: map, projects: [:], selected: .constant(nil), openTerminal: { _ in }, browseTerminal: { _ in }, branch: .constant(EpicMapBranch()))
            .environment(app)
        let (window, host) = self.window(view, size: CGSize(width: 880, height: 680))
        defer { window.close() }
        await Nap.ms(120)
        try capture(host, name: "dense-overview")
        window.setContentSize(CGSize(width: 340, height: 440))
        await Nap.ms(120)
        host.layoutSubtreeIfNeeded()
        try capture(host, name: "dense-small")
    }


    @Test func keyboardBacktracksMountedBranchAndCapturesNestedState() async throws {
        try await captureOverviewInSmallWindow()
        let state = DenseMapBranchState()
        let leaf = AgentMapLowZoomTests.session("Flush incomplete lines", .needsYou)
        let deepest = AgentMapLowZoomTests.session("Handle partial lines", .working, children: [leaf])
        let nested = AgentMapLowZoomTests.session("Replay buffered output", .working, children: [deepest])
        let worker = AgentMapLowZoomTests.session("Recover scrollback", .working, children: [nested])
        let lead = AgentMapLowZoomTests.session("Restore sessions", .working, children: [worker])
        let map = AgentMap(chains: [MapChain(slug: "recovery", name: "Restore sessions", project: "/tmp",
            roots: [lead], subchains: [])], unchained: [], links: [])
        let roots = EpicMapBranch.roots(EpicMapGeometry.epics(from: map))
        state.branch.open(worker.id, in: roots)
        let app = AppModel(core: FakeOracleCore([]))
        let view = DenseAgentMap(map: map, projects: [:], selected: .constant(nil), openTerminal: { _ in }, browseTerminal: { _ in },
            branch: Binding(get: { state.branch }, set: { state.branch = $0 })).environment(app)
        let (window, host) = self.window(view, size: CGSize(width: 880, height: 680))
        defer { window.close() }
        await Nap.ms(150)
        try capture(host, name: "dense-child")
        state.branch.open(nested.id, in: roots)
        await Nap.ms(50)
        try capture(host, name: "dense-nested")
        state.branch.open(deepest.id, in: roots)
        await Nap.ms(50)
        try capture(host, name: "dense-level-three")
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        window.sendEvent(event)
        await Nap.ms(80)
        #expect(state.branch.path == ["chain:recovery", worker.id, nested.id])
    }

    @Test func livePtyGridFollowsFocusSurfaceAndSmallWindow() async throws {
        struct Resolver: BinaryResolver {
            let path: String
            func command(for provider: ProviderId) -> String { path }
        }
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("dense-pty-\(UUID()).sh")
        try "#!/bin/bash\nprintf 'READY\\n'\nfor round in 1 2 3 4; do IFS= read -r -t 10 line || exit 0; stty size; done\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        defer { try? FileManager.default.removeItem(at: script) }
        let registry = SessionRegistry(env: SessionEnvironment(resolver: Resolver(path: script.path),
            discoverCliSessionId: { _, _, _ in nil }))
        let session = try registry.create(provider: .claude, cwd: "/tmp", cols: 80, rows: 24)
        defer { session.kill() }
        let resize = DenseMapResizeState()
        let view = DenseMapResizeProbe(session: session, state: resize)
        let (window, host) = self.window(view, size: CGSize(width: 600, height: 460))
        defer { window.close() }
        let initialDeadline = Date().addingTimeInterval(5)
        while (resize.cols == 0 || session.appliedGrid()?.cols != resize.cols || session.appliedGrid()?.rows != resize.rows), Date() < initialDeadline { await Nap.ms(20) }
        host.layoutSubtreeIfNeeded()
        let first = try #require(session.appliedGrid())
        resize.held = true
        await Nap.ms(50)
        window.setContentSize(CGSize(width: 340, height: 280))
        await Nap.ms(150)
        let held = try #require(session.appliedGrid())
        // The existing heal may briefly nudge one row for SIGWINCH; it must not adopt
        // the much smaller surface's columns or height while resize is deferred.
        #expect(held.cols == first.cols && abs(held.rows - first.rows) <= 1)
        resize.held = false
        let deadline = Date().addingTimeInterval(5)
        while (resize.cols == first.cols || session.appliedGrid()?.cols != resize.cols || session.appliedGrid()?.rows != resize.rows), Date() < deadline { await Nap.ms(20) }
        host.layoutSubtreeIfNeeded()
        let small = try #require(session.appliedGrid())
        #expect(small.cols > 0 && small.rows > 0)
        #expect(small.cols < first.cols && small.rows < first.rows)
        session.write("size\n")
        let outputDeadline = Date().addingTimeInterval(5)
        let expected = "\(small.rows) \(small.cols)"
        while !String(decoding: session.getScrollback(), as: UTF8.self).contains(expected), Date() < outputDeadline { await Nap.ms(20) }
        #expect(String(decoding: session.getScrollback(), as: UTF8.self).contains(expected))
        try capture(host, name: "live-pty-small")

        // A panel switch creates a new surface, even for a PTY we displayed before.
        resize.generation += 1
        window.setContentSize(CGSize(width: 600, height: 460))
        let remountDeadline = Date().addingTimeInterval(5)
        while (resize.cols != first.cols || resize.rows != first.rows), Date() < remountDeadline { await Nap.ms(20) }
        await Nap.ms(450) // Include the delayed resize heal and its one-row nudge.
        // A loaded main thread may still be between the two SIGWINCH updates.
        while session.appliedGrid()?.rows != first.rows, Date() < remountDeadline { await Nap.ms(20) }
        let remounted = try #require(session.appliedGrid())
        #expect(remounted.cols == first.cols && remounted.rows == first.rows)
        #expect(remounted.cols == resize.cols && remounted.rows == resize.rows)
    }

}

@MainActor @Observable final class DenseMapBranchState { var branch = EpicMapBranch() }

@MainActor @Observable final class DenseMapResizeState {
    var generation = 0
    var held = false
    var cols = 0
    var rows = 0
}

@MainActor private struct DenseMapResizeProbe: View {
    let session: Session
    let state: DenseMapResizeState
    var body: some View {
        GhosttyLive(session: session, remembersSize: false, autoFocusOnAppear: false,
            onGrid: { state.cols = $0; state.rows = $1 }, deferResize: state.held)
            .id(state.generation)
    }
}
