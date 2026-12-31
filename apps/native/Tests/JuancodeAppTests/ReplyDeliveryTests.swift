import AppKit
import Testing
import JuancodeCore
@testable import JuancodeApp

/// A reply from the Needs-you map either reaches the session or says why it cannot,
/// and never queues where the daemon would hold it unseen.
@MainActor struct ReplyDeliveryTests {
    // codex: a claude meta would make `reactivate` search the real ~/.claude/projects.
    private func meta(_ id: String) -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: "/p", title: id, status: .running,
                    exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: "cli-\(id)",
                    skipPermissions: false, worktreePath: nil, usage: nil)
    }

    @Test func idleLiveSessionTakesTheReply() async throws {
        _ = NSApplication.shared
        let core = FakeOracleCore([meta("s")], liveIds: ["s"])
        let app = AppModel(core: core)
        app.activities["s"] = .idle
        #expect(await app.replyBlocker("s") == nil)
        try await app.answerProseQuestion("s", "yes")
        #expect(core.queued.withLock { $0 } == ["s"])
    }

    /// juancode-q5kn.2: the note request is appended only when asked for, and only in a chain.
    @Test func aReplyAsksForANoteOnlyWhenTheOptionIsOn() async throws {
        _ = NSApplication.shared
        let chain = Chain(slug: "c", name: "Restore", members: [.init(kind: .session, ref: "s")])
        let core = FakeOracleCore([meta("s"), meta("loose")], liveIds: ["s", "loose"], chains: [chain],
                                  capabilities: ["chains"])
        let app = AppModel(core: core)
        for _ in 0..<100 where app.chains["c"] == nil { await Nap.ms(10) }
        let id = try #require(app.chains["c"]?.id)
        app.activities = ["s": .idle, "loose": .idle]
        try await app.answerProseQuestion("s", "why?")
        try await app.answerProseQuestion("s", "why?", saveNote: true)
        try await app.answerProseQuestion("loose", "why?", saveNote: true)
        let texts = core.queuedTexts.withLock { $0 }
        try #require(texts.count == 3)
        #expect(texts[0] == "why?")
        #expect(texts[1] == ChainNotes.replyText("why?", savingTo: id))
        #expect(texts[1].hasPrefix("why?\n\n["))
        #expect(texts[1].contains("chain \"\(id)\", fromSessionId your own session id"))
        #expect(texts[2] == "why?")
    }

    @Test func aKeyOnlyPromptRefusesTextWithoutQueueing() async {
        _ = NSApplication.shared
        let core = FakeOracleCore([meta("s")], liveIds: ["s"])
        let app = AppModel(core: core)
        app.activities["s"] = .waitingInput
        await #expect(throws: AppModel.ReplyBlocked.self) { try await app.answerProseQuestion("s", "yes") }
        #expect(core.queued.withLock { $0 }.isEmpty)
    }

    @Test func aSessionThatCannotBeResumedRefusesWithoutQueueing() async {
        _ = NSApplication.shared
        let core = FakeOracleCore([meta("s")]) // not live, and the fake's resume refuses
        let app = AppModel(core: core)
        let reason = await app.replyBlocker("s")
        #expect(reason?.contains("could not be resumed") == true)
        await #expect(throws: AppModel.ReplyBlocked.self) { try await app.answerProseQuestion("s", "yes") }
        #expect(core.queued.withLock { $0 }.isEmpty)
    }

    /// A chat about a note goes straight into an idle session (a queued one waits for the next
    /// idle, oracle-bf5) and queues behind a busy turn.
    @Test func aChatAboutANoteIsTypedWhenIdleAndQueuedWhenBusy() async throws {
        _ = NSApplication.shared
        let core = FakeOracleCore([meta("s")], liveIds: ["s"])
        let app = AppModel(core: core)
        app.activities["s"] = .idle
        try await app.sendAboutNote("s", text: "still true?")
        let live = try #require(core.live.withLock { $0["s"] })
        #expect(live.submitted.withLock { $0 } == ["still true?"])
        #expect(core.queued.withLock { $0 }.isEmpty)

        app.activities["s"] = .busy
        try await app.sendAboutNote("s", text: "and now?")
        #expect(live.submitted.withLock { $0 }.count == 1)
        #expect(core.queued.withLock { $0 } == ["s"])
    }

    @Test func aChatAboutANoteNeverVanishesIntoASessionThatCannotTakeIt() async {
        _ = NSApplication.shared
        let core = FakeOracleCore([meta("asks"), meta("ended")], liveIds: ["asks"])
        let app = AppModel(core: core)
        app.activities["asks"] = .waitingInput
        for id in ["asks", "ended"] {
            await #expect(throws: AppModel.ReplyBlocked.self) { try await app.sendAboutNote(id, text: "hi") }
        }
        #expect(core.queued.withLock { $0 }.isEmpty)
    }

    /// The writer is deleted: the question opens a new session in the same chain, with the note.
    @Test func aChatWithADeletedWriterStartsASessionInTheChain() async throws {
        _ = NSApplication.shared
        let chain = Chain(slug: "c", name: "Restore", members: [.init(kind: .session, ref: "s")])
        let core = FakeOracleCore([meta("s")], chains: [chain], capabilities: ["chains"])
        let app = AppModel(core: core)
        for _ in 0..<100 where app.chains["c"] == nil { await Nap.ms(10) }
        let note = ChainNote(at: 1, author: "gone", authorName: "Worker", kind: "handoff", text: "shipped it",
                             attachments: [.init(kind: "ticket", ref: "x-1")])
        #expect(app.noteTarget(note, chain: chain) == .newSession)
        let text = NoteStyle.message("Which commit?", about: note, writer: app.noteWriter(note), chain: chain)
        let id = try await app.askAboutNoteInNewSession(chain, text: text)
        let seed = try #require(core.initialInputs.withLock { $0.last ?? nil })
        for part in ["> shipped it", "ticket x-1", "Which commit?", "by Worker"] { #expect(seed.contains(part)) }
        #expect(core.sessionChains.withLock { $0[id] } == "c")
    }
}
