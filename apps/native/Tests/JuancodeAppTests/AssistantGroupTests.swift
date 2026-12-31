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

@Suite struct AssistantGroupTests {
    private func meta(_ id: String, parent: String? = nil, kind: SessionKind = .agent) -> SessionMeta {
        SessionMeta(id: id, provider: .claude, cwd: "/p", title: id, status: .running,
                    exitCode: nil, createdAt: 0, updatedAt: 0, cliSessionId: nil,
                    skipPermissions: false, worktreePath: nil, usage: nil,
                    kind: kind, parentSessionId: parent)
    }

    /// Nested dispatches count toward the chat at the top; editors, strays and cycles don't.
    @Test func lineageWalksParentsToTheChat() {
        let sessions = [
            meta("chat"), meta("other"),
            meta("a", parent: "chat"), meta("b", parent: "a"), meta("c", parent: "b"),
            meta("ed", parent: "a", kind: .editor),
            meta("stray", parent: "nobody"),
            meta("x", parent: "y"), meta("y", parent: "x"),
        ]
        let lineage = AssistantLineage(sessions: sessions, chats: ["chat", "other"])
        #expect(lineage.origin == ["a": "chat", "b": "chat", "c": "chat"])
        #expect(Set(lineage.descendants(of: "chat")) == ["a", "b", "c"])
        #expect(lineage.descendants(of: "other").isEmpty)
    }

    @Test func shortAgeBuckets() {
        let now = 10 * 86_400_000
        #expect(shortAge(now - 30_000, now: now) == "now")
        #expect(shortAge(now - 5 * 60_000, now: now) == "5m")
        #expect(shortAge(now - 2 * 3_600_000, now: now) == "2 h")
        #expect(shortAge(now - 30 * 3_600_000, now: now) == "yest.")
        #expect(shortAge(now - 3 * 86_400_000, now: now) == "3 d")
    }

    /// Live chats expose every re-homed dock/rail action; idle chats omit Restart and Kill;
    /// pinned chats flip Pin → Unpin.
    @Test func chatMenuEntriesMatchLiveAndPinnedState() {
        let liveUnpinned = AssistantChatMenuEntry.entries(live: true, pinned: false)
        let actions = liveUnpinned.compactMap { entry -> AssistantChatAction? in
            if case let .item(_, action, _) = entry { return action }
            return nil
        }
        #expect(actions == [.rename, .togglePin, .restart, .kill, .activity, .close, .delete])
        #expect(liveUnpinned.contains(.item(title: "Pin", action: .togglePin)))
        #expect(liveUnpinned.contains(.item(title: "Kill Agent", action: .kill, destructive: true)))
        #expect(liveUnpinned.contains(.item(title: "Delete…", action: .delete, destructive: true)))

        let livePinned = AssistantChatMenuEntry.entries(live: true, pinned: true)
        #expect(livePinned.contains(.item(title: "Unpin", action: .togglePin)))

        let idleUnpinned = AssistantChatMenuEntry.entries(live: false, pinned: false)
        let idleActions = idleUnpinned.compactMap { entry -> AssistantChatAction? in
            if case let .item(_, action, _) = entry { return action }
            return nil
        }
        #expect(idleActions == [.rename, .togglePin, .activity, .close, .delete])
    }

    /// Frame E: compacting swaps the % slot for the fold glyph while `.running`, leaves the
    /// slot empty after `.done` until a later turn clears it, and ignores stale sidecar state
    /// once a chat is no longer live.
    @Test func contextSlotFollowsCompactionLifecycle() {
        #expect(AssistantRowContextSlot.resolve(live: true, compaction: .running, usagePercent: 84) == .compacting)
        #expect(AssistantRowContextSlot.resolve(live: true, compaction: .done, usagePercent: 84) == .empty)
        #expect(AssistantRowContextSlot.resolve(live: true, compaction: .queued, usagePercent: 82) == .percent(82))
        #expect(AssistantRowContextSlot.resolve(live: true, compaction: .failed, usagePercent: 91) == .percent(91))
        #expect(AssistantRowContextSlot.resolve(live: true, compaction: nil, usagePercent: 45) == .percent(45))
        #expect(AssistantRowContextSlot.resolve(live: true, compaction: nil, usagePercent: nil) == .empty)
        // A chat that exited mid-compact keeps its last real % rather than spinning forever.
        #expect(AssistantRowContextSlot.resolve(live: false, compaction: .running, usagePercent: 84) == .percent(84))
        #expect(AssistantRowContextSlot.resolve(live: false, compaction: .done, usagePercent: 84) == .percent(84))
    }

