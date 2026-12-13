import Foundation

public enum SessionError: Error, CustomStringConvertible {
    case spawnFailed
    case notResumable
    case notRunning
    /// The provider's CLI couldn't be found anywhere (PATH, login shell, the usual
    /// install dirs). Refused before forkpty so the user gets this instead of a pane
    /// whose child died in `execvp` (juancode-meqj).
    case cliNotFound(provider: ProviderId, command: String)

    public var description: String {
        switch self {
        case .spawnFailed: return "the pty couldn't be spawned"
        case .notResumable: return "the session has no resumable CLI conversation"
        case .notRunning: return "the session isn't running"
        case let .cliNotFound(provider, command):
            return "the \(Providers.spec(for: provider).label) CLI isn't installed — "
                + "`\(command)` isn't on PATH, in your login shell, or in the usual install dirs. "
                + "Install it, or point JUANCODE_\(provider.rawValue.uppercased())_BIN at it."
        }
    }
}

/// The result of seeding a fresh session with an initial prompt (`Session.autoSubmit`).
/// `.failed` carries a human-readable reason so the caller can surface it instead of
/// leaving the session silently idle with an undelivered prompt.
public enum AutoSubmitOutcome: Sendable, Equatable {
    case submitted
    case failed(reason: String)
}

/// Dependencies a `Session` needs, injected by the registry so tests can supply
/// fakes (in-memory store, fake binary resolver, stub codex discovery).
public struct SessionEnvironment: Sendable {
    public var resolver: BinaryResolver
    public var store: SessionStore
    /// Per-session outbound message queue (oracle-cj3 / juancode-r82): the
    /// session drives this on idle-edge transitions to deliver queued messages in
    /// order. Defaults to a process-local in-memory queue; the server injects the
    /// persisted one so the queue survives reconnects / restarts.
    public var messageQueue: MessageQueue
    public var scrollbackLimit: Int
    /// Discover a CLI session id post-spawn, for the providers that can't have one
    /// pinned (Codex, opencode, kimi — each mints its own id in its own store).
    /// Defaults to the real scanners, one per store; tests override it.
    /// `(provider, cwd, sinceMs) -> id?`.
    public var discoverCliSessionId: @Sendable (
        _ provider: ProviderId, _ cwd: String, _ sinceMs: Int
    ) async -> String?
    /// Read the CLI's generated title from its transcript. Injected from
    /// `JuancodeServices` (`deriveSessionTitle`) so the core stays dependency-free;
    /// defaults to nil (no title polling). `(provider, cliSessionId) -> title?`.
    public var deriveTitle: @Sendable (_ provider: ProviderId, _ cliSessionId: String) async -> String?
    /// Read the CLI transcript's token usage. Nothing injects this any more — the
    /// Swift reader was deleted with the rest of the fork and usage is the Rust
    /// core's (`juancoded-core/src/usage.rs`), so on this core it stays at its
    /// default of nil. `(provider, cliSessionId) -> usage?`.
    public var deriveUsage: @Sendable (_ provider: ProviderId, _ cliSessionId: String) async -> SessionUsage?
    /// Start tailing the CLI's stream-json transcript for structured activity pulses
    /// (juancode-1c9), the preferred wording-independent busy/idle signal. Injected
    /// from `JuancodeServices` so the core stays dependency-free; the default is a
    /// no-op (screen-only detection, e.g. in tests). The session passes a *getter* for
    /// the CLI session id (Codex discovers it after spawn) and an `onBatch` callback
    /// receiving each parsed batch of transcript kinds + tool ids plus a `reset` flag
    /// (true for the one-shot backlog). Returns a stop handle the session calls on
    /// exit/kill.
    public var startActivityTail: @Sendable (
        _ provider: ProviderId,
        _ cliSessionId: @escaping @Sendable () -> String?,
        _ onBatch: @escaping @Sendable (_ batch: StructuredEventBatch, _ reset: Bool) -> Void
    ) -> (@Sendable () -> Void)
    /// Durable lifecycle/activity event sink (`SessionActivityLog` in the app);
    /// defaults to a no-op so tests stay quiet.
    public var log: SessionActivityLogging

    public init(
        resolver: BinaryResolver = DefaultBinaryResolver(),
        store: SessionStore = InMemorySessionStore(),
        messageQueue: MessageQueue = MessageQueue(),
        scrollbackLimit: Int = 256 * 1024,
        discoverCliSessionId: @escaping @Sendable (ProviderId, String, Int) async -> String? = {
            provider, cwd, sinceMs in
            switch provider {
            case .codex:
                return await CodexSessionDiscovery.capture(cwd: cwd, sinceMs: sinceMs)
            case .opencode:
                return await OpencodeStore.capture(cwd: cwd, sinceMs: sinceMs)
            case .kimi:
                return await KimiStore.capture(cwd: cwd, sinceMs: sinceMs)
            case .antigravity, .cursor:
                return nil  // these providers' stores are not read yet, so no id is discovered
            case .claude:
                return nil  // pins the id at spawn; there is nothing to discover
            }
        },
        deriveTitle: @escaping @Sendable (ProviderId, String) async -> String? = { _, _ in nil },
        deriveUsage: @escaping @Sendable (ProviderId, String) async -> SessionUsage? = { _, _ in nil },
        startActivityTail: @escaping @Sendable (
            ProviderId,
            @escaping @Sendable () -> String?,
            @escaping @Sendable (StructuredEventBatch, Bool) -> Void
        ) -> (@Sendable () -> Void) = { _, _, _ in {} },
        log: SessionActivityLogging = NoopSessionActivityLog()
    ) {
        self.resolver = resolver
        self.store = store
        self.messageQueue = messageQueue
        self.scrollbackLimit = scrollbackLimit
        self.discoverCliSessionId = discoverCliSessionId
        self.deriveTitle = deriveTitle
        self.deriveUsage = deriveUsage
        self.startActivityTail = startActivityTail
        self.log = log
    }
}

/// One live session = one pty running a real CLI, with fan-out to N subscribers.
/// Mirrors `apps/server/src/session.ts`. Title/usage polling (u34.6) and the
/// GRDB store (u34.5) plug in behind `SessionEnvironment`; here the store is the
/// in-memory default.
/// `@unchecked Sendable`: every mutable field (`_meta`, the listener maps,
/// `scroll`, `nextToken`, the persist/title bookkeeping) is read and written only
/// under `lock` (an `NSRecursiveLock`); the immutable collaborators (`env`,
/// `spec`, `workQueue`) are `let`. The lock is the synchronization invariant, so
/// the type is safe to share across the pty queue, the title-poll timer, and
/// caller threads.
public final class Session: @unchecked Sendable {
    /// A subscriber-cancel handle: call it to detach.
    public typealias Cancel = @Sendable () -> Void
    public typealias OutputListener = @Sendable (_ bytes: [UInt8]) -> Void
    public typealias ExitListener = @Sendable (_ exitCode: Int?) -> Void
    public typealias ActivityListener = @Sendable (_ state: SessionActivity, _ notify: Bool) -> Void
    /// Fires on every granted arbitrated resize (`owner` + the new dims) and on a
    /// real ownership release (`owner` nil, dims = last desired grid). The render
    /// side uses it to adopt a remote owner's grid while the local pane isn't
    /// driving (juancode-slz); the UI layer can watch it for "remote is driving"
    /// state (juancode-2t4).
    public typealias GridChangeListener = @Sendable (_ owner: String?, _ cols: Int, _ rows: Int) -> Void
    /// Fires when a persisted meta field changes out-of-band from a turn edge —
    /// the title/usage poll landing a CLI-generated title, a manual rename, an
    /// archive/dormant flip. The sidebar rebuilds its list from this; without it
    /// a derived title only surfaces on the next unrelated `refresh()` (juancode).
    public typealias MetaChangeListener = @Sendable (_ meta: SessionMeta) -> Void

    private let lock = NSRecursiveLock()
    private var _meta: SessionMeta
    private let env: SessionEnvironment
    private let spec: ProviderSpec
    private var proc: PtyProcess?
    /// Whether this session writes to the persistent store. False for `.editor`
    /// sessions, which are transient (no transcript, no resume) — keeping them out
    /// of the DB also keeps them out of the retention cap and the disk-restore set.
    private let persistEnabled: Bool

    private var scroll: Scrollback
    private var outputListeners: [Int: OutputListener] = [:]
    private var exitListeners: [Int: ExitListener] = [:]
    private var activityListeners: [Int: ActivityListener] = [:]
    private var gridListeners: [Int: GridChangeListener] = [:]
    private var metaListeners: [Int: MetaChangeListener] = [:]
    private var nextToken = 0

    private let workQueue: DispatchQueue
    private var detector: ActivityDetector!

    /// Headless VT engine for this session (juancode-a2h.1): a real SwiftTerm
    /// `Terminal` with no view, fed the pty stream once on `workQueue` in
    /// `handleData`. Views seed from it (a2h.2), remote clients stream its damage
    /// (a2h.3), and the activity detector classifies off its rendered screen — the
    /// single VT parse per chunk. Internally locked, so it's an immutable
    /// collaborator like `workQueue`.
    public let terminalModel: SessionTerminalModel

    /// Arbitrates which client controls this session's single shared pty grid, so
    /// two different-sized viewers can't flap it last-write-wins (juancode-1th.1).
    private let grid = GridArbiter()

    /// The controlling client's most recent desired grid, seeded with the spawn
    /// size and updated on every arbitrated resize. The server re-asserts it across
    /// the boot window so a CLI that installs its SIGWINCH handler late (slow MCP
    /// load) still lands at the right size — no client-side retry timers needed
    /// (juancode-1th.3). Guarded by `lock`.
    private var desiredCols = 0
    private var desiredRows = 0
    /// Backing store for `bootGridSettled`. Guarded by `lock`.
    private var _bootGridSettled = false
    /// The grid last written to the store as the scrollback's parse width
    /// (juancode-r5cf), so a resize that changes nothing costs no SQLite write.
    /// Guarded by `lock`.
    private var persistedGrid: (cols: Int, rows: Int)?

    /// Previous activity, tracked to fire the queue flush on the edge into idle
    /// (oracle-cj3 / juancode-r82). Guarded by `lock`.
    private var prevQueueActivity: SessionActivity?
    /// True while `flushQueue` is mid-delivery, so overlapping edges don't double
    /// up a paste. Guarded by `lock`.
    private var flushingQueue = false
    /// Id of the queued message whose paste we already wrote to the pty. Set on the
    /// write, not on the confirmation: the bytes are in the child either way, so the
    /// next attempt for that same message re-sends the Enter instead of the paste and
    /// a retry can't stack a second copy. Guarded by `lock`.
    private var pastedQueuedId: String?
    /// The footer as it looked immediately *before* that paste, kept so a retry can
    /// use the same "changed since the paste" land check the pasting pass used —
    /// a bare signature match would pass off text the transcript already held.
    /// Guarded by `lock`.
    private var pastedQueuedFooter: FooterSnapshot?
    /// Consecutive failed delivery passes, and the message they belong to, so the
    /// self-armed retry backs off instead of polling at a fixed rate. Guarded by `lock`.
    private var queuedRetryId: String?
    private var queuedRetries = 0
    /// True while a retry beat is scheduled, so every non-delivery path can arm one
    /// without the chains multiplying. Guarded by `lock`.
    private var queueBeatArmed = false

