import Foundation
import JuancodeCore

/// What a `RemoteLiveSession` needs from the connection that owns it. Kept to the
/// frames one session drives, so the handle never reaches for the client's other
/// state and the two can be tested apart.
protocol RemoteSessionTransport: AnyObject, Sendable {
    /// Human name of the core, for error text ("the rust core").
    var backendName: String { get }
    func supports(_ capability: CoreCapability) -> Bool
    func sendInput(sessionId: String, text: String)
    /// Send a `resize`, returning the seq the matching `resizeAck` will carry.
    func sendResize(sessionId: String, cols: Int, rows: Int, take: Bool) -> Int
    /// Send an `attach`, which is what joins this connection to a session's byte
    /// stream. Answered with `attached`; no ack of its own.
    func sendAttach(sessionId: String, cols: Int, rows: Int)
    func sendKill(sessionId: String)
    /// Ask the core to put a session to sleep: it flags its OWN row dormant and only
    /// then kills the pty. `false` when the connected core does not advertise
    /// `sessionSleep`, and the caller falls back to a kill it knows is one.
    func sendSleep(sessionId: String) -> Bool
    /// Ask the core to write the row's human-owned fields — its name, whether it is
    /// archived — into its OWN store. A patch: nil means unchanged. `false` when the
    /// connected core does not advertise `sessionEdit`, and the caller is left with
    /// the mirror row it already wrote.
    @discardableResult
    func sendSetMeta(sessionId: String, title: String?, archived: Bool?) -> Bool
    /// Write a row (and optionally its scrollback) into the desktop's mirror store.
    func persist(_ meta: SessionMeta, scrollback: [UInt8]?)
}

/// `LiveSession` over the wire: the same member set the terminal surfaces
/// subscribe to, answered from frames instead of from a pty this process owns.
///
/// Every member is one of three kinds, and which one it is matters more than the
/// code:
///
/// 1. A frame each way, so behaviour is the same as the in-process core: `write`
///    (`input`), `resizeLocal` (`resize`/`resizeAck`), `kill`, `onExit` (`exit`),
///    `onActivity` (`activity`), `getScrollback`/`subscribeOutput` (`attached` +
///    `output`).
/// 2. Degraded, because the operation is core-side by decision (juancode-ysjc) and
///    the connected core has not implemented it: `submit`/`insert`/`autoSubmit`
///    deliver a bracketed paste with no land check against the core's headless VT
///    model and therefore no retry, and `kickQueue` is inert without the `queue`
///    capability. `markDormant` was in this list and is not any more: it has the
///    `sleepSession` frame now, and only falls back to a kill on a core that does
///    not advertise it. Nor are `setTitle`/`setArchived`, for the same reason and a
///    sharper one — a mirror-only write there was not a degraded rename, it was one
///    the core's own broadcasts undid seconds later (juancode-0yao).
/// 3. Absent by decision: `childPid` is nil for good — a pid from another process
///    is not addressable — which the one caller (agent-worktree detection) already
///    handles by falling back to the session cwd.
final class RemoteLiveSession: LiveSession, @unchecked Sendable {
    let id: String

    private let transport: RemoteSessionTransport
    private let lock = NSLock()

    private var storedMeta: SessionMeta
    private var storedActivity: SessionActivity = .idle
    private var running: Bool
    private var scrollback: [UInt8] = []
    // Keep parsed state across pane lifetimes; byte history cannot be replayed at a new width.
    private var terminalModel = SessionTerminalModel(cols: 80, rows: 24, scrollbackLines: 2000)
    private var modelListeners: [Int: OutputListener] = [:]
    private let scrollbackLimit: Int
    /// The CLI's last DECTCEM (`ESC[?25l`/`h`). TUIs hide the cursor once at startup,
    /// so trimming the ring drops it and a replay showed a stray block cursor.
    private var cursorHidden = false

    private var nextToken = 1
    private var outputListeners: [Int: OutputListener] = [:]
    private var exitListeners: [Int: ExitListener] = [:]
    private var activityListeners: [Int: ActivityListener] = [:]
    private var gridListeners: [Int: GridChangeListener] = [:]
    private var metaListeners: [Int: MetaChangeListener] = [:]