    /// Tooltip reflects compacting status while `.running` and hides the stale pre-compact %
    /// once `.done`, matching the empty slot.
    @MainActor @Test func rowHelpReflectsCompactionState() {
        let usage = SessionUsage(
            inputTokens: 168_000, outputTokens: 1_000, cacheReadTokens: 0, cacheWriteTokens: 0,
            totalTokens: 169_000, costUsd: nil,
            contextTokens: 168_000, contextWindow: 200_000, model: "claude-opus-5-5")
        let chat = SessionMeta(
            id: "o1", provider: .claude, cwd: "/p", title: "Chat", status: .running,
            exitCode: nil, createdAt: 0, updatedAt: Int(Date().timeIntervalSince1970 * 1000),
            cliSessionId: nil, skipPermissions: true, worktreePath: nil, usage: usage)

        let running = AssistantConversationList.rowHelp(chat, live: true, activity: .idle, failed: false,
                                             unread: false, chain: nil, asks: 0, compaction: .running)
        #expect(running.hasPrefix("Compacting context · "))

        let done = AssistantConversationList.rowHelp(chat, live: true, activity: .idle, failed: false,
                                          unread: false, chain: nil, asks: 0, compaction: .done)
        #expect(done.contains("Context compacted"))
        #expect(!done.contains("Context 84%"))

        let deadRunning = AssistantConversationList.rowHelp(chat, live: false, activity: nil, failed: false,
                                                 unread: false, chain: nil, asks: 0, compaction: .running)
        #expect(!deadRunning.hasPrefix("Compacting context"))
        #expect(deadRunning.contains("Context 84%"))
    }

    @MainActor @Test func assistantCanSelectEverySavedChatWithoutReplacingSessions() {
        _ = NSApplication.shared
        let saved = [ProviderId.claude, .codex, .opencode].enumerated().map { index, provider in
            oracleMeta("chat-\(index)", provider: provider, cwd: OraclePaths.controlDir, createdAt: index)
        }
        var closed = oracleMeta("closed", cwd: OraclePaths.controlDir, createdAt: 4)
        closed.archived = true
        let core = FakeOracleCore(saved + [closed, meta("unrelated")])
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        let key = OracleModel.activeChatKey
        let previous = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }

