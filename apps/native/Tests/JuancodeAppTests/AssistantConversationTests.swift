import AppKit
import Foundation
import Testing
import JuancodeClient
import JuancodeCore
import JuancodeServices
@testable import JuancodeApp

/// juancode-krvn.11: the Assistant conversation on the real CLI session.
@MainActor @Suite(.serialized) struct AssistantConversationTests {
    private func make(live: Bool) -> (FakeOracleCore, AppModel, OracleModel) {
        _ = NSApplication.shared
        let chat = SessionMeta(id: "c1", provider: .codex, cwd: OraclePaths.controlDir, title: "c1",
                               status: live ? .running : .exited, exitCode: nil, createdAt: 1, updatedAt: 1,
                               cliSessionId: "cli-1", skipPermissions: true, worktreePath: nil, usage: nil,
                               dormant: !live)
        let core = FakeOracleCore([chat], liveIds: live ? ["c1"] : [], capabilities: ["queue"])
        core.say("c1", "user", "hello")
        core.say("c1", "assistant", "hi")
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        oracle.conversation.echoGraceMs = 100
        oracle.oracleSessionId = "c1"
        return (core, app, oracle)
    }

    private func until(_ done: () -> Bool) async -> Bool {
        for _ in 0..<500 { if done() { return true }; await Nap.ms(10) }
        return done()
    }

    @Test func aSleepingConversationIsWokenAndGetsTheMessageOnce() async {
        let (core, _, oracle) = make(live: false)
        let chat = oracle.conversation
        #expect(await until { chat.loaded })
        #expect(chat.state == .asleep)
        core.resumeWorks.withLock { $0 = true }

        #expect(await chat.send("do it"))
        #expect(core.resumedIds.withLock { $0 } == ["c1"])
        #expect(core.queueRows.withLock { $0.map(\.text) } == ["do it"])
        #expect(core.live.withLock { $0["c1"] }?.submitted.withLock { $0 } == [])
        #expect(chat.pending.map(\.text) == ["do it"])

        core.setQueue([])  // the daemon typed it
        core.say("c1", "user", "do it")
        #expect(await until { chat.pending.isEmpty })
        #expect(chat.messages.map(\.text) == ["hello", "hi", "do it"])
        #expect(core.queued.withLock { $0.count } == 1)
    }

    @Test func aFailedWakeKeepsTheTextSaysWhyAndRetriesWithoutASecondCopy() async {
        let (core, app, oracle) = make(live: false)
        let chat = oracle.conversation
        await chat.send("keep me")
        #expect(chat.pending.map(\.text) == ["keep me"])
        #expect(app.resumeFailures["c1"] != nil)
        #expect(chat.state == .failed(app.resumeFailures["c1"] ?? ""))
        #expect(oracle.oracleSessionId == "c1")

        core.resumeWorks.withLock { $0 = true }
        #expect(await until { if case .queued = chat.pending.first?.delivery { true } else { false } })
        #expect(await chat.retry(chat.pending[0].id))
        #expect(chat.state == .idle)
        #expect(core.queueRows.withLock { $0.map(\.text) } == ["keep me"])
    }