    /// The grid the core confirmed reached the pty, from `resizeAck.applied`.
    private var acked: (cols: Int, rows: Int)?
    /// The grid another client drove the pty to, while it holds it.
    private var held: (cols: Int, rows: Int)?
    /// The grid we last asked for, so an ack can be matched without a seq table.
    private var requested: (cols: Int, rows: Int)?
    /// Set when the core denied our last resize: another client owns the grid, so
    /// the next `resizeLocal` reports failure instead of pretending it took.
    private var deniedGrid = false
    /// `resizeAck.owner` / `gridChange.owner` when the core sends one, else nil.
    private var owner: String?
    /// Whether this connection has asked the core for this session's byte stream.
    /// Attachment is per CONNECTION and per session, and only the client that
    /// CREATED a session is attached to it for free — a session somebody else
    /// created (an Oracle dispatch) reaches us as a broadcast row with no bytes
    /// behind it, and stays a black pane until we ask. Set on the way out so a
    /// resize storm sends one attach, and again on the way in so a create's own
    /// `attached` counts (juancode-zrxy).
    private var attachAsked = false
    /// Whether this connection is the owner, resolved against `serverInfo.clientId`.
    private let clientId: String?

    init(meta: SessionMeta, running: Bool, transport: RemoteSessionTransport,
         clientId: String?, scrollbackLimit: Int = Config.scrollbackLimit) {
        self.id = meta.id
        self.storedMeta = meta
        self.running = running
        self.transport = transport
        self.clientId = clientId
        self.scrollbackLimit = scrollbackLimit
    }

    // Match live SwiftTerm's parse → session lock order during resize callbacks.
    private func withTerminalLock<T>(_ body: () -> T) -> T {
        SwiftTermParse.locked { lock.withLock(body) }
    }

    // MARK: - Identity and state

    var meta: SessionMeta { lock.withLock { storedMeta } }
    var isRunning: Bool { lock.withLock { running } }
    var activity: SessionActivity { lock.withLock { storedActivity } }

    /// Nil for good on a remote core: a pid belongs to the process that forked it.
    var childPid: pid_t? { nil }

    // MARK: - Input

    func write(_ bytes: [UInt8]) { write(String(decoding: bytes, as: UTF8.self)) }