        #expect(Set(oracle.orderedChats.map(\.id)) == Set(saved.map(\.id)))
        #expect(oracle.closedChats.map(\.id) == [closed.id])
        for chat in oracle.orderedChats + oracle.closedChats {
            oracle.showConversation(chat.id)
            #expect(oracle.conversation.sessionId == chat.id)
        }
        #expect(core.created.withLock { $0.isEmpty })
        #expect(core.killedIds.withLock { $0.isEmpty })
        #expect(core.deletedIds.withLock { $0.isEmpty })
    }

    @MainActor @Test func deleteOracleRepointsActiveChatAndTearsDownSession() {
        _ = NSApplication.shared
        let controlDir = OraclePaths.controlDir
        let newest = oracleMeta("o2", cwd: controlDir, createdAt: 200)
        let older = oracleMeta("o1", cwd: controlDir, createdAt: 100)
        let core = FakeOracleCore([newest, older])
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        let savedOrder = oracle.chatOrder
        defer { oracle.chatOrder = savedOrder }

        oracle.chatOrder = ["o2", "o1"]
        oracle.oracleSessionId = "o2"

        oracle.deleteOracle("o2")

        #expect(oracle.oracleSessionId == "o1")
        #expect(!oracle.chatOrder.contains("o2"))
        #expect(core.killedIds.withLock { $0 } == ["o2"])
        #expect(core.deletedIds.withLock { $0 } == ["o2"])

        // Deleting a non-active chat leaves oracleSessionId alone; deleting the last clears it.
        oracle.deleteOracle("o1")
        #expect(oracle.oracleSessionId == nil)
        #expect(core.deletedIds.withLock { $0 } == ["o2", "o1"])
    }

    @MainActor @Test func restartAgentKillsTargetWithoutDeletingAndSpawnsFreshOnSameProvider() async {
        _ = NSApplication.shared
        let controlDir = OraclePaths.controlDir
        let claudeChat = oracleMeta("o-claude", provider: .claude, cwd: controlDir, createdAt: 100)
        let codexChat = oracleMeta("o-codex", provider: .codex, cwd: controlDir, createdAt: 200)
        let core = FakeOracleCore([claudeChat, codexChat], liveIds: ["o-claude", "o-codex"])
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        oracle.ready = true
        oracle.oracleSessionId = "o-claude"

        oracle.restartAgent("o-codex")
        for _ in 0..<200 where oracle.startingAgents > 0 { await Nap.ms(10) }

        // Target pty was killed, persisted row was kept (not deleted), and a fresh codex chat opened.
        #expect(core.liveKillIds.withLock { $0 } == ["o-codex"])
        #expect(core.deletedIds.withLock { $0 }.isEmpty)
        let created = core.created.withLock { $0 }
        #expect(created.count == 1)
        #expect(created.first?.provider == ProviderId.codex)
        #expect(created.first?.cwd == controlDir)
        #expect(oracle.oracleSessionId == created.first?.id)
    }

    /// juancode-krvn.24: docked when juancode is frontmost, the floating window otherwise.
    @MainActor @Test func assistantShortcutDocksInJuancodeAndFloatsOverOtherApps() {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([], liveIds: []))
        let oracle = OracleModel(app: app)
        func shown() -> Bool { NSApp.windows.contains { $0 is AssistantWindow && $0.isVisible } }

        app.showingGitHub = true
        openFromGlobalShortcut(model: app, oracle: oracle, appActive: true)
        #expect(app.showingAgentMap && app.agentMapCommand == .showAssistant && !shown())
        app.agentMapActivePanel = .assistant // what the mounted map reports
        openFromGlobalShortcut(model: app, oracle: oracle, appActive: true)
        #expect(app.agentMapCommand == .assistant && !shown())

        openFromGlobalShortcut(model: app, oracle: oracle, appActive: false)
        #expect(shown())
        openFromGlobalShortcut(model: app, oracle: oracle, appActive: false)
        #expect(!shown())
    }

    @MainActor @Test func assistantShortcutTogglesTheWindowAndSelectsNoSession() throws {
        _ = NSApplication.shared
        let chat = oracleMeta("o-toggle", cwd: OraclePaths.controlDir, createdAt: 100)
        let worker = meta("worker-toggle")
        let core = FakeOracleCore([chat, worker], liveIds: [chat.id, worker.id])
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        app.agentMapLastSession = worker.id
        func shown() -> [NSWindow] { NSApp.windows.filter { $0 is AssistantWindow && $0.isVisible } }

        performShortcut(.oracle, model: app, oracle: oracle)
        #expect(shown().count == 1)
        performShortcut(.oracle, model: app, oracle: oracle)
        #expect(shown().isEmpty)
        #expect(app.agentMapLastSession == worker.id)

        // The same chord pressed inside the window hides it.
        let window = AssistantWindow(model: app, oracle: oracle)
        defer { window.close() }
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderBack(nil)
        let binding = Shortcuts().binding(for: .oracle)
        let press = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: binding.control ? .control : .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
            isARepeat: false, keyCode: 49))
        window.sendEvent(press)
        #expect(!window.isVisible)
    }

    @MainActor @Test func restartAgentWithNoIdTargetsActiveChat() async {
        _ = NSApplication.shared
        let controlDir = OraclePaths.controlDir
        let active = oracleMeta("o-active", provider: .opencode, cwd: controlDir, createdAt: 100)
        let core = FakeOracleCore([active], liveIds: ["o-active"])
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        oracle.ready = true
        oracle.oracleSessionId = "o-active"

        oracle.restartAgent()
        for _ in 0..<200 where oracle.startingAgents > 0 { await Nap.ms(10) }

        #expect(core.liveKillIds.withLock { $0 } == ["o-active"])
        let created = core.created.withLock { $0 }
        #expect(created.count == 1)
        #expect(created.first?.provider == ProviderId.opencode)
        #expect(oracle.oracleSessionId == created.first?.id)
    }

    private func oracleMeta(_ id: String, provider: ProviderId = .claude, cwd: String, createdAt: Int) -> SessionMeta {
        SessionMeta(id: id, provider: provider, cwd: cwd, title: id, status: .running,
                    exitCode: nil, createdAt: createdAt, updatedAt: createdAt, cliSessionId: nil,
                    skipPermissions: true, worktreePath: nil, usage: nil)
    }
}

