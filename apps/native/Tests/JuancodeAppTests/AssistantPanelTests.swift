import AppKit
import SwiftUI
import Testing
import JuancodeClient
import JuancodeCore
import JuancodeServices
import JuancodeWire
import os
@testable import JuancodeApp

/// juancode-krvn.12: the docked Assistant panel over the real session's conversation.
@MainActor @Suite(.serialized) struct AssistantPanelTests {
    private typealias M = ChatTranscript.Message

    @MainActor private struct Panel {
        let core: FakeOracleCore, app: AppModel, oracle: OracleModel, window: NSWindow
        var chat: AssistantConversation { oracle.conversation }
        var live: FakeLiveSession? { core.live.withLock { $0["c1"] } }
        /// The conversation's scroll view: the tallest document in the panel.
        var scroll: NSScrollView? {
            AssistantPanelTests.all(NSScrollView.self, in: window.contentView!)
                .max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
        }
        var fromEnd: CGFloat {
            guard let scroll, let doc = scroll.documentView else { return -1 }
            return doc.frame.height - scroll.documentVisibleRect.maxY
        }
    }

    static func all<V: NSView>(_ type: V.Type, in view: NSView) -> [V] {
        (view as? V).map { [$0] } ?? [] + view.subviews.flatMap { all(type, in: $0) }
    }