    @Test func aMessageSentWhileItWorksIsQueuedAndAnIdleOneIsTyped() async throws {
        let (core, _, oracle) = make(live: true)
        let chat = oracle.conversation
        let live = try #require(core.live.withLock { $0["c1"] })
        #expect(await until { chat.loaded })

        await chat.send("first", files: [URL(fileURLWithPath: "/tmp/a b.png")])
        #expect(live.submitted.withLock { $0 } == ["'/tmp/a b.png' first"])
        // Not in the transcript yet: a second one must not reach the same input box.
        await chat.send("second")
        #expect(live.submitted.withLock { $0.count } == 1)
        #expect(core.queueRows.withLock { $0.map(\.text) } == ["second"])

        live.activityNow.withLock { $0 = .busy }
        core.say("c1", "user", "[Image #1] first\n[Image: source: /tmp/a b.png]")
        core.say("c1", "toolCall", #"{"command":"ls"}"#, tool: "Bash")
        #expect(await until { chat.pending.map(\.text) == ["second"] && chat.messages.last?.tool == "Bash" })
        guard case let .working(action) = chat.state else { Issue.record("\(chat.state)"); return }
        #expect(action?.tool == "Bash")

        chat.stop()
        #expect(live.written.withLock { $0 } == [[0x1b]])
        live.activityNow.withLock { $0 = .idle }
        chat.stop()
        #expect(live.written.withLock { $0.count } == 1)
    }

    @Test func aRefusedOrUnrecordedMessageKeepsItsText() async throws {
        let (core, _, oracle) = make(live: true)
        let chat = oracle.conversation
        let live = try #require(core.live.withLock { $0["c1"] })
        live.submitOutcome.withLock { $0 = .aborted(reason: "it exited") }
        #expect(await chat.send("one") == false)
        #expect(chat.pending.map(\.delivery) == [.failed("it exited")])

        live.submitOutcome.withLock { $0 = .delivered }
        #expect(await chat.retry(chat.pending[0].id))
        #expect(await until { if case .failed = chat.pending.first?.delivery { true } else { false } })
        #expect(chat.pending.map(\.text) == ["one"])
        // Its late arrival clears it.
        core.say("c1", "user", "one")
        #expect(await until { chat.pending.isEmpty })

        live.activityNow.withLock { $0 = .busy }
        core.queueRefuses.withLock { $0 = true }
        #expect(await chat.send("two") == false)
        #expect(chat.pending.map(\.text) == ["two"])
    }

    @Test func anUnchangedTranscriptIsNotReadAgainAndNewTextReadsOnlyTheGap() async throws {
        let (core, _, oracle) = make(live: true)
        let chat = oracle.conversation
        try #require(core.live.withLock { $0["c1"] }).activityNow.withLock { $0 = .busy }
        #expect(await until { chat.loaded })
        #expect(core.reads.withLock { $0 } == [AssistantConversation.window])

        let same = core.transcript.withLock { $0.map { MapCurrentAction.Record(role: $0.role, seq: $0.seq) } }
        for _ in 0..<5 { core.push("c1", same) }
        await Nap.ms(100)
        #expect(core.reads.withLock { $0.count } == 1)

        core.say("c1", "assistant", "partial")  // mid-turn
        #expect(await until { chat.messages.last?.text == "partial" })
        #expect(core.reads.withLock { $0 } == [AssistantConversation.window, 1 + AssistantConversation.overlap])
        #expect(chat.messages.map(\.text) == ["hello", "hi", "partial"])
    }

    /// The daemon keeps the session, its queue and its transcript; a new app picks all three up.
    @Test func aRelaunchedAppFindsTheTurnAndTheQueuedMessage() async throws {
        let (core, _, first) = make(live: true)
        try #require(core.live.withLock { $0["c1"] }).activityNow.withLock { $0 = .busy }
        await first.conversation.send("after this turn")
        #expect(UserDefaults.standard.string(forKey: OracleModel.activeChatKey) == "c1")

        let second = OracleModel(app: AppModel(core: core))
        second.oracleSessionId = "c1"
        let chat = second.conversation
        #expect(await until { chat.loaded && chat.pending.map(\.text) == ["after this turn"] })
        #expect(chat.state == .working(nil))
        core.say("c1", "assistant", "done")
        #expect(await until { chat.messages.last?.text == "done" })
        #expect(core.queued.withLock { $0.count } == 1)
    }

    @Test func withNoConversationTheFirstMessageStartsOne() async {
        _ = NSApplication.shared
        let core = FakeOracleCore([], capabilities: ["queue"])
        let oracle = OracleModel(app: AppModel(core: core))
        #expect(await oracle.conversation.send("begin"))
        #expect(core.initialInputs.withLock { $0 } == ["begin"])
        #expect(oracle.conversation.sessionId == "spawned-1")
        #expect(core.queued.withLock { $0.isEmpty })
    }

    @Test func aShortMessageIsNotTakenForPartOfAnother() {
        let item = AssistantConversation.Outgoing(sessionId: "c1", text: "ok")
        #expect(AssistantConversation.echoes(" ok\n", item))
        #expect(!AssistantConversation.echoes("look at this", item))
    }
}
