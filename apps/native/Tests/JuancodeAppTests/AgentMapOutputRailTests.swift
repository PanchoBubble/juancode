import AppKit
import SwiftUI
import Testing
import JuancodeWire
import JuancodeCore
@testable import JuancodeApp

/// Container regression: compact tools and decisions must not relinquish the PTY host.
@MainActor @Suite(.serialized) struct AgentMapOutputRailTests {
    @Test func inboxKeepsSessionMountedAcrossPanelsAndResize() async throws {
        _ = NSApplication.shared
        let meta = SessionMeta(id: "compact-rail-live", provider: .codex, cwd: "/tmp", title: "Reconnect PTY",
            status: .running, exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil,
            skipPermissions: false, worktreePath: nil, usage: nil)
        let chain = Chain(slug: "rail-chain", members: [.init(kind: .session, ref: meta.id, role: "orchestrator")])
        let question = ChainHandoff(id: "pending-rail-decision", chainSlug: chain.slug,
            source: .session(meta.id), target: .human, summary: "Keep incomplete lines?")
        let core = FakeOracleCore([meta], liveIds: [meta.id], chains: [chain], handoffs: [question])
        let app = AppModel(core: core)
        app.sessions = [meta]
        app.activities[meta.id] = .busy
        app.agentMapProject = nil
        app.mapStore.rebuild()
        app.openAgentMap()
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 540, height: 540),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let oracle = OracleModel(app: app)
        await oracle.assistant.selectFixture(true)
        let host = NSHostingView(rootView: AgentMapView().environment(app).environment(oracle))
        app.hostWindow = window
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(650)
        app.agentMap(.terminal(meta.id))
        await Nap.ms(250)
        #expect(app.agentMapTerminalHost == meta.id)
        let terminal = try #require(terminal(in: host))
        #expect(app.assistantQuestions.map(\.id) == [question.id])
        #expect(WorkspaceNeedsYou(app, project: nil).count == 1)
        let output = try JSONDecoder().decode(AttentionItem.self, from: JSONSerialization.data(withJSONObject: [
            "id": "retained-rail-output", "sessionId": meta.id, "kind": "completion", "createdAt": 1,
            "updatedAt": 1, "acknowledged": false, "resolved": true,
            "result": ["session": try JSONSerialization.jsonObject(with: JSONEncoder().encode(meta)),
                "role": "orchestrator", "messages": [], "output": "Retained output"] as [String: Any]
        ]))
        core.attentionListener.withLock { $0 }?([output])
        await Nap.ms(30)
        OutputInboxStore.shared.stage([output])
        defer { OutputInboxStore.shared.undo() }
        try capture(host, "compact-terminal")
        #expect(window.makeFirstResponder(terminal.terminal))
        let shortcut = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .option], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "i", charactersIgnoringModifiers: "i", isARepeat: false, keyCode: 34))
        #expect(window.performKeyEquivalent(with: shortcut))
        await Nap.ms(AgentMapPanelMotion.settleDelayMs)
        #expect(app.agentMapTerminalHost == meta.id)
        #expect(self.terminal(in: host) === terminal)
        #expect(window.firstResponder !== terminal.terminal)
        #expect(app.agentMapInboxOpen == true)
        try capture(host, "compact-keyboard-inbox")
        // Type into the Inbox's real reply sheet, then cross every layout boundary.
        await Nap.ms(200)
        try await click(window, x: 250, fromTop: 135)
        for _ in 0..<20 where window.attachedSheet == nil { await Nap.ms(50) }
        let sheet = try #require(window.attachedSheet)
        if let content = sheet.contentView { try capture(content, "answer-all") }
        let editor = try #require(sheet.firstResponder as? NSTextView)
        editor.insertText("Keep my draft", replacementRange: NSRange(location: NSNotFound, length: 0))
        for width in [860, 1280, 1728, 2576, 860, 540] {
            window.setContentSize(CGSize(width: width, height: 800))
            await Nap.ms(150)
            #expect(window.attachedSheet === sheet && sheet.firstResponder === editor)
            #expect(editor.string == "Keep my draft")
            #expect(self.terminal(in: host) === terminal && app.agentMapLastSession == meta.id)
        }
        sheet.cancelOperation(nil)
        await Nap.ms(400)
        #expect(window.performKeyEquivalent(with: shortcut))
        await Nap.ms(100)
        #expect(self.terminal(in: host) === terminal)
        try capture(host, "compact-inbox-closed")
        app.agentMap(.needsYou)
        await Nap.ms(100)
        #expect(app.agentMapTerminalHost == meta.id)
        #expect(OutputInboxStore.shared.transaction?.contains(output) == true)
        OutputInboxStore.shared.undo()
        #expect(core.acknowledgedAttention.withLock { $0 }.isEmpty)
        try capture(host, "compact-inbox")
        for command in [AgentMapCommand.prs, .tickets, .brief, .assistant] {
            app.agentMap(command)
            await Nap.ms(650)
            #expect(app.assistantQuestions.map(\.id) == [question.id])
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
        let initialInbox = try #require(app.agentMapInboxOpen)
        for expected in [!initialInbox, initialInbox] {
            app.agentMap(.inbox)
            await Nap.ms(250)
            #expect(app.agentMapInboxOpen == expected)
            #expect(self.terminal(in: host) === terminal)
        }
        app.agentMap(.inbox)
        await Nap.ms(350)
        app.agentMap(.tickets)
        await Nap.ms(650)
        #expect(app.agentMapTerminalHost == meta.id)
        try capture(host, "desktop-tickets")
        for command in [AgentMapCommand.brief, .assistant, .designs, .prs, .tickets] {
            app.agentMap(command)
            await Nap.ms(650)
            #expect(app.assistantQuestions.map(\.id) == [question.id])
            #expect(app.agentMapTerminalHost == meta.id)
            #expect(self.terminal(in: host) === terminal)
            #expect(app.agentMapInboxOpen == true)
            try capture(host, "desktop-\(command)")
            window.setContentSize(CGSize(width: 860, height: 800))
            await Nap.ms(350)
            #expect(app.agentMapInboxOpen == true)
            #expect(self.terminal(in: host) === terminal)
            try capture(host, "half-\(command)")
            window.setContentSize(CGSize(width: 1440, height: 800))
            await Nap.ms(350)
        }
        #expect(window.makeFirstResponder(terminal.terminal))
        app.agentMap(.brief)
        await Nap.ms(650)
        #expect(window.firstResponder !== terminal.terminal)
        #expect(app.agentMapActivePanel == .assistant)
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        window.sendEvent(escape)
        await Nap.ms(650)
        #expect(app.agentMapActivePanel == nil)
        #expect(self.terminal(in: host) === terminal)
        app.agentMap(.inbox)
        await Nap.ms(350)
        window.setContentSize(CGSize(width: 540, height: 540))
        await Nap.ms(400)
        #expect(app.agentMapTerminalHost == meta.id)
        #expect(self.terminal(in: host) === terminal)
        #expect(app.agentMapInboxOpen == false)
        #expect(window.makeFirstResponder(terminal.terminal))
        for width in [2576, 1728, 1280, 600, 860] {
            window.setContentSize(CGSize(width: width, height: 800))
            await Nap.ms(350)
            #expect(window.firstResponder === terminal.terminal)
            #expect(self.terminal(in: host) === terminal && app.agentMapLastSession == meta.id)
            try capture(host, "session-\(width)")
            if width <= 1728 {
                let size = terminal.terminal.frame.size
                app.agentMap(.inbox)
                await Nap.ms(300)
                #expect(app.agentMapInboxOpen == true)
                #expect(window.firstResponder === terminal.terminal)
                #expect(self.terminal(in: host) === terminal)
                let frame = terminal.terminal.convert(terminal.terminal.bounds, to: host)
                #expect(frame.maxX <= host.bounds.width - 280)
                if width <= 1280 { #expect(frame.width < size.width) }
                try capture(host, "inbox-\(width)")
                #expect(window.performKeyEquivalent(with: shortcut))
                await Nap.ms(300)
                #expect(terminal.terminal.frame.size == size)
                #expect(app.agentMapInboxOpen == false)
                #expect(window.firstResponder === terminal.terminal)
            }
        }
        try await click(window, x: 52, fromTop: 24)
        #expect(app.agentMapLastSession == nil)
        try capture(host, "active-860")
        app.agentMap(.inbox)
        await Nap.ms(350)
        try capture(host, "active-inbox-860")
        #expect(core.liveKillIds.withLock { $0 }.isEmpty)
    }

    @Test func expandedCardAndSheetKeepTheSelectedReplyWhenAnotherRowLeaves() async throws {
        _ = NSApplication.shared
        let meta = SessionMeta(id: "card-test", provider: .codex, cwd: "/tmp", title: "Feedback orchestrator",
            status: .running, exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil,
            skipPermissions: false, worktreePath: nil, usage: nil)
        let chain = Chain(slug: "cards", members: [.init(kind: .session, ref: meta.id, role: "orchestrator")])
        let now = Int(Date().timeIntervalSince1970 * 1000)
        let first = ChainHandoff(id: "first", chainSlug: chain.slug, source: .session(meta.id),
            target: .human, summary: "Restore sessions?", createdAt: now - 240_000)
        let second = ChainHandoff(id: "second", chainSlug: chain.slug, source: .session(meta.id),
            target: .human, summary: """
            Which new look should the Needs you card get?
            1. One expanded decision — Keep the other cards compact. (recommended)
            2. Answer in place — Show options on every card.
            Blocked: Building the new Needs you card
            """, createdAt: now - 120_000)
        let core = FakeOracleCore([meta], liveIds: [meta.id], chains: [chain], handoffs: [first, second])
        let model = AppModel(core: core)
        model.sessions = [meta]
        let defaults = try #require(UserDefaults(suiteName: "card-test-" + UUID().uuidString))
        let replies = WorkspaceReplyStore(defaults: defaults)
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 276, height: 700),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: WorkspaceOutputRail(openSession: { _ in },
            readStore: OutputInboxStore(defaults: defaults), replyStore: replies)
            .environment(model)
            .environment(OracleModel(app: model)).defaultAppStorage(defaults))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(250)
        try await click(window, x: 240, fromTop: 180) // Expand the second card.
        #expect(window.attachedSheet == nil)
        try capture(host, "expanded-question")
        try await click(window, x: 90, fromTop: 295) // Pick its non-recommended option.
        try await click(window, x: 90, fromTop: 190)
        let sheet = try #require(window.attachedSheet)
        #expect(replies.reserve(first.id, answer: "Restore"))
        replies.finish(first.id, recorded: true)
        await Nap.ms(150)
        if let content = sheet.contentView { try capture(content, "answer-all-options") }
        let shortcut = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: .command, timestamp: 0, windowNumber: sheet.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        #expect(sheet.performKeyEquivalent(with: shortcut))
        for _ in 0..<50 where replies.receipts[second.id] == nil { await Nap.ms(20) }
        #expect(replies.receipts[second.id]?.answer == second.questionOptions.last)
        #expect(replies.receipts[first.id]?.answer == "Restore")
        sheet.cancelOperation(nil)
    }

    private func click(_ window: NSWindow, x: CGFloat, fromTop: CGFloat) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: window.contentLayoutRect.height - fromTop),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            window.sendEvent(event)
            await Nap.ms(30)
        }
        await Nap.ms(350)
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
