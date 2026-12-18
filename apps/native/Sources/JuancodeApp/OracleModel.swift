import Foundation
import Observation
import AppKit
import SwiftUI
import JuancodeClient
import JuancodeCore
import JuancodeDesktop
import JuancodeServices

/// Drives the global "Oracle" helper (juancode-wjg): bootstraps the control dir,
/// owns the pinned Oracle agent session, keeps `state.json` fresh, tails the
/// dispatch mailbox to spawn agents into projects, and exposes the global bd
/// tracker.
///
/// It sits alongside `AppModel` (held by the app, injected as a second
/// `EnvironmentObject`) and leans on it for the real work: session creation,
/// worktree isolation, and the live registry are all `AppModel`'s.
@MainActor
@Observable
final class OracleModel {
    private let app: AppModel
    let assistant = AssistantModel()
    let workspaceAssistant = WorkspaceAssistantState()

    var workspaceChats: [SessionMeta] {
        app.sessions.filter { $0.cwd == controlDir }.sorted(by: sessionCreationPrecedes)
    }

    /// True once the control dir is bootstrapped and the agent session is up.
    var ready = false
    /// Whatever went wrong during bootstrap.
    var setupError: String?
    /// How many agent spawns / revives are in flight. Drives `chatState`: while one
    /// is running the chat shows "Starting Oracle…" rather than the start CTA, so
    /// opening a chat over a booting agent doesn't flash a dead-end button.
    private(set) var startingAgents = 0

    /// What the chat renders: the live terminal, a spawn in flight, or the CTA.
    var chatState: OracleChatState {
        OracleChatRouting.chatState(hasSession: session != nil,
                                    starting: startingAgents > 0,
                                    canResume: canResumeActiveOracle)
    }

    /// The Oracle agent session currently shown in the chat. You can run several
    /// Oracles in parallel (all live in the control dir); this points at the active
    /// one (see `oracleSessions`).
    var oracleSessionId: String? {
        didSet { app.activeOracleSessionId = oracleSessionId }
    }

    /// Bumped to ask the main-pane chat to focus its composer (⌃Space).
    var chatFocusToken = 0

    /// Files dropped elsewhere (the Today pane) for the Assistant chat to attach; it takes them.
    var handedFiles: [URL] = []
    /// A prompt drafted elsewhere (the Daily brief) for the Assistant chat's composer; it
    /// is added after any unsent text there and never sent on its own.
    var handedDraft: String?

    /// The assistant composer holds focus. It is a text field, but ⌃F still opens
    /// hint mode there, as it did when the assistant was a terminal.
    var composerFocused = false

    /// Each Assistant chat's in-place compaction, by session id, as the sidecar
    /// publishes it at `GET /api/compaction` (juancode-ioxf). Absent: none under way, so
    /// the chat's own context % is the truth. Read by the chat pane and the sidebar rows.
    private(set) var compaction: [String: ChatCompaction] = [:]

    /// Byte offset into `dispatch.jsonl` we've consumed up to. Restored from
    /// `dispatch.offset` at bootstrap so lines queued while the app was down are
    /// replayed exactly once; primed to EOF only on the very first run.
    @ObservationIgnored private var dispatchOffset = 0
    /// Byte offset into `ask.jsonl` we've consumed up to (mirrors `dispatchOffset`,
    /// persisted to `ask.offset`).
    @ObservationIgnored private var askOffset = 0
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// Oracles with a resume in flight, so re-tapping a row during the (up to ~5s)
    /// confirmation can't stack a second revive on the same session.
    @ObservationIgnored private var reviving: Set<String> = []
    /// Last snapshot written to `state.json`, to skip rewriting an unchanged file
    /// every tick (the timestamp is excluded from the comparison).
    private var lastState: OracleState?

    /// The Oracle agent's working directory (its control dir). Sessions in this cwd
    /// are Oracle's own and are hidden from the per-project sidebar.
    var controlDir: String { OraclePaths.controlDir }

    /// The live Oracle agent session currently shown in the chat, if running.
    var session: (any LiveSession)? { oracleSessionId.flatMap { app.liveSession($0) } }