    private let persistDebounceMs = 2000
    private var persistGeneration = 0

    /// Serial queue every *routine* store write hops onto, shared by all sessions
    /// (juancode-mapj). A `dbQueue.write` is a whole-ring TEXT UPDATE plus (for a
    /// full flush) an FTS re-tokenize, and the store serializes every session's
    /// writes onto one database queue — so doing it inline left one session's
    /// workQueue, the queue that feeds the terminal model and fans bytes to the
    /// attached views, parked behind every other session's disk write. Utility QoS:
    /// crash-safety persistence must never outrank painting a frame. The exit-time
    /// write stays synchronous (see `handleExit`) so a quit can't lose the final row.
    private static let persistQueue = DispatchQueue(
        label: "juancode.session.persist", qos: .utility)

    /// The store write waiting on `persistQueue`, if any — the coalescing gate. A
    /// queued write reads the ring when it runs, so it already covers everything
    /// appended since it was queued; a second one would be duplicate work. A
    /// scrollback-only write pending when a full one is asked for upgrades in place.
    /// Guarded by `lock`.
    private var queuedPersist: PersistKind?

    /// The two routine store writes, ordered by how much they do.
    private enum PersistKind {
        /// Scrollback column + `updated_at` (crash safety, no FTS reindex).
        case scrollbackOnly
        /// Metadata + scrollback + FTS reindex (turn boundary: search catches up).
        case full
    }

    /// Throttles how eagerly the (capped) scrollback ring is written back, keeping
    /// the expensive full write (column + FTS reindex) off the per-output hot path.
    /// Guarded by `lock`. See `ScrollbackWriteThrottle` (juancode-5qw.1).
    private var writeThrottle = ScrollbackWriteThrottle(flushThresholdBytes: 128 * 1024)
    /// Generation guard for the deferred full flush armed when a turn edge asked for a
    /// reindex sooner than the throttle's window allows. Guarded by `lock`.
    private var deferredFullGeneration = 0
    /// Previous activity, tracked to fire a full (FTS-reindexing) flush on the edge
    /// into idle — a turn boundary is when search wants the latest scrollback.
    /// Guarded by `lock`.
    private var prevPersistActivity: SessionActivity?
    /// Set the instant `handleExit` starts, so the teardown's own synthetic idle
    /// transition cannot erase the durable mid-turn marker on the way out. See
    /// `maybePersistMidTurn`.
    private var exiting = false
    /// Last value written by `maybePersistMidTurn`, so only a real busy edge spends a
    /// write. Guarded by `lock`.
    private var persistedMidTurn = false

    private let titlePollMs = 4000
    private var titleTimer: DispatchSourceTimer?

    /// Stop handle for the structured-transcript activity tail (juancode-1c9),
    /// started at spawn and invoked on exit/kill. Guarded by `lock`; nil-ed after
    /// the first stop so it runs at most once.
    private var stopActivityTail: (@Sendable () -> Void)?

    /// Set once the user renames the session manually, so the CLI-derived title
    /// poll stops clobbering their chosen name.
    private var titleIsManual = false

    /// Set once the CLI names the session itself via an OSC 0/2 window title
    /// (surfaced by `terminalModel.onTitleChange`). The CLI's own tab title is the
    /// fresher signal, so once seen it also stops the transcript poll from writing
    /// the title — a manual rename still beats both. Guarded by `lock`.
    private var titleFromOsc = false

    /// ms-since-epoch of the last input written to the pty (keystrokes, pastes,
    /// queue deliveries — everything funnels through `write`). Seeded with the
    /// spawn time. The idle reaper (juancode-lgq) uses it so a half-typed,
    /// unsubmitted prompt — invisible to the activity detector and the transcript
    /// — still protects the session from being reaped. Guarded by `lock`.
    private var _lastInputMs: Int

    /// ms-since-epoch of the last pty *output* byte, and the cumulative byte count.
    /// The counterpart to `_lastInputMs` for a session nobody is typing at: a
    /// dispatched agent works for hours without a keystroke, so input alone is not
    /// a liveness signal — see `ReapSample.outputBytes`. Guarded by `lock`.
    private var _lastOutputMs: Int
    private var _outputBytes = 0

    /// ms-since-epoch of the last moment the `ActivityDetector` classified this
    /// session as anything other than idle (busy, or waiting on a prompt). The
    /// detector's own state is a snapshot: a turn that starts and finishes between
    /// two reaper sweeps is invisible to `activity`, while this latch records that
    /// it happened. Guarded by `lock`.
    private var _lastBusyMs = 0

    public var meta: SessionMeta { lock.withLock { _meta } }
    public var id: String { lock.withLock { _meta.id } }
    public var isRunning: Bool { lock.withLock { _meta.status == .running } }
    public var activity: SessionActivity { detector.activity }
    /// An agent tool call the CLI opened and hasn't resolved (a Bash run, a
    /// delegated subagent). The idle reaper treats it as "still running something"
    /// no matter what the classified activity says — see
    /// `ActivityDetector.hasPendingToolUse`.
    public var hasPendingToolUse: Bool { detector.hasPendingToolUse }
    public var lastInputMs: Int { lock.withLock { _lastInputMs } }
    /// When the pty last produced output, and how much it has produced in total.
    /// Read together by the reaper as a rate: output the agent is streaming is
    /// work, while a TUI repainting itself is not.
    public var lastOutputMs: Int { lock.withLock { _lastOutputMs } }
    public var outputBytes: Int { lock.withLock { _outputBytes } }
    /// When the detector last saw this session working (or holding a prompt), 0 if
    /// it never has. The reaper reads it so a turn that ran entirely between two
    /// sweeps still restarts the idle streak.
    public var lastBusyMs: Int { lock.withLock { _lastBusyMs } }

    /// The pty child's pid while the session is running, nil once exited. The
    /// idle reaper walks its descendants for the OS-ground-truth idle checks.
    public var childPid: pid_t? {
        lock.withLock { _meta.status == .running ? proc?.pid : nil }
    }

    // MARK: - factories

    /// Start a brand-new conversation. `dispatchId` (an Oracle dispatch's
    /// sidecar-minted UUID) rides onto the persisted meta so lifecycle events can
    /// be correlated back to the dispatch; nil for interactive creates.
    public static func create(
        provider: ProviderId,
        cwd: String,
        cols: Int,
        rows: Int,
        opts: SpawnOptions = SpawnOptions(),
        worktreePath: String? = nil,
        dispatchId: String? = nil,
        env: SessionEnvironment
    ) throws -> Session {
        let spec = Providers.spec(for: provider)
        let now = nowMs()
        let id = UUID().uuidString.lowercased()
        let folder = (cwd as NSString).lastPathComponent
        let meta = SessionMeta(
            id: id,
            provider: provider,
            cwd: cwd,
            title: "\(spec.label) · \(folder.isEmpty ? cwd : folder)",
            status: .running,
            exitCode: nil,
            createdAt: now,
            updatedAt: now,
            // Claude's id is pinned up front; Codex's is discovered post-spawn.
            cliSessionId: spec.pinsSessionId ? id : nil,
            skipPermissions: opts.skipPermissions,
            worktreePath: worktreePath,
            usage: nil,
            dispatchId: dispatchId
        )
        return try Session(meta: meta, args: spec.startArgs(id, opts), cols: cols, rows: rows,
                           isNew: true, spawnMode: "create", env: env)
    }

    /// Revive an exited session by resuming its prior CLI conversation in a fresh
    /// pty, keeping the same juancode id. Requires a captured `cliSessionId`.
    public static func resume(
        _ prev: SessionMeta,
        cols: Int,
        rows: Int,
        priorScrollback: [UInt8] = [],
        env: SessionEnvironment
    ) throws -> Session {
        guard let cliSessionId = prev.cliSessionId else { throw SessionError.notResumable }
        let spec = Providers.spec(for: prev.provider)
        var meta = prev
        meta.status = .running
        meta.exitCode = nil
        meta.dormant = false // waking a reaped session — it's live again
        meta.updatedAt = nowMs()
        let opts = SpawnOptions(skipPermissions: meta.skipPermissions)
        return try Session(meta: meta, args: spec.resumeArgs(cliSessionId, opts), cols: cols, rows: rows,
                           isNew: false, spawnMode: "resume", env: env, seedScrollback: priorScrollback)
    }

    /// Restart an exited session as a brand-new CLI conversation in place, keeping
    /// the same juancode id (and pane/db row). For pinned-id providers (Claude) a
    /// *fresh* CLI session id is pinned so the first completed turn writes a resumable
    /// transcript and future revives can `--resume` it; discovered providers (Codex)
    /// reset to nil so post-spawn discovery recaptures the id. A fresh pin (rather
    /// than reusing the old one) avoids Claude's "session id already in use" error
    /// when a stale transcript for the old id lingers. Used when a session can't be
    /// resumed because it never produced a transcript — booting fresh beats a dead
    /// replay-only pane.
    public static func restartFresh(
        _ prev: SessionMeta,
        cols: Int,
        rows: Int,
        env: SessionEnvironment
    ) throws -> Session {
        let spec = Providers.spec(for: prev.provider)
        var meta = prev
        meta.status = .running
        meta.exitCode = nil
        meta.dormant = false
        meta.updatedAt = nowMs()
        let freshPin = UUID().uuidString.lowercased()
        meta.cliSessionId = spec.pinsSessionId ? freshPin : nil
        let opts = SpawnOptions(skipPermissions: meta.skipPermissions)
        let startId = spec.pinsSessionId ? freshPin : prev.id
        return try Session(meta: meta, args: spec.startArgs(startId, opts), cols: cols, rows: rows,
                           isNew: false, spawnMode: "restartFresh", env: env)
    }

    /// Open an editor (`executable` + `args`, e.g. nvim + `["."]`) rooted in
    /// `parent`'s effective working directory, as a first-class pty session linked
    /// back to `parent`. Reuses the same forkpty path as an agent session so it
    /// renders in the ordinary terminal surface and groups in the sidebar, but is
    /// `.editor` kind — excluded from agent-turn notifications and never persisted.
    public static func editor(
        parent: SessionMeta,
        executable: String,
        args: [String],
        cols: Int,
        rows: Int,
        env: SessionEnvironment
    ) throws -> Session {
        let cwd = parent.effectiveCwd
        let now = nowMs()
        let folder = (cwd as NSString).lastPathComponent
        let editorName = (executable as NSString).lastPathComponent
        let meta = SessionMeta(
            id: UUID().uuidString.lowercased(),
            provider: parent.provider,
            cwd: cwd,
            title: "\(editorName) · \(folder.isEmpty ? cwd : folder)",
            status: .running,
            exitCode: nil,
            createdAt: now,
            updatedAt: now,
            cliSessionId: nil,
            skipPermissions: false,
            worktreePath: parent.worktreePath,
            usage: nil,
            kind: .editor,
            parentSessionId: parent.id
        )
        return try Session(meta: meta, args: args, cols: cols, rows: rows,
                           isNew: true, spawnMode: "editor", env: env,
                           executableOverride: executable, persist: false)
    }

    // MARK: - init