    func write(_ text: String) {
        guard !text.isEmpty else { return }
        // Typing at the Mac while the phone drives the grid: take it back first, so the
        // keystroke lands in a TUI laid out for this pane (juancode-3aq8.26).
        let (foreign, grid) = lock.withLock { (deniedGrid, requested) }
        if foreign {
            // Our renderer answers the CLI's queries on its own (cursor and device reports, DA,
            // DECRPM, kitty flags, OSC/DCS replies, focus). The grid owner answers those, and a
            // reply is not the user typing here: forwarding it would steal the grid back the
            // instant the phone takes it, since the CLI asks `ESC[c` after every resize.
            // macOS F3 can use the cursor-report sequence for row 1, columns 2–8, so that
            // key range still counts as input.
            if text.wholeMatch(of: /(?:\x1b\[(?:\?[0-9]+;[0-9]+(?:;[0-9]+)?|(?:[2-9]|[0-9]{2,});[0-9]+|1;(?:[019]|[0-9]{2,}))R|\x1b\[[?>=][0-9;]*c|\x1b\[\?[0-9]+u|\x1b\[\??[0-9;]+\$y|\x1b\[[0-9]n|\x1b\[[0-9;]+t|\x1b\[[IO]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1bP[^\x1b]*\x1b\\)+/) != nil { return }
            if let grid { _ = transport.sendResize(sessionId: id, cols: grid.cols, rows: grid.rows, take: true) }
        }
        // Device replies, focus reports and navigation keys must not consume the mode.
        transport.sendInput(sessionId: id, text: text)
    }

    /// Bracketed paste plus a separate CR, which is the *shape* of what the core's
    /// paste engine does but not the substance: the engine checks the pasted text
    /// landed in the CLI's input box against the headless VT model and retries when
    /// it did not, and that model lives in the core. So `.delivered` here means
    /// "written to the pty", not "verified in the prompt".
    func submit(_ text: String, onResult: (@Sendable (PasteOutcome) -> Void)?) {
        paste(text, thenEnter: true, onResult: onResult)
    }

    func insert(_ text: String, onResult: (@Sendable (PasteOutcome) -> Void)?) {
        paste(text, thenEnter: false, onResult: onResult)
    }

    /// NOT the path an opening prompt takes. A prompt belongs on the `create` frame,
    /// which is what reaches the core's verified engine; this is what is left for a
    /// caller that seeds a session it did not create, and it is worse in the way that
    /// matters. "The CLI has printed something" is the only "the TUI is up" signal
    /// available without the core's model, and it fires on the startup banner —
    /// seconds before the input box is interactive. There is no land check and no
    /// retry, so the prompt is typed into a booting TUI and the CR that follows is
    /// read by nobody: the agent sits with it unsent (the dispatch stall,
    /// juancode-t0vj).
    func autoSubmit(_ text: String, onResult: (@Sendable (AutoSubmitOutcome) -> Void)?) {
        guard !text.isEmpty else { onResult?(.submitted); return }
        waitForFirstOutput(timeout: 20) { [weak self] sawOutput in
            guard let self else { return }
            guard self.isRunning else {
                onResult?(.failed(reason: "the session exited before its prompt could be sent"))
                return
            }
            guard sawOutput else {
                onResult?(.failed(reason: "the \(self.transport.backendName) core printed nothing within 20s, so the prompt was not sent"))
                return
            }
            self.paste(text, thenEnter: true) { outcome in
                switch outcome {
                case .delivered: onResult?(.submitted)
                case .rejected(let reason), .aborted(let reason):
                    onResult?(.failed(reason: reason))
                }
            }
        }
    }

    /// A hint, and on a remote core a hint with nothing to carry it — correctly, now
    /// that the queue behind it is real (juancode-rzl7).
    ///
    /// There is no `kickQueue` frame: juancode-ysjc keeps the operation core-side and
    /// the fourth verb it needs is that ticket's. What makes the absence harmless
    /// rather than another silent drop is that the daemon does not need to be kicked.
    /// Its delivery pump (`queue_delivery::PUMP_TICK`, 250ms) looks at every session
    /// holding a pending row four times a second and delivers on the first tick the
    /// session is running and not busy — so a message queued into an already-idle
    /// session, which is exactly the case this call exists for, goes out a quarter of a
    /// second later without anybody asking.
    ///
    /// The queue write itself is confirmed before a caller reports anything, in
    /// `RustCoreClient.queueMessageConfirmed`. This call is not on that path and must
    /// not be read as part of it.
    func kickQueue() {
        guard transport.supports(.queue) else { return }
    }

    // MARK: - Grid

    /// Optimistic by necessity: the answer only arrives in `resizeAck`, and this is
    /// called on every drag frame. Reports failure once the core has told us the
    /// grid is denied, which is the state the pane actually needs to know about.
    @discardableResult
    func resizeLocal(cols: Int, rows: Int) -> Bool {
        let (denied, needsAttach): (Bool, Bool) = withTerminalLock {
            requested = (cols, rows)
            if !deniedGrid { terminalModel.resize(cols: cols, rows: rows) }
            let first = running && !attachAsked
            if first { attachAsked = true }
            return (deniedGrid, first)
        }
        // A mounting pane is the first moment we know we want this session's bytes,
        // and the only frame that delivers them is `attach`. It is a superset of a
        // resize — the core resizes to the grid we pass before it answers — but the
        // resize still goes, so the `resizeAck` path that owns `acked` and grid
        // arbitration is untouched.
        if needsAttach { transport.sendAttach(sessionId: id, cols: cols, rows: rows) }
        // Layout and repaint work can fire while someone is using the phone.
        _ = transport.sendResize(sessionId: id, cols: cols, rows: rows, take: false)
        return !denied
    }

    func reclaimGrid() {
        let grid = lock.withLock { deniedGrid ? requested : nil }
        if let grid { _ = transport.sendResize(sessionId: id, cols: grid.cols, rows: grid.rows, take: true) }
    }

    func appliedGrid() -> (cols: Int, rows: Int)? { lock.withLock { held ?? acked } }

    /// Nothing to send: the Mac keeps its claims (the core frees them when the connection
    /// closes), and a phone that wants a grid takes it (`resize` with `take`).
    func releaseGrid(owner: String) {}

    func gridOwner() -> String? { lock.withLock { owner } }

    @discardableResult
    func onGridChange(_ listener: @escaping GridChangeListener) -> Cancel {
        let token = lock.withLock { () -> Int in
            let t = claimToken()
            gridListeners[t] = listener
            return t
        }
        return { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.gridListeners[token] = nil }
        }
    }

    // MARK: - Output

    func getScrollback() -> [UInt8] { lock.withLock { scrollback } }

    @discardableResult
    func subscribeOutput(replay: Bool, _ listener: @escaping OutputListener) -> Cancel {
        let (token, replayBytes): (Int, [UInt8]) = lock.withLock {
            let t = claimToken()
            outputListeners[t] = listener
            return (t, replay ? replayBytes() : [])
        }
        if !replayBytes.isEmpty { listener(replayBytes) }
        return { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.outputListeners[token] = nil }
        }
    }

    @discardableResult
    func subscribeFromModelSeed(_ onBytes: @escaping OutputListener) -> Cancel {
        let token = lock.withLock {
            let token = claimToken()
            modelListeners[token] = onBytes
            onBytes(Array("\u{1b}c\u{1b}[3J".utf8) + terminalModel.seedBytes())
            return token
        }
        return { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.modelListeners[token] = nil }
        }
    }

    func repaintFromModel(matching grid: (cols: Int, rows: Int)?, _ onBytes: @escaping OutputListener) {
        lock.withLock {
            let snapshot = terminalModel.snapshot()
            if let grid, (snapshot.cols != grid.cols || snapshot.rows != grid.rows) { return }
            onBytes(terminalModel.screenRepaintBytes())
        }
    }

    // MARK: - Lifecycle and meta

    func kill() { transport.sendKill(sessionId: id) }

    /// Put this session to sleep: pty gone, row still a conversation to come back to.
    /// The reason is a local diagnostic (it goes to the app's own activity log);
    /// a remote session can only ask the core to sleep it.
    func markDormant(reason: SessionSleepReason, audit: [String: String]) {
        markDormant()
    }

    /// Asks the core with `sleepSession` so the flag lands on the core's OWN row, and
    /// falls back to a plain kill only on a core that has no such frame.
    ///
    /// The fallback is the bug this used to be. With no frame to ask with, a pause was
    /// a `kill` plus `dormant` written onto the desktop's private mirror row, so the
    /// core could not tell five sessions somebody paused from five somebody ended —
    /// and its reaper, its boot-time rehydrate and every liveness accounting behind
    /// them read the kill (juancode-nizo). The mirror row is still written here, and
    /// still first: it is what the sidebar redraws from this instant, and on the frame
    /// path the core's own `sessionMeta` arrives moments later saying the same thing.
    func markDormant() {
        let (row, bytes) = lock.withLock { () -> (SessionMeta, [UInt8]) in
            storedMeta.dormant = true
            storedMeta.updatedAt = nowMs()
            return (storedMeta, scrollback)
        }
        transport.persist(row, scrollback: bytes)
        notifyMeta(row)
        if !transport.sendSleep(sessionId: id) {
            transport.sendKill(sessionId: id)
        }
    }

    /// Rename the session, in the core's row and not only in ours.
    ///
    /// The mirror row is still written here, and still first: it is what the sidebar
    /// redraws from this instant. But it is a CACHE, and writing only the cache was
    /// the bug — the core adopts the CLI's OSC 0/2 window title and broadcasts the
    /// row, and this client replaces its mirror row from every such broadcast, so a
    /// rename under the rust core held until the CLI's next repaint and then flipped
    /// back to whatever the CLI called the session (juancode-0yao). The frame is what
    /// pins the name core-side, which is where the adoption happens and the only
    /// place a pin could stop it.
    ///
    /// On a core with no `sessionEdit` the mirror-only write is what is left, and it
    /// is still the honest answer: the alternative is a rename sheet that refuses.
    func setTitle(_ title: String) {
        let row = lock.withLock { () -> SessionMeta in
            storedMeta.title = title
            storedMeta.updatedAt = nowMs()
            return storedMeta
        }
        transport.persist(row, scrollback: nil)
        notifyMeta(row)
        transport.sendSetMeta(sessionId: id, title: title, archived: nil)
    }

    /// Archive or unarchive, in the core's row and not only in ours. Same reasoning as
    /// `setTitle`, minus the escape: nothing derives `archived`, but the core's boot
    /// backfill replaces the whole mirror from the core's own list, so a flag written
    /// only here came back cleared on the next launch.
    func setArchived(_ archived: Bool) {
        let row = lock.withLock { () -> SessionMeta in
            storedMeta.archived = archived
            storedMeta.updatedAt = nowMs()
            return storedMeta
        }
        transport.persist(row, scrollback: nil)
        notifyMeta(row)
        transport.sendSetMeta(sessionId: id, title: nil, archived: archived)
    }

    @discardableResult
    func onExit(_ listener: @escaping ExitListener) -> Cancel {
        let token = lock.withLock { () -> Int in
            let t = claimToken()
            exitListeners[t] = listener
            return t
        }
        return { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.exitListeners[token] = nil }
        }
    }

    @discardableResult
    func onActivity(_ listener: @escaping ActivityListener) -> Cancel {
        let token = lock.withLock { () -> Int in
            let t = claimToken()
            activityListeners[t] = listener
            return t
        }
        return { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.activityListeners[token] = nil }
        }
    }

    /// Fires for edits this app made (a pinned title, an archive flip, going
    /// dormant) and, on a core that advertises `sessionMeta`, for the core's own
    /// edits. On a core without it the CLI-derived title never arrives here.
    @discardableResult
    func onMetaChange(_ listener: @escaping MetaChangeListener) -> Cancel {
        let token = lock.withLock { () -> Int in
            let t = claimToken()
            metaListeners[t] = listener
            return t
        }
        return { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.metaListeners[token] = nil }
        }
    }

    // MARK: - Frame intake (called by the client)

    func apply(attachedScrollback bytes: [UInt8], meta: SessionMeta, grid seedGrid: (cols: Int, rows: Int)? = nil) {
        let listeners: [OutputListener] = withTerminalLock {
            cursorHidden = DECTCEM.hidden(after: bytes) ?? false
            scrollback = trimmed(bytes)
            let grid = seedGrid ?? held ?? acked ?? requested ?? (cols: 80, rows: 24)
            terminalModel = SessionTerminalModel(cols: grid.cols, rows: grid.rows, scrollbackLines: 2000)
            terminalModel.feed(bytes)
            let seed = Array("\u{1b}c\u{1b}[3J".utf8) + terminalModel.seedBytes()
            for listener in modelListeners.values { listener(seed) }
            storedMeta = meta
            running = meta.status == .running
            attachAsked = true
            return Array(outputListeners.values)
        }
        // A late `attached` is a repaint of everything we know, which is what the
        // frame means when the core re-sends it after an overflow.
        if !bytes.isEmpty { for l in listeners { l(bytes) } }
        notifyMeta(meta)
    }

    func apply(output bytes: [UInt8]) {
        let listeners: [OutputListener] = withTerminalLock {
            cursorHidden = DECTCEM.hidden(after: scrollback.suffix(5) + bytes) ?? cursorHidden
            scrollback = trimmed(scrollback + bytes)
            terminalModel.feed(bytes)
            for listener in modelListeners.values { listener(bytes) }
            return Array(outputListeners.values)
        }
        for l in listeners { l(bytes) }
    }

    func apply(meta: SessionMeta) {
        let changed: Bool = lock.withLock {
            guard storedMeta != meta else { return false }
            storedMeta = meta
            running = meta.status == .running
            return true
        }
        if changed { notifyMeta(meta) }
    }

    func apply(activity state: SessionActivity, notify: Bool) {
        let listeners: [ActivityListener] = lock.withLock {
            storedActivity = state
            if !running {
                // Activity for a session we thought was dead means the core has it
                // live: the desktop learned about it from a mirror row, not a frame.
                running = true
                storedMeta.status = .running
            }
            return Array(activityListeners.values)
        }
        for l in listeners { l(state, notify) }
    }

    func apply(exitCode: Int?) {
        let (listeners, row, bytes) = lock.withLock { () -> ([ExitListener], SessionMeta, [UInt8]) in
            running = false
            storedMeta.status = .exited
            storedMeta.exitCode = exitCode
            storedMeta.updatedAt = nowMs()
            return (Array(exitListeners.values), storedMeta, scrollback)
        }
        // Persist on the exit edge: nothing else writes the mirror's scrollback, so
        // this is where a finished session's transcript becomes searchable.
        transport.persist(row, scrollback: bytes)
        for l in listeners { l(exitCode) }
        notifyMeta(row)
    }

    func apply(resizeAck cols: Int, rows: Int, applied: Bool, denied: Bool, owner: String?) {
        let listeners: [GridChangeListener] = withTerminalLock {
            deniedGrid = denied
            if let owner { self.owner = owner }
            guard applied else { return [] }
            acked = (cols, rows)
            terminalModel.resize(cols: cols, rows: rows)
            return Array(gridListeners.values)
        }
        for l in listeners { l(owner ?? clientId, cols, rows) }
    }

    func apply(gridOwner owner: String?, cols: Int, rows: Int) {
        let (listeners, reclaim): ([GridChangeListener], (cols: Int, rows: Int)?) = withTerminalLock {
            let lost = deniedGrid
            self.owner = owner
            deniedGrid = owner != nil && owner != clientId
            // Another client (the phone) resized the pty: that is the grid it has now, so a
            // pane coming back to the front sees the drift and takes it back.
            held = deniedGrid ? (cols, rows) : nil
            terminalModel.resize(cols: cols, rows: rows)
            // The phone let go of a grid it took from us: claim it back at our size.
            let reclaim = owner == nil && lost ? requested : nil
            return (Array(gridListeners.values), reclaim)
        }
        for l in listeners { l(owner, cols, rows) }
        if let g = reclaim { _ = transport.sendResize(sessionId: id, cols: g.cols, rows: g.rows, take: false) }
    }

    /// The grid to (re)attach at: what the core confirmed, else what we asked for.
    var attachGrid: (cols: Int, rows: Int)? { lock.withLock { acked ?? requested } }

    /// Everything worth persisting when the app is going away.
    var snapshotForMirror: (meta: SessionMeta, scrollback: [UInt8]) {
        lock.withLock { (storedMeta, scrollback) }
    }

    // MARK: - Internals

    private func paste(_ text: String, thenEnter: Bool,
                       onResult: (@Sendable (PasteOutcome) -> Void)?) {
        guard isRunning else {
            onResult?(.aborted(reason: "the session is not running"))
            return
        }
        let spec = Providers.spec(for: meta.provider)
        let payload = spec.bracketedPaste ? "\u{1b}[200~\(text)\u{1b}[201~" : text
        transport.sendInput(sessionId: id, text: payload)
        guard thenEnter else { onResult?(.delivered); return }
        // A separate CR after a beat, like the in-process engine: the CLIs treat a
        // CR inside the paste as a newline in the box, not a submit.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self] in
            guard let self else { return }
            guard self.isRunning else {
                onResult?(.aborted(reason: "the session exited before the prompt was submitted"))
                return
            }
            self.transport.sendInput(sessionId: self.id, text: "\r")
            onResult?(.delivered)
        }
    }