    /// Every Oracle agent session — they all live in the control dir — most-recent
    /// first. Excludes archived ones.
    var oracleSessions: [SessionMeta] {
        app.sessions
            .filter { $0.cwd == controlDir && !$0.archived }
            .sorted(by: sessionCreationPrecedes)
    }

    /// The order the user dragged the sidebar's chats into (persisted).
    var chatOrder: [String] = (UserDefaults.standard.array(forKey: "juancode.assistantChatOrder") as? [String]) ?? [] {
        didSet { UserDefaults.standard.set(chatOrder, forKey: "juancode.assistantChatOrder") }
    }

    /// The sidebar's chats: pinned first, then the dragged order, new chats on top.
    var orderedChats: [SessionMeta] {
        oracleSessions.sorted { chatManualPrecedes($0, $1, pinned: app.pinnedSessions, order: chatOrder) }
    }

    /// Drop `dragged` onto `target`'s row. Saves the whole on-screen order, so chats
    /// started later still land above it.
    func moveChat(_ dragged: String, onto target: String) {
        let order = movedOrder(orderedChats.map(\.id), moving: dragged, onto: target)
        withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) { chatOrder = order }
    }

    /// The provider the Oracle in play is running on — the active chat's, else the
    /// most recent Oracle's, else Claude. Auto-spawns and provider-less dispatches
    /// inherit it, so picking codex/opencode for an Oracle carries through to the
    /// agents it starts.
    var oracleProvider: ProviderId {
        if let active = workspaceChats.first(where: { $0.id == oracleSessionId }) { return active.provider }
        return currentOracleProvider(active: nil, oracles: oracleSessions)
    }

    /// Toggle the last-used chat, starting one when there is none.
    func toggleLastChat() {
        if app.showingAgentMap {
            if app.agentMapAssistantOpen {
                app.agentMap(.hideAssistant)
                return
            }
        } else if let id = app.selection, app.isOracleSession(id), !showTerminal,
                  !app.showingGitHub, !app.showingBeads, !app.showingBrief, !app.showingDiffReview,
                  app.chainView == nil, app.designs.shown == nil {
            app.goBack(clearingSelectionIfExhausted: true)
            return
        }
        if let id = oracleSessionId ?? oracleSessions.first?.id {
            openAssistantChat(id)
            focusChat()
        } else {
            newAssistantChat()
        }
    }

    /// The chat shows the agent's raw terminal instead of messages: for interactive
    /// prompts the transcript doesn't carry.
    var showTerminal = false

    func focusChat() {
        chatFocusToken += 1
    }

    init(app: AppModel) {
        self.app = app
        app.openAssistantChat = { [weak self] id in self?.openAssistantChat(id) }
        app.focusAssistantChat = { [weak self] id in
            guard let self, !showTerminal, app.isOracleSession(id) else { return false }
            focusChat()
            return true
        }
    }

    deinit { loop?.cancel() }

    /// One-time setup: create the control dir + tracker, restore-or-spawn the agent
    /// session, prime the dispatch offset, and start the tail/state loop. Safe to
    /// call once on launch; no-ops if already ready.
    func bootstrap() {
        guard !ready, setupError == nil, loop == nil else { return }
        // Fast, subprocess-free prep so chats are usable immediately — the slow
        // tracker setup (git init / bd init) runs in the background below.
        do {
            try prepareOracleControlDir()
        } catch {
            setupError = (error as? OracleError)?.message ?? error.localizedDescription
            return
        }
        // Resume the mailboxes from their persisted offsets so anything queued while
        // the app was down (the sidecar's offline fallback) is replayed exactly once.
        // With no persisted offset yet (first run under the offset scheme) prime to
        // EOF — pre-existing lines predate durable offsets and were already handled.
        dispatchOffset = restoreOffset(mailbox: OraclePaths.dispatchFile,
                                       offsetFile: OraclePaths.dispatchOffsetFile)
        askOffset = restoreOffset(mailbox: OraclePaths.askFile,
                                  offsetFile: OraclePaths.askOffsetFile)
        ready = true
        startLoop()
        Task {
            // Stand up the bd tracker and load the global tickets. The agent
            // itself is NOT spawned here — it comes up lazily when a chat is opened.
            await ensureOracleTracker()
            app.loadBeads(controlDir)
        }
    }

    /// Bring the Oracle agent back up from the chat tab's "Start Oracle" button.
    /// `bootstrap()` is a one-shot (its guard no-ops once `ready`/`loop` are set),
    /// so once the agent session exits the chat needs its own re-entry point.
    ///
    /// Routed through `OracleChatRouting.start` rather than straight into
    /// adopting a live Oracle: the CTA sits under the conversation the user is looking
    /// at, so reviving THAT Oracle has to win over adopting some other live one.
    func startAgent() {
        guard ready else { bootstrap(); return }
        let resumable = oracleSessionId.map { id in workspaceChats.contains { $0.id == id } } ?? false
        apply(OracleChatRouting.start(
            active: oracleSessionId, activeIsResumable: resumable,
            otherLive: app.liveSession(inCwd: controlDir)?.id,
            mostRecent: oracleSessions.first?.id))
    }

    /// Whether the chat's CTA is continuing an existing conversation (vs. starting a
    /// brand-new Oracle), so the button can say which.
    var canResumeActiveOracle: Bool {
        guard let id = oracleSessionId, app.liveSession(id) == nil else { return false }
        return workspaceChats.contains { $0.id == id }
    }

    /// Open an assistant chat as messages in the main pane (juancode-i2hv.9): select it
    /// there, make it the active Oracle, and revive it if it has exited. The one entry
    /// point for the sidebar's Assistant group and every other caller.
    func openAssistantChat(_ id: String) {
        showTerminal = false
        // On Agents at work the chat opens in the map's Assistant panel, not over the map.
        if app.showingAgentMap { app.agentMap(.showAssistant) } else { app.selection = id }
        apply(OracleChatRouting.select(id, active: oracleSessionId, isLive: app.liveSession(id) != nil))
    }

    /// Carry out a routing decision: point the chat at the chosen Oracle and, when it
    /// isn't running, revive it.
    private func apply(_ action: OracleChatAction) {
        switch action {
        case .none:
            return
        case let .focus(id), let .adopt(id):
            oracleSessionId = id
            focusChat()
        case let .revive(id):
            oracleSessionId = id
            focusChat()
            reviveOracle(id)
        case .spawnFresh:
            spawnAgent(provider: oracleProvider)
        }
    }

    /// Resume an exited Oracle's CLI conversation in place, falling back to a fresh
    /// spawn when it can't be resumed (stale/absent CLI session) so the chat never
    /// dead-ends on a pane with no pty. Coalesced: a resume takes up to ~5s to confirm,
    /// and re-tapping the row meanwhile must not start a second one.
    private func reviveOracle(_ id: String) {
        guard app.liveSession(id) == nil, reviving.insert(id).inserted else { return }
        startingAgents += 1
        Task {
            defer { reviving.remove(id); startingAgents -= 1 }
            if await app.reactivate(id, grid: dockGrid) { return }
            // The user may have switched Oracles while the resume was in flight —
            // only the chat still pointed here gets the fresh-spawn fallback.
            guard oracleSessionId == id else { return }
            // Clear the resume error so the chat doesn't show a stale "no conversation
            // to resume" banner over a working fresh Oracle.
            app.errorMessage = nil
            spawnAgent(provider: oracleProvider)
        }
    }

    /// Spawn the Oracle agent. By default it boots **silent** — its role and startup
    /// routine live in the control dir's `AGENTS.md`, which the CLI reads on launch, so
    /// there's no seed prompt typed into the chat. `seed` is only non-empty on the ask
    /// path (`receiveAsk`), where the remote question is delivered as the first turn.
    /// Start a chat and open it in the main pane (juancode-i2hv.10): the sidebar
    /// Assistant group's "+ Chat", the chat's provider menu and ⌃Space with no chats.
    /// The CLIs an assistant chat can run on: the ones the daemon projects a transcript for.
    static let chatProviders: [ProviderId] = [.claude, .codex, .opencode]

    /// `open: false` only points the chat at it, for a chat shown outside the main pane (the map).
    func newAssistantChat(provider: ProviderId? = nil, open: Bool = true) {
        bootstrap()
        guard ready else { return }
        spawnAgent(provider: provider ?? oracleProvider, open: open)
    }

    /// Close an assistant chat: stop its agent and hide the row, keeping its history
    /// (the session list's ⌘W). The sidebar row's "Close chat" and ⌘W in the chat.
    func closeAssistantChat(_ id: String) {
        app.closeKeepingHistory(id)
        // Otherwise ⌃Space would reopen, and so revive, the chat just closed.
        if oracleSessionId == id { oracleSessionId = nil }
    }

    /// Permanently delete an Oracle session (Assistant chat menu → Delete): kill its pty,
    /// drop its persisted row + scrollback, and remove any auto-created worktree — the
    /// same full teardown the per-project sidebar's Delete does (`app.delete`). Unlike
    /// `restartAgent` (kill ≠ delete, keeps it in the list to resume), this discards the
    /// conversation for good. If the deleted Oracle was the active chat, repoint to the
    /// next-most-recent Oracle *before* tearing it down so nothing renders a dead session.
    func deleteOracle(_ id: String) {
        if oracleSessionId == id {
            oracleSessionId = oracleSessions.first { $0.id != id }?.id
        }
        chatOrder.removeAll { $0 == id }
        app.delete(id)
    }

    /// Restart an Assistant chat's agent: stop its pty while keeping its persisted row so
    /// the conversation stays in the list to resume later (kill ≠ delete), and spawn a
    /// fresh chat on the same provider. Targets `id`, or the active chat when omitted.
    func restartAgent(_ id: String? = nil) {
        bootstrap()
        guard ready else { return }
        let target = id ?? oracleSessionId
        let provider = target.flatMap { tid in oracleSessions.first { $0.id == tid }?.provider } ?? oracleProvider
        if let target { app.liveSession(target)?.kill() }
        if oracleSessionId == target { oracleSessionId = nil }
        spawnAgent(provider: provider, open: true)
    }

    private func spawnAgent(provider: ProviderId, seed: String = "", open: Bool = false) {
        // Counted so the chat shows "Starting Oracle…" rather than the start CTA
        // while the pty is coming up — a spawn costs real time here (fork+exec alone
        // is ~250ms), and a CTA over a booting agent invites a second spawn.
        startingAgents += 1
        Task {
            defer { startingAgents -= 1 }
            // Accept-all so Oracle can run bd + manage its mailbox without prompts;
            // it operates only in its own control dir. Don't steal the selection.
            let grid = dockGrid
            let s = await app.create(provider: provider, cwd: controlDir, skipPermissions: true,
                                     isolateWorktree: false, initialInput: seed,
                                     select: false, cols: grid.cols, rows: grid.rows)
            if open, let id = s?.id { openAssistantChat(id) } else { oracleSessionId = s?.id }
        }
    }

    /// Deliver a remote ask (drained from `ask.jsonl`, appended by the MCP sidecar)
    /// to the Oracle agent. Writes into the live session if one is up; otherwise
    /// spawns the agent seeded with the ask text so the question isn't lost; the
    /// exchange shows on the chat's sidebar row.
    func receiveAsk(_ text: String) {
        if let s = session {
            // Route through `submit` (bracketed paste + separate Enter), not a raw
            // `"\(text)\r"` burst — the latter makes the CLI read a multi-line ask
            // as a paste and keep the CR as a literal newline, leaving it unsent.
            s.submit(text)
        } else {
            spawnAgent(provider: oracleProvider, seed: text)
        }
    }

    /// The grid the agent CLI boots into: the one the retired dock last measured
    /// (`OracleDockGrid`, shared with the server-side revive paths), else an estimate
    /// from the window height at the old dock's default width. Cell metrics
    /// (~9.85×18pt) are SwiftTerm's defaults.
    private var dockGrid: (cols: Int, rows: Int) {
        if let stored = OracleDockGrid.stored() { return stored }
        let w = 600.0
        let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible })
        let winH = Double(window?.contentView?.bounds.height ?? 820)
        let cols = max(40, Int((w - 20) / 9.85))
        let rows = max(14, Int((winH - 92) / 18.0))
        return (cols, rows)
    }

    /// Dispatch an agent into a project. Routed through the same mailbox the agent
    /// uses, so UI- and agent-initiated dispatch share one code path; the tail loop
    /// turns it into a real session.
    func dispatch(project: String, prompt: String, provider: ProviderId = .claude,
                  worktree: Bool = false, model: String? = nil) {
        // Minted id so a line replayed after a crash (offset not yet persisted)
        // can't double-spawn — the tail claims it in the dispatch ledger.
        let req = OracleDispatch(project: project, prompt: prompt,
                                 provider: provider.rawValue, worktree: worktree, model: model,
                                 dispatchId: UUID().uuidString.lowercased())
        try? appendOracleDispatch(req)
    }


    // MARK: - Tail + state loop

    private func startLoop() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                await Nap.duration(.milliseconds(1500))
            }
        }
    }

    /// A sidecar that is down or old answers nothing: no compaction is shown, the % stays.
    private func refreshCompaction() async {
        guard !oracleSessions.isEmpty,
              let url = URL(string: "\(SessionHandoff.sidecarBase)/api/compaction") else { return }
        var request = SessionHandoff.sidecarRequest(url)
        request.timeoutInterval = 1
        let next = (try? await URLSession.shared.data(for: request))
            .flatMap { try? JSONDecoder().decode([String: ChatCompaction].self, from: $0.0) } ?? [:]
        if next != compaction { compaction = next }
    }

    /// Restore a mailbox's persisted consumption offset; on the very first run
    /// (no offset file yet) prime to the file's end and persist that.
    private func restoreOffset(mailbox: String, offsetFile: String) -> Int {
        if let persisted = readOracleMailboxOffset(at: offsetFile) { return persisted }
        let end = (try? Data(contentsOf: URL(fileURLWithPath: mailbox)).count) ?? 0
        writeOracleMailboxOffset(end, at: offsetFile)
        return end
    }

    /// One pass: publish the live state snapshot and process any new dispatch + ask lines.
    private func tick() async {
        await writeState()
        await refreshCompaction()
        // The mailboxes are read whole each pass, so off main (juancode-kelq.2).
        let since = dispatchOffset
        let (dispatches, newOffset) = await Task.detached(priority: .utility) {
            readOracleDispatches(since: since)
        }.value
        if newOffset != dispatchOffset {
            dispatchOffset = newOffset
            writeOracleMailboxOffset(newOffset, at: OraclePaths.dispatchOffsetFile)
        }
        for d in dispatches {
            // A dispatch that already ran via the WS create path (or a replayed line
            // after a crash) is skipped — the ledger is the double-spawn guard.
            if let id = d.dispatchId, !OracleDispatchLedger.shared.claim(id) { continue }
            // Guard the target path: a dispatch to a non-existent dir would otherwise
            // silently spawn a session in the wrong place. Reject it and tell Oracle
            // so it can re-dispatch to a real `projects` entry rather than guessing.
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: d.project, isDirectory: &isDir), isDir.boolValue else {
                rejectDispatch(d)
                continue
            }
            // Spawn in the background: a dispatch must never pull you off what you're on.
            // Legacy mailbox lines need an id too, so the daemon gives them a chain.
            let s = await app.create(provider: d.resolvedProvider(default: oracleProvider), cwd: d.project,
                                     skipPermissions: true, isolateWorktree: d.worktree ?? false,
                                     initialInput: d.prompt, select: false, model: d.model,
                                     dispatchId: d.dispatchId ?? UUID().uuidString,
                                     fromSessionId: d.fromSessionId, role: d.role, ticket: d.ticket, checkout: d.checkout)
            // The core refused a dispatch it already started: a no-ack WS create the
            // sidecar also queued here. Its session is the outcome, not a failure.
            if s == nil, let error = app.errorMessage, error.contains("was already processed") {
                app.errorMessage = nil
                if let id = d.dispatchId, let started = app.sessions.first(where: { $0.dispatchId == id }) {
                    recordDispatchOutcome(d, sessionId: started.id, error: nil)
                }
                continue
            }
            recordDispatchOutcome(d, sessionId: s?.id,
                                  error: s == nil ? (app.errorMessage ?? "failed to start the session") : nil)
        }
        // Drain the ask mailbox (remote/MCP path) into the live Oracle session.
        let askSince = askOffset
        let (asks, newAskOffset) = await Task.detached(priority: .utility) {
            readOracleAsks(since: askSince)
        }.value
        if newAskOffset != askOffset {
            askOffset = newAskOffset
            writeOracleMailboxOffset(newAskOffset, at: OraclePaths.askOffsetFile)
        }
        for a in asks { receiveAsk(a.text) }
    }

    /// Write the current session/workdir snapshot for the agent to read. Only live
    /// sessions: the Oracle reads this whole file into context at the start of every
    /// conversation, and the exited ones were most of its size. What became of a past
    /// dispatch is answered by `/api/dispatches`.
    ///
    /// Main only copies the inputs; filtering ~3,000 sessions, listing the workspace
    /// root, encoding and the write run off main, which held 1.5 s ticks at ~18 ms of
    /// main thread each (juancode-kelq.2).
    private func writeState() async {
        let sessions = app.sessions
        let live = app.liveSessionIds()
        let activities = app.activities
        let controlDir = controlDir
        let workspaceRoot = Config.workspaceRoot
        let last = lastState
        let written = await Task.detached(priority: .utility) { () -> OracleState? in
            let snaps = sessions.filter { live.contains($0.id) }.map { meta in
                OracleSessionSnapshot(
                    id: meta.id, title: meta.title, cwd: meta.cwd,
                    provider: meta.provider.rawValue, status: meta.status.rawValue,
                    activity: activities[meta.id]?.rawValue, live: true)
            }
            let cwds = sessions.compactMap { $0.cwd == controlDir ? nil : $0.cwd }
            // Distinct project work dirs in play, excluding the Oracle control dir itself.
            let workdirs = Set(cwds).sorted { $0.localizedCompare($1) == .orderedAscending }
            let projects = discoverOracleProjects(workspaceRoot: workspaceRoot, sessionCwds: cwds)
            let next = OracleState(updatedAt: nowMs(), workdirs: workdirs, sessions: snaps, projects: projects)
            // Skip the write when nothing meaningful changed (ignore the timestamp).
            if let last, last.workdirs == next.workdirs, last.sessions == next.sessions,
               last.projects == next.projects { return nil }
            try? writeOracleState(next)
            return next
        }.value
        if let written { lastState = written }
    }

    /// Tell the Oracle agent a dispatch was rejected (bad `project` path) so it can
    /// correct itself instead of silently losing the work. The rejection is recorded
    /// durably (dispatch-results.jsonl) so the sidecar relays it to the remote
    /// caller/Telegram too — the live-pty message alone is invisible off the Mac.
    private func rejectDispatch(_ d: OracleDispatch) {
        recordDispatchOutcome(d, sessionId: nil,
                              error: "\"\(d.project)\" is not an existing directory")
        guard let s = session else { return }
        s.submit("⚠️ Dispatch rejected: \"\(d.project)\" is not an existing directory. "
            + "Use the exact `path` of an entry in state.json's `projects` list — don't guess paths.")
    }

    /// Append a dispatch's durable outcome for the sidecar to tail and relay.
    private func recordDispatchOutcome(_ d: OracleDispatch, sessionId: String?, error: String?) {
        try? appendOracleDispatchResult(OracleDispatchResult(
            dispatchId: d.dispatchId, project: d.project, ok: error == nil,
            sessionId: sessionId, error: error, at: nowMs()))
    }
}

/// One Assistant chat's in-place compaction (apps/oracle-mcp/src/auto-handoff.ts).
struct ChatCompaction: Decodable, Equatable {
    enum State: String, Decodable { case queued, running, done, failed }
    let state: State
    /// The context % that set it off.
    let percent: Int
}

extension OracleModel {
    /// Browsing history must not revive a CLI or replace a retained conversation.
    func browseWorkspaceChat(_ id: String) {
        guard workspaceChats.contains(where: { $0.id == id }) else { return }
        oracleSessionId = id
        showTerminal = false
        focusChat()
    }
}
