import AppKit
import Foundation
import os
import Testing
import JuancodeClient
import JuancodeCore
import JuancodePersistence
import JuancodeServer
import JuancodeWire
@testable import JuancodeApp

/// juancode-l4im.17: only the owner archives. A launch with more persisted sessions in
/// one project than the old launch overflow limit (10) must archive none of them.
@MainActor @Suite struct LaunchArchivesNothingTests {
    @Test func launchWithManySessionsInOneProjectArchivesNone() async throws {
        let repo = "/w/launch-archive"
        let core = StoreCore((0..<25).map { i in
            SessionMeta(id: "s\(i)", provider: .claude, cwd: repo, title: "s\(i)",
                        status: .exited, exitCode: 0, createdAt: i, updatedAt: i,
                        cliSessionId: nil, skipPermissions: false, worktreePath: nil,
                        usage: nil)
        })
        _ = NSApplication.shared // AppModel reads NSApp.isActive
        let model = AppModel(core: core)
        // The scan is async; once it maps the repo, anything chained to it has run.
        for _ in 0..<500 where model.worktreeRepoRoots[repo] == nil { await Nap.ms(10) }
        #expect(model.worktreeRepoRoots[repo] != nil)
        #expect(core.archivedIds.withLock { $0 }.isEmpty)
        #expect(core.sessions().allSatisfy { !$0.archived })
    }

    /// juancode-l4im.30: the app opens on Agents at work, whatever terminal
    /// surface an older version saved.
    @Test func launchOpensOnAgentsAtWork() {
        _ = NSApplication.shared
        let key = "juancode.terminal.useGhostty"
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        let model = AppModel(core: StoreCore([]))
        #expect(model.showingAgentMap)
    }
}

/// A `CoreClient` over a fixed list of persisted sessions that records archive calls.
private final class StoreCore: CoreClient, @unchecked Sendable {
    let info = CoreServerInfo(protocolVersion: WireProtocol.version, capabilities: [])
    let globalPause = GlobalPauseBook(storage: .memory())
    let metas: [SessionMeta]
    let archivedIds = OSAllocatedUnfairLock<[String]>(initialState: [])

    init(_ metas: [SessionMeta]) { self.metas = metas }

    private struct Refused: Error {}

    func create(provider: ProviderId, cwd: String, cols: Int, rows: Int, opts: SpawnOptions,
                worktree: SessionWorktree?, dispatchId: String?, initialInput: String?,
                fromSessionId: String?, role: String?,
                onSeedFailure: (@Sendable (String, String) -> Void)?) throws -> any LiveSession { throw Refused() }
    func createEditorSession(parent: SessionMeta, file: String?, line: Int?, cols: Int,
                             rows: Int) throws -> any LiveSession { throw Refused() }
    func resume(_ meta: SessionMeta, cols: Int, rows: Int,
                priorScrollback: [UInt8]) throws -> any LiveSession { throw Refused() }
    func restartFresh(_ meta: SessionMeta, cols: Int, rows: Int) throws -> any LiveSession { throw Refused() }
    func setSkipPermissions(_ sessionId: String, skipPermissions: Bool, cols: Int,
                            rows: Int) async throws -> any LiveSession { throw Refused() }
    func kill(_ sessionId: String) {}
    func liveSession(_ id: String) -> (any LiveSession)? { nil }
    func liveSessions() -> [any LiveSession] { [] }
    func onSessionCreated(_ listener: @escaping (any LiveSession) -> Void) -> () -> Void { {} }
    func sessions() -> [SessionMeta] {
        let archived = Set(archivedIds.withLock { $0 })
        return metas.map { var m = $0; m.archived = archived.contains(m.id); return m }
    }
    func recentSessions(perProject: Int, olderProjects: Set<String>, alsoIds: Set<String>) -> SessionLoad {
        SessionLoad(sessions: sessions(), olderCounts: [:])
    }
    func session(_ id: String) -> SessionMeta? { sessions().first { $0.id == id } }
    func insertSession(_ meta: SessionMeta) {}
    func updateSession(_ meta: SessionMeta, scrollback: [UInt8]) {}
    func deleteSession(_ id: String) {}
    func storedScrollback(_ id: String) -> [UInt8]? { nil }
    func setTitle(_ id: String, title: String) {}
    func setArchived(_ id: String, archived: Bool) { archivedIds.withLock { $0.append(id) } }
    func setCliSessionId(_ id: String, cliSessionId: String) {}
    func usedCliSessionIds() -> Set<String> { [] }
    func searchSessions(_ query: String, limit: Int) -> [SearchHit] { [] }
    // The worktree scan that used to trigger the launch trim; one repo, no linked trees.
    func worktrees(cwd: String) async throws -> [Worktree] {
        [Worktree(path: cwd, branch: nil, head: nil, main: true, lockedReason: nil)]
    }
    func enforceSessionCap(projectKey: (String) -> String, keepIds: Set<String>) {}
    func performMaintenance() throws -> GRDBStore.MaintenanceReport { throw Refused() }
    func queueMessage(_ sessionId: String, text: String) -> QueuedMessage { QueuedMessage(text: text) }
    func queuedMessages(_ sessionId: String) -> [QueuedMessage] { [] }
    func dequeueMessage(_ sessionId: String, messageId: String) -> Bool { false }
    func subscribeQueue(_ sessionId: String,
                        _ listener: @escaping MessageQueue.Listener) -> @Sendable () -> Void { {} }
    func openEditorPty(cwd: String, file: String, line: Int?, cols: Int, rows: Int) throws -> EphemeralPty { throw Refused() }
    func openTerminalPty(cwd: String, cols: Int, rows: Int) throws -> EphemeralPty { throw Refused() }
    func trackedPrs() async -> [TrackedPr] { [] }
    func trackPr(_ pr: PullRequest, cwd: String, cols: Int, rows: Int,
                 adoptSessionId: String?) async -> TrackedPr? { nil }
    func untrackPr(_ trackedId: String) async {}
    func resolveTrackNotification(trackedId: String, notificationId: String) async {}
    func subscribeTrackedPrs(
        _ onEvent: @escaping @Sendable (TrackedPrEvent) -> Void) async -> @Sendable () -> Void { {} }
    var crashOrphanIds: Set<String> { [] }
    var midTurnOrphanIds: Set<String> { [] }
    func markDesktopActive() {}
    func logSessionEvent(_ event: String, sessionId: String, project: String,
                         fields: [String: String]) {}
    func flushSessionLog() -> String { "" }
    func setReaperIdleWindow(minutes: Int) async {}
    func setReaperProtectedIds(_ ids: Set<String>) async {}
    func shutdown() {}
    func shutdownGracefully(timeout: TimeInterval) {}
}
