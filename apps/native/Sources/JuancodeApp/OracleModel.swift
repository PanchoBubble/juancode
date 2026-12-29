import Foundation
import Observation
import AppKit
import SwiftUI
import JuancodeClient
import JuancodeCore
import JuancodeDesktop
import JuancodeServices

/// What a new Assistant conversation starts with. Changing it later means a new conversation.
struct ChatSetup: Equatable {
    var provider: ProviderId
    /// Nil keeps the CLI's own default.
    var model: String?
    /// Where "dispatch this" goes; the session itself stays in the Assistant folder.
    var project: String?
}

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
    /// The active chat (`oracleSessionId`) as every Assistant surface reads and sends to it.
    let conversation: AssistantConversation

    var workspaceChats: [SessionMeta] {
        app.sessions.filter { $0.cwd == controlDir }.sorted(by: sessionCreationPrecedes)
    }

    /// True once the control dir is bootstrapped and the agent session is up.
    var ready = false
    /// Whatever went wrong during bootstrap.
    var setupError: String?
    /// How many agent spawns / revives are in flight.
    private(set) var startingAgents = 0

    /// The Oracle agent session currently shown in the chat. You can run several
    /// Oracles in parallel (all live in the control dir); this points at the active
    /// one (see `oracleSessions`).
    var oracleSessionId: String? {
        didSet {
            app.activeOracleSessionId = oracleSessionId
            conversation.follow(oracleSessionId)
            if oldValue != oracleSessionId { UserDefaults.standard.set(oracleSessionId, forKey: Self.activeChatKey) }
        }
    }

    /// The active chat outlives the app.
    static let activeChatKey = "juancode.activeAssistantChat"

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
        if !app.showingAgentMap, let id = app.selection, app.isOracleSession(id),
                  !app.showingGitHub, !app.showingBeads, !app.showingBrief, !app.showingDiffReview,
                  app.chainView == nil, app.designs.shown == nil {
            app.goBack(clearingSelectionIfExhausted: true)
            return
        }
        if let id = oracleSessionId ?? oracleSessions.first?.id {
            openAssistantChat(id)
        } else {
            newAssistantChat()
        }
    }

    init(app: AppModel) {
        self.app = app
        conversation = AssistantConversation(app: app)
        conversation.approvals = { [assistant] in assistant.approvals }
        conversation.setup = { [weak self] in self?.setup ?? ChatSetup(provider: .claude) }
        conversation.start = { [weak self] text, setup in await self?.spawn(setup, seed: text) }
        conversation.adopt = { [weak self] id in self?.oracleSessionId = id }
        app.openAssistantChat = { [weak self] id in self?.openAssistantChat(id) }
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
        if oracleSessionId == nil, let last = UserDefaults.standard.string(forKey: Self.activeChatKey),
           let meta = app.core.session(last), meta.cwd == controlDir, !meta.archived {
            oracleSessionId = last
        }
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

    /// Open an Oracle session as its terminal, like any other session: make it the active
    /// Oracle and revive it if it has exited. The one entry point for the sidebar's
    /// Assistant group and every other caller.
    func openAssistantChat(_ id: String) {
        // On Agents at work its pebble's terminal panel opens, which revives it as any session's does.
        if app.showingAgentMap, app.sessionOnAgentMap(id) != nil {
            oracleSessionId = id
            app.agentMap(.terminal(id))
            return
        }
        app.selection = id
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
        case let .revive(id):
            oracleSessionId = id
            reviveOracle(id)
        case .spawnFresh:
            spawnAgent(provider: oracleProvider)
        }
    }

    /// Resume an exited Oracle's CLI conversation in place. A failure leaves the chat
    /// selected and starts nothing: the pane states why (`ResumeFailedCard`). Coalesced: a resume takes up to ~5s to confirm,
    /// and re-tapping the row meanwhile must not start a second one.
    private func reviveOracle(_ id: String) {
        guard app.liveSession(id) == nil, reviving.insert(id).inserted else { return }
        startingAgents += 1
        Task {
            defer { reviving.remove(id); startingAgents -= 1 }
            await app.reactivate(id, grid: dockGrid)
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

    /// The picker's choice for the next conversation; nil follows the chat in play.
    var setupChoice: ChatSetup?
    var setup: ChatSetup {
        setupChoice ?? ChatSetup(provider: Self.chatProvider(oracleProvider))
    }

    static func chatProvider(_ provider: ProviderId) -> ProviderId {
        chatProviders.contains(provider) ? provider : .claude
    }

    /// The project each conversation was started for, by session id.
    private(set) var chatProjects = (UserDefaults.standard.dictionary(forKey: "juancode.assistantChatProjects") as? [String: String]) ?? [:] {
        didSet { UserDefaults.standard.set(chatProjects, forKey: "juancode.assistantChatProjects") }
    }

    /// Closed conversations, newest first; their history is kept.
    var closedChats: [SessionMeta] {
        workspaceChats.filter(\.archived).sorted { $0.updatedAt > $1.updatedAt }
    }

    /// An empty conversation: the first message starts its session.
    func startNewConversation() {
        bootstrap()
        setupChoice = nil
        conversation.startNew()
        oracleSessionId = nil
        conversation.draft.focus()
    }

    /// Show a conversation here without opening its terminal; a closed one comes back to
    /// the list. Sending to it wakes it.
    func showConversation(_ id: String) {
        if workspaceChats.first(where: { $0.id == id })?.archived == true { app.setArchived(id, false) }
        oracleSessionId = id
    }

    /// Why sends would not be asked first, or nil when they are. Asks the CLI itself, so
    /// only when a picker or a chat opens.
    @ObservationIgnored var gateWarning: (ProviderId, SessionMeta?) async -> String? = OracleModel.sidecarGateWarning

    static func gateURL(_ provider: ProviderId, chat: SessionMeta?) -> URL? {
        var url = URLComponents(string: "\(SessionHandoff.sidecarBase)/api/assistant/gate-status/\(provider.rawValue)")
        // shortcut: the session's creation stands for the CLI process start, which is not
        // on the wire. A woken Codex chat can read "not gated" until its first checked call.
        if let chat {
            url?.queryItems = [URLQueryItem(name: "launchedAt", value: String(chat.createdAt))]
                + (chat.cliSessionId.map { [URLQueryItem(name: "sessionId", value: $0)] } ?? [])
        }
        return url?.url
    }

    private static func sidecarGateWarning(_ provider: ProviderId, chat: SessionMeta?) async -> String? {
        struct Status: Decodable { let gated: Bool; let reason: String }
        guard chatProviders.contains(provider) else {
            return "\(Providers.spec(for: provider).label) has no send check."
        }
        guard let url = gateURL(provider, chat: chat),
              let (data, _) = try? await URLSession.shared.data(for: SessionHandoff.sidecarRequest(url)),
              let status = try? JSONDecoder().decode(Status.self, from: data)
        else { return "Could not confirm the send check: the sidecar did not answer." }
        return status.gated ? nil : status.reason
    }

    /// `open: false` only points the chat at it, for a chat shown outside the main pane (the map).
    func newAssistantChat(provider: ProviderId? = nil, open: Bool = true) {
        bootstrap()
        guard ready else { return }
        spawnAgent(provider: provider ?? Self.chatProvider(oracleProvider), open: open)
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
        let old = target.flatMap { tid in oracleSessions.first { $0.id == tid } }
        let provider = Self.chatProvider(old?.provider ?? oracleProvider)
        if let target { app.liveSession(target)?.kill() }
        if oracleSessionId == target { oracleSessionId = nil }
        spawnAgent(provider: provider, model: old?.provider == provider ? old?.pinnedModel : nil, open: true)
    }

    private func spawnAgent(provider: ProviderId, model: String? = nil, seed: String = "", open: Bool = false) {
        startingAgents += 1  // before the task runs, so a second tap already sees it
        Task {
            defer { startingAgents -= 1 }
            guard let id = await spawn(ChatSetup(provider: provider, model: model), seed: seed) else { return }
            oracleSessionId = id
            if open { openAssistantChat(id) }
        }
    }

    /// Start a chat; nil when it could not start. Making it the active one is the caller's.
    private func spawn(_ setup: ChatSetup, seed: String) async -> String? {
        // Counted so the chat shows "Starting Oracle…" rather than the start CTA
        // while the pty is coming up — a spawn costs real time here (fork+exec alone
        // is ~250ms), and a CTA over a booting agent invites a second spawn.
        startingAgents += 1
        defer { startingAgents -= 1 }
        // Accept-all so Oracle can run bd + manage its mailbox without prompts;
        // it operates only in its own control dir. Don't steal the selection.
        let grid = dockGrid
        let note = seed.isEmpty ? nil : setup.project.map(AssistantDraft.projectNote)
        let s = await app.create(provider: setup.provider, cwd: controlDir, skipPermissions: true,
                                 isolateWorktree: false, initialInput: seed + (note ?? ""),
                                 select: false, cols: grid.cols, rows: grid.rows, model: setup.model)
        if let s, note != nil { chatProjects[s.id] = setup.project }
        return s?.id
    }

    /// Deliver a remote ask (drained from `ask.jsonl`, appended by the MCP sidecar) to the
    /// active conversation, which wakes, queues or starts one as needed. A failure stays in
    /// the conversation, with Retry.
    func receiveAsk(_ text: String) {
        Task { await conversation.send(text) }
    }

    /// Open the Assistant panel on `section`: beside the map when it is showing, else over the pane.
    func showAssistant(_ section: AssistantModel.BriefSection = .chat) {
        assistant.briefSection = section
        if app.showingAgentMap { app.agentMap(section == .brief ? .brief : .showAssistant) } else { app.showingBrief = true }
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