final class FakeLiveSession: LiveSession, @unchecked Sendable {
    let meta: SessionMeta
    var id: String { meta.id }
    let isRunning = true
    let activityNow = OSAllocatedUnfairLock<SessionActivity>(initialState: .idle)
    var activity: SessionActivity { activityNow.withLock { $0 } }
    let childPid: pid_t? = nil
    private let onKill: @Sendable (String) -> Void

    init(meta: SessionMeta, onKill: @escaping @Sendable (String) -> Void) {
        self.meta = meta
        self.onKill = onKill
    }

    let written = OSAllocatedUnfairLock<[[UInt8]]>(initialState: [])
    func write(_ bytes: [UInt8]) { written.withLock { $0.append(bytes) } }
    func write(_ text: String) {}
    let submitOutcome = OSAllocatedUnfairLock<PasteOutcome>(initialState: .delivered)
    let submitted = OSAllocatedUnfairLock<[String]>(initialState: [])
    func submit(_ text: String, onResult: (@Sendable (PasteOutcome) -> Void)?) {
        submitted.withLock { $0.append(text) }
        onResult?(submitOutcome.withLock { $0 })
    }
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
    func kill() { onKill(id) }
    func markDormant() {}
    func markDormant(reason: SessionSleepReason, audit: [String: String]) {}
    func setTitle(_ title: String) {}
    func setArchived(_ archived: Bool) {}
    func onExit(_ listener: @escaping ExitListener) -> Cancel { {} }
    func onActivity(_ listener: @escaping ActivityListener) -> Cancel { {} }
    func onMetaChange(_ listener: @escaping MetaChangeListener) -> Cancel { {} }
}

final class FakeOracleCore: CoreClient, @unchecked Sendable {
    let info: CoreServerInfo
    let globalPause = GlobalPauseBook(storage: .memory())
    let metas: OSAllocatedUnfairLock<[SessionMeta]>
    let live: OSAllocatedUnfairLock<[String: FakeLiveSession]>
    let killedIds = OSAllocatedUnfairLock<[String]>(initialState: [])
    let liveKillIds = OSAllocatedUnfairLock<[String]>(initialState: [])
    let deletedIds = OSAllocatedUnfairLock<[String]>(initialState: [])
    let created = OSAllocatedUnfairLock<[SessionMeta]>(initialState: [])
    let initialInputs = OSAllocatedUnfairLock<[String?]>(initialState: [])
    let attentionListener = OSAllocatedUnfairLock<(@Sendable ([AttentionItem]?) -> Void)?>(initialState: nil)
    let acknowledgedAttention = OSAllocatedUnfairLock<[String]>(initialState: [])
    func subscribeAttention(_ listener: @escaping @Sendable ([AttentionItem]?) -> Void) -> @Sendable () -> Void {
        attentionListener.withLock { $0 = listener }
        return { [attentionListener] in attentionListener.withLock { $0 = nil } }
    }
    func acknowledgeAttention(_ id: String) async throws {
        acknowledgedAttention.withLock { $0.append(id) }
    }


