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
}