    private init(
        meta: SessionMeta,
        args: [String],
        cols: Int,
        rows: Int,
        isNew: Bool,
        spawnMode: String,
        env: SessionEnvironment,
        seedScrollback: [UInt8] = [],
        executableOverride: String? = nil,
        persist: Bool = true
    ) throws {
        self._meta = meta
        self.env = env
        self.persistEnabled = persist
        self._lastInputMs = nowMs()
        self._lastOutputMs = nowMs()
        self.spec = Providers.spec(for: meta.provider)
        self.scroll = Scrollback(limit: env.scrollbackLimit, seed: seedScrollback)
        self.workQueue = DispatchQueue(label: "juancode.session.\(meta.id)")
        // Bound the parsed-scrollback memory sensibly against the byte-ring cap
        // (~64 bytes/line is a conservative average for wrapped agent output).
        self.terminalModel = SessionTerminalModel(
            cols: cols, rows: rows, scrollbackLines: max(2000, env.scrollbackLimit / 64))
        // A revived session seeds the model with the prior history's replay — the
        // exact byte stream a reattaching client gets, alt-resync prefix included —
        // so the rendered screen shows the prior content, matching remote renders.
        // This must happen HERE: before the pty spawns (no concurrent feed), before
        // the detector exists (a historical footer/prompt never drives activity
        // classification — only live output re-reads the screen), and before the
        // OSC-title listener is registered (a stale OSC title in the history can't
        // fire adoptOscTitle against the restored/manual title).
        let priorReplay = scroll.replay
        if !priorReplay.isEmpty { terminalModel.feed(priorReplay) }

        // The detector classifies off the shared model's rendered screen — no
        // second VT parse. `handleData` feeds the model before the detector so the
        // screen the settle logic re-reads always includes the arming chunk.
        self.detector = ActivityDetector(
            observing: terminalModel,
            onWatchdogSettle: { [weak self] in self?.logEvent("watchdogSettle") }
        ) { [weak self] state, notify in
            self?.emitActivity(state, notify)
        }

        // An agent session is only worth spawning if its CLI actually exists: without
        // this, an uninstalled provider costs the caller the full resolver probe (up to
        // an interactive-shell round trip) and then hands back a live-looking session
        // whose child already `_exit(127)`ed — a black pane with no explanation
        // (juancode-meqj). An editor session brings its own executable, so it keeps the
        // permissive path.
        let command: String
        if let executableOverride {
            command = executableOverride
        } else if let found = env.resolver.resolved(for: meta.provider) {
            command = found
        } else {
            let bare = env.resolver.command(for: meta.provider)
            env.log.log("cliNotFound", sessionId: meta.id, project: meta.cwd,
                        fields: ["provider": meta.provider.rawValue, "command": bare])
            throw SessionError.cliNotFound(provider: meta.provider, command: bare)
        }
        guard let proc = PtyProcess(
            executable: command,
            args: args,
            cwd: meta.cwd,
            cols: cols,
            rows: rows,
            // Only ever non-empty for a knob a CLI exposes solely as an env var
            // (opencode's opt-in bypass); every other spawn inherits `environ` verbatim.
            envOverrides: meta.kind == .agent
                ? spec.spawnEnv(SpawnOptions(skipPermissions: meta.skipPermissions))
                : [:],
            queue: workQueue,
            onData: { [weak self] bytes in self?.handleData(bytes) },
            onExit: { [weak self] code in self?.handleExit(code) }
        ) else {
            env.log.log("spawnFailed", sessionId: meta.id, project: meta.cwd,
                        fields: ["mode": spawnMode])
            throw SessionError.spawnFailed
        }
        self.proc = proc
        // With no live view on this session, the headless model is the only VT the
        // child has — so let it answer the child's device queries (juancode-roi0).
        // An attached pane takes the duty back via `attachLiveView`.
        if Config.answerDetachedDeviceQueries {
            terminalModel.setDeviceQueryResponder { [weak self] response in
                self?.respondToDeviceQuery(response)
            }
        }
        logEvent("spawn", ["mode": spawnMode, "provider": meta.provider.rawValue,
                           "cols": "\(cols)", "rows": "\(rows)"])

        if persist {
            if isNew {
                env.store.insert(meta)
            } else {
                env.store.update(meta, scrollback: scroll.replay)
            }
            // The spawn grid is the width everything the CLI prints from here is
            // parsed at, so record it now rather than waiting for a resize that a
            // headless session may never get (juancode-r5cf).
            recordScrollbackGrid(cols: cols, rows: rows)
        }

        // The transcript-driven machinery below (codex id discovery, title/usage
        // polling, structured activity tail) only makes sense for a real agent CLI.
        // An editor session has no transcript, so it skips all of it.
        if meta.kind == .agent {
            // Codex and opencode have no flag to pin a session id, so discover the one
            // the CLI just created (its rollout file / its own database).
            if !spec.pinsSessionId && meta.cliSessionId == nil {
                captureCliSessionId()
            }

            // Keep the title + usage in sync with the CLI's own transcript.
            startTitleWatch()
            // A CLI that sets its own OSC window title names the session directly —
            // the model parses OSC for free, so adopt it as it changes. Sessions
            // whose CLI never sets one keep the transcript-derived / placeholder
            // title. The listener fires on the workQueue (the feeding thread).
            terminalModel.onTitleChange { [weak self] title in
                self?.adoptOscTitle(title)
            }
            // Preferred activity signal: pulse the detector busy on each batch of agent
            // records the CLI appends to its transcript. The id is read via a getter so
            // Codex (which discovers its id after spawn) starts tailing once it lands. The
            // backlog (`reset: true`) is skipped so a resumed session's replayed prior turns
            // don't spuriously pulse busy at startup — only newly appended records count.
            let stop = env.startActivityTail(
                meta.provider,
                { [weak self] in self?.meta.cliSessionId },
                { [weak self] batch, reset in
                    if !reset { self?.detector.feedStructured(batch) }
                }
            )
            lock.withLock { stopActivityTail = stop }
        }
        // Seed the desired grid with the spawn size and re-assert it once the TUI is
        // up, so a slow-booting CLI that missed early SIGWINCHs still adopts it
        // (juancode-1th.3) — the server-side replacement for per-client retry timers.
        lock.withLock {
            desiredCols = cols
            desiredRows = rows
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.reapplyGridWhenReady()
        }
    }

    /// Invoke and clear the activity-tail stop handle (idempotent).
    private func stopActivityTailIfNeeded() {
        let stop = lock.withLock { () -> (@Sendable () -> Void)? in
            let s = stopActivityTail
            stopActivityTail = nil
            return s
        }
        stop?()
    }

    // MARK: - pty callbacks (on workQueue)

    private func handleData(_ bytes: [UInt8]) {
        let flushNow = lock.withLock { () -> Bool in
            scroll.append(bytes)
            // Liveness for a session nobody types at: when output last arrived and
            // how much of it there has been (the reaper reads the pair as a rate).
            _lastOutputMs = nowMs()
            _outputBytes += bytes.count
            return writeThrottle.onOutput(bytes.count)
        }
        // Parse into the headless model once, here on the workQueue (juancode-a2h) —
        // before the detector, which reads its screen state from this model.
        terminalModel.feed(bytes)
        detector.feed(bytes)
        for l in snapshotOutput() { l(bytes) }
        // Mid-burst crash-safety flush once enough new output has piled up (a
        // continuously streaming session never pauses long enough to trip the
        // trailing debounce), otherwise (re)arm the debounce for the tail.
        if flushNow { enqueuePersist(.scrollbackOnly) }
        schedulePersist()
    }

    /// One-line append to the injected activity log (a no-op by default). The
    /// logger hands off to its own queue, so this is safe on any hot path.
    private func logEvent(_ event: String, _ fields: [String: String] = [:]) {
        let (id, cwd) = lock.withLock { (_meta.id, _meta.cwd) }
        env.log.log(event, sessionId: id, project: cwd, fields: fields)
    }

    private func handleExit(_ code: Int32) {
        logEvent("exit", ["code": "\(code)"])
        lock.withLock {
            _meta.status = .exited
            _meta.exitCode = Int(code)
            _meta.updatedAt = nowMs()
        }
        // Before the reset: it transitions the detector to idle, and an idle
        // transition is what clears the durable mid-turn marker. Erasing it here
        // would erase it on exactly the deaths it exists to describe — the quit that
        // killed a mid-turn agent runs this path for every session, so the marker the
        // next boot reads to offer a Continue was being wiped by the teardown itself.
        lock.withLock { exiting = true }
        detector.reset()
        stopTitleWatch()
        stopActivityTailIfNeeded()
        // One last transcript read to catch a late-generated title / final usage.
        refreshTitleAndUsage()
        persistNow()
        let listeners = lock.withLock { Array(exitListeners.values) }
        for l in listeners { l(Int(code)) }
    }

    private func emitActivity(_ state: SessionActivity, _ notify: Bool) {
        logEvent("activity", ["state": state.rawValue])
        // Latch the non-idle moment: the reaper samples every 90s, so a whole turn
        // can begin and end between two sweeps and leave `activity` reading idle.
        if state != .idle { lock.withLock { _lastBusyMs = nowMs() } }
        for l in lock.withLock({ Array(activityListeners.values) }) { l(state, notify) }
        maybeFlushQueueOnEdge(state)
        maybePersistOnIdleEdge(state)
        maybePersistMidTurn(state)
    }

    /// Keep the store's durable "this agent was working" marker in step with the
    /// busy edge, so a crash (where nothing gets to run) still leaves the next
    /// launch enough to offer a Continue. Only real edges write — the detector
    /// re-evaluates on every keystroke echo — and the write rides the shared persist
    /// queue so the emit path never blocks on sqlite.
    private func maybePersistMidTurn(_ state: SessionActivity) {
        guard persistEnabled else { return }
        let busy = state == .busy
        let changed = lock.withLock { () -> Bool in
            // Once the pty is gone the marker is a record of how the session died,
            // not live state, so the exit path leaves it exactly as the last real
            // edge left it: true for an agent cut off mid-turn, false for one that
            // had already finished.
            guard !exiting else { return false }
            guard persistedMidTurn != busy else { return false }
            persistedMidTurn = busy
            return true
        }
        guard changed else { return }
        let (store, id) = lock.withLock { (env.store, _meta.id) }
        Self.persistQueue.async { store.setMidTurn(id, busy) }
    }

    /// On the edge into idle (a turn boundary), do a full flush so search picks up the
    /// turn's output. No-op unless something new was written since the last full
    /// flush, so a chattery detector flipping idle->busy->idle can't spam full writes.
    ///
    /// Rate-limited by the throttle (juancode-5bwj): an agent crosses this edge once
    /// per tool call, and a reindex re-tokenizes the whole ring, so edges arriving
    /// inside the window arm a single deferred flush instead of running one each. The
    /// deferral is what keeps it correct — a session that goes idle and stays idle
    /// still indexes its last turn, just a few seconds later.
    private func maybePersistOnIdleEdge(_ state: SessionActivity) {
        let decision = lock.withLock { () -> ScrollbackWriteThrottle.FullFlushDecision in
            let was = prevPersistActivity
            prevPersistActivity = state
            guard state == .idle, was != nil, was != .idle else { return .skip }
            return writeThrottle.fullFlushDecision(nowMs: nowMs())
        }
        switch decision {
        case .skip: break
        case .now: enqueuePersist(.full)
        case .after(let ms): scheduleDeferredFullFlush(afterMs: ms)
        }
    }

