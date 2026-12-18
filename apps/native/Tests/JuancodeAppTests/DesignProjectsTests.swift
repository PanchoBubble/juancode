import AppKit
import Foundation
import Testing
import JuancodeCore
@testable import JuancodeApp

/// `designProjects` and `knownRepoFolders` (the input of `resolveRepoIdentities`) must still follow
/// the session list now that an in-place meta patch skips the fold (juancode-znj8.8).
@MainActor @Suite(.serialized) struct DesignProjectsTests {
    private func row(_ id: String, _ cwd: String, worktree: String? = nil) -> SessionMeta {
        SessionMeta(id: id, provider: .claude, cwd: cwd, title: id, status: .running, exitCode: nil,
                    createdAt: 1, updatedAt: 1, cliSessionId: nil, skipPermissions: false,
                    worktreePath: worktree, usage: nil)
    }

    @Test func designProjectsFollowAddRemoveAndRelocate() {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        app.sessions = [row("a", "/proj/alpha")]
        #expect(app.designProjects == ["/proj/alpha"])

        app.sessions.append(row("b", "/proj/beta"))
        #expect(app.designProjects == ["/proj/alpha", "/proj/beta"])

        // A title/usage patch keeps the folders and must not disturb them.
        var retitled = row("b", "/proj/beta")
        retitled.title = "renamed"
        app.applyMetaPatch(retitled)
        #expect(app.sessions.first { $0.id == "b" }?.title == "renamed")
        #expect(app.designProjects == ["/proj/alpha", "/proj/beta"])

        // A patch that moves the session's cwd refreshes the folders.
        app.applyMetaPatch(row("b", "/proj/gamma"))
        #expect(app.designProjects == ["/proj/alpha", "/proj/gamma"])

        app.sessions.removeAll { $0.id == "a" }
        #expect(app.designProjects == ["/proj/gamma"])
    }

    @Test func knownRepoFoldersPicksUpNewCwdsAndWorktrees() {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        app.sessions = [row("a", "/proj/alpha")]
        #expect(app.knownRepoFolders.contains("/proj/alpha"))
        #expect(!app.knownRepoFolders.contains("/proj/beta"))
        app.sessions.append(row("b", "/proj/beta"))
        #expect(app.knownRepoFolders.contains("/proj/beta"))
    }

    @Test func patchDropsAcknowledgementOnlyForItsOwnRecoveredSession() {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        var failed = row("a", "/proj/alpha")
        failed.status = .exited
        failed.exitCode = 1
        app.sessions = [failed, row("b", "/proj/beta")]
        app.acknowledgedFailures = ["a", "gone"]
        // Unrelated patch: acknowledgements stand.
        app.applyMetaPatch(row("b", "/proj/beta"))
        #expect(app.acknowledgedFailures == ["a", "gone"])
        // The failed session recovers: its acknowledgement lapses, the unloaded one stays.
        app.applyMetaPatch(row("a", "/proj/alpha"))
        #expect(app.acknowledgedFailures == ["gone"])
    }
}
