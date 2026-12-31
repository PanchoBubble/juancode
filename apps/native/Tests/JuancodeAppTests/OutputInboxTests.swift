import AppKit
import SwiftUI
import Testing
import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

@MainActor @Suite(.serialized) struct OutputInboxTests {
    private func item(_ id: String, project: String = "/project", version: Int = 1, result: Bool = true, read: Bool = false) throws -> AttentionItem {
        let meta = SessionMeta(id: "session", provider: .codex, cwd: project, title: "Restore persisted terminal output",
            status: .exited, exitCode: 0, createdAt: 1, updatedAt: 2, cliSessionId: nil,
            skipPermissions: false, worktreePath: nil, usage: nil)
        var body: [String: Any] = ["id": id, "sessionId": "session", "kind": result ? "completion" : "waiting",
            "createdAt": version, "updatedAt": version, "acknowledged": read, "resolved": result]
        if result {
            body["result"] = ["session": try JSONSerialization.jsonObject(with: JSONEncoder().encode(meta)),
                "role": "orchestrator", "ticket": "p-1", "messages": [], "output": "Final output retained after session removal."] as [String: Any]
        }
        return try JSONDecoder().decode(AttentionItem.self, from: JSONSerialization.data(withJSONObject: body))
    }
    private func defaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "output-inbox-test-" + UUID().uuidString))
    }

    @Test func allPagesSnapshotExcludesNewResultsDecisionsAndOtherProjects() throws {
        let outputs = try (1...10).map { try item("r\($0)", version: $0) }
        let question = try item("question", result: false)
        let other = try item("other", project: "/other")
        let scoped = OutputInbox.scoped(AttentionItem.savedResults(outputs + [question, other]), project: "/project")
        #expect(scoped.count == 10)
        #expect(OutputInbox.page(scoped, index: 1).map(\.id) == ["r7", "r6", "r5"])
        #expect(OutputInbox.page(scoped, index: 99).map(\.id) == ["r1"])
        let worktree = try item("worktree", project: "/project-worktrees/slot-01")
        #expect(OutputInbox.scoped(AttentionItem.savedResults([worktree]), project: "/project").count == 1)
        let transaction = OutputReadTransaction(items: scoped)
        #expect(transaction.versions.count == 10)
        #expect(!transaction.contains(question))
        #expect(!transaction.contains(other))
        #expect(!transaction.contains(try item("new", version: 11)))
        #expect(!transaction.contains(try item("r1", version: 12)))
        #expect(try JSONDecoder().decode(OutputReadTransaction.self, from: JSONEncoder().encode(transaction)) == transaction)
    }

    @Test func undoSurvivesReloadAndNeverAcknowledgesAnything() async throws {
        let preferences = try defaults()
        let store = OutputInboxStore(defaults: preferences)
        store.stage([try item("r1"), try item("q", result: false)])
        let restored = OutputInboxStore(defaults: preferences)
        #expect(restored.transaction?.versions.map(\.id) == ["r1"])
        restored.undo()
        var acknowledged: [String] = []
        await restored.commit(items: { [] }, acknowledge: { acknowledged.append($0) })
        #expect(acknowledged.isEmpty)
        #expect(OutputInboxStore(defaults: preferences).transaction == nil)
    }

    @Test func expiredReadAcknowledgesOnlyCapturedVersionsAndReportsFailures() async throws {
        let store = OutputInboxStore(defaults: try defaults())
        let a = try item("a")
        let b = try item("b")
        store.stage([a, b], now: Date(timeIntervalSinceNow: -10))
        var acknowledged: [String] = []
        let current = [a, try item("b", version: 2), try item("c"), try item("q", result: false)]
        await store.commit(items: { current }, acknowledge: { acknowledged.append($0) })
        #expect(acknowledged == ["a"])
        #expect(store.transaction == nil)
        store.stage([b], now: Date(timeIntervalSinceNow: -10))
        struct Failure: Error {}
        await store.commit(items: { [b] }, acknowledge: { _ in throw Failure() })
        #expect(store.error != nil)
        #expect(store.transaction == nil)
    }

    @Test func consecutiveReadsShareUndoAndKeepExactVersions() async throws {
        let preferences = try defaults()
        let store = OutputInboxStore(defaults: preferences)
        let items = try [item("first"), item("second")]
        var acknowledged: [String] = []
        store.stage([items[0]])
        store.scheduleCommit(items: { items }, acknowledge: { acknowledged.append($0) })
        store.stage([items[1]], now: Date(timeIntervalSinceNow: -10))
        #expect(OutputInboxStore(defaults: preferences).transaction?.versions.map(\.id) == ["first", "second"])
        await store.commit(items: { items }, acknowledge: { acknowledged.append($0) })
        #expect(acknowledged == ["first", "second"])
    }

    @Test func leavingPanelDoesNotAbandonScheduledRead() async throws {
        let store = OutputInboxStore(defaults: try defaults())
        let output = try item("reserved")
        store.stage([output], now: Date(timeIntervalSinceNow: -10))
        var acknowledged: [String] = []
        let viewTask = Task {
            store.scheduleCommit(items: { [output] }, acknowledge: { acknowledged.append($0) })
        }
        await viewTask.value
        viewTask.cancel()
        await Nap.ms(20)
        #expect(acknowledged == ["reserved"])
        #expect(store.transaction == nil)
    }

    @Test func multipleMountedRailsCommitOneSnapshotOnce() async throws {
        let store = OutputInboxStore(defaults: try defaults())
        let output = try item("one")
        store.stage([output], now: Date(timeIntervalSinceNow: -10))
        var acknowledged: [String] = []
        let first = Task { await store.commit(items: { [output] }, acknowledge: { id in
            acknowledged.append(id)
            await Nap.ms(20)
        }) }
        let second = Task { await store.commit(items: { [output] }, acknowledge: { acknowledged.append($0) }) }
        await first.value
        await second.value
        #expect(acknowledged == ["one"])
    }

    @Test func replyReservationSurvivesReloadAndNeverReplaysAmbiguousOrRecordedAnswers() throws {
        let preferences = try defaults()
        let first = WorkspaceReplyStore(defaults: preferences)
        #expect(first.reserve("question", answer: "Keep the partial line"))
        let reloaded = WorkspaceReplyStore(defaults: preferences)
        #expect(reloaded.receipts["question"]?.state == "submitting")
        #expect(!reloaded.reserve("question", answer: "Duplicate"))
        reloaded.finish("question", recorded: false)
        let uncertain = WorkspaceReplyStore(defaults: preferences)
        #expect(uncertain.receipts["question"]?.state == "uncertain")
        #expect(!uncertain.reserve("question", answer: "Retry"))
        #expect(uncertain.reserve("different-question", answer: "Discard"))
        uncertain.finish("different-question", recorded: false, refused: true, error: "owner changed")
        let refused = WorkspaceReplyStore(defaults: preferences)
        #expect(refused.receipts["different-question"]?.answer == "Discard")
        #expect(refused.reserve("different-question", answer: "Discard"))
        uncertain.finish("different-question", recorded: true)
        #expect(!WorkspaceReplyStore(defaults: preferences).reserve("different-question", answer: "Duplicate"))
    }

    @Test func inboxRoutesOnlyCurrentQuestionsAndHoldsDuplicateReplies() async throws {
        _ = NSApplication.shared
        let meta = SessionMeta(id: "inbox-prose", provider: .codex, cwd: "/tmp", title: "Recovery",
            status: .running, exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil,
            skipPermissions: false, worktreePath: nil, usage: nil)
        let core = FakeOracleCore([meta], liveIds: [meta.id])
        let model = AppModel(core: core)
        model.sessions = [meta]
        let replies = WorkspaceReplyStore(defaults: try defaults())
        let old = QuestionItem(sessionId: meta.id, .init(questions: ["First?"], reply: "", at: 1))
        let latest = AppModel.ProseQuestion(questions: ["Next?"], reply: "Next?", at: 2)
        model.detectedProseQuestions[meta.id] = latest
        let current = QuestionItem(sessionId: meta.id, latest)
        #expect(old.replyID != current.replyID)
        #expect(await !replies.submit(old, answer: "Wrong draft", saveNote: false, model: model))
        #expect(replies.receipts.isEmpty)
        #expect(await replies.submit(current, answer: "Right draft", saveNote: false, model: model))
        model.detectedProseQuestions[meta.id] = latest
        #expect(await !replies.submit(current, answer: "Duplicate", saveNote: false, model: model))
        #expect(core.queued.withLock { $0 } == [meta.id])
        #expect(core.queueRows.withLock { $0.map(\.text) } == ["Right draft"])

        let terminal = MapSession.offMap(meta, activity: .waitingInput)
        let needs = WorkspaceNeedsYou(pending: [], requests: [terminal],
                                      prose: [meta.id: latest], replies: replies)
        #expect(needs.questions.isEmpty && needs.sessions.map(\.id) == [meta.id])
    }

    @Test func liveSubmittingHandoffBlocksAStaleCardWithoutAReceipt() async throws {
        _ = NSApplication.shared
        let meta = SessionMeta(id: "held-test", provider: .codex, cwd: "/tmp", title: "Recovery",
            status: .running, exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil,
            skipPermissions: false, worktreePath: nil, usage: nil)
        let chain = Chain(slug: "held", members: [.init(kind: .session, ref: meta.id, role: "orchestrator")])
        var question = ChainHandoff(id: "held-question", chainSlug: chain.slug, source: .session(meta.id),
            target: .human, summary: "Recover?")
        let stale = QuestionItem(question)
        question.delivery = .submitting
        let core = FakeOracleCore([meta], liveIds: [meta.id], chains: [chain], handoffs: [question])
        let model = AppModel(core: core)
        model.sessions = [meta]
        let replies = WorkspaceReplyStore(defaults: try defaults())
        for _ in 0..<50 where model.assistantQuestions.isEmpty { await Nap.ms(20) }
        #expect(WorkspaceNeedsYou(model, project: nil, replies: replies).questions.first?.submitting == true)
        #expect(await !replies.submit(stale, answer: "Retry", saveNote: false, model: model))
        #expect(replies.receipts.isEmpty)
    }

    @Test func reviewLinksKeepTheirDistinctDestinations() {
        let pr = "https://github.com/example/project/pull/42"
        let links = [pr, pr + "#discussion_r123", pr + "#discussion_r456"]
        let prompt = WorkspaceReplyModal.prompt("See (\(links[0])), \(links[1]) and \(links[2]).")
        #expect(prompt.runs.compactMap { $0.link?.absoluteString } == links)
    }

    @Test(arguments: [false, true])
    func commandReturnReservesAnswerAndOnlyRecordedRepliesDisappear(typed: Bool) async throws {
        _ = NSApplication.shared
        let meta = SessionMeta(id: "reply-test", provider: .codex, cwd: "/tmp", title: "Recovery",
            status: .running, exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil,
            skipPermissions: false, worktreePath: nil, usage: nil)
        let chain = Chain(slug: "reply", members: [.init(kind: .session, ref: meta.id, role: "orchestrator")])
        let question = ChainHandoff(id: "reply-key", chainSlug: chain.slug, source: .session(meta.id),
            target: .human, summary: typed ? "Recover?" : "❓ Recover?\n1. Keep lines (recommended)\n2. Discard lines")
        let core = FakeOracleCore([meta], liveIds: [meta.id], chains: [chain], handoffs: [question])
        let app = AppModel(core: core)
        app.sessions = [meta]
        let replies = WorkspaceReplyStore(defaults: try defaults())
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 680, height: 640),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: WorkspaceReplyModal(question: question,
            openSession: { _ in }, replyStore: replies).environment(app))
        window.orderBack(nil)
        defer { window.close() }
        if typed {
            for _ in 0..<100 where !(window.firstResponder is NSTextView) { await Nap.ms(20) }
            let editor = try #require(window.firstResponder as? NSTextView)
            editor.insertText("Recover only complete lines", replacementRange: editor.selectedRange())
            let result = try item("new-output")
            core.attentionListener.withLock { $0 }?([result])
            for _ in 0..<100 where app.savedResults.isEmpty { await Nap.ms(20) }
            #expect(app.savedResults.first?.id == result.id)
        }
        let shortcut = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        for _ in 0..<100 {
            await Nap.ms(20)
            if window.performKeyEquivalent(with: shortcut) { break }
        }
        // FakeOracleCore rejects closeHandoff, leaving the answer available for inspection.
        for _ in 0..<100 where replies.receipts[question.id]?.state != "uncertain" { await Nap.ms(20) }
        #expect(replies.receipts[question.id]?.answer == (typed ? "Recover only complete lines" : "Keep lines"))
        #expect(replies.receipts[question.id]?.state == "uncertain")
        #expect(WorkspaceNeedsYou(app, project: nil, replies: replies).count == 1)
        replies.finish(question.id, recorded: true)
        #expect(WorkspaceNeedsYou(app, project: nil, replies: replies).count == 0)
    }

    @Test func captureIsolatedRail() async throws {
        guard let path = ProcessInfo.processInfo.environment["JUANCODE_OUTPUT_SNAPSHOTS"] else { return }
        _ = NSApplication.shared
        let sessions = ["Sean’s brief", "Saatchi feedback email"].map { title in
            SessionMeta(id: title, provider: .codex, cwd: "/tmp", title: title, status: .running,
                exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil,
                skipPermissions: false, worktreePath: nil, usage: nil)
        }
        let chain = Chain(slug: "capture", members: sessions.map { .init(kind: .session, ref: $0.id, role: "worker") })
        let asks = ["Should I include the revised timeline in Sean’s brief?", "Send the feedback email now or keep it as a draft?"]
        let now = Int(Date().timeIntervalSince1970 * 1000)
        let handoffs = zip(sessions, asks).map { session, ask in
            ChainHandoff(id: session.id, chainSlug: chain.slug, source: .session(session.id), target: .human,
                         summary: ask, createdAt: now - 180_000)
        }
        let core = FakeOracleCore(sessions, liveIds: Set(sessions.map(\.id)), chains: [chain], handoffs: handoffs)
        let app = AppModel(core: core)
        app.sessions = sessions
        app.agentMapProject = nil
        let outputs = try (1...8).map { try item("capture\($0)", version: now - $0 * 3_600_000) }
        core.attentionListener.withLock { $0 }?(outputs)
        await Nap.ms(50)
        let oracle = OracleModel(app: app)
        await oracle.assistant.selectFixture(true)
        await oracle.assistant.perform(.task(itemId: "fixture-review"))
        await oracle.assistant.perform(.start(itemId: "fixture-dispatch"))
        let storage = try defaults()
        storage.set(false, forKey: "sidebar.myTasks.collapsed")
        let host = NSHostingView(rootView: WorkspaceOutputRail(openSession: { _ in }, readStore: OutputInboxStore(defaults: try defaults()),
            replyStore: WorkspaceReplyStore(defaults: try defaults())).environment(app)
            .environment(oracle).defaultAppStorage(storage))
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 360, height: 1246), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(100)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path).appendingPathComponent("output-rail.png"))
        #expect(core.acknowledgedAttention.withLock { $0 }.isEmpty)
        let question = ChainHandoff(id: "visual-question", chainSlug: "restore", source: .session("session"),
            target: .human, summary: """
            ❓ Keep incomplete lines when the session closes?
            1. Keep the last line and mark it as incomplete. (recommended)
            2. Discard the incomplete line.
            Blocked: Complete scrollback recovery
            """)
        func captureReply(_ store: WorkspaceReplyStore, name: String) async throws {
            let modal = NSHostingView(rootView: WorkspaceReplyModal(question: question, openSession: { _ in }, replyStore: store).environment(app))
            let modalWindow = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 680, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            modalWindow.isReleasedWhenClosed = false
            modalWindow.contentView = modal
            modalWindow.orderBack(nil)
            defer { modalWindow.close() }
            await Nap.ms(80)
            modal.layoutSubtreeIfNeeded()
            let bitmap = try #require(modal.bitmapImageRepForCachingDisplay(in: modal.bounds))
            modal.cacheDisplay(in: modal.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
        }
        try await captureReply(WorkspaceReplyStore(defaults: try defaults()), name: "reply-options")
        let recorded = WorkspaceReplyStore(defaults: try defaults())
        #expect(recorded.reserve(question.id, answer: "Keep the last line and mark it as incomplete."))
        recorded.finish(question.id, recorded: true)
        try await captureReply(recorded, name: "reply-recorded")
        let uncertain = WorkspaceReplyStore(defaults: try defaults())
        #expect(uncertain.reserve(question.id, answer: "Keep the last line and mark it as incomplete."))
        uncertain.finish(question.id, recorded: false, error: "The connection closed before a receipt arrived.")
        try await captureReply(uncertain, name: "reply-unconfirmed")

    }
}