    /// Resolve once the session has printed anything, or on timeout.
    private func waitForFirstOutput(timeout: TimeInterval,
                                    _ done: @escaping @Sendable (Bool) -> Void) {
        if !getScrollback().isEmpty { done(true); return }
        let fired = Latch()
        var cancel: Cancel?
        cancel = subscribeOutput(replay: false) { _ in
            guard fired.take() else { return }
            done(true)
        }
        let held = cancel
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
            held?()
            guard fired.take() else { return }
            done(false)
        }
    }

    /// The ring plus the cursor state it may have trimmed away. Caller holds `lock`.
    private func replayBytes() -> [UInt8] {
        guard cursorHidden, !scrollback.isEmpty else { return scrollback }
        return scrollback + DECTCEM.hide
    }

    private func trimmed(_ bytes: [UInt8]) -> [UInt8] {
        guard bytes.count > scrollbackLimit else { return bytes }
        return Array(bytes.suffix(scrollbackLimit))
    }

    private func notifyMeta(_ meta: SessionMeta) {
        let listeners = lock.withLock { Array(metaListeners.values) }
        for l in listeners { l(meta) }
    }

    /// Caller holds the lock.
    private func claimToken() -> Int {
        let token = nextToken
        nextToken += 1
        return token
    }
}

/// One-shot "did this already happen", for a wait that can be resolved by either
/// a frame or a timeout.
private final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    /// True exactly once.
    func take() -> Bool {
        lock.withLock {
            guard !fired else { return false }
            fired = true
            return true
        }
    }
}

/// DECTCEM, the cursor-visibility mode (`ESC[?25l` hides, `ESC[?25h` shows).
enum DECTCEM {
    static let hide: [UInt8] = Array("\u{1B}[?25l".utf8)
    static let show: [UInt8] = Array("\u{1B}[?25h".utf8)

    /// Whether the last DECTCEM in `bytes` hid the cursor; nil when there is none.
    /// shortcut: only the plain form, not one combined with other modes (`?1049;25l`),
    /// which none of the CLIs we host emit; widen it if one starts to.
    static func hidden<C: Collection>(after bytes: C) -> Bool? where C.Element == UInt8 {
        let a = Array(bytes)
        guard a.count >= hide.count else { return nil }
        for i in stride(from: a.count - hide.count, through: 0, by: -1) where a[i] == 0x1B {
            let s = a[i..<(i + hide.count)]
            if s.elementsEqual(hide) { return true }
            if s.elementsEqual(show) { return false }
        }
        return nil
    }
}