    private func open(_ messages: [ChatTranscript.Message], live: Bool = true, activity: SessionActivity = .idle,
                      extra: [SessionMeta] = [], width: CGFloat = 521, height: CGFloat = 670) async -> Panel {
        _ = NSApplication.shared
        let meta = SessionMeta(id: "c1", provider: .claude, cwd: OraclePaths.controlDir, title: "Morning catch-up",
                               status: live ? .running : .exited, exitCode: nil, createdAt: 1, updatedAt: 1,
                               cliSessionId: "cli-1", skipPermissions: true, worktreePath: nil, usage: nil, dormant: !live)
        let core = FakeOracleCore([meta] + extra, liveIds: Set((live ? ["c1"] : []) + extra.map(\.id)), capabilities: ["queue"])
        core.transcript.withLock { $0 = messages }
        core.live.withLock { $0["c1"] }?.activityNow.withLock { $0 = activity }
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        oracle.conversation.echoGraceMs = 100
        oracle.gateWarning = { _, _ in nil }
        await oracle.assistant.selectFixture(true)
        oracle.oracleSessionId = "c1"
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: WorkspaceAssistantDestination(showsInbox: false, close: {})
            .environment(app).environment(oracle).environment(\.colorScheme, .dark))
        window.orderBack(nil)
        let panel = Panel(core: core, app: app, oracle: oracle, window: window)
        _ = await until { panel.chat.loaded }
        await Nap.ms(300)
        return panel
    }

    private func hosted(_ panel: Panel, _ view: some View) -> NSWindow {
        let host = NSHostingView(rootView: view.background(WorkspaceTheme.panel)
            .environment(panel.app).environment(panel.oracle).environment(\.colorScheme, .dark))
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10000, y: -10000), size: host.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderBack(nil)
        return window
    }

    private func floating(_ panel: Panel, defaults: UserDefaults = .standard) -> AssistantWindow {
        let window = AssistantWindow(model: panel.app, oracle: panel.oracle, defaults: defaults)
        window.appearance = NSAppearance(named: .darkAqua)
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderBack(nil)
        return window
    }

    @Test func floatingWindowSharesDraftAndHidesWithoutInterrupting() async throws {
        let panel = await open(history(1), activity: .busy)
        let window = floating(panel)
        defer { window.close(); panel.window.close() }
        #expect(window.styleMask.contains(.nonactivatingPanel))
        #expect(window.canBecomeKey && !window.canBecomeMain)
        #expect(window.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]))
        func composer(_ window: NSWindow) -> NSTextField? {
            // The history search field is editable too.
            Self.all(NSTextField.self, in: window.contentView!).filter(\.isEditable)
                .max { $0.bounds.width < $1.bounds.width }
        }
        try #require(await until { composer(window) != nil })
        let field = try #require(composer(window))
        window.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("Check my calendar", replacementRange: editor.selectedRange())
        #expect(await until { composer(panel.window)?.stringValue == "Check my calendar" })
        window.cancelOperation(nil)
        #expect(!window.isVisible)
        panel.chat.draft.text += " today"
        window.orderBack(nil)
        #expect(await until { composer(window)?.stringValue == "Check my calendar today" })
        #expect(await until { composer(panel.window)?.stringValue == panel.chat.draft.text })
        try #require(window.isVisible)
        window.toggle()
        #expect(!window.isVisible)
        #expect(panel.live?.written.withLock { $0.isEmpty } == true)
        #expect(panel.chat.draft.text == "Check my calendar today")
    }

    @Test func floatingWindowRestoresItsFrameOnlyWhereItCanBeReached() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let other = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        func place(_ saved: CGRect?, _ screens: [CGRect]) -> CGRect {
            AssistantWindow.placement(saved: saved, screens: screens, fallback: screen)
        }
        let saved = CGRect(x: 1800, y: 100, width: 700, height: 800)
        #expect(place(saved, [screen, other]) == saved)
        // The second display is gone: same size, centred on the pointer's screen.
        #expect(place(saved, [screen]) == CGRect(x: 370, y: 50, width: 700, height: 800))
        // Header above the screen: unreachable, so it moves.
        #expect(screen.contains(place(CGRect(x: 100, y: 600, width: 521, height: 620), [screen])))
        #expect(place(nil, [screen]).width == 689)
        let narrow = CGRect(x: 865, y: 100, width: 575, height: 700)
        let grown = place(narrow, [screen])
        #expect(grown.width == 743 && grown.maxX == screen.maxX && grown.maxY == narrow.maxY)
        #expect(place(grown, [screen]) == grown)
        #expect(AssistantWindow.placement(saved: grown, screens: [screen], fallback: screen,
                                          showChats: false, savedShowChats: true).width == 575)
        #expect(AssistantWindow.placement(saved: narrow, screens: [screen], fallback: screen,
                                          savedShowChats: true) == narrow)
        let small = CGRect(x: 0, y: 0, width: 580, height: 800)
        #expect(AssistantWindow.placement(saved: nil, screens: [small], fallback: small).width == 580)
    }

    @Test func floatingWindowStartsAChatOnCommandNAndKeepsItsSize() async throws {
        let panel = await open(history(1))
        let suite = "juancode.tests.assistantWindow"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let window = floating(panel, defaults: defaults)
        defer { window.close(); panel.window.close(); defaults.removePersistentDomain(forName: suite) }
        func saved() -> NSSize? { defaults.string(forKey: AssistantWindow.frameKey).map { NSRectFromString($0).size } }
        await Nap.ms(300)
        window.setContentSize(NSSize(width: 700, height: 800))
        await Nap.ms(300)
        #expect(window.frame.size == NSSize(width: 700, height: 800))
        // Empty header space takes the mouse-down for a window drag.
        let content = try #require(window.contentView)
        func dragsAt(_ x: CGFloat) -> Bool {
            content.hitTest(NSPoint(x: x, y: content.bounds.height - 27)) is WindowDragArea.Handle
        }
        #expect(dragsAt(350) && !dragsAt(105))

        let top = window.frame.maxY
        panel.oracle.assistant.briefSection = .brief
        await Nap.ms(100)
        let commandN = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "n", charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45))
        #expect(window.performKeyEquivalent(with: commandN))
        #expect(await until { panel.oracle.oracleSessionId == nil && window.frame.height < 400 })
        #expect(panel.oracle.assistant.briefSection == .chat)
        #expect(window.frame.width == 700 && window.frame.maxY == top)
        // The compact height is not the one remembered.
        #expect(saved() == NSSize(width: 700, height: 800))
        panel.oracle.assistant.briefSection = .inbox
        #expect(await until { window.frame.height == 800 })
        panel.oracle.assistant.briefSection = .chat
        #expect(await until { window.frame.height < 400 })
        panel.oracle.oracleSessionId = "c1"
        #expect(await until { window.frame.height == 800 })
        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        window.sendEvent(escape)
        #expect(!window.isVisible)
    }

    @Test func unpinnedFloatingWindowOrdersNormallyAndTheShortcutRaisesIt() async throws {
        let panel = await open(history(1))
        let suite = "juancode.tests.assistantWindowPin"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let window = floating(panel, defaults: defaults)
        defer { window.close(); panel.window.close(); defaults.removePersistentDomain(forName: suite) }
        #expect(window.keepOnTop && window.isFloatingPanel && window.level == .floating)
        window.keepOnTop = false
        #expect(!window.isFloatingPanel && window.level == .normal)
        let reopened = AssistantWindow(model: panel.app, oracle: panel.oracle, defaults: defaults)
        #expect(!reopened.keepOnTop && reopened.level == .normal)
        reopened.close()
        // Showing but without the keyboard: raised, not hidden. With it: hidden.
        try #require(window.isVisible && !window.isKeyWindow)
        window.toggle()
        #expect(window.isVisible && window.isKeyWindow)
        window.toggle()
        #expect(!window.isVisible)
        window.keepOnTop = true
        #expect(window.level == .floating)
    }

    /// What AppKit does for the reader's own scrolling; a window off screen takes no wheel events.
    private func read(_ scroll: NSScrollView, up points: CGFloat) {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, scroll.documentVisibleRect.minY - points)))
        scroll.reflectScrolledClipView(scroll.contentView)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
    }

    private func until(_ done: () -> Bool) async -> Bool {
        for _ in 0..<300 { if done() { return true }; await Nap.ms(10) }
        return done()
    }

    /// `turns` of a question, two tool calls with narration, and a markdown reply: five messages each.
    private func history(_ turns: Int) -> [ChatTranscript.Message] {
        (0..<turns).flatMap { t -> [M] in
            let s = UInt64(t * 5), at = 1_798_500_000_000 + t * 60_000
            return [
                M(seq: s, role: "user", tool: nil, text: "Question \(t): what changed in the growth notes?", atMs: at),
                M(seq: s + 1, role: "toolCall", tool: "Read", text: #"{"file_path":"/notes/growth-\#(t).md"}"#, atMs: at),
                M(seq: s + 2, role: "assistant", tool: nil, text: "I have the notes, checking the tickets.", atMs: at),
                M(seq: s + 3, role: "toolCall", tool: "Bash", text: #"{"command":"bd ready"}"#, atMs: at),
                M(seq: s + 4, role: "assistant", tool: nil, text: """
                ## Growth \(t)
                Two things changed since **Monday**, both in `growth-\(t).md`:

                - The [signup test](https://example.com) finished and the new page won.
                - The rework of the pricing copy is waiting for a second look.

                | Page | Before | After |
                |---|---|---|
                | Signup | 3.1% | 4.0% |

                ```
                bd show growth-\(t)
                ```
                """, atMs: at),
            ]
        }
    }

    // MARK: Behaviour

    @Test func eachTurnsWorkFoldsAndOnlyTheReplyStaysOpen() {
        func shape(_ messages: [M], open: Bool) -> [String] {
            AssistantRow.fold(ChatTranscript.rows(messages, openTurn: open), open: open).map { row in
                let head = row.speaks ? "*" : ""
                switch row.content {
                case let .worked(steps): return head + "worked \(AssistantRow.steps(steps))"
                case let .transcript(.user(m)): return "user \(m.seq)"
                case let .transcript(.assistant(m, _)): return head + "says \(m.seq)"
                case .transcript: return "other"
                }
            }
        }
        let turn = history(1)
        #expect(shape(turn, open: false) == ["user 0", "*worked 3", "says 4"])
        // While it runs, what it has said so far stays readable.
        #expect(shape(Array(turn.prefix(4)), open: true) == ["user 0", "*worked 1", "says 2"])
        // Two texts with no tool between them are both the reply.
        let double = [M(seq: 0, role: "user", tool: nil, text: "hi"), M(seq: 1, role: "assistant", tool: nil, text: "One."),
                      M(seq: 2, role: "assistant", tool: nil, text: "Two.")]
        #expect(shape(double, open: false) == ["user 0", "*says 1", "says 2"])
        // Two reports for the owner in a row: the first is not folded away.
        let notice = "[Session notification 1]\n{\"sessionId\":\"a\",\"state\":\"idle\",\"output\":\"x\"}"
        let reports = [M(seq: 0, role: "user", tool: nil, text: notice), M(seq: 1, role: "assistant", tool: nil, text: "[owner] First."),
                       M(seq: 2, role: "toolCall", tool: "Bash", text: "{}"), M(seq: 3, role: "assistant", tool: nil, text: "[owner] Second.")]
        #expect(shape(reports, open: false).filter { $0.contains("says") }.count == 2)
    }

    @Test func aQuestionAboutTheBriefCarriesItsTextButShowsOnlyTheQuestion() {
        let draft = AssistantDraft()
        draft.about = .init(title: "Daily brief, 29 Dec", text: "Growth review at 11.")
        #expect(!draft.canSend)
        draft.text = " What should I read first? "
        #expect(draft.message.contains("Growth review at 11."))
        #expect(AssistantDraft.shown(draft.message) == ("What should I read first?", "Daily brief, 29 Dec"))
        #expect(AssistantDraft.shown("[1] plain") == ("[1] plain", nil))
    }

    @Test func commandReturnSendsTheDraftToTheSessionOnce() async throws {
        let panel = await open(history(1))
        defer { panel.window.close() }
        panel.chat.draft.text = "Check my calendar"
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: panel.window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36))
        #expect(await until { panel.window.performKeyEquivalent(with: key) })
        #expect(await until { panel.live?.submitted.withLock { $0 } == ["Check my calendar"] })
        #expect(panel.chat.draft.text.isEmpty)
        // The CLI never recorded it: one place keeps the text, and the composer stays empty.
        #expect(await until { panel.chat.pending.first?.isFailed == true })
        #expect(panel.chat.pending.map(\.text) == ["Check my calendar"] && panel.chat.draft.text.isEmpty)
    }

    /// Follows new text only from the end; a reader further up, or in another section, is not moved.
    @Test func newTextScrollsOnlyAReaderAtTheEnd() async throws {
        let panel = await open(history(40), activity: .busy)
        defer { panel.window.close() }
        #expect(await until { panel.fromEnd >= 0 && panel.fromEnd < 40 })
        let long = String(repeating: "A line of the reply that is long enough to wrap in the panel. ", count: 20)
        panel.core.say("c1", "assistant", long)
        #expect(await until { panel.chat.messages.last?.text == long })
        await Nap.ms(300)
        #expect(panel.fromEnd < 40, "left \(panel.fromEnd) from the end")

        let scroll = try #require(panel.scroll)
        read(scroll, up: 1500)
        await Nap.ms(300)
        let before = scroll.documentVisibleRect.minY
        #expect(panel.fromEnd > 1000)
        for i in 0..<3 { panel.core.say("c1", "assistant", "\(i) " + long); await Nap.ms(100) }
        await Nap.ms(200)
        #expect(abs(scroll.documentVisibleRect.minY - before) < 2, "moved from \(before) to \(scroll.documentVisibleRect.minY)")

        panel.oracle.assistant.briefSection = .brief
        await Nap.ms(200)
        panel.core.say("c1", "assistant", "While you were away. " + long)
        await Nap.ms(200)
        panel.oracle.assistant.briefSection = .chat
        await Nap.ms(300)
        #expect(abs(scroll.documentVisibleRect.minY - before) < 2, "moved from \(before) to \(scroll.documentVisibleRect.minY)")
    }

    @Test func aSessionThatDiedMidTurnSaysSoButAnInterruptedOneDoesNot() async {
        let cut = await open(Array(history(1).prefix(4)), live: false)
        defer { cut.window.close() }
        #expect(cut.chat.interrupted)
        cut.core.say("c1", "user", "[Request interrupted by user]")
        #expect(await until { cut.chat.messages.count == 5 })
        #expect(!cut.chat.interrupted)
    }

    @Test func aSendApprovalNamesWhoAndWhat() {
        let send = AssistantApproval(id: "1", tool: "mcp__claude_ai_Slack__slack_send_message",
            summary: "Slack slack_send_message → channel: Alex River | message: Can we review at 11?", sessionId: "c1", state: "pending", createdAt: "")
        let parts = AssistantApprovalCard.parts(send)
        #expect(parts.sends && parts.title == "Send this to Alex River?" && parts.detail == "Slack send message\n\nmessage: Can we review at 11?")
        let other = AssistantApproval(id: "2", tool: "Bash", summary: "rm -r build", sessionId: "c1", state: "pending", createdAt: "")
        #expect(!AssistantApprovalCard.parts(other).sends)
    }

    // MARK: Measurements and pictures, on request

    /// The longest the main thread was unavailable while `work` and everything it set off ran:
    /// a background thread keeps asking main to answer, so later layout passes count too.
    private func stall(_ work: () -> Void) async -> Double {
        let worst = OSAllocatedUnfairLock(initialState: 0.0), stop = OSAllocatedUnfairLock(initialState: false)
        let began = OSAllocatedUnfairLock(initialState: false), ended = OSAllocatedUnfairLock(initialState: false)
        Thread.detachNewThread {
            while !stop.withLock({ $0 }) {
                let t = ContinuousClock.now, answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                answered.wait()
                let d = ContinuousClock.now - t
                worst.withLock { $0 = max($0, Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000) }
                began.withLock { $0 = true }
                usleep(200)
            }
            ended.withLock { $0 = true }
        }
        while !began.withLock({ $0 }) { await Nap.ms(1) }
        worst.withLock { $0 = 0 }
        work()
        await Nap.ms(40)
        stop.withLock { $0 = true }
        while !ended.withLock({ $0 }) { await Nap.ms(1) }
        return worst.withLock { $0 }
    }

    /// JUANCODE_ASSISTANT_PERF=1: longest main-thread stall per keystroke, streamed message and scroll.
    @Test func typingAndStreamingCost() async throws {
        guard ProcessInfo.processInfo.environment["JUANCODE_ASSISTANT_PERF"] != nil else { return }
        func report(_ name: String, _ v: [Double]) {
            let s = v.sorted()
            print("PERF \(name): median \(String(format: "%.2f", s[s.count / 2])) p95 \(String(format: "%.2f", s[s.count * 95 / 100])) max \(String(format: "%.2f", s.last!)) ms, n=\(s.count)")
        }
        for turns in [1, 80] {
            let t = ContinuousClock.now
            let panel = await open(history(turns), activity: .busy)
            print("PERF \(turns * 5) messages: opened in \(ContinuousClock.now - t) (300 ms of it is a fixed wait), \(panel.chat.rows.count) rows")
            defer { panel.window.close() }
            let field = try #require(Self.all(NSTextField.self, in: panel.window.contentView!).last { $0.isEditable })
            panel.window.makeFirstResponder(field)
            let editor = try #require(field.currentEditor() as? NSTextView)
            var idle: [Double] = [], typed: [Double] = [], streamed: [Double] = [], scrolled: [Double] = []
            for _ in 0..<60 { idle.append(await stall {}) }
            for i in 0..<120 {
                typed.append(await stall { editor.insertText(i % 6 == 5 ? " " : "a", replacementRange: editor.selectedRange()) })
            }
            #expect(panel.chat.draft.text.count == 120)
            for i in 0..<60 {
                streamed.append(await stall {
                    if i % 2 == 0 { panel.core.say("c1", "toolCall", #"{"command":"ls"}"#, tool: "Bash") }
                    else { panel.core.say("c1", "assistant", "Step \(i) is **done**, next one. See `notes.md`.") }
                })
            }
            #expect(panel.chat.messages.last?.text.hasPrefix("Step 59") == true)
            let scroll = try #require(panel.scroll)
            for _ in 0..<(turns == 1 ? 3 : 40) {
                scrolled.append(await stall { read(scroll, up: 400) })
            }
            report("\(turns * 5) messages, idle", idle)
            report("\(turns * 5) messages, per keystroke", typed)
            report("\(turns * 5) messages, per streamed message", streamed)
            report("\(turns * 5) messages, per 400 pt scroll", scrolled)
        }
    }

    /// juancode-krvn.13: the picker's choice is what the CLI is launched with, and messages
    /// typed in two new conversations never share one.
    @Test func newConversationsStartWithTheirOwnChoiceAndKeepTheirMessages() async throws {
        let core = FakeOracleCore([], capabilities: ["queue"])
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        oracle.conversation.echoGraceMs = 100
        let chat = oracle.conversation
        defer { UserDefaults.standard.removeObject(forKey: "juancode.assistantChatProjects") }

        oracle.startNewConversation()
        oracle.setupChoice = ChatSetup(provider: .codex, model: "gpt-6-luna", project: "/work/luma")
        async let first = chat.send("First ask")
        await Nap.ms(1)
        oracle.startNewConversation()
        oracle.setupChoice = ChatSetup(provider: .claude)
        async let second = chat.send("Second ask")
        _ = await (first, second)

        let created = core.created.withLock { $0 }
        #expect(created.map(\.provider) == [.codex, .claude])
        #expect(created.map(\.pinnedModel) == ["gpt-6-luna", nil])
        #expect(core.initialInputs.withLock { $0 } == ["First ask\n\n[Project for this conversation: /work/luma]", "Second ask"])
        #expect(oracle.oracleSessionId == "spawned-2")
        #expect(chat.pending.map(\.text) == ["Second ask"])
        #expect(oracle.chatProjects == ["spawned-1": "/work/luma"])
        oracle.showConversation("spawned-1")
        #expect(chat.pending.map(\.text) == ["First ask"])
        #expect(AssistantConversation.echoes("First ask\n\n[Project for this conversation: /work/luma]", chat.pending[0]))
        #expect(AssistantDraft.shown("First ask\n\n[Project for this conversation: /work/luma]").text == "First ask")
    }

    /// JUANCODE_ASSISTANT_SNAPSHOTS=<dir>: the design's states, drawn from fakes.
    @Test func panelCaptures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["JUANCODE_ASSISTANT_SNAPSHOTS"] else { return }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        func capture(_ window: NSWindow, _ name: String) async throws {
            await Nap.ms(300)
            let view = window.contentView!
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
            window.close()
        }
        func shoot(_ panel: Panel, _ name: String) async throws {
            try await capture(panel.window, name)
        }
        let now = Int(Date().timeIntervalSince1970 * 1000)
        let ask = M(seq: 0, role: "user", tool: nil, text: "Get an agent on the Saatchi tasks and another to check my calendar. Find my public SSH key for GitHub so I can access Luma. Write short notes on growth, what I missed and the Luma rework.", atMs: now)
        let reply = M(seq: 2, role: "assistant", tool: nil, text: "Two agents are checking Saatchi and your calendar. I found your public key and started the growth notes.\n\n### Luma access\nAdd this public key to GitHub. I’ll check the repo\n\n```\nssh-ed25519 AAAA…sample…Luma\n```", atMs: now)
        let dispatch = M(seq: 1, role: "toolCall", tool: "mcp__oracle__oracle_dispatch", text: #"{"description":"Starting calendar agent"}"#, atMs: now)
        let check = M(seq: 3, role: "toolCall", tool: "WebFetch", text: #"{"description":"Checking Luma access"}"#, atMs: now)
        func agent(_ id: String, _ title: String) -> SessionMeta {
            SessionMeta(id: id, provider: .claude, cwd: "/p", title: title, status: .running, exitCode: nil, createdAt: 2, updatedAt: 2,
                        cliSessionId: nil, skipPermissions: true, worktreePath: nil, usage: nil, parentSessionId: "c1")
        }
        let agents = [agent("a", "Saatchi tasks"), agent("b", "Calendar check")]

        let working = await open([ask, dispatch, reply, check], activity: .busy, extra: agents)
        working.chat.draft.text = "Include links to the growth notes."
        try await capture(floating(working), "window-working")
        working.chat.draft.text = ""
        await working.chat.send("Include links to the growth notes.")
        try await shoot(working, "working-queued")
        try await shoot(await open([ask, dispatch, reply], extra: agents), "finished")
        let empty = await open([])
        empty.oracle.oracleSessionId = nil
        try await capture(floating(empty), "window-new")
        try await shoot(empty, "new")
        let failed = await open([ask, dispatch, reply], live: false)
        await failed.chat.send("Include links to the growth notes.")
        try await shoot(failed, "wake-failed")
        let unsent = await open([ask, dispatch, reply])
        unsent.live?.submitOutcome.withLock { $0 = .aborted(reason: "The session exited before it took the message.") }
        await unsent.chat.send("Include links to the growth notes.")
        try await shoot(unsent, "message-failed")
        try await shoot(await open([ask, dispatch], live: false), "reply-interrupted")
        let approval = await open([M(seq: 0, role: "user", tool: nil, text: "Send Alex a Slack update on the growth notes.", atMs: now)], activity: .busy)
        approval.chat.approvals = { [.init(id: "1", tool: "mcp__claude_ai_Slack__slack_send_message", summary: "Slack send_message → channel: Alex River | message: I’ve added the growth notes and a summary of the Luma rework. Can we review them at 11?", sessionId: "c1", state: "pending", createdAt: "")] }
        approval.app.coreConnectionDown = "x"; approval.app.coreConnectionDown = nil
        try await capture(floating(approval), "window-approval")
        try await shoot(approval, "approval")
        let offline = await open([ask, dispatch, reply])
        offline.chat.draft.text = "Include links to the growth notes."
        offline.app.coreConnectionDown = "connection refused"
        try await shoot(offline, "offline")
        var seeded = try await FixtureAssistantClient().load()
        for (id, role, text) in [("brief:today", "assistant", "## Today\nYour first meeting is the growth review at 11:00.\nThe Luma rework is ready for a second look.\n\n## Saatchi\nThe last task list is from yesterday. Beads didn’t finish syncing this morning."),
                                 ("old-1", "user", "What did I miss?"), ("old-2", "assistant", "Two replies on the pricing copy.")] {
            seeded.messages.append(.init(id: id, conversationId: seeded.conversationId, role: role, text: text, createdAt: FixtureAssistantClient.instant()))
        }
        UserDefaults.standard.set(try JSONEncoder().encode(seeded), forKey: "assistant.fixture.v1")
        defer { UserDefaults.standard.removeObject(forKey: "assistant.fixture.v1") }
        let brief = await open([ask, dispatch, reply])
        brief.oracle.assistant.briefSection = .brief
        try await shoot(brief, "brief")
        let switching = await open([ask, dispatch, reply], extra: [
            SessionMeta(id: "r", provider: .codex, cwd: OraclePaths.controlDir, title: "Release review", status: .running,
                        exitCode: nil, createdAt: 0, updatedAt: 0, cliSessionId: nil, skipPermissions: true, worktreePath: nil, usage: nil),
        ])
        try await capture(hosted(switching, AssistantConversationList(assistant: switching.oracle.assistant, done: {}, onBrief: {})
            .frame(width: 521, height: 522)), "conversations")
        let defaults = try #require(UserDefaults(suiteName: "juancode.tests.assistantCaptures"))
        defer { defaults.removePersistentDomain(forName: "juancode.tests.assistantCaptures") }
        switching.app.openAgentMap()
        let map = hosted(switching, AgentMapView().frame(width: 1440, height: 760))
        await Nap.ms(300)
        switching.app.agentMap(.showAssistant)
        await Nap.ms(400)
        try await capture(map, "docked-default")
        let screen = CGRect(x: -12000, y: -10000, width: 1440, height: 900)
        let saved = CGRect(x: screen.maxX - 575, y: screen.minY + 100, width: 575, height: 700)
        for frame in [nil, saved] {
            let window = floating(switching, defaults: defaults)
            window.setFrame(AssistantWindow.placement(saved: frame, screens: [screen], fallback: screen), display: true)
            try await capture(window, frame == nil ? "window-default" : "window-saved-575")
        }
        for width in [440, 610] {
            let window = floating(switching, defaults: defaults)
            window.setContentSize(NSSize(width: CGFloat(width), height: 620))
            try await capture(window, "window-\(width)")
            try await capture(hosted(switching, WorkspaceAssistantDestination(showsInbox: false, close: {})
                .frame(width: CGFloat(width), height: 620)), "docked-\(width)")
        }
        switching.oracle.startNewConversation()
        switching.oracle.setupChoice = ChatSetup(provider: .codex)
        switching.oracle.gateWarning = { _, _ in "Codex skips the send check until you trust it: open /hooks in a Codex chat here." }
        try await capture(hosted(switching, AssistantSetupPicker()), "new-picker")
        try await capture(floating(switching), "window-new-ungated")
        switching.window.close()
        let wide = await open(history(6), width: 1000, height: 800)
        try await shoot(wide, "long-wide")
    }
}
