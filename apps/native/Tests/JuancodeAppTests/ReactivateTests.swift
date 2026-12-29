import AppKit
import Foundation
import os
import Testing
import JuancodeClient
import JuancodeCore
import JuancodeDesktop
import JuancodePersistence
import JuancodeServer
import JuancodeServices
import JuancodeWire
@testable import JuancodeApp

@MainActor @Suite struct ReactivateTests {
    private func dormantMeta(_ id: String, cliId: String = "cli-1") -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: "/project", title: id,
                    status: .exited, exitCode: 0, createdAt: 1, updatedAt: 2,
                    cliSessionId: cliId, skipPermissions: false, worktreePath: nil,
                    usage: nil, dormant: true)
    }

    @Test func openPersistedPaneClearsActivatingAtShortSettleWithoutMainThreadReads() async {
        _ = NSApplication.shared
        let prior = Array("prior scrollback bytes\r\n".utf8)
        let core = ReactivateFakeCore([dormantMeta("s1")], scrollback: ["s1": prior])
        let app = AppModel(core: core)
        core.resetCounters()

        let started = ContinuousClock.now
        await app.openPersistedPane("s1")
        let elapsed = started.duration(to: .now)

        #expect(!app.isActivating("s1"))
        #expect(elapsed < .seconds(3))
        #expect(core.resumedIds.withLock { $0 } == ["s1"])
        #expect(core.restartedFreshIds.withLock { $0 }.isEmpty)
        #expect(core.storedScrollbackOnMain.withLock { $0 } == 0)
        #expect(core.recentSessionsOnMain.withLock { $0 } == 0)
        #expect(app.sessions.first { $0.id == "s1" }?.status == .running)
    }

    @Test func openMapSessionClearsActivatingAtShortSettleWithoutMainThreadReads() async {
        _ = NSApplication.shared
        let prior = Array("map prior scrollback\r\n".utf8)
        let core = ReactivateFakeCore([dormantMeta("s2")], scrollback: ["s2": prior])
        let app = AppModel(core: core)
        core.resetCounters()

        let started = ContinuousClock.now
        #expect(app.openMapSession("s2"))
        #expect(app.isActivating("s2"))
        let deadline = Date().addingTimeInterval(3)
        while app.isActivating("s2"), Date() < deadline { await Nap.ms(20) }
        let elapsed = started.duration(to: .now)

        #expect(!app.isActivating("s2"))
        #expect(elapsed < .seconds(3))
        #expect(core.resumedIds.withLock { $0 } == ["s2"])
        #expect(core.storedScrollbackOnMain.withLock { $0 } == 0)
        #expect(core.recentSessionsOnMain.withLock { $0 } == 0)
    }

    @Test func fastExitFallsBackToFreshStartAndRollsBackPriorScrollback() async {
        _ = NSApplication.shared
        let prior = Array("keep this prior output\r\n".utf8)
        let core = ReactivateFakeCore([dormantMeta("s3", cliId: "stale-cli")],
                                      scrollback: ["s3": prior])
        core.exitAfterResumeMs = 100
        let app = AppModel(core: core)
        core.resetCounters()

        await app.openPersistedPane("s3")

        #expect(!app.isActivating("s3"))
        #expect(core.resumedIds.withLock { $0 } == ["s3"])
        #expect(core.restartedFreshIds.withLock { $0 } == ["s3"])
        let updates = core.updatedSessions.withLock { $0 }
        let rollback = updates.first { $0.meta.id == "s3" }
        #expect(rollback?.meta.cliSessionId == nil)
        #expect(rollback?.meta.status == .exited)
        #expect(rollback?.scrollback == prior)
    }

    @Test func detachedGraceWatcherInvalidatesSessionThatDiesAfterSettle() async {
        _ = NSApplication.shared
        let prior = Array("prior before late exit\r\n".utf8)
        let core = ReactivateFakeCore([dormantMeta("s4", cliId: "late-fail-cli")],
                                      scrollback: ["s4": prior])
        let app = AppModel(core: core)
        core.resetCounters()

        await app.openPersistedPane("s4")
        #expect(!app.isActivating("s4"))
        #expect(core.restartedFreshIds.withLock { $0 }.isEmpty)

        // Simulate exit during the detached full-grace window (between 1.2s and 5s)
        // after RemoteLiveSession.apply(exitCode:) has overwritten mirror scrollback.
        core.failLiveSession("s4", overwritingScrollback: Array("No conversation found\r\n".utf8))
        let deadline = Date().addingTimeInterval(1.5)
        while core.updatedSessions.withLock({ $0.isEmpty }), Date() < deadline {
            await Nap.ms(25)
        }

        let rollback = core.updatedSessions.withLock { $0.first { $0.meta.id == "s4" } }
        #expect(rollback?.meta.cliSessionId == nil)
        #expect(rollback?.meta.status == .exited)
        #expect(rollback?.scrollback == prior)
    }

    @Test func openMapSessionFallsBackToFreshStartWhenStoredDormantSessionCannotResume() async {
        _ = NSApplication.shared
        let unresumable = SessionMeta(id: "s5", provider: .codex, cwd: "/luma-desktop",
                                      title: "Complete OAuth desktop artifact", status: .exited,
                                      exitCode: 0, createdAt: 1, updatedAt: 2, cliSessionId: nil,
                                      skipPermissions: false, worktreePath: "/worktrees/slot-13",
                                      usage: nil, dormant: true)
        let core = ReactivateFakeCore([unresumable], capabilities: ["restartFresh"])
        let app = AppModel(core: core)
        core.resetCounters()

        #expect(app.openMapSession("s5"))
        let deadline = Date().addingTimeInterval(3)
        while app.isActivating("s5"), Date() < deadline { await Nap.ms(20) }

        #expect(!app.isActivating("s5"))
        #expect(core.resumedIds.withLock { $0 }.isEmpty)
        #expect(core.restartedFreshIds.withLock { $0 } == ["s5"])
        #expect(app.isLive("s5"))
    }

    /// juancode-givn.8: the terminal view and the Agents at work panel can both be mounted with
    /// the same Resume and Continue buttons, and the panel's open announces a restore too.
    @Test func resumeAndContinueFireOnceAndThePanelOpenAnnouncesTheRestore() async {
        _ = NSApplication.shared
        // s6 was mid-turn when the app died, so the launch sweep revives it; s7 and s8 sleep.
        let core = ReactivateFakeCore([dormantMeta("s6"), dormantMeta("s7", cliId: "cli-7"),
                                       dormantMeta("s8", cliId: "cli-8")])
        core.midTurn = ["s6"]
        let app = AppModel(core: core)
        for _ in 0..<300 where !app.offersContinue("s6") { await Nap.ms(20) }

        app.continueRestoredSession("s6")
        app.continueRestoredSession("s6")
        #expect(core.submitted.withLock { $0 } == [SessionContinueOffer.prompt])
        #expect(!app.offersContinue("s6"))

        #expect(app.openMapSession("s7"))
        #expect(app.restoredBannerPhase("s7") == nil)    // announced once the revive starts
        for _ in 0..<300 where app.restoredBannerPhase("s7") == nil { await Nap.ms(5) }
        #expect(app.restoredBannerPhase("s7") == .resuming)

        async let first: Void = app.openPersistedPane("s8")
        async let second: Void = app.openPersistedPane("s8")
        _ = await (first, second)
        #expect(core.resumedIds.withLock { $0 }.filter { $0 == "s8" }.count == 1)
        #expect(core.restartedFreshIds.withLock { $0 }.isEmpty)
    }

    /// juancode-krvn.5: every way of opening a sleeping Assistant chat used to put an
    /// empty new one in its place when the resume failed.
    @Test func failedAssistantResumeKeepsTheChatAndStartsNothing() async {
        _ = NSApplication.shared
        let chat = SessionMeta(id: "o1", provider: .claude, cwd: OraclePaths.controlDir, title: "o1",
                               status: .exited, exitCode: 0, createdAt: 1, updatedAt: 2,
                               cliSessionId: "kept-cli", skipPermissions: true, worktreePath: nil,
                               usage: nil, dormant: true)
        let core = ReactivateFakeCore([chat], capabilities: ["restartFresh", "queue"])
        core.exitAfterResumeMs = 100
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        oracle.oracleSessionId = "o1"

        oracle.openAssistantChat("o1")        // revive
        await app.openPersistedPane("o1")     // and the pane that mounts for it
        #expect(app.openMapSession("o1"))     // and the map's terminal panel
        for _ in 0..<300 where oracle.startingAgents > 0 || app.isActivating("o1") { await Nap.ms(20) }

        #expect(oracle.oracleSessionId == "o1")
        #expect(core.restartedFreshIds.withLock { $0 }.isEmpty)
        #expect(core.createCount.withLock { $0 } == 0)
        #expect(app.resumeFailures["o1"] != nil)
        #expect(core.session("o1")?.cliSessionId == "kept-cli")
        #expect(app.errorMessage == nil)

        oracle.receiveAsk("do not lose me")
        for _ in 0..<300 where core.queuedTexts.withLock({ $0.isEmpty }) { await Nap.ms(20) }
        #expect(core.queuedTexts.withLock { $0 } == ["do not lose me"])
        #expect(core.createCount.withLock { $0 } == 0)
    }
}