    let chainBook: ChainBook
    let sessionChains = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
    func setChainMember(_ kind: ChainMemberKind, ref: String, slug: String?,
                        title: String?, url: String?, ticket: String?) async throws {
        guard info.has("chains"), kind == .session, let slug, chainBook[slug] != nil else { throw Refused() }
        sessionChains.withLock { $0[ref] = slug }
    }

    let handoffBook: ChainHandoffBook
    func subscribeChains(_ listener: @escaping @Sendable (ChainBook) -> Void) -> @Sendable () -> Void {
        listener(chainBook)
        return {}
    }
    func subscribeHandoffs(_ listener: @escaping @Sendable (ChainHandoffBook) -> Void) -> @Sendable () -> Void {
        listener(handoffBook)
        return {}
    }

    init(_ initial: [SessionMeta], liveIds: Set<String> = [], chains: [Chain] = [], handoffs: [ChainHandoff] = [],
         capabilities: [String] = ["reopenResult"]) {
        self.info = CoreServerInfo(protocolVersion: WireProtocol.version, capabilities: capabilities)
        self.chainBook = ChainBook(chains)
        self.handoffBook = ChainHandoffBook(handoffs)
        self.metas = OSAllocatedUnfairLock(initialState: initial)
        self.live = OSAllocatedUnfairLock(initialState: [:])
        let killLog = self.liveKillIds
        let liveMap = self.live
        var map: [String: FakeLiveSession] = [:]
        for m in initial where liveIds.contains(m.id) {
            map[m.id] = FakeLiveSession(meta: m) { id in
                killLog.withLock { $0.append(id) }
                _ = liveMap.withLock { $0.removeValue(forKey: id) }
            }
        }
        let initialMap = map
        self.live.withLock { $0 = initialMap }
    }

    private struct Refused: Error {}

    func create(provider: ProviderId, cwd: String, cols: Int, rows: Int, opts: SpawnOptions,
                worktree: SessionWorktree?, dispatchId: String?, initialInput: String?,
                fromSessionId: String?, role: String?,
                onSeedFailure: (@Sendable (String, String) -> Void)?) throws -> any LiveSession {
        initialInputs.withLock { $0.append(initialInput) }
        let next = created.withLock { $0.count } + 1
        let meta = SessionMeta(id: "spawned-\(next)", provider: provider, cwd: cwd, title: "spawned-\(next)",
                               status: .running, exitCode: nil, createdAt: 1000 + next, updatedAt: 1000 + next,
                               cliSessionId: nil, skipPermissions: opts.skipPermissions, worktreePath: nil, usage: nil,
                               pinnedModel: opts.model)
        let killLog = self.liveKillIds
        let liveMap = self.live
        let s = FakeLiveSession(meta: meta) { id in
            killLog.withLock { $0.append(id) }
            _ = liveMap.withLock { $0.removeValue(forKey: id) }
        }
        metas.withLock { $0.append(meta) }
        created.withLock { $0.append(meta) }
        live.withLock { $0[meta.id] = s }
        return s
    }

    func createEditorSession(parent: SessionMeta, file: String?, line: Int?, cols: Int,
                             rows: Int) throws -> any LiveSession { throw Refused() }
    func resume(_ meta: SessionMeta, cols: Int, rows: Int,
                priorScrollback: [UInt8]) throws -> any LiveSession {
        resumedIds.withLock { $0.append(meta.id) }
        guard resumeWorks.withLock({ $0 }) else { throw Refused() }
        var running = meta
        running.status = .running
        let s = FakeLiveSession(meta: running) { _ in }
        live.withLock { $0[meta.id] = s }
        return s
    }
    let resumeWorks = OSAllocatedUnfairLock<Bool>(initialState: false)

