import AppKit
import SwiftUI
import Testing
import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

/// Optional visual evidence uses disposable projects and an isolated HTTP endpoint only.
@MainActor @Suite(.serialized) struct WorkspaceIntegrationTests {
    @Test func selectedEpicUsesOriginalProjectAndNeverGuessesAnAmbiguousOwner() {
        var owner = SessionMeta(id: "owner", provider: .codex, cwd: "/original", title: "Owner", status: .running,
            exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil, skipPermissions: false,
            worktreePath: "/original-worktrees/slot", usage: nil)
        let chain = Chain(slug: "chain", members: [.init(kind: .session, ref: owner.id, role: "orchestrator")], epic: "same-id")
        #expect(MapTicketScope.selection(chain: chain, sessions: [owner]) == .scopedEpic(.init(project: "/original", ticket: "same-id")))
        #expect(MapTicketScope.selection(chain: chain, sessions: []) == .epic("same-id"))
        var ambiguous = chain
        owner.id = "foreign"
        owner.cwd = "/other"
        ambiguous.members.append(.init(kind: .session, ref: owner.id, role: "orchestrator"))
        var original = owner
        original.id = "owner"
        original.cwd = "/original"
        #expect(MapTicketScope.selection(chain: ambiguous, sessions: [original, owner]) == .epic("same-id"))
        #expect(MapTicketScope.selection(chain: nil, sessions: [original, owner]) == .all)
    }

    @Test func captureEntryPaletteTicketAndDesignDestinations() async throws {
        guard let directory = ProcessInfo.processInfo.environment["JUANCODE_INTEGRATION_SNAPSHOTS"],
              let project = ProcessInfo.processInfo.environment["JUANCODE_CAPTURE_PROJECT"],
              ProcessInfo.processInfo.environment["ORACLE_MCP_PORT"] != nil,
              ProcessInfo.processInfo.environment["ORACLE_MCP_PORT"] != "4281" else { return }
        _ = NSApplication.shared
        let meta = SessionMeta(id: "workspace-capture", provider: .codex, cwd: project, title: "Restore sessions",
            status: .running, exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil,
            skipPermissions: false, worktreePath: nil, usage: nil)
        let chain = Chain(slug: "restore", name: "Restore sessions",
            members: [.init(kind: .session, ref: meta.id, role: "orchestrator", ticket: "capture-1")], epic: "capture-epic")
        let core = FakeOracleCore([meta], liveIds: [meta.id], chains: [chain])
        let app = AppModel(core: core)
        app.activities[meta.id] = .busy
        let savedOrder = app.projectOrder
        defer { app.projectOrder = savedOrder }
        app.projectOrder = [project]
        let savedProject = app.agentMapProject
        defer { app.agentMapProject = savedProject }
        app.agentMapProject = project
        app.openAgentMap()
        let oracle = OracleModel(app: app)
        await oracle.assistant.selectFixture(true)
        let preferences = try #require(UserDefaults(suiteName: "WorkspaceIntegration-\(UUID())"))
        func capture<V: View>(_ content: V, name: String, width: CGFloat = 1152, height: CGFloat = 800, query: String? = nil) async throws {
            let host = NSHostingView(rootView: content.environment(app).environment(oracle)
                .defaultAppStorage(preferences).preferredColorScheme(.dark))
            let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: width, height: height),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            await Nap.ms(name == "designs" ? 6000 : 900)
            if let query {
                func searchField(_ view: NSView) -> NSTextField? {
                    if let field = view as? NSTextField, field.isEditable { return field }
                    return view.subviews.lazy.compactMap { searchField($0) }.first
                }
                let field = try #require(searchField(host))
                field.selectText(nil)
                let editor = try #require(window.fieldEditor(true, for: field) as? NSTextView)
                editor.selectAll(nil)
                editor.insertText(query, replacementRange: editor.selectedRange())
                await Nap.ms(100)
            }
            host.layoutSubtreeIfNeeded()
            host.display()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            try #require(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
        }
        await Nap.ms(100)
        app.mapStore.rebuild()
        try await capture(RootView().environment(Shortcuts()), name: "workspace-shell", width: 1440, height: 900)
        app.workspaceEntry.open(.launcher)
        try await capture(WorkspaceEntryHost(), name: "entry")
        app.workspaceEntry.query = project
        try await capture(WorkspaceEntryHost(), name: "project-match")
        app.workspaceEntry.project = project
        app.workspaceEntry.query = ""
        app.workspaceEntry.provider = .codex
        app.workspaceEntry.branch = "restore-output"
        app.workspaceEntry.base = "main"
        try await capture(WorkspaceEntryHost(), name: "provider-worktree")
        app.workspaceEntry.surface = nil
        try await capture(JumpPaletteView(), name: "palette-designs", width: 620, height: 460, query: "designs")
        try await capture(JumpPaletteView(), name: "palette-tickets", width: 620, height: 460, query: "tickets")
        app.agentMap(.tickets)
        try await capture(AgentMapView(), name: "tickets")
        try await capture(WorkspaceTicketDetail(key: .init(project: project, ticket: "capture-1")),
            name: "ticket-details", width: 650, height: 720)
        let polling = Task { await app.designs.poll(projects: [project]) }
        defer { polling.cancel() }
        let deadline = Date().addingTimeInterval(20)
        while app.designs.pages.isEmpty && Date() < deadline { await Nap.ms(100) }
        let doc = try #require(app.designs.docs[project]?.first)
        let frames = try #require(app.designs.pages[doc.path]?.first?.frames)
        let screen = try #require(DesignScreen.group(frames).first)
        let frame = try #require(screen.states.first)
        let shown = ShownDesignFrame(project: project, path: doc.path, docName: doc.name, frame: frame, screen: screen)
        app.designs.shown = shown
        try await capture(DesignFrameViewer(shown: shown), name: "designs")
        let threads = DesignThreads()
        for frame in frames {
            let comments = try await app.designs.comments(path: doc.path, frame: frame.id)
            threads.items += comments.map { DesignFrameThread(frame: frame, comment: $0) }
        }
        threads.loaded = true
        try await capture(DesignCommentsPanel(shown: shown, selected: .constant(nil), threads: threads)
            .foregroundStyle(WorkspaceTheme.text).background(WorkspaceTheme.panel), name: "design-comments", width: 320)
    }
}