private final class ReactivateFakeSession: LiveSession, @unchecked Sendable {
    let meta: SessionMeta
    var id: String { meta.id }
    private let runningState = OSAllocatedUnfairLock<Bool>(initialState: true)
    var isRunning: Bool { runningState.withLock { $0 } }
    let activity: SessionActivity = .idle
    let childPid: pid_t? = nil

    let submitted: OSAllocatedUnfairLock<[String]>

    init(meta: SessionMeta, submitted: OSAllocatedUnfairLock<[String]> = .init(initialState: [])) {
        self.meta = meta
        self.submitted = submitted
    }

    func stop() { runningState.withLock { $0 = false } }

    func write(_ bytes: [UInt8]) {}
    func write(_ text: String) {}
    func submit(_ text: String, onResult: (@Sendable (PasteOutcome) -> Void)?) { submitted.withLock { $0.append(text) } }
    func insert(_ text: String, onResult: (@Sendable (PasteOutcome) -> Void)?) {}
    func autoSubmit(_ text: String, onResult: (@Sendable (AutoSubmitOutcome) -> Void)?) {}
    func kickQueue() {}
    func resizeLocal(cols: Int, rows: Int) -> Bool { true }
    func appliedGrid() -> (cols: Int, rows: Int)? { (80, 24) }
    func releaseGrid(owner: String) {}
    func gridOwner() -> String? { nil }
    func onGridChange(_ listener: @escaping GridChangeListener) -> Cancel { {} }
    func getScrollback() -> [UInt8] { [] }
    func subscribeOutput(replay: Bool, _ listener: @escaping OutputListener) -> Cancel { {} }
    func subscribeFromModelSeed(_ onBytes: @escaping OutputListener) -> Cancel { {} }
    func repaintFromModel(matching grid: (cols: Int, rows: Int)?, _ onBytes: @escaping OutputListener) {}
    func kill() { stop() }
    func markDormant() {}
    func markDormant(reason: SessionSleepReason, audit: [String: String]) {}
    func setTitle(_ title: String) {}
    func setArchived(_ archived: Bool) {}
    func onExit(_ listener: @escaping ExitListener) -> Cancel { {} }
    func onActivity(_ listener: @escaping ActivityListener) -> Cancel { {} }
    func onMetaChange(_ listener: @escaping MetaChangeListener) -> Cancel { {} }
}