    /// The daemon's transcript and the limits it was read with.
    let transcript = OSAllocatedUnfairLock<[ChatTranscript.Message]>(initialState: [])
    let reads = OSAllocatedUnfairLock<[Int]>(initialState: [])
    func chatMessages(sessionId: String, limit: Int) async throws -> [ChatTranscript.Message] {
        reads.withLock { $0.append(limit) }
        return transcript.withLock { Array($0.suffix(limit)) }
    }
    private let recordListener = OSAllocatedUnfairLock<(@Sendable (String, [MapCurrentAction.Record]) -> Void)?>(initialState: nil)
    func subscribeToolRecords(
        _ onRecords: @escaping @Sendable (String, [MapCurrentAction.Record]) -> Void) -> @Sendable () -> Void {
        recordListener.withLock { $0 = onRecords }
        return {}
    }
    /// Append to the transcript and push its tail, as the daemon's pump does.
    func say(_ id: String, _ role: String, _ text: String, tool: String? = nil) {
        let tail = transcript.withLock { t -> [MapCurrentAction.Record] in
            t.append(.init(seq: (t.last?.seq).map { $0 + 1 } ?? 0, role: role, tool: tool, text: text))
            return t.suffix(12).map { .init(role: $0.role, tool: $0.tool, seq: $0.seq) }
        }
        push(id, tail)
    }
    func push(_ id: String, _ rows: [MapCurrentAction.Record]) { recordListener.withLock { $0 }?(id, rows) }