    /// Arm the one deferred full flush for this session, replacing any already armed
    /// (later edges inside the same window are covered by the pending one — it reads
    /// the ring when it runs). Re-checks the throttle on wake so an intervening flush
    /// (an exit, a threshold write) turns this into a no-op.
    private func scheduleDeferredFullFlush(afterMs: Int) {
        let gen = lock.withLock { () -> Int in
            deferredFullGeneration += 1
            return deferredFullGeneration
        }
        workQueue.asyncAfter(deadline: .now() + .milliseconds(afterMs)) { [weak self] in
            guard let self else { return }
            let due = self.lock.withLock { () -> Bool in
                guard gen == self.deferredFullGeneration else { return false }
                return self.writeThrottle.fullFlushDecision(nowMs: nowMs()) == .now
            }
            if due { self.enqueuePersist(.full) }
        }
    }

    // MARK: - input / lifecycle

    public func write(_ bytes: [UInt8]) {
        lock.withLock { _lastInputMs = nowMs() }
        if isRunning { proc?.write(bytes) }
    }

    public func write(_ text: String) {
        write(Array(text.utf8))
    }

    /// A device-query reply from the headless model, on its way to the child. Not
    /// `write`: the terminal answering a question the child asked is not the user
    /// typing, so it must not move `lastInputMs` — the reaper reads that as "someone
    /// is here", and a TUI that polls the cursor position would keep an abandoned
    /// session looking attended forever.
    private func respondToDeviceQuery(_ response: [UInt8]) {
        guard isRunning, !response.isEmpty else { return }
        proc?.write(response)
    }

    /// Announce that a live view is attached to this session and answers the child's
    /// VT device queries itself, so the headless model stops answering them
    /// (juancode-roi0). Release the returned handle when the view detaches — a
    /// pool-hidden pane that stopped feeding counts as detached, since its surface no
    /// longer sees the queries.
    ///
    /// Claim BEFORE subscribing, release AFTER cancelling: the overlap costs at worst
    /// an unanswered query in the chunk that straddles the attach, and the child
    /// re-asks. The reverse order would let one chunk be answered twice, which lands
    /// in the pty as garbage keystrokes.
    @discardableResult
    public func attachLiveView() -> Cancel {
        terminalModel.claimDeviceQueries()
    }

    // MARK: - seeding a fresh session (autoSubmit)

    /// Tunables for the verified initial-prompt delivery in `autoSubmit`.
    private enum Seed {
        /// Cap on waiting for the TUI to settle before pasting (MCP loading on
        /// startup can be slow); we paste anyway once it elapses.
        static let readyMaxMs = 45_000
        static let readyPollMs = 200
        /// Per-attempt budget to confirm the paste landed in the input box.
        static let landMs = 2_000
        /// Total budget for the paste to land, re-pasting every `landMs`. Generous so
        /// an input box that only becomes interactive several seconds after the screen
        /// first looks stable (concurrent spawns, slow MCP startup) is still caught,
        /// instead of giving up after a couple of tries.
        static let landDeadlineMs = 24_000
        /// Per-attempt budget to confirm the Enter submitted (agent went busy or
        /// the prompt left the input box).
        static let submitMs = 4_000
        /// Settle gap between the bracketed-paste end (`ESC[201~`) and the
        /// submitting Enter, so the CR never races the still-open paste and get
        /// swallowed as a literal newline. Mirrors `pasteAndSubmit`'s delay; the
        /// symptom without it shows up when the laptop is locked (App Nap
        /// coalesces the land-poll to zero, so the CR would fire instantly).
        static let submitSettleMs = 200
        static let pollMs = 150
        static let maxAttempts = 3
        /// Rows of the bottom screen region treated as the input-box area.
        static let inputRows = 16
    }

    /// Tunables for the server-owned desired-grid re-apply (juancode-1th.3). Mirrors
    /// the `GRID` block in `apps/server/src/session.ts`.
    private enum GridReapply {
        /// Settle-check rounds across the boot window; the nudge fires at most once,
        /// on the first round whose screen genuinely settles.
        static let attempts = 3
        /// Per-round budget for the TUI to settle (stable frames).
        static let settleMaxMs = 8_000
        static let settlePollMs = 200
        /// Gap between the `rows-1` nudge and the real `rows` (a genuine size change).
        static let nudgeMs = 60
    }

