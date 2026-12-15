import AppKit
import SwiftUI
import Testing
import JuancodeWire
import JuancodeCore
@testable import JuancodeApp

/// Container regression: compact tools and decisions must not relinquish the PTY host.
@MainActor @Suite(.serialized) struct AgentMapOutputRailTests {
    @Test func compactOverlaysKeepSessionMountedAcrossPanelsAndResize() async throws {
        _ = NSApplication.shared
        let meta = SessionMeta(id: "compact-rail-live", provider: .codex, cwd: "/tmp", title: "Reconnect PTY",
            status: .running, exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil,
            skipPermissions: false, worktreePath: nil, usage: nil)
        let core = FakeOracleCore([meta], liveIds: [meta.id])
        let app = AppModel(core: core)
        app.sessions = [meta]
        app.activities[meta.id] = .busy
        app.agentMapProject = nil
        app.mapStore.rebuild()
        app.openAgentMap()
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 540, height: 540),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentMapView().environment(app).environment(OracleModel(app: app)))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(350)
        app.agentMap(.terminal(meta.id))
        await Nap.ms(250)
        #expect(app.agentMapTerminalHost == meta.id)
        let terminal = try #require(terminal(in: host))
        try capture(host, "compact-terminal")
        #expect(window.makeFirstResponder(terminal.terminal))
        let shortcut = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .option], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "i", charactersIgnoringModifiers: "i", isARepeat: false, keyCode: 34))
        #expect(window.performKeyEquivalent(with: shortcut))
        await Nap.ms(100)
        #expect(app.agentMapTerminalHost == meta.id)
        #expect(self.terminal(in: host) === terminal)
        #expect(window.firstResponder !== terminal.terminal)
        try capture(host, "compact-keyboard-inbox")
        #expect(window.performKeyEquivalent(with: shortcut))
        await Nap.ms(100)
        #expect(self.terminal(in: host) === terminal)
        try capture(host, "compact-inbox-closed")
        app.agentMap(.needsYou)
        await Nap.ms(100)
        #expect(app.agentMapTerminalHost == meta.id)
        try capture(host, "compact-inbox")
        for command in [AgentMapCommand.prs, .tickets, .assistant] {
            app.agentMap(command)
            await Nap.ms(350)
            #expect(app.agentMapTerminalHost == meta.id)
            #expect(self.terminal(in: host) === terminal)
            try capture(host, "compact-\(command)")
        }
        app.agentMap(.prs)
        await Nap.ms(100)
        window.setContentSize(CGSize(width: 1440, height: 800))
        await Nap.ms(400)
        #expect(app.agentMapTerminalHost == meta.id)
        try capture(host, "desktop-prs")
        app.agentMap(.tickets)
        await Nap.ms(350)
        #expect(app.agentMapTerminalHost == meta.id)
        try capture(host, "desktop-tickets")
        window.setContentSize(CGSize(width: 540, height: 540))
        await Nap.ms(400)
        #expect(app.agentMapTerminalHost == meta.id)
        #expect(self.terminal(in: host) === terminal)
        #expect(core.liveKillIds.withLock { $0 }.isEmpty)
    }

    private func terminal(in view: NSView) -> GhosttyHostView? {
        if let terminal = view as? GhosttyHostView { return terminal }
        return view.subviews.lazy.compactMap { terminal(in: $0) }.first
    }

    private func capture(_ view: NSView, _ name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["JUANCODE_MAP_SNAPSHOTS"] else { return }
        view.layoutSubtreeIfNeeded()
        view.display()
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }
}