    /// The daemon's queue: rows stay until a test delivers them.
    let queueRows = OSAllocatedUnfairLock<[QueuedMessage]>(initialState: [])
    private let queueListener = OSAllocatedUnfairLock<MessageQueue.Listener?>(initialState: nil)
    func setQueue(_ rows: [QueuedMessage]) {
        queueRows.withLock { $0 = rows }
        queueListener.withLock { $0 }?(rows)
    }
    let queueRefuses = OSAllocatedUnfairLock<Bool>(initialState: false)
    func queueMessageConfirmed(_ sessionId: String, text: String) async throws -> QueuedMessage {
        if queueRefuses.withLock({ $0 }) { throw Refused() }
        let row = queueMessage(sessionId, text: text)
        setQueue(queueRows.withLock { $0 } + [row])
        return row
    }
    let reopenedIds = OSAllocatedUnfairLock<[String]>(initialState: [])
    func reopenResult(_ id: String, cols: Int, rows: Int) throws -> any LiveSession {
        reopenedIds.withLock { $0.append(id) }
        throw Refused()
    }
    func restartFresh(_ meta: SessionMeta, cols: Int, rows: Int) throws -> any LiveSession { throw Refused() }
    func setSkipPermissions(_ sessionId: String, skipPermissions: Bool, cols: Int,
                            rows: Int) async throws -> any LiveSession { throw Refused() }
    func kill(_ sessionId: String) {
        killedIds.withLock { $0.append(sessionId) }
        _ = live.withLock { $0.removeValue(forKey: sessionId) }
    }
    let resumedIds = OSAllocatedUnfairLock<[String]>(initialState: [])
    let attachedIds = OSAllocatedUnfairLock<[String]>(initialState: [])
    func attachRunningSession(_ id: String) { attachedIds.withLock { $0.append(id) } }
    func liveSession(_ id: String) -> (any LiveSession)? { live.withLock { $0[id] } }
    func liveSessions() -> [any LiveSession] { live.withLock { Array($0.values) } }
    func onSessionCreated(_ listener: @escaping (any LiveSession) -> Void) -> () -> Void { {} }
    func sessions() -> [SessionMeta] { metas.withLock { $0 } }
    func recentSessions(perProject: Int, olderProjects: Set<String>, alsoIds: Set<String>) -> SessionLoad {
        SessionLoad(sessions: sessions(), olderCounts: [:])
    }
    func session(_ id: String) -> SessionMeta? { metas.withLock { $0.first { $0.id == id } } }
    func insertSession(_ meta: SessionMeta) { metas.withLock { $0.append(meta) } }
    func updateSession(_ meta: SessionMeta, scrollback: [UInt8]) {}
    func deleteSession(_ id: String) {
        deletedIds.withLock { $0.append(id) }
        metas.withLock { $0.removeAll { $0.id == id } }
    }
    func storedScrollback(_ id: String) -> [UInt8]? { nil }
    func setTitle(_ id: String, title: String) {}
    func setArchived(_ id: String, archived: Bool) {}
    func setCliSessionId(_ id: String, cliSessionId: String) {}
    func usedCliSessionIds() -> Set<String> { [] }
    func searchSessions(_ query: String, limit: Int) -> [SearchHit] { [] }
    func worktrees(cwd: String) async throws -> [Worktree] { [] }
    func enforceSessionCap(projectKey: (String) -> String, keepIds: Set<String>) {}
    func performMaintenance() throws -> GRDBStore.MaintenanceReport { throw Refused() }
    let queued = OSAllocatedUnfairLock<[String]>(initialState: [])
    let queuedTexts = OSAllocatedUnfairLock<[String]>(initialState: [])
    func queueMessage(_ sessionId: String, text: String) -> QueuedMessage {
        queued.withLock { $0.append(sessionId) }
        queuedTexts.withLock { $0.append(text) }
        return QueuedMessage(text: text)
    }
    func queuedMessages(_ sessionId: String) -> [QueuedMessage] { queueRows.withLock { $0 } }
    func dequeueMessage(_ sessionId: String, messageId: String) -> Bool { false }
    func subscribeQueue(_ sessionId: String,
                        _ listener: @escaping MessageQueue.Listener) -> @Sendable () -> Void {
        queueListener.withLock { $0 = listener }
        listener(queueRows.withLock { $0 })
        return {}
    }
    let editorRoots = OSAllocatedUnfairLock<[String]>(initialState: [])
    func openEditorPty(cwd: String, file: String, line: Int?, cols: Int, rows: Int) throws -> EphemeralPty {
        editorRoots.withLock { $0.append(cwd) }
        let editor = FakeShell(cwd: cwd)
        guard editors.withLock({ $0?.append(editor) }) != nil else { throw Refused() }
        return EphemeralPty(id: UUID().uuidString, backend: editor)
    }
    /// Editors opened so far; nil until a test turns them on, which refuses them.
    let editors = OSAllocatedUnfairLock<[FakeShell]?>(initialState: nil)
    /// Shells opened so far; nil until a test turns them on, which refuses them.
    let shells = OSAllocatedUnfairLock<[FakeShell]?>(initialState: nil)
    func openTerminalPty(cwd: String, cols: Int, rows: Int) throws -> EphemeralPty {
        let shell = FakeShell(cwd: cwd)
        guard shells.withLock({ $0?.append(shell) }) != nil else { throw Refused() }
        return EphemeralPty(id: UUID().uuidString, backend: shell)
    }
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
    let reaperProtected = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    func setReaperProtectedIds(_ ids: Set<String>) async { reaperProtected.withLock { $0 = ids } }
    func shutdown() {}
    func shutdownGracefully(timeout: TimeInterval) {}
}

final class FakeShell: EphemeralPtyBackend, Sendable {
    let cwd: String
    let written = OSAllocatedUnfairLock<[UInt8]>(initialState: [])
    let grids = OSAllocatedUnfairLock<[[Int]]>(initialState: [])
    let killed = OSAllocatedUnfairLock<Bool>(initialState: false)
    init(cwd: String) { self.cwd = cwd }
    var typed: String { String(decoding: written.withLock { $0 }, as: UTF8.self) }
    func write(_ bytes: [UInt8]) { written.withLock { $0 += bytes } }
    func resize(cols: Int, rows: Int) -> Bool { grids.withLock { $0.append([cols, rows]) }; return true }
    func kill() { killed.withLock { $0 = true } }
}