    /// Seed a fresh session with an initial prompt and **verify** it was actually
    /// delivered, retrying on failure and reporting the outcome via `onResult`
    /// instead of leaving the session silently idle with an unsent prompt.
    ///
    /// The old approach fired on the *first* output byte then pasted blind after a
    /// fixed delay — but the first byte is the startup banner / MCP-loading chatter,
    /// emitted seconds before the input box is in raw mode, so the paste could land
    /// nowhere and the prompt would just rot in the box. Instead we:
    ///   1. wait for the screen to *settle* (stable frames) so the input box is up,
    ///   2. paste (bracketed `ESC[200~ … ESC[201~`) and confirm a signature of the
    ///      prompt appears in the input-box region, re-pasting if it didn't,
    ///   3. send a lone Enter and confirm submission — the agent goes busy or the
    ///      prompt leaves the box — re-sending Enter if it didn't.
    /// The bracketed-paste-then-separate-Enter split is still essential: a
    /// `"\(text)\r"` burst makes the CLI read the chunk as a paste and keep the CR
    /// as a literal newline, leaving the prompt unsent.
    public func autoSubmit(_ text: String, onResult: (@Sendable (AutoSubmitOutcome) -> Void)? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { onResult?(.submitted); return }
        logEvent("autoSubmit", ["chars": "\(trimmed.count)"])
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { onResult?(.failed(reason: "session was released")); return }
            let outcome = await self.deliverSeed(trimmed)
            switch outcome {
            case .submitted:
                self.logEvent("seedResult", ["outcome": "submitted"])
            case let .failed(reason):
                self.logEvent("seedResult", ["outcome": "failed", "reason": reason])
            }
            onResult?(outcome)
        }
    }

    /// The verified delivery state machine for `autoSubmit`. Runs off the main
    /// actor; every collaborator it touches (`write`, `isRunning`, `detector`) is
    /// thread-safe.
    private func deliverSeed(_ trimmed: String) async -> AutoSubmitOutcome {
        // Keep App Nap from throttling the settle/land/submit timers while the
        // laptop is locked or the app is occluded — coalesced `Task.sleep`s
        // collapse the paste→Enter gap and the CR gets eaten as a newline, so
        // the prompt lands but never submits.
        let activityToken = ProcessInfo.processInfo.beginActivity(
            options: .userInitiated, reason: "Delivering initial prompt to a fresh session")
        defer { ProcessInfo.processInfo.endActivity(activityToken) }

        let signature = InitialPromptDelivery.signature(for: trimmed)

        // 1) Wait for the TUI to settle so the input box exists before we paste.
        let settled = await waitForStableScreen(maxMs: Seed.readyMaxMs, pollMs: Seed.readyPollMs)
        logEvent("seedSettle", ["settled": "\(settled)"])
        guard isRunning else { return .failed(reason: "session exited during startup") }

        // A fresh session that's already working (self-started) needs no seeding.
        // Checked once, up front only: our own paste churn below can flip the
        // detector to busy, and treating that as "submitted" used to short-circuit
        // out before the Enter — leaving the prompt sitting unsent in the box.
        if activity == .busy { return .submitted }

        // Re-assert the pane's real grid now, while the screen is idle and the input
        // box is up. A seeded session (tracked PRs auto-submit at spawn) starts
        // streaming right after this and never goes idle again, so the server-side
        // `reapplyGridWhenReady` gives up on the busy screen — leaving the pty stuck at
        // its narrow boot grid if Claude missed the local pane's early SIGWINCH (the
        // "tracked PR terminal opens narrow" bug). This settle point is the one safe
        // moment for a genuine size re-assert before the seed response floods in; by now
        // the local pane has set `desiredCols/Rows` to the true on-screen width.
        nudgeReapply()

        // 2) Paste, then confirm the prompt actually landed on screen.
        // `waitForStableScreen` can report "settled" on an early partial paint — the
        // banner is up but the input box isn't interactive yet — especially when
        // several sessions spawn at once and contend for CPU. So don't give up after
        // a fixed few tries: keep re-pasting until it lands or a generous deadline
        // passes, so a box that only becomes ready seconds later is still caught.
        // Only re-paste while nothing has landed: a tall multi-line seed renders as
        // literal text taller than the input box, and stacking duplicate copies
        // pushes its first line (the signature) off-screen — which is what defeated
        // detection and left several unsent copies in the box.
        var landed = false
        var elapsedMs = 0
        var pasteAttempt = 0
        while elapsedMs < Seed.landDeadlineMs {
            guard isRunning else { return .failed(reason: "session exited before the prompt was typed") }
            if seedLanded(signature) { landed = true; break }
            pasteAttempt += 1
            logEvent("seedPaste", ["attempt": "\(pasteAttempt)"])
            paste(trimmed)
            landed = await waitUntil(maxMs: Seed.landMs, pollMs: Seed.pollMs) { self.seedLanded(signature) }
            if landed { break }
            elapsedMs += Seed.landMs
        }
        guard landed else {
            return .failed(
                reason: "the prompt never appeared on screen after \(Seed.landDeadlineMs / 1000)s")
        }

        // 3) Submit, then confirm it went through (agent busy, or the box cleared).
        // Let the paste-end sequence settle before the CR so the CLI is out of
        // paste mode and reads the Enter as submit, not a literal newline.
        await Nap.duration(.milliseconds(Seed.submitSettleMs))
        for attempt in 0..<Seed.maxAttempts {
            guard isRunning else { return .failed(reason: "session exited before the prompt was submitted") }
            logEvent("seedEnter", ["attempt": "\(attempt + 1)"])
            write("\r")
            let submitted = await waitUntil(maxMs: Seed.submitMs, pollMs: Seed.pollMs) {
                self.activity == .busy
                    || (!self.inputBoxContains(signature) && !self.inputBoxShowsCollapsedPaste())
            }
            if submitted { return .submitted }
        }
        return .failed(reason: "the prompt stayed in the input box; it was never submitted")
    }

    /// True if the prompt `signature` is currently visible in the input-box region.
    /// Empty signature (all-whitespace prompt) is treated as "present" so delivery
    /// of a content-free seed doesn't loop — though `autoSubmit` rejects those up front.
    private func inputBoxContains(_ signature: String) -> Bool {
        guard !signature.isEmpty else { return true }
        return InitialPromptDelivery.region(terminalModel.bottomText(Seed.inputRows),
                                            contains: signature)
    }

    /// True if the input-box region shows a collapsed-paste chip (Claude renders one
    /// for a large/multi-line paste in place of the literal text), which the seed
    /// loop treats as the paste having landed. See `InitialPromptDelivery`.
    private func inputBoxShowsCollapsedPaste() -> Bool {
        InitialPromptDelivery.regionShowsCollapsedPaste(terminalModel.bottomText(Seed.inputRows))
    }

    /// True once the seed is detectably on screen — its `signature` or a collapsed-
    /// paste chip, searched across the *whole* visible screen rather than only the
    /// input-box footer. A tall multi-line seed renders as literal text taller than
    /// the footer, so its first line (the signature) scrolls above the bottom rows;
    /// scoping the land check to the footer missed it and the Enter was never sent.
    /// Safe to search the whole screen here because a freshly settled session shows
    /// only the banner + empty box. Submission is still confirmed against the footer
    /// (see `deliverSeed`), where "the prompt left the box" is the right signal.
    private func seedLanded(_ signature: String) -> Bool {
        let screen = terminalModel.visibleText()
        return InitialPromptDelivery.region(screen, contains: signature)
            || InitialPromptDelivery.regionShowsCollapsedPaste(screen)
    }

    /// Poll until the rendered screen stops changing (two identical, non-empty
    /// frames `pollMs` apart) or `maxMs` elapses — a CLI-agnostic "TUI is ready"
    /// signal that replaces trusting the first output byte. Returns whether the
    /// screen actually settled (false = it was still changing at `maxMs`), so a
    /// caller can tell "ready" from "busy streaming" and avoid disturbing the
    /// latter.
    @discardableResult
    private func waitForStableScreen(maxMs: Int, pollMs: Int) async -> Bool {
        var elapsed = 0
        var prev = terminalModel.visibleText()
        while elapsed < maxMs {
            await Nap.duration(.milliseconds(pollMs))
            elapsed += pollMs
            let cur = terminalModel.visibleText()
            if !cur.isEmpty && cur == prev { return true }
            prev = cur
        }
        return false
    }

    /// Poll `cond` every `pollMs` until it's true or `maxMs` elapses; returns whether
    /// it became true.
    private func waitUntil(maxMs: Int, pollMs: Int, _ cond: @escaping @Sendable () -> Bool) async -> Bool {
        if cond() { return true }
        var elapsed = 0
        while elapsed < maxMs {
            await Nap.duration(.milliseconds(pollMs))
            elapsed += pollMs
            if cond() { return true }
        }
        return false
    }

    /// Paste `text` and submit it into an **already-live** session whose TUI is
    /// up, without waiting for output first. `autoSubmit` waits for the startup
    /// render before pasting; that listener never fires for a session that's
    /// idle (agent done, TUI static, no new output), so a mid-session injection
    /// — e.g. the PR-tracker pushing a follow-up prompt — must paste straight
    /// away. Same bracketed-paste + separate-Enter delivery: writing
    /// `"\(text)\r"` in one burst lets the CLI misread the chunk as a paste and
    /// keep the CR as a literal newline, leaving the prompt unsent in the box.
    public func submit(_ text: String, onResult: (@Sendable (PasteOutcome) -> Void)? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { onResult?(.delivered); return }
        deliverPaste(trimmed, submit: true, onResult: onResult)
    }

    /// Insert `text` into an already-live session's prompt **without** submitting
    /// — a bracketed paste with no trailing Enter, so the user can review/edit it
    /// before sending. Used by the ⌘K prompt-template palette's "insert" action
    /// (juancode-2vd) and the batched review submission. `submit` is the same
    /// delivery plus the separate Enter. `onResult` reports oversize rejection /
    /// mid-paste abort so the caller can surface it.
    public func insert(_ text: String, onResult: (@Sendable (PasteOutcome) -> Void)? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { onResult?(.delivered); return }
        deliverPaste(trimmed, submit: false, onResult: onResult)
    }

    /// Tunables for chunked programmatic paste delivery (`PasteEngine`).
    private enum Paste {
        /// Settle gap between the paste and the submitting Enter, so the CR isn't
        /// swallowed as a literal newline inside a still-open paste. Mirrors the
        /// seed path's `submitSettleMs`.
        static let submitSettleMs = 150
        /// Per-chunk write budget. A chunk that doesn't flush within this (child
        /// wedged, pty buffer stuck) aborts the operation loudly instead of hanging
        /// the caller forever.
        static let chunkTimeoutMs = 5_000
    }

    /// Program-aware paste policy for this session (bracketed iff the CLI reads
    /// bracketed-paste markers).
    private var pastePolicy: PasteEngine.Policy {
        var policy = PasteEngine.Policy.agentPrompt
        policy.bracketed = spec.bracketedPaste
        return policy
    }

    /// Plan `text` through the `PasteEngine`, then deliver its chunks serially with
    /// backpressure and a per-chunk timeout. Over-size text is rejected up front; a
    /// session that dies (or a chunk that stalls) mid-paste aborts loudly via
    /// `onResult` rather than silently wedging the TUI. Delivery runs off the main
    /// thread; every collaborator it touches is thread-safe.
    private func deliverPaste(_ text: String, submit: Bool, onResult: (@Sendable (PasteOutcome) -> Void)?) {
        switch PasteEngine.plan(text, policy: pastePolicy) {
        case .reject(let reason):
            onResult?(.rejected(reason: reason))
        case .deliver(let chunks):
            guard !chunks.isEmpty else { onResult?(.delivered); return }
            guard isRunning else { onResult?(.aborted(reason: "session isn't running")); return }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { onResult?(.aborted(reason: "session was released")); return }
                // Evaluate the delivery FIRST, then report it. Writing it as
                // `onResult?(runPasteDelivery(...))` short-circuits the whole
                // expression when `onResult` is nil — Swift never evaluates the
                // argument — so a fire-and-forget paste (seed/queue flush, which pass
                // no callback) would never actually deliver.
                let outcome = self.runPasteDelivery(chunks: chunks, submit: submit)
                onResult?(outcome)
            }
        }
    }

    /// Write `chunks` one at a time, waiting for each to flush before the next
    /// (backpressure), then optionally send the submitting Enter after a settle
    /// gap. Blocks its background thread on a per-chunk semaphore; a stall past
    /// `chunkTimeoutMs` or a dead session returns `.aborted`.
    private func runPasteDelivery(chunks: [[UInt8]], submit: Bool) -> PasteOutcome {
        for chunk in chunks {
            guard isRunning, let proc else { return .aborted(reason: "session exited during paste") }
            let sem = DispatchSemaphore(value: 0)
            let ok = FlagBox()
            proc.write(chunk) { flushed in
                ok.value = flushed
                sem.signal()
            }
            if sem.wait(timeout: .now() + .milliseconds(Paste.chunkTimeoutMs)) == .timedOut {
                return .aborted(reason: "paste stalled — a chunk didn't flush within \(Paste.chunkTimeoutMs)ms")
            }
            guard ok.value else { return .aborted(reason: "the pty rejected the paste (session may be exiting)") }
        }
        if submit {
            guard isRunning else { return .aborted(reason: "session exited before the paste was submitted") }
            Thread.sleep(forTimeInterval: Double(Paste.submitSettleMs) / 1000)
            guard isRunning else { return .aborted(reason: "session exited before the paste was submitted") }
            write([0x0D]) // carriage return submits
        }
        return .delivered
    }

    /// Write `trimmed` as a bracketed paste (`ESC[200~ … ESC[201~`) without the
    /// submitting Enter — `autoSubmit` pastes, verifies it landed, then submits
    /// separately. Fire-and-forget; the seed loop verifies the landing itself.
    private func paste(_ trimmed: String) {
        deliverPaste(trimmed, submit: false, onResult: nil)
    }

    // MARK: - outbound message queue (oracle-cj3 / juancode-r82)

    /// Tunables for delivering queued messages on an idle transition. Mirrors the
    /// `QUEUE` constants in `apps/server/src/session.ts`.
    private enum Queue {
        /// How long to confirm a delivered message took (the agent went busy).
        static let acceptMs = 4_000
        static let pollMs = 120
        /// Backoff before a failed pass re-kicks itself, holding at the last step.
        /// Never capped: a session that is already idle and stays idle produces no
        /// edge, so a chain that gave up would strand the message. A retry never
        /// re-pastes (`pastedQueuedId`), so holding at 10s costs one footer read.
        static let retryBackoffMs = [3_000, 6_000, 10_000]
    }

    /// Tunable per-session only so tests can exercise land-budget expiry without waiting
    /// out the full production window.
    var queueAcceptMs = Queue.acceptMs

    /// The wait before retry number `attempt` (1-based) of the same message.
    static func queueRetryDelayMs(attempt: Int) -> Int {
        let steps = Queue.retryBackoffMs
        return steps[min(max(attempt, 1), steps.count) - 1]
    }

    /// Nudge the queue when a message is added while the session is already idle —
    /// otherwise the next message would wait for an activity edge that never comes.
    /// Safe to call any time; it no-ops unless idle with something to deliver.
    public func kickQueue() {
        if isRunning && activity == .idle { startFlushQueue() }
    }

    /// Fire the queue flush only on a real transition *into* idle (turn boundary).
    private func maybeFlushQueueOnEdge(_ state: SessionActivity) {
        let was: SessionActivity? = lock.withLock {
            let prev = prevQueueActivity
            prevQueueActivity = state
            return prev
        }
        if state == .idle && was != nil && was != .idle { startFlushQueue() }
    }

    /// Run the flush off the main actor; every collaborator it touches is thread-safe.
    private func startFlushQueue() {
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.flushQueue()
        }
    }

    /// Deliver queued messages one at a time while the session sits idle. Each is
    /// sent with the seed path's verified bracketed-paste-then-Enter (`deliverQueued`).
    /// We pop a message only once we've confirmed it submitted; that also ends this
    /// pass — the agent finishing the turn fires the next idle edge, which delivers
    /// the next message in order. A stalled delivery is left queued and retried on a
    /// backed-off beat (`armQueueRetry`) rather than spun on or abandoned.
    private func flushQueue() async {
        let claimed = lock.withLock { () -> Bool in
            if flushingQueue { return false }
            flushingQueue = true
            return true
        }
        guard claimed else { return }
        defer { lock.withLock { flushingQueue = false } }

        guard isRunning, let item = env.messageQueue.peek(id) else { return }
        // The beat or edge that started this checked idle a scheduling hop ago. A
        // session that has since gone busy will usually hand us an idle edge, but
        // "usually" is how a message got stranded, so the beat is armed either way.
        guard activity == .idle else {
            armQueueRetry(for: item.id)
            return
        }
        // Drop the message only once it verifiably submitted; otherwise leave it
        // queued and arm the next beat.
        let startedMs = nowMs()
        let delivered = await deliverQueued(item)
        let attempt = lock.withLock { queuedRetryId == item.id ? queuedRetries + 1 : 1 }
        logEvent("queuedResult", [
            "delivered": "\(delivered)", "chars": "\(item.text.count)",
            "attempt": "\(attempt)", "ms": "\(nowMs() - startedMs)",
        ])
        if delivered {
            env.messageQueue.remove(id, item.id)
        } else {
            armQueueRetry(for: item.id)
        }
    }

    /// Schedule the next delivery beat for `messageId`, backing off per message.
    /// "Retried on the next idle edge" is only true while edges keep arriving: a
    /// session that is already idle and stays idle produces none. At most one beat
    /// is outstanding, so arming from every non-delivery path cannot fan out.
    private func armQueueRetry(for messageId: String) {
        let delayMs: Int? = lock.withLock {
            if queuedRetryId != messageId {
                queuedRetryId = messageId
                queuedRetries = 0
            }
            guard !queueBeatArmed else { return nil }
            queueBeatArmed = true
            queuedRetries += 1
            return Self.queueRetryDelayMs(attempt: queuedRetries)
        }
        guard let delayMs else { return }
        Task.detached(priority: .utility) { [weak self] in
            await Nap.duration(.milliseconds(delayMs))
            self?.queueBeat()
        }
    }

    /// One retry beat. Unlike `kickQueue` it never ends the chain while there is
    /// still a message to deliver: a session that is not idle yet gets the next beat.
    private func queueBeat() {
        lock.withLock { queueBeatArmed = false }
        guard isRunning, let item = env.messageQueue.peek(id) else { return }
        if activity == .idle {
            startFlushQueue()
        } else {
            armQueueRetry(for: item.id)
        }
    }

    /// Forget the pasted-but-unsubmitted payload. Call under `lock`.
    private func clearQueuedPasteLocked() {
        pastedQueuedId = nil
        pastedQueuedFooter = nil
        queuedRetryId = nil
        queuedRetries = 0
    }

    /// Paste one queued message and verify it submitted — the seed path's
    /// land-then-verified-Enter, minus the startup settle (the session is already
    /// live and idle). A blind paste + single CR loses the Enter whenever the CLI
    /// is still digesting a long paste (the CR lands as a literal newline), so the
    /// message sits in the box unsent and the queue's retry stacks a duplicate on
    /// the next idle edge. Returns whether the message went through (agent busy,
    /// or the prompt left the box).
    ///
    /// Unlike the seed, the land check stays scoped to the input-box footer. This
    /// runs mid-session against a screen full of transcript where the message text
    /// may already be visible — the user typed it earlier, the agent quoted it back,
    /// a previous failed delivery left it in the history — so a whole-screen match
    /// would report landed off that stale text. What the footer scope costs is the
    /// head signature (a paste taller than those rows pushes its first line above
    /// them), so we match the payload's tail too, which is exactly what the footer
    /// holds, and require the footer to have changed since before the paste.
    private func deliverQueued(_ item: QueuedMessage) async -> Bool {
        let head = InitialPromptDelivery.signature(for: item.text)
        let tail = Self.tailSignature(for: item.text)

        // Sampled *before* the paste, never after: pasting a long message makes the
        // CLI repaint its working footer, and reading that churn as "the agent took
        // the turn" is what skipped the Enter and left the message unsent. A session
        // that is genuinely working isn't ours to paste into either, so leave the
        // message queued for the next idle edge.
        guard activity != .busy else { return false }

        // A retry for a message that is already sitting in the box sends the Enter
        // again instead of re-pasting; re-pasting is what stacked duplicate copies.
        let before: FooterSnapshot
        if let pasted = lock.withLock({ pastedQueuedId == item.id ? pastedQueuedFooter : nil }) {
            before = pasted
        } else {
            before = footerSnapshot()
            logEvent("queuedPaste", ["chars": "\(item.text.count)"])
            // Report what the write did rather than firing and forgetting: a stalled
            // delivery otherwise leaves no record of whether we even got the bytes out.
            // Note this says the pty ACCEPTED them — a tty whose input queue is full
            // drops the rest below this layer and still reports a clean write, which is
            // exactly what juancode-xfbr turned out to be.
            let pastedAtMs = nowMs()
            deliverPaste(item.text, submit: false) { [weak self] outcome in
                self?.logEvent("queuedPasteWrote", [
                    "outcome": "\(outcome)", "ms": "\(nowMs() - pastedAtMs)",
                ])
            }
            // Recorded here rather than after the land check below, because the write
            // has already happened: a CLI whose echo is slower than `acceptMs` fails
            // this pass with the payload sitting in the child's box, and a retry that
            // did not know it had pasted would send a second copy. An unconfirmed
            // paste leaves the message queued; it never earns a blind re-paste.
            lock.withLock {
                pastedQueuedId = item.id
                pastedQueuedFooter = before
            }
        }
        _ = await waitUntil(maxMs: queueAcceptMs, pollMs: Queue.pollMs) {
            !self.isRunning || self.queuedLanded(head: head, tail: tail, before: before)
        }
        guard isRunning, queuedLanded(head: head, tail: tail, before: before) else { return false }

        await Nap.duration(.milliseconds(Seed.submitSettleMs))
        for attempt in 0..<Seed.maxAttempts {
            guard isRunning else { return false }
            logEvent("queuedEnter", ["attempt": "\(attempt + 1)"])
            write("\r")
            let submitted = await waitUntil(maxMs: Seed.submitMs, pollMs: Seed.pollMs) {
                self.activity == .busy
                    || !Self.footerHoldsQueued(self.footerSnapshot().text, head: head, tail: tail)
            }
            if submitted {
                lock.withLock { clearQueuedPasteLocked() }
                return true
            }
        }
        return false
    }

    /// The input-box footer as the queued land check compares it: its normalized text
    /// plus the grid it was rendered at. `bottomText` is a window on the bottom rows,
    /// so a resize re-frames that window and every row in it appears to change — the
    /// boot-time grid nudge on its own would otherwise read as "the paste landed".
    struct FooterSnapshot {
        let text: String
        let cols: Int
        let rows: Int
    }

    private func footerSnapshot() -> FooterSnapshot {
        FooterSnapshot(text: InitialPromptDelivery.normalize(terminalModel.bottomText(Seed.inputRows)),
                       cols: terminalModel.cols, rows: terminalModel.rows)
    }

    /// Whether `footer` shows the queued payload at all: its head or tail signature,
    /// or the collapsed-paste chip Claude renders instead of the literal text. Used
    /// bare to confirm submission ("the message left the box").
    static func footerHoldsQueued(_ footer: String, head: String, tail: String) -> Bool {
        InitialPromptDelivery.region(footer, contains: head)
            || InitialPromptDelivery.region(footer, contains: tail)
            || InitialPromptDelivery.regionShowsCollapsedPaste(footer)
    }

    /// Whether the footer shows the payload *because of the paste we just sent*: it
    /// must hold a signature and also differ from `before`, the pre-paste snapshot.
    /// Text that was already on those rows — an earlier copy of the message in the
    /// transcript, the user's own typing, a previous failed delivery — otherwise
    /// passes for this delivery, and the Enter then goes into a box the paste never
    /// reached.
    ///
    /// A grid change makes the two texts incomparable (the window re-frames and every
    /// row differs), and it may never change back, so waiting for it pinned the
    /// message forever. What does survive the reflow is whether `before` held the
    /// payload at all: if it did not, the payload now on screen can only be the paste.
    /// If it did, a changed grid leaves nothing that separates the paste from the old
    /// copy, and the message waits for the grid to come back.
    private func queuedLanded(head: String, tail: String, before: FooterSnapshot) -> Bool {
        Self.queuedLanded(now: footerSnapshot(), before: before, head: head, tail: tail)
    }

    static func queuedLanded(now: FooterSnapshot, before: FooterSnapshot, head: String, tail: String) -> Bool {
        guard footerHoldsQueued(now.text, head: head, tail: tail) else { return false }
        if now.cols == before.cols, now.rows == before.rows { return now.text != before.text }
        return !footerHoldsQueued(before.text, head: head, tail: tail)
    }

    /// `InitialPromptDelivery.signature(for:)` taken from the *end* of the payload.
    /// A tall paste pushes its first line above the input-box footer while its last
    /// line is exactly what those bottom rows hold, so the tail is the signature that
    /// survives a footer-scoped land check.
    static func tailSignature(for text: String, maxLen: Int = 24) -> String {
        let lastLine = text
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let lastLine else { return "" }
        return String(InitialPromptDelivery.normalize(String(lastLine)).prefix(maxLen))
    }

    /// Resize the pty grid. Returns whether the grid reached the live pty (false
    /// when the session isn't running yet — the resize is then dropped and a
    /// sequenced remote client can re-assert it, juancode-uz6).
    @discardableResult
    public func resize(cols: Int, rows: Int) -> Bool {
        let applied = isRunning ? (proc?.resize(cols: cols, rows: rows) ?? false) : false
        terminalModel.resize(cols: cols, rows: rows)
        recordScrollbackGrid(cols: cols, rows: rows)
        return applied
    }

    /// Keep the store's record of the grid the retained scrollback was parsed at in
    /// step with the model (juancode-r5cf). On the grid's own edge, never per flush:
    /// the bytes move constantly and the grid almost never does, and a client that
    /// attaches after the pty is gone can only replay that log at the width it was
    /// produced for.
    private func recordScrollbackGrid(cols: Int, rows: Int) {
        guard persistEnabled, cols > 0, rows > 0 else { return }
        let changed = lock.withLock { () -> Bool in
            guard persistedGrid?.cols != cols || persistedGrid?.rows != rows else { return false }
            persistedGrid = (cols, rows)
            return true
        }
        guard changed else { return }
        let id = meta.id
        Self.persistQueue.async { [weak self] in
            self?.env.store.setScrollbackGrid(id, cols: cols, rows: rows)
        }
    }

    /// Arbitrated grid resize for a specific client (juancode-1th.1). Only the
    /// *controlling* owner may write the shared pty grid; a non-owner's request is
    /// denied so the CLI TUI never flaps between two viewers' sizes. `applied` is
    /// whether the grid reached a live pty (as `resize`); `denied` is true when
    /// another client owns the grid — the caller renders the pty's actual grid
    /// as-is, and the `resizeAck.denied` flag tells its tracker to stop retrying.
    public func resizeGrid(owner: String, cols: Int, rows: Int) -> (applied: Bool, denied: Bool) {
        guard grid.request(owner) else { return (applied: false, denied: true) }
        // Remember the controlling owner's grid so the server can re-assert it if
        // this resize raced the CLI's SIGWINCH-handler install (juancode-1th.3).
        if cols > 0, rows > 0 {
            lock.withLock {
                desiredCols = cols
                desiredRows = rows
            }
        }
        let applied = resize(cols: cols, rows: rows)
        emitGridChange(owner: owner, cols: cols, rows: rows)
        return (applied: applied, denied: false)
    }

    /// Grid resize from the in-process local view (the native app's own terminal),
    /// which preempts remote viewers per the "native is the primary surface"
    /// policy (juancode-1th.1). Returns whether the grid reached a live pty.
    @discardableResult
    public func resizeLocal(cols: Int, rows: Int) -> Bool {
        resizeGrid(owner: GridArbiter.localOwner, cols: cols, rows: rows).applied
    }

    /// The grid the live pty has actually applied (`TIOCGWINSZ` readback), or nil
    /// when the session isn't running. A client compares this against its surface
    /// grid to repair only on true drift — verifying beats re-sending blindly,
    /// because every forced SIGWINCH makes the CLI's TUI repaint for nothing.
    public func appliedGrid() -> (cols: Int, rows: Int)? {
        isRunning ? proc?.currentGrid() : nil
    }

    /// Release this session's grid ownership held by `owner` — its client
    /// disconnected, or (for the local view) its terminal was torn down — so the
    /// next client's resize can take over the grid (juancode-1th.1). No-op if
    /// `owner` isn't the current owner.
    public func releaseGrid(owner: String) {
        guard grid.release(owner) else { return }
        let (cols, rows) = lock.withLock { (desiredCols, desiredRows) }
        emitGridChange(owner: nil, cols: cols, rows: rows)
    }

    /// The client currently controlling this session's pty grid
    /// (`GridArbiter.current`), or nil when unclaimed. `GridArbiter.localOwner`
    /// is the native app's own pane; anything else is a remote viewer.
    public func gridOwner() -> String? {
        grid.current
    }

    /// True while a remote viewer (web / phone) owns the pty grid — the native
    /// pane should render at the remote grid instead of fighting for ownership
    /// (juancode-slz); the UI layer can surface "remote is driving" from this
    /// (juancode-2t4).
    public var isGridRemotelyOwned: Bool {
        RemoteGridFit.isRemote(owner: grid.current)
    }

    /// Re-assert the desired grid once the TUI is up (juancode-1th.3). A CLI that
    /// installs its SIGWINCH handler late (slow MCP load) can miss a resize that
    /// landed during boot; once the screen settles, one genuine SIGWINCH makes it
    /// re-read the size — and one is enough, a settled TUI is fully initialized.
    /// The nudge fires ONLY on a genuinely settled screen: forcing it into a CLI
    /// that's actively streaming (resumed mid-turn, auto-submitted prompt) makes
    /// the TUI full-redraw twice mid-stream and lands mis-rendered frames in
    /// scrollback permanently — the "terminal garbles without any resize" bug. If
    /// the screen never settles across the rounds, skip entirely: a streaming CLI
    /// is demonstrably rendering, and any later real client resize re-asserts the
    /// grid anyway. Runs server-side so no client needs its own retry timers.
    private func reapplyGridWhenReady() async {
        for _ in 0..<GridReapply.attempts {
            let settled = await waitForStableScreen(maxMs: GridReapply.settleMaxMs,
                                                    pollMs: GridReapply.settlePollMs)
            guard isRunning else { break }
            if settled {
                nudgeReapply(then: { [weak self] in self?.markBootGridSettled() })
                return
            }
        }
        markBootGridSettled()
    }

    /// Push the desired grid to the pty as a `rows-1` → `rows` pair: a genuine size
    /// change forces a SIGWINCH the settled CLI can't miss, where re-sending the
    /// same size can be a no-op. No-op until a desired grid is known / the pty is
    /// live. `then` runs once the pair is fully written (or was skipped), on the
    /// work queue that wrote it.
    private func nudgeReapply(then: (@Sendable () -> Void)? = nil) {
        let (cols, rows) = lock.withLock { (desiredCols, desiredRows) }
        guard isRunning, cols > 0, rows > 0 else { then?(); return }
        _ = resize(cols: cols, rows: rows > 2 ? rows - 1 : rows + 1)
        let workQueue = self.workQueue
        workQueue.asyncAfter(deadline: .now() + .milliseconds(GridReapply.nudgeMs)) { [weak self] in
            defer { then?() }
            guard let self, self.isRunning else { return }
            _ = self.resize(cols: cols, rows: rows)
        }
    }

    /// True once the boot grid re-apply is over: either its nudge has written both
    /// halves of the `rows-1` → `rows` pair, or the screen never settled and no
    /// nudge will fire. A caller that has to reason about the model's grid can wait
    /// on this instead of guessing how long boot takes — mid-nudge the grid is one
    /// row off what anyone asked for, and the `matching:` guard in
    /// `repaintFromModel` correctly refuses to paint into it. Only the tests read
    /// it; production panes resize with the surface they own. Note an `autoSubmit`
    /// seed nudges once more at its own settle point, so this is the boot re-apply
    /// being done, not a promise that the grid is frozen for good.
    var bootGridSettled: Bool { lock.withLock { _bootGridSettled } }

    private func markBootGridSettled() {
        lock.withLock { _bootGridSettled = true }
    }

    public func kill() {
        if isRunning { logEvent("kill") }
        stopTitleWatch()
        stopActivityTailIfNeeded()
        if isRunning { proc?.terminate() }
    }

    /// Mark the session dormant and persist the flag, then let the caller `kill()`
    /// it: the idle reaper (juancode-lgq) flags *before* killing so the persisted
    /// row `handleExit` finalises already carries `dormant = true` and the UI can
    /// tell "reaped while idle, wake me on demand" from a crash/exit. The flag is
    /// cleared by `Session.resume`.
    public func markDormant() {
        markDormant(reason: .unspecified)
    }

    /// Sleep this session, recording *who* slept it and on what evidence.
    ///
    /// Every dormancy used to write the same bare `dormant` line, so a verified
    /// idle reap, a live-session-cap eviction and an app quit killing 25 mid-turn
    /// agents were indistinguishable in `session-activity.log` after the fact —
    /// which is what turned one bad night into three forensic sessions
    /// (oracle-qb5). `reason` plus the sampled `audit` fields make the next
    /// occurrence readable in one grep: which path decided, how long the session
    /// had been quiet, and which signal said so.
    public func markDormant(reason: SessionSleepReason, audit: [String: String] = [:]) {
        logEvent("dormant", audit.merging(["reason": reason.rawValue]) { _, new in new })
        let meta = lock.withLock { () -> SessionMeta in
            _meta.dormant = true
            _meta.updatedAt = nowMs()
            return _meta
        }
        // Written on the caller's thread rather than the persist queue: the caller
        // kills the pty the moment this returns, and `handleExit` writes the exited
        // row from the reader thread. A deferred write would race that, and since the
        // meta path rewrites the whole row, the loser resurrects `status = .running`
        // with a nil exit code over a session whose pty is already gone.
        if persistEnabled { env.store.updateMeta(meta) }
        emitMetaChange(meta)
    }

    public func getScrollback() -> [UInt8] {
        lock.withLock { scroll.replay }
    }

    // MARK: - fan-out

    /// Subscribe to output bytes. With `replay: true` (default) the current
    /// scrollback is delivered immediately so a late subscriber paints history,
    /// exactly as the WS layer does on (re)attach. Returns a cancel handle.
    @discardableResult
    public func subscribeOutput(replay: Bool = true, _ listener: @escaping OutputListener) -> Cancel {
        let (token, replayBytes): (Int, [UInt8]) = lock.withLock {
            let t = nextToken; nextToken += 1
            outputListeners[t] = listener
            return (t, replay ? scroll.replay : [])
        }
        if replay && !replayBytes.isEmpty { listener(replayBytes) }
        return { [weak self] in self?.lock.withLock { _ = self?.outputListeners.removeValue(forKey: token) } }
    }

    /// Seed a freshly-attached local view from the headless model and subscribe to
    /// subsequent live output with NO gap and NO overlap (juancode-a2h.2). The work
    /// runs on the session `workQueue`, so it is ordered against `handleData` (which
    /// feeds the model, then fans bytes out to listeners): the model seed reflects
    /// every byte parsed up to the subscription point, and `onBytes` then receives
    /// only bytes fed *after* it. This closes the race that a separate
    /// `seedBytes()` + `subscribeOutput(replay:false)` would leave — where the boot
    /// burst of a brand-new session (the `?1049h` alt-screen switch, the first frame)
    /// could be fanned out between the two calls and lost, leaving an idle pane blank.
    ///
    /// `onBytes` fires on the workQueue: first the one-shot clean seed, then each
    /// live chunk. Hop to your executor before touching UI. Returns a cancel handle
    /// safe to call before the async registration lands.
    @discardableResult
    public func subscribeFromModelSeed(_ onBytes: @escaping OutputListener) -> Cancel {
        let deferred = DeferredCancel()
        workQueue.async { [weak self] in
            guard let self else { return }
            // Read the seed and register the listener in one uninterrupted block on
            // the serial workQueue — no handleData can interleave, so seed + future
            // bytes partition cleanly.
            let seed = self.terminalModel.seedBytes()
            let token = self.lock.withLock { () -> Int in
                let t = self.nextToken; self.nextToken += 1
                self.outputListeners[t] = onBytes
                return t
            }
            let remove: @Sendable () -> Void = { [weak self] in
                self?.lock.withLock { _ = self?.outputListeners.removeValue(forKey: token) }
            }
            // If cancel fired before we got here, undo the registration and skip the seed.
            if deferred.arm(remove) { remove(); return }
            onBytes(seed)
        }
        return { deferred.cancel() }
    }

    /// Hand `onBytes` a repaint of the headless model's current screen, in stream
    /// order (juancode-8llo). The encode happens on the session `workQueue`, the same
    /// serial queue `handleData` feeds the model and fans bytes out on, so the repaint
    /// can never interleave with a chunk: the caller sees every byte before it, then
    /// the repaint, then every byte after it.
    ///
    /// Used by a live pane once a resize settles. The model is always at the pty's
    /// grid (both move together in `resize`), so its rows are the frame the CLI
    /// actually drew — unlike the surface's, which reflowed a layout tick early and
    /// laid the CLI's in-flight bytes out at the wrong width. Carries no scrollback
    /// history (`screenRepaintBytes`), so repainting can't duplicate what the pane
    /// already has.
    ///
    /// `matching` is the grid the caller's surface is at. The repaint paints rows at
    /// absolute positions, so painting a model that sits at a *different* grid would
    /// itself mis-place them — when the dims don't match we skip instead, and the
    /// pending resize that caused the mismatch brings the CLI's own repaint anyway.
    /// The check runs on the workQueue next to the encode, so no resize can slip
    /// between the two. Pass nil to repaint unconditionally.
    public func repaintFromModel(matching grid: (cols: Int, rows: Int)? = nil,
                                 _ onBytes: @escaping OutputListener) {
        repaintFromModel(matching: grid, onBytes, decided: nil)
    }

    /// The repaint above, plus a report of what the grid guard decided — painted or
    /// skipped — delivered on the work queue right after the decision. A test can
    /// then assert on the decision itself instead of waiting out a duration long
    /// enough that the paint has "probably" arrived, or (for a skip) long enough
    /// that it has "probably" not. Production passes nil, so the whole cost is one
    /// optional call on a path that already hops queues.
    func repaintFromModel(matching grid: (cols: Int, rows: Int)?,
                          _ onBytes: @escaping OutputListener,
                          decided: (@Sendable (Bool) -> Void)?) {
        workQueue.async { [weak self] in
            guard let self else { decided?(false); return }
            if let grid, self.terminalModel.cols != grid.cols || self.terminalModel.rows != grid.rows {
                decided?(false)
                return
            }
            onBytes(self.terminalModel.screenRepaintBytes())
            decided?(true)
        }
    }

    @discardableResult
    public func onExit(_ listener: @escaping ExitListener) -> Cancel {
        let token = lock.withLock { () -> Int in
            let t = nextToken; nextToken += 1
            exitListeners[t] = listener
            return t
        }
        return { [weak self] in self?.lock.withLock { _ = self?.exitListeners.removeValue(forKey: token) } }
    }

    @discardableResult
    public func onActivity(_ listener: @escaping ActivityListener) -> Cancel {
        let token = lock.withLock { () -> Int in
            let t = nextToken; nextToken += 1
            activityListeners[t] = listener
            return t
        }
        return { [weak self] in self?.lock.withLock { _ = self?.activityListeners.removeValue(forKey: token) } }
    }

    /// Subscribe to arbitrated grid-state changes (see `GridChangeListener`).
    /// Listeners are invoked on the caller's queue of the resize/release that
    /// triggered them — hop to your own executor before touching UI.
    @discardableResult
    public func onGridChange(_ listener: @escaping GridChangeListener) -> Cancel {
        let token = lock.withLock { () -> Int in
            let t = nextToken; nextToken += 1
            gridListeners[t] = listener
            return t
        }
        return { [weak self] in self?.lock.withLock { _ = self?.gridListeners.removeValue(forKey: token) } }
    }

    private func emitGridChange(owner: String?, cols: Int, rows: Int) {
        let listeners = lock.withLock { Array(gridListeners.values) }
        for l in listeners { l(owner, cols, rows) }
    }

    /// Subscribe to persisted meta changes (see `MetaChangeListener`). Fires on
    /// the queue that made the edit (the title-poll timer, a caller thread) — hop
    /// to your own executor before touching UI.
    @discardableResult
    public func onMetaChange(_ listener: @escaping MetaChangeListener) -> Cancel {
        let token = lock.withLock { () -> Int in
            let t = nextToken; nextToken += 1
            metaListeners[t] = listener
            return t
        }
        return { [weak self] in self?.lock.withLock { _ = self?.metaListeners.removeValue(forKey: token) } }
    }

    private func emitMetaChange(_ meta: SessionMeta) {
        for l in lock.withLock({ Array(metaListeners.values) }) { l(meta) }
    }

    private func snapshotOutput() -> [OutputListener] {
        lock.withLock { Array(outputListeners.values) }
    }

    // MARK: - title / usage polling

    /// Poll the CLI transcript every `titlePollMs` so the title + token usage
    /// reflect the live session (mirrors `startTitleWatch` in session.ts). The
    /// derive closures come from `SessionEnvironment` (injected by the server/app
    /// from `JuancodeServices`), keeping the core dependency-free.
    private func startTitleWatch() {
        guard titleTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + .milliseconds(titlePollMs),
                       repeating: .milliseconds(titlePollMs))
        timer.setEventHandler { [weak self] in self?.refreshTitleAndUsage() }
        titleTimer = timer
        timer.resume()
        refreshTitleAndUsage() // immediate first read
    }

    private func stopTitleWatch() {
        titleTimer?.cancel()
        titleTimer = nil
    }

    private func refreshTitleAndUsage() {
        Task { [weak self] in
            await self?.refreshTitle()
            await self?.refreshUsage()
        }
    }

    /// Rename the live session: persist a new title and pin it so the CLI-derived
    /// title poll won't overwrite the user's choice. No-op for an unchanged name.
    public func setTitle(_ title: String) {
        let changed = lock.withLock { () -> Bool in
            titleIsManual = true
            guard title != _meta.title else { return false }
            _meta.title = title
            return true
        }
        if changed { persistMeta() }
    }

    /// Archive / unarchive the live session and persist the flag.
    public func setArchived(_ archived: Bool) {
        let changed = lock.withLock { () -> Bool in
            guard archived != _meta.archived else { return false }
            _meta.archived = archived
            return true
        }
        if changed { persistMeta() }
    }

    /// Adopt an OSC 0/2 window title the CLI set (via `terminalModel.onTitleChange`)
    /// as the session title, unless the user pinned a manual name. Once one lands,
    /// the transcript poll stops writing the title (see `titleFromOsc`).
    private func adoptOscTitle(_ raw: String) {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        let changed = lock.withLock { () -> Bool in
            guard !titleIsManual else { return false }
            titleFromOsc = true
            guard title != _meta.title else { return false }
            _meta.title = title
            return true
        }
        if changed { persistMeta() }
    }

    /// Read the CLI's generated title (or first prompt) and persist if changed.
    private func refreshTitle() async {
        let (cliSessionId, provider, pinned) = lock.withLock {
            (_meta.cliSessionId, _meta.provider, titleIsManual || titleFromOsc)
        }
        guard !pinned else { return } // manual rename or the CLI's own OSC title wins
        guard let cliSessionId else { return } // Codex id not discovered yet
        guard let title = await env.deriveTitle(provider, cliSessionId) else { return }
        let changed = lock.withLock { () -> Bool in
            guard title != _meta.title else { return false }
            _meta.title = title
            return true
        }
        if changed { persistMeta() }
    }

    /// Read the CLI transcript's token usage and persist if it changed.
    private func refreshUsage() async {
        let (cliSessionId, provider) = lock.withLock { (_meta.cliSessionId, _meta.provider) }
        guard let cliSessionId else { return }
        guard let usage = await env.deriveUsage(provider, cliSessionId) else { return }
        // Whole-value compare, not just the token total: a compaction can move
        // context occupancy (juancode-lncw) on a poll where the totals happen to
        // land the same, and the sidecar's threshold alert reads that field.
        let changed = lock.withLock { () -> Bool in
            guard usage != _meta.usage else { return false }
            _meta.usage = usage
            return true
        }
        if changed { persistMeta() }
    }

    // MARK: - post-spawn cli id discovery + persistence

    private func captureCliSessionId() {
        let since = nowMs()
        let cwd = lock.withLock { _meta.cwd }
        let id = lock.withLock { _meta.id }
        let provider = lock.withLock { _meta.provider }
        Task { [weak self] in
            guard let self else { return }
            let captured = await self.env.discoverCliSessionId(provider, cwd, since)
            guard let captured else { return }
            let shouldSet = self.lock.withLock { () -> Bool in
                // Don't clobber a value set by a later resume.
                guard self._meta.cliSessionId == nil else { return false }
                self._meta.cliSessionId = captured
                return true
            }
            if shouldSet { self.env.store.setCliSessionId(id, cliSessionId: captured) }
        }
    }

    private func schedulePersist() {
        let gen = lock.withLock { () -> Int in persistGeneration += 1; return persistGeneration }
        workQueue.asyncAfter(deadline: .now() + .milliseconds(persistDebounceMs)) { [weak self] in
            guard let self, self.lock.withLock({ gen == self.persistGeneration }) else { return }
            self.enqueuePersist(.scrollbackOnly)
        }
    }

    /// Hand a routine store write to `persistQueue`, coalescing against one already
    /// waiting there (juancode-mapj) — so the caller's queue (the pty workQueue for a
    /// crash-safety flush, the detector queue for a turn boundary) returns immediately
    /// instead of blocking on the shared database queue.
    private func enqueuePersist(_ kind: PersistKind) {
        guard persistEnabled else { return }
        let dispatch = lock.withLock { () -> Bool in
            switch (queuedPersist, kind) {
            case (nil, _):
                queuedPersist = kind
                return true
            case (.scrollbackOnly, .full):
                // Upgrade the waiting write; it hasn't read the ring yet.
                queuedPersist = .full
                return false
            default:
                return false // an equal-or-heavier write is already waiting
            }
        }
        guard dispatch else { return }
        Self.persistQueue.async { [weak self] in self?.runQueuedPersist() }
    }

    /// Run whatever write was waiting, on `persistQueue`.
    private func runQueuedPersist() {
        let kind = lock.withLock { () -> PersistKind? in
            let k = queuedPersist
            queuedPersist = nil
            return k
        }
        switch kind {
        case .scrollbackOnly: flushScrollbackOnly()
        case .full: persistNow()
        case nil: break
        }
    }

    /// Crash-safety flush of the scrollback column only — no metadata write, no FTS
    /// reindex (juancode-5qw.1). Driven by the output debounce and the mid-burst
    /// byte-threshold flush; search is refreshed on the busy->idle edge / exit.
    /// Runs on `persistQueue`; the ring join happens under `lock`, the write outside it.
    private func flushScrollbackOnly() {
        guard persistEnabled else { return }
        let (id, bytes, updatedAt) = lock.withLock { () -> (String, [UInt8], Int) in
            _meta.updatedAt = nowMs()
            persistGeneration += 1 // cancel any pending debounce
            writeThrottle.didFlushScrollback()
            return (_meta.id, scroll.replay, _meta.updatedAt)
        }
        env.store.updateScrollback(id, scrollback: bytes, updatedAt: updatedAt)
    }

    /// Persist a metadata edit (title/usage/archive/dormant) via the meta-only write
    /// path so it doesn't rewrite the scrollback column (juancode-5qw.1). Always
    /// notifies — a meta edit moves the sidebar.
    private func persistMeta() {
        let meta = lock.withLock { () -> SessionMeta in
            _meta.updatedAt = nowMs()
            return _meta
        }
        // The store write goes to `persistQueue`, so the caller never waits on
        // SQLite. That matters most for a meta edit raised from
        // inside a parse (an OSC window title): a synchronous write there held the
        // model + global parse locks across a disk write, stalling every session's
        // parse and the main thread's own feed (juancode-c438). The listener side stays
        // inline — the sidebar shouldn't wait behind a utility-QoS disk queue.
        if persistEnabled {
            Self.persistQueue.async { [weak self] in
                guard let self else { return }
                // Re-read instead of replaying the snapshot above: `updateMeta` writes
                // the whole row, so an edit that queued before the session exited and
                // ran after it would put `status = .running` back on a dead session.
                // Latest-wins is the only safe rule for a full-row write.
                self.env.store.updateMeta(self.lock.withLock { self._meta })
            }
        }
        emitMetaChange(meta)
    }

    /// Full persist: metadata + scrollback — the heavy write, reserved for the
    /// busy->idle edge and exit, where search needs to catch up. Pass
    /// `notify: true` to rebuild the sidebar.
    ///
    /// Called on `persistQueue` for the turn boundary (via `enqueuePersist`) and
    /// SYNCHRONOUSLY from `handleExit`: the final row must be on disk before the app
    /// can quit, so that one write is deliberately not deferred.
    private func persistNow(notify: Bool = false) {
        let (meta, bytes) = lock.withLock { () -> (SessionMeta, [UInt8]) in
            _meta.updatedAt = nowMs()
            persistGeneration += 1 // cancel any pending debounce
            deferredFullGeneration += 1 // and any deferred reindex: this covers it
            writeThrottle.didFullFlush(nowMs: _meta.updatedAt)
            return (_meta, scroll.replay)
        }
        if persistEnabled { env.store.update(meta, scrollback: bytes) }
        if notify { emitMetaChange(meta) }
    }
}

