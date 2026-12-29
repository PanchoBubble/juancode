import AppKit
import Foundation
import Testing
@testable import JuancodeApp
import JuancodeCore
import JuancodeWire

/// Closing a session is the owner saying its row is done (juancode-givn.24).
@MainActor @Suite struct OwnerCloseTests {
    private func meta(_ id: String, parent: String? = nil) -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: "/tmp/givn24", title: id, status: .running,
                    exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: "cli-\(id)",
                    skipPermissions: false, worktreePath: nil, usage: nil, parentSessionId: parent)
    }

    @Test func onlyAnOwnerCloseMovesTheRow() throws {
        _ = NSApplication.shared
        let suite = "owner-close-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // `lead` dispatched `child`; the others are rows of their own.
        let rows = [meta("lead"), meta("child", parent: "lead"), meta("ended"), meta("slept"), meta("phone")]
        let core = FakeOracleCore(rows, liveIds: Set(rows.map(\.id)))
        let app = AppModel(core: core, dismissalsDefaults: defaults)
        app.sessions = rows
        app.mapStore.rebuild()
        func past() -> [String] { app.laneMoves.filter(\.past).map(\.card).sorted() }
        // As the daemon reports it: in its own rows, so the app's refreshes agree.
        func report(_ id: String, _ change: (inout SessionMeta) -> Void) {
            var metas = core.sessions()
            guard let i = metas.firstIndex(where: { $0.id == id }) else { return }
            change(&metas[i])
            let next = metas
            core.metas.withLock { $0 = next }
            if let j = app.sessions.firstIndex(where: { $0.id == id }) { app.sessions[j] = next[i] }
        }
        func exit(_ id: String) { report(id) { $0.status = .exited } }

        exit("ended")
        app.sleepSession("slept")
        #expect(past().isEmpty)

        app.killSession("child")
        exit("child")
        #expect(past().isEmpty) // the lead is still running
        app.killSession("lead")
        #expect(past() == ["session:lead"])

        // Closing one that already ended by itself counts too, and its archived row still shows.
        app.closeKeepingHistory("ended")
        #expect(past() == ["session:ended", "session:lead"])
        #expect(LaneMove.showing([archived("ended")], keptBy: app.laneMoves).map(\.archived) == [false])

        // The phone's Close goes straight to the daemon: archived first, then stopped.
        report("phone") { $0.archived = true }
        exit("phone")
        #expect(past() == ["session:ended", "session:lead", "session:phone"])

        // Kept across a restart; a resume brings the row back.
        let again = AppModel(core: FakeOracleCore(rows), dismissalsDefaults: defaults)
        #expect(again.laneMoves == app.laneMoves)
        report("child") { $0.status = .running }
        #expect(past() == ["session:ended", "session:phone"])

        // Archiving on purpose afterwards hides it again.
        app.setArchived("ended", true)
        #expect(LaneMove.showing([archived("ended")], keptBy: app.laneMoves).map(\.archived) == [true])
    }

    private func archived(_ id: String) -> SessionMeta {
        var row = meta(id)
        row.archived = true
        return row
    }
}
