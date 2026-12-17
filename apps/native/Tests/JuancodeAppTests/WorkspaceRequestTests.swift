import AppKit
import Vision
import Foundation
import Testing
import SwiftUI
import JuancodeCore
import JuancodeServices
@testable import JuancodeApp

private actor WorkspaceTransportFixture {
    var requests: [URLRequest] = []
    var receipt = "{\"state\":\"planned\"}"
    func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        if request.httpMethod == "POST" { throw URLError(.networkConnectionLost) }
        return (Data(receipt.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    func finish() { receipt = "{\"state\":\"done\",\"value\":{\"ticket\":\"test-1\",\"sessionId\":\"session-1\",\"action\":\"dispatched\"}}" }
    func all() -> [URLRequest] { requests }
}

@Suite struct WorkspaceRequestTests {
    @MainActor @Test func lostAcknowledgementSurvivesReopenAndOnlyReadsOriginalReceipt() async throws {
        let defaults = try #require(UserDefaults(suiteName: "WorkspaceRequestTests-\(UUID())"))
        let fixture = WorkspaceTransportFixture()
        let input = WorkspaceRequestInput(project: "/tmp/original project", text: "Continue test-1", provider: .codex,
                                          model: "custom-model", worktree: true,
                                          checkout: WorkspaceCheckout(mode: .new, branch: "feature/explicit", base: "release"))
        let model = WorkspaceRequestModel(defaults: defaults, token: { "fixture" }, transport: { try await fixture.send($0) })
        await model.submit(input)
        #expect(model.pending == input)
        #expect(model.message != nil)
        await model.submit(WorkspaceRequestInput(project: "/tmp/elsewhere", text: "replacement", provider: .claude, worktree: false))
        let reopened = WorkspaceRequestModel(defaults: defaults, token: { "fixture" }, transport: { try await fixture.send($0) })
        #expect(reopened.pending == input)
        await reopened.checkReceipt()
        #expect(reopened.pending == input)
        await fixture.finish()
        await reopened.checkReceipt()
        #expect(reopened.pending == nil)
        #expect(reopened.takeResult()?.sessionId == "session-1")
        let calls = await fixture.all()
        #expect(calls.count == 3)
        #expect(calls.filter { $0.httpMethod == "POST" }.count == 1)
        let sent = try JSONDecoder().decode(WorkspaceRequestInput.self, from: #require(calls[0].httpBody))
        #expect(sent == input)
        for call in calls.dropFirst() {
            #expect(call.url?.lastPathComponent == input.requestId)
            #expect(URLComponents(url: call.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == input.project)
        }
    }

    @MainActor @Test func projectSearchIgnoresParentNamesUnlessSearchingByPath() {
        let entry = WorkspaceEntryModel()
        let paths = ["/.juancode/oracle", "/a/my-juancode", "/b/juancode-tools", "/z/juancode"]
        entry.query = "juan"
        #expect(entry.matches(paths).first == "/z/juancode")
        entry.query = "JuanCode"
        #expect(entry.matches(paths) == ["/z/juancode", "/b/juancode-tools", "/a/my-juancode"])
        entry.query = "juancode/or"
        #expect(entry.matches(paths) == ["/.juancode/oracle"])
    }

    @MainActor @Test func launcherIncludesSessionProjectsWithoutLinearFiltering() {
        let app = AppModel(core: FakeOracleCore([]))
        func meta(_ id: String, _ cwd: String) -> SessionMeta {
            SessionMeta(id: id, provider: .codex, cwd: cwd, title: id, status: .running,
                        exitCode: nil, createdAt: 0, updatedAt: 0, cliSessionId: nil,
                        skipPermissions: false, worktreePath: nil, usage: nil)
        }
        app.projectOrder = []
        app.sessions = [meta("owned", "/outside/juancode-worktrees/slot-04/src")]
        app.externalSessions = [meta("external", "/custom/tree/subdir"),
                                meta("oracle", OraclePaths.controlDir)]
        app.worktreeRepoRoots = ["/custom/tree": "/outside/other"]
        #expect(!app.trackableFolders.contains("/outside/juancode"))
        #expect(app.launcherProjects == ["/outside/juancode", "/outside/other"])
        app.workspaceEntry.query = "JuanCode"
        #expect(app.workspaceEntry.matches(app.launcherProjects) == ["/outside/juancode"])
        app.workspaceEntry.chooseProject(app.workspaceEntry.matches(app.launcherProjects).first)
        #expect(app.workspaceEntry.project == "/outside/juancode")
    }

    @MainActor @Test func launcherRanksCanonicalProjectsByLatestSession() {
        let app = AppModel(core: FakeOracleCore([]))
        func meta(_ id: String, _ cwd: String, _ time: Int) -> SessionMeta {
            SessionMeta(id: id, provider: .codex, cwd: cwd, title: id, status: .running,
                        exitCode: nil, createdAt: 0, updatedAt: time, cliSessionId: nil,
                        skipPermissions: false, worktreePath: nil, usage: nil)
        }
        app.projectOrder = ["/unused"]
        app.sessions = [meta("old", "/a", 10), meta("new", "/tree/src", 30)]
        app.externalSessions = [meta("middle", "/b", 20), meta("oracle", OraclePaths.controlDir, 40)]
        app.worktreeRepoRoots = ["/tree": "/z"]
        #expect(app.launcherProjects == ["/z", "/b", "/a", "/unused"])
        #expect(app.workspaceEntry.matches(app.launcherProjects) == app.launcherProjects)
    }

    @MainActor @Test func projectChoiceRestoresWorktreePreferenceAndClearsBranch() {
        let entry = WorkspaceEntryModel { $0 == "/one" }
        entry.open(.launcher, project: "/one")
        entry.branch = "only-one"
        entry.project = "/two"
        #expect(entry.checkout == WorkspaceCheckout(mode: .current))
        entry.project = "/one"
        #expect(entry.checkout == WorkspaceCheckout(mode: .new))
        entry.surface = nil
        entry.open(.quick, project: "/two")
        #expect(entry.checkout.mode == .current)
    }

    @MainActor @Test func checkoutChoicesSurviveEntrySurfaceSwitchesAndResetWithProject() {
        let entry = WorkspaceEntryModel()
        entry.open(.launcher, project: "/tmp/project")
        entry.branch = "feature/exact"; entry.base = "release"
        entry.open(.quick, project: "/tmp/project")
        #expect(entry.checkout == WorkspaceCheckout(mode: .new, branch: "feature/exact", base: "release"))
        entry.checkoutMode = .existing; entry.existingCheckout = "/tmp/existing"
        entry.open(.launcher, project: "/tmp/project")
        #expect(entry.checkout == WorkspaceCheckout(mode: .existing, path: "/tmp/existing"))
        entry.open(.quick, project: "/tmp/another-project")
        #expect(entry.checkout == WorkspaceCheckout(mode: .new))
        #expect(entry.existingCheckout == nil)
    }

    @MainActor @Test func projectChangeRejectsPreviousCheckoutPickerUpdates() {
        let entry = WorkspaceEntryModel { $0 == "/one" }
        entry.chooseProject("/one")
        entry.chooseCheckout("/trees/one", for: "/one", choices: ["/trees/one"])
        #expect(entry.checkout == WorkspaceCheckout(mode: .existing, path: "/trees/one"))
        entry.branch = "old-branch"
        entry.base = "old-base"
        entry.chooseProject("/two")
        entry.chooseCheckout("/trees/one", for: "/one", choices: ["/trees/one"])
        #expect(entry.checkout == WorkspaceCheckout(mode: .current))
        entry.chooseCheckout("/trees/one", for: "/two", choices: ["/trees/two"])
        #expect(entry.checkout == WorkspaceCheckout(mode: .current))
        #expect(entry.existingCheckout == nil)
        #expect(entry.branch.isEmpty && entry.base.isEmpty)
        entry.chooseCheckout("/trees/two", for: "/two", choices: ["/trees/two"])
        #expect(entry.checkout == WorkspaceCheckout(mode: .existing, path: "/trees/two"))
        entry.chooseProject(nil)
        entry.query = "one"
        entry.chooseProject(entry.matches(["/two", "/one"]).first)
        #expect(entry.checkout == WorkspaceCheckout(mode: .new))
    }

    @MainActor @Test func queuedRequestRetainsCheckoutUntilNativeSessionConfirmation() async throws {
        let defaults = try #require(UserDefaults(suiteName: "WorkspaceRequestTests-\(UUID())"))
        let input = WorkspaceRequestInput(project: "/tmp/project", text: "new work", provider: .codex, worktree: false,
            checkout: WorkspaceCheckout(mode: .existing, path: "/tmp/existing"))
        let transport: WorkspaceRequestModel.Transport = { request in
            let json = request.httpMethod == "POST"
                ? #"{"ok":true,"result":{"ticket":"test-1","sessionId":null,"action":"dispatched"}}"#
                : #"{"state":"done","value":{"ticket":"test-1","sessionId":"confirmed","action":"dispatched"}}"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let model = WorkspaceRequestModel(defaults: defaults, token: { "fixture" }, transport: transport)
        await model.submit(input)
        #expect(model.pending == input)
        #expect(model.result == nil)
        let reopened = WorkspaceRequestModel(defaults: defaults, token: { "fixture" }, transport: transport)
        #expect(reopened.pending?.checkout == input.checkout)
        await reopened.checkReceipt()
        #expect(reopened.pending == nil)
        #expect(reopened.takeResult()?.sessionId == "confirmed")
    }

    @MainActor @Test func missingReceiptNeverPermitsReplacement() async throws {
        let defaults = try #require(UserDefaults(suiteName: "WorkspaceRequestTests-\(UUID())"))
        let model = WorkspaceRequestModel(defaults: defaults, token: { "fixture" }, transport: { request in
            if request.httpMethod == "POST" { throw URLError(.timedOut) }
            return (Data("null".utf8), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        })
        let input = WorkspaceRequestInput(project: "/tmp/p", text: "do work", provider: .opencode, worktree: false)
        await model.submit(input)
        await model.checkReceipt()
        #expect(model.pending == input)
        #expect(model.result == nil)
    }

    @MainActor @Test func keyboardEventsResolveQuickInputAndLauncherWithoutSpawning() throws {
        _ = NSApplication.shared
        let shortcuts = Shortcuts()
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .shift], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        #expect(ShortcutAction.quickWorkspaceInput.defaultBinding.matches(event))
        #expect(ShortcutAction.quickWorkspaceInput.defaultBinding.keyEquivalent == .return)
        let app = AppModel(core: FakeOracleCore([]))
        let oracle = OracleModel(app: app)
        performShortcut(.newSessionSheet, model: app, oracle: oracle)
        #expect(app.workspaceEntry.surface == .launcher)
        #expect(app.workspaceEntry.project == nil)
        app.workspaceEntry.text = "draft survives Spotlight"
        performShortcut(.quickWorkspaceInput, model: app, oracle: oracle)
        #expect(app.workspaceEntry.surface == .quick)
        performShortcut(.jumpPalette, model: app, oracle: oracle)
        #expect(app.showingJumpPalette)
        #expect(app.workspaceEntry.text == "draft survives Spotlight")
        _ = shortcuts
    }
}

@Suite(.serialized) @MainActor struct WorkspaceEntryKeyboardTests {
    private final class FixtureWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }
    private final class FixtureTerminal: NSView, JuancodeTerminalResponder {
        override var acceptsFirstResponder: Bool { true }
    }

    @Test(arguments: [
        ("", 0, "/recent"),
        ("", 3, "/z/juancode"),
        ("juan", 0, "/z/juancode"),
        ("juan", 1, "/b/juancode-tools"),
        ("missing", 1, "")
    ]) func projectSearchKeysConfirmHighlightedResult(query: String, down: Int, expected: String) async throws {
        _ = NSApplication.shared
        let core = FakeOracleCore([])
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        app.projectOrder = ["/a/my-juancode", "/b/juancode-tools", "/z/juancode"]
        app.sessions = [SessionMeta(id: "recent", provider: .codex, cwd: "/recent", title: "Recent",
            status: .running, exitCode: nil, createdAt: 0, updatedAt: 100, cliSessionId: nil,
            skipPermissions: false, worktreePath: nil, usage: nil)]
        let window = FixtureWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: WorkspaceEntryHost().environment(app).environment(oracle))
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        app.workspaceEntry.open(.launcher)
        let deadline = Date().addingTimeInterval(2)
        while !(window.firstResponder is NSTextView), Date() < deadline { await Nap.ms(15) }
        let editor = try #require(window.firstResponder as? NSTextView)
        if !query.isEmpty || down > 0 {
            // Clearing a previous search must also preselect the most recent project.
            editor.insertText("stale", replacementRange: editor.selectedRange())
            await Nap.ms(30)
            editor.insertText(query, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            await Nap.ms(30)
        }
        func key(_ code: UInt16, _ chars: String) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: chars,
                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        if down > 0 {
            // Up clamps at the first result; Down then Up restores the highlight.
            try key(126, "\u{f700}")
            try key(125, "\u{f701}")
            try key(126, "\u{f700}")
            for _ in 0..<down { try key(125, "\u{f701}") }
        }
        try key(36, "\r")
        #expect(app.workspaceEntry.project == (expected.isEmpty ? nil : expected))
        #expect(core.created.withLock { $0.isEmpty })
    }

    @Test(arguments: [false, true]) func actualWindowKeysPreserveQuickDraftAndLaunchProjectWithAnOpeningMessage(attachmentOnly: Bool) async throws {
        _ = NSApplication.shared
        let core = FakeOracleCore([], chains: [
            Chain(slug: "old", name: "Ship Mac", state: .inactive),
            Chain(slug: "live", name: "Ship Mac")
        ], capabilities: ["chains"])
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        let window = FixtureWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        let terminal = FixtureTerminal(frame: window.contentView!.bounds)
        window.contentView = terminal
        #expect(window.makeFirstResponder(terminal))
        let monitor = try #require(installPaneNavigation(model: app, oracle: oracle, shortcuts: Shortcuts(), host: terminal))
        defer { NSEvent.removeMonitor(monitor); window.contentView = nil }
        func key(_ code: UInt16, _ chars: String, _ mods: NSEvent.ModifierFlags = [], inWindow: Bool = false) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods,
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
            if inWindow {
                if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
            }
            else { NSApp.sendEvent(event) }
        }
        try key(36, "\r", [.command, .shift])
        #expect(app.workspaceEntry.surface == .quick)
        app.workspaceEntry.previousResponder = terminal
        app.workspaceEntry.text = "keep this draft"
        try key(40, "k", .command)
        #expect(app.showingJumpPalette)
        app.showingJumpPalette = false
        app.showingBeads = true
        try key(53, "\u{1b}")
        #expect(app.workspaceEntry.surface == nil)
        #expect(app.showingBeads)
        #expect(window.firstResponder === terminal)
        #expect(app.workspaceEntry.text == "keep this draft")
        let overlay = NSHostingView(rootView: WorkspaceEntryHost().environment(app).environment(oracle))
        overlay.frame = terminal.bounds
        terminal.addSubview(overlay)
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try key(45, "N", [.command, .shift])
        #expect(app.workspaceEntry.surface == .launcher)
        #expect(app.workspaceEntry.project == nil)
        func focusedEditor() async throws -> NSTextView {
            let deadline = Date().addingTimeInterval(2)
            while !(window.firstResponder is NSTextView), Date() < deadline { await Nap.ms(15) }
            return try #require(window.firstResponder as? NSTextView)
        }
        let editor = try await focusedEditor()
        editor.insertText("project", replacementRange: editor.selectedRange())
        #expect(app.workspaceEntry.query == "project")
        #expect(window.makeFirstResponder(terminal))
        try key(45, "N", [.command, .shift])
        _ = try await focusedEditor()
        #expect(app.workspaceEntry.query == "project")

        let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        let search = try await focusedEditor()
        search.insertText(project.path, replacementRange: NSRange(location: 0, length: search.string.utf16.count))
        await Nap.ms(50)
        try #require(app.workspaceEntry.query == project.path)
        try key(36, "\r", inWindow: true)
        try #require(app.workspaceEntry.project == project.path)
        #expect(core.created.withLock { $0.isEmpty })
        let focusDeadline = Date().addingTimeInterval(2)
        while window.firstResponder === search, search.string == project.path, Date() < focusDeadline {
            await Nap.ms(15)
        }
        let message = try await focusedEditor()
        try key(20, "3", .command)
        #expect(app.workspaceEntry.provider == .opencode)
        try key(18, "1", inWindow: true)
        try key(13, "w", inWindow: true)
        message.insertText(" task", replacementRange: message.selectedRange())
        #expect(app.workspaceEntry.firstMessage == "1w task")
        #expect(app.workspaceEntry.text == "keep this draft")
        try key(3, "f", .command)
        #expect(app.workspaceEntry.searchingChains)
        await Nap.ms(50)
        let chainSearch = try await focusedEditor()
        chainSearch.insertText("Ship", replacementRange: chainSearch.selectedRange())
        await Nap.ms(50)
        try key(36, "\r", inWindow: true)
        #expect(app.workspaceEntry.chain == "live")
        #expect(!app.workspaceEntry.searchingChains)
        await Nap.ms(50)
        let restoredMessage = try await focusedEditor()
        try #require(restoredMessage.string == "1w task")
        let attachment = project.appendingPathComponent("first file.txt")
        try Data("fixture".utf8).write(to: attachment)
        app.workspaceEntry.attachments = AssistantChatView.adding([attachment, attachment], to: [])
        await Nap.ms(50)
        #expect(app.workspaceEntry.attachments == [attachment])
        if attachmentOnly {
            restoredMessage.insertText("", replacementRange: NSRange(location: 0, length: restoredMessage.string.utf16.count))
        } else {
            restoredMessage.insertText("\nsecond line", replacementRange: NSRange(location: restoredMessage.string.utf16.count, length: 0))
            #expect(app.workspaceEntry.firstMessage == "1w task\nsecond line")
            #expect(core.created.withLock { $0.isEmpty })
        }
        let expectedInput = NewSessionDraft.initialInput(prompt: app.workspaceEntry.firstMessage,
                                                        attachments: [attachment], orchestrator: true)
        try key(36, "\r", .command, inWindow: true)
        let spawnDeadline = Date().addingTimeInterval(2)
        while app.workspaceEntry.surface != nil, Date() < spawnDeadline { await Nap.ms(15) }
        #expect(core.created.withLock { $0.map(\.provider) } == [.opencode])
        #expect(core.initialInputs.withLock { $0 } == [expectedInput!])
        #expect(core.sessionChains.withLock { $0 } == ["spawned-1": "live"])
        #expect(app.workspaceEntry.surface == nil)
        #expect(app.workspaceEntry.firstMessage.isEmpty)
        #expect(app.workspaceEntry.attachments.isEmpty)
    }

    /// The rows drawn after typing, read off the window: the bug was in what SwiftUI drew, not in `matches`.
    private func drawnText(_ view: NSView) throws -> [String] {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let request = VNRecognizeTextRequest()
        try VNImageRequestHandler(cgImage: try #require(rep.cgImage)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    @Test func typedProjectSearchRedrawsRowsForTheQuery() async throws {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        let oracle = OracleModel(app: app)
        app.projectOrder = []
        app.sessions = [("a", "/w/juancode", 30), ("b", "/w/luma-desktop", 20), ("c", "/w/luma-core", 10)].map {
            SessionMeta(id: $0.0, provider: .codex, cwd: $0.1, title: $0.0, status: .exited, exitCode: nil,
                        createdAt: 0, updatedAt: $0.2, cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        }
        let window = FixtureWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: WorkspaceEntryHost().environment(app).environment(oracle))
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        app.workspaceEntry.open(.launcher)
        let deadline = Date().addingTimeInterval(2)
        while !(window.firstResponder is NSTextView), Date() < deadline { await Nap.ms(15) }
        let editor = try #require(window.firstResponder as? NSTextView)
        #expect(try drawnText(host).contains("juancode"))
        // One key at a time, as typed: each keystroke re-renders the list.
        for key in "luma-de" {
            editor.insertText(String(key), replacementRange: editor.selectedRange())
            await Nap.ms(30)
        }
        #expect(app.workspaceEntry.query == "luma-de")
        let drawn = try drawnText(host)
        #expect(drawn.contains("luma-desktop"))
        #expect(!drawn.contains("juancode"))
        #expect(!drawn.contains("luma-core"))
    }
}