private final class ReactivateFakeCore: CoreClient, @unchecked Sendable {
    let info: CoreServerInfo
    let globalPause = GlobalPauseBook(storage: .memory())
    let metas: OSAllocatedUnfairLock<[SessionMeta]>
    let scrollbacks: OSAllocatedUnfairLock<[String: [UInt8]]>
    let live = OSAllocatedUnfairLock<[String: ReactivateFakeSession]>(initialState: [:])
    let resumedIds = OSAllocatedUnfairLock<[String]>(initialState: [])
    let restartedFreshIds = OSAllocatedUnfairLock<[String]>(initialState: [])
    let updatedSessions = OSAllocatedUnfairLock<[(meta: SessionMeta, scrollback: [UInt8])]>(initialState: [])
    let storedScrollbackOnMain = OSAllocatedUnfairLock<Int>(initialState: 0)
    let recentSessionsOnMain = OSAllocatedUnfairLock<Int>(initialState: 0)
    var exitAfterResumeMs: Int?
    let createCount = OSAllocatedUnfairLock<Int>(initialState: 0)
    let queuedTexts = OSAllocatedUnfairLock<[String]>(initialState: [])

    init(_ initial: [SessionMeta], scrollback: [String: [UInt8]] = [:], capabilities: [String] = []) {
        self.info = CoreServerInfo(protocolVersion: WireProtocol.version, capabilities: capabilities)
        self.metas = OSAllocatedUnfairLock(initialState: initial)
        self.scrollbacks = OSAllocatedUnfairLock(initialState: scrollback)
    }

    func resetCounters() {
        storedScrollbackOnMain.withLock { $0 = 0 }
        recentSessionsOnMain.withLock { $0 = 0 }
    }

    func failLiveSession(_ id: String, overwritingScrollback bytes: [UInt8]) {
        scrollbacks.withLock { $0[id] = bytes }
        let s = live.withLock { $0.removeValue(forKey: id) }
        s?.stop()
    }

    private struct Refused: Error {}