/// `@unchecked Sendable` one-shot boolean, written in a pty-write completion and
/// read after the paste-delivery semaphore is signalled. The semaphore
/// signal→wait pair establishes the happens-before ordering, so the plain field
/// needs no lock of its own.
final class FlagBox: @unchecked Sendable {
    var value = false
    init() {}
}

/// `@unchecked Sendable`: a one-shot, lock-guarded slot for a subscriber cancel
/// handle, so a `@Sendable` listener can detach itself (in `autoSubmit` and in
/// the registry's accept-all flip) without capturing a mutable `var` across
/// concurrency domains. All access to the underlying optional goes through the
/// `NSLock`.
final class CancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: Session.Cancel?

    init() {}

    func set(_ handle: @escaping Session.Cancel) {
        lock.withLock { self.handle = handle }
    }

    func cancel() {
        let h = lock.withLock { () -> Session.Cancel? in
            let h = handle
            handle = nil
            return h
        }
        h?()
    }
}

/// Bridges a synchronously-returned cancel handle to work that finishes registering
/// a listener LATER on another queue (`Session.subscribeFromModelSeed`). If cancel
/// fires before registration lands, `arm` reports it so the registrant can undo
/// immediately; if it fires after, the stored remover runs. Either way the listener
/// never leaks. `@unchecked Sendable`: the two fields are only touched under `lock`.
final class DeferredCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var remove: (@Sendable () -> Void)?

    /// Store the remover once the listener is registered. Returns true if cancel has
    /// already fired — the caller must then undo the registration itself.
    func arm(_ remove: @escaping @Sendable () -> Void) -> Bool {
        lock.withLock {
            if cancelled { return true }
            self.remove = remove
            return false
        }
    }

    func cancel() {
        let r: (@Sendable () -> Void)? = lock.withLock {
            cancelled = true
            let r = remove; remove = nil
            return r
        }
        r?()
    }
}