    func create(provider: ProviderId, cwd: String, cols: Int, rows: Int, opts: SpawnOptions,
                worktree: SessionWorktree?, dispatchId: String?, initialInput: String?,
                fromSessionId: String?, role: String?,
                onSeedFailure: (@Sendable (String, String) -> Void)?) throws -> any LiveSession {
        createCount.withLock { $0 += 1 }
        throw Refused()
    }
    func createEditorSession(parent: SessionMeta, file: String?, line: Int?, cols: Int,
                             rows: Int) throws -> any LiveSession { throw Refused() }

    func resume(_ meta: SessionMeta, cols: Int, rows: Int,
                priorScrollback: [UInt8]) throws -> any LiveSession {
        resumedIds.withLock { $0.append(meta.id) }
        var running = meta
        running.status = .running
        running.dormant = false
        let s = ReactivateFakeSession(meta: running, submitted: submitted)
        live.withLock { $0[meta.id] = s }
        if let delayMs = exitAfterResumeMs {
            Task.detached { [weak self] in
                await Nap.ms(delayMs)
                self?.failLiveSession(meta.id, overwritingScrollback: Array("No conversation found\r\n".utf8))
            }
        }
        return s
    }

    func restartFresh(_ meta: SessionMeta, cols: Int, rows: Int) throws -> any LiveSession {
        restartedFreshIds.withLock { $0.append(meta.id) }
        var running = meta
        running.status = .running
        running.dormant = false
        let s = ReactivateFakeSession(meta: running)
        live.withLock { $0[meta.id] = s }
        return s
    }

    func setSkipPermissions(_ sessionId: String, skipPermissions: Bool, cols: Int,
                            rows: Int) async throws -> any LiveSession { throw Refused() }
    func kill(_ sessionId: String) {
        let s = live.withLock { $0.removeValue(forKey: sessionId) }
        s?.stop()
    }
    func liveSession(_ id: String) -> (any LiveSession)? {
        let s = live.withLock { $0[id] }
        return s?.isRunning == true ? s : nil
    }
    func liveSessions() -> [any LiveSession] {
        live.withLock { Array($0.values) }.filter(\.isRunning)
    }
    func onSessionCreated(_ listener: @escaping (any LiveSession) -> Void) -> () -> Void { {} }
    func sessions() -> [SessionMeta] { metas.withLock { $0 } }
    func recentSessions(perProject: Int, olderProjects: Set<String>, alsoIds: Set<String>) -> SessionLoad {
        if Thread.isMainThread { recentSessionsOnMain.withLock { $0 += 1 } }
        return SessionLoad(sessions: sessions(), olderCounts: [:])
    }
    func session(_ id: String) -> SessionMeta? { metas.withLock { $0.first { $0.id == id } } }
    func insertSession(_ meta: SessionMeta) { metas.withLock { $0.append(meta) } }
    func updateSession(_ meta: SessionMeta, scrollback: [UInt8]) {
        updatedSessions.withLock { $0.append((meta, scrollback)) }
        scrollbacks.withLock { $0[meta.id] = scrollback }
        metas.withLock { list in
            if let i = list.firstIndex(where: { $0.id == meta.id }) { list[i] = meta }
        }
    }
    func deleteSession(_ id: String) {}
    func storedScrollback(_ id: String) -> [UInt8]? {
        if Thread.isMainThread { storedScrollbackOnMain.withLock { $0 += 1 } }
        return scrollbacks.withLock { $0[id] }
    }
    func setTitle(_ id: String, title: String) {}
    func setArchived(_ id: String, archived: Bool) {}
    func setCliSessionId(_ id: String, cliSessionId: String) {}
    func usedCliSessionIds() -> Set<String> { [] }
    func searchSessions(_ query: String, limit: Int) -> [SearchHit] { [] }
    func worktrees(cwd: String) async throws -> [Worktree] { [] }
    func enforceSessionCap(projectKey: (String) -> String, keepIds: Set<String>) {}
    func performMaintenance() throws -> GRDBStore.MaintenanceReport { throw Refused() }
    func queueMessage(_ sessionId: String, text: String) -> QueuedMessage {
        queuedTexts.withLock { $0.append(text) }
        return QueuedMessage(text: text)
    }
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
    var midTurn: Set<String> = []
    let submitted = OSAllocatedUnfairLock<[String]>(initialState: [])
    var crashOrphanIds: Set<String> { midTurn }
    var midTurnOrphanIds: Set<String> { midTurn }
    func markDesktopActive() {}
    func logSessionEvent(_ event: String, sessionId: String, project: String,
                         fields: [String: String]) {}
    func flushSessionLog() -> String { "" }
    func setReaperIdleWindow(minutes: Int) async {}
    func setReaperProtectedIds(_ ids: Set<String>) async {}
    func shutdown() {}
    func shutdownGracefully(timeout: TimeInterval) {}
}
