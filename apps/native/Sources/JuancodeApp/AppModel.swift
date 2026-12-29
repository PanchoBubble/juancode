import Foundation
import Observation
import AppKit
import SwiftUI
import OSLog
import JuancodeCore
import JuancodeDesktop
import JuancodeServices
import JuancodeClient

/// Launch-time database compaction (juancode-hv06) — rare, so it reports to the
/// system log rather than the per-session activity trail.
private let storeMaintenanceLog = Logger(subsystem: "dev.juancode.app", category: "db-maintenance")
private let reactivateLog = Logger(subsystem: "dev.juancode.app", category: "reactivate")
private let proseRoutingLog = Logger(subsystem: "dev.juancode.app", category: "prose-routing")

/// UserDefaults key for the turn-boundary notification toggle (Dock bounce + badge).
private let notifyDefaultsKey = "juancode.notify.turnEnd"

/// UserDefaults key for the outbound notification webhook URL (juancode-xac). Empty
/// = off. POSTed (Slack-compatible JSON) on the same turn-end/needs-input edge.
private let notifyWebhookUrlKey = "juancode.notify.webhookUrl"

/// UserDefaults key for the "keep awake" toggle (block idle system sleep).
private let keepAwakeDefaultsKey = "juancode.keepAwake"

/// UserDefaults key for the idle-session sleep window driving the core's reaper,
/// in minutes (`0` = never / disabled). Key name predates the reaper.
private let autoCloseIdleMinutesKey = "juancode.autoCloseIdleMinutes"

/// UserDefaults key for the user's custom sidebar project (folder) order — cwds.
private let projectOrderKey = "juancode.projectOrder"

/// UserDefaults key for the projects the user removed from the sidebar (folder
/// cwds). Removal only hides the folder — its sessions keep running.
private let hiddenProjectsKey = "juancode.hiddenProjects"

/// UserDefaults key for the user's manual within-project session order:
/// project cwd → ordered session ids (a plist-safe [String: [String]]).
private let sessionOrderKey = "juancode.sessionOrder"

/// UserDefaults key for the sessions the user pinned to the top of their project
/// (a plist-safe [String] of session ids).
private let pinnedSessionsKey = "juancode.pinnedSessions"
private let keepAliveSessionsKey = "juancode.keepAliveSessions"

/// UserDefaults key for the per-project "new sessions land on a fresh worktree"
/// toggle: project cwd → Bool (a plist-safe [String: Bool]).
private let worktreeByProjectKey = "juancode.worktreeByProject"

/// UserDefaults key for the app-wide "new sessions land on a fresh worktree"
/// default, which every project follows unless it holds its own entry in
/// `worktreeByProject`.
private let worktreeDefaultAllKey = "juancode.worktreeDefaultAll"

/// UserDefaults key for each project's run commands (the play buttons): project
/// cwd → `RunCommand.Pair.plist` (["main": …, "worktree": …]).
private let runCommandByProjectKey = "juancode.runCommandByProject"

/// UserDefaults keys for "Address comments": the edited prompt template, and each
/// repo's (owner/name, lowercased) comment that makes its reviewer run again.
private let addressCommentsTemplateKey = "juancode.addressComments.template"
private let addressCommentsReviewCommandKey = "juancode.addressComments.reviewCommandByRepo"

/// UserDefaults key for the user's saved custom dev ports in the Kill Port utility
/// (added on top of the built-in suggestions).
private let savedPortsKey = "juancode.killPort.savedPorts"

/// UserDefaults key for the last selected session id, so a relaunch lands back on the
/// pane you were in instead of an empty one. Written on every selection change (one
/// small plist write per click, off every hot path) and read once at launch. Losing it
/// to a crash is harmless: `SessionRestorePlan` falls back to the most recently updated
/// session that was live.
private let lastFocusedSessionKey = "juancode.lastFocusedSession"

/// UserDefaults keys for the estimated-cost budget (juancode-qoc): a USD ceiling
/// (`0` = off) and the percent-of-budget at which the total turns amber.
private let costBudgetUsdKey = "juancode.costBudgetUsd"
private let costBudgetWarnPercentKey = "juancode.costBudgetWarnPercent"

/// A resumable external CLI conversation offered in the new-session sheet's
/// "Continue existing" picker (juancode-g4c): a cwd-scoped, header-only
/// `listExternalSessions` hit enriched with a derived display title. Selecting one
/// adopts + resumes it through the T2 path (`adoptExternal`, juancode-iqi).
struct ResumableSession: Identifiable, Sendable {
    let provider: ProviderId
    let cliSessionId: String
    let startMs: Int
    let title: String
    var id: String { cliSessionId }
}

/// One session's activity, observable on its own.
///
/// `AppModel.activities` is a single `@Observable` property, so a row body that reads it
/// depends on EVERY session's activity: one echoing keystroke re-rendered every visible
/// row (and, before the split, the whole sidebar). A box per session narrows that to the
/// one row whose agent actually changed state (juancode-2n0).
@MainActor
@Observable
final class SessionActivityBox {
    var activity: SessionActivity?
    init(_ activity: SessionActivity?) { self.activity = activity }
}

/// Observable view-model bridging the SwiftUI shell to a harness core. Every
/// call goes through `CoreClient`; with the in-process Swift core that makes the
/// local UI a direct subscriber to the same registry the embedded server drives,
/// with no WS hop for the local view.
@MainActor
@Observable
final class AppModel {
    let core: any CoreClient

    /// Set when the on-disk database failed to open and the app fell back to an
    /// ephemeral in-memory store (juancode-4zk). Non-nil = degraded: nothing this
    /// launch persists. The value is the underlying open error, shown in the
    /// recovery sheet; `corruptDbPath` is the on-disk file the user can reset.
    let degradedReason: String?
    let corruptDbPath: String?

    /// Which core this launch asked for, which one it got, and where its database
    /// is (`CoreBoot`). Read-only for the launch: flipping the Settings picker
    /// records a choice for the NEXT launch and never migrates live sessions.
    let coreSelection: CoreSelection

    /// What the paired Mac this launch drives can start (juancode-5gf0.6). Nil on This
    /// Mac, before it answers, and from an older remote daemon without `hostInfo`.
    var remoteHostInfo: RemoteHostInfo?

    /// The providers a launcher offers: on a paired Mac, the ones whose CLI it has;
    /// every pickable one on This Mac or when the remote cannot say.
    var pickableProviders: [ProviderId] { RemoteHostInfo.offered(remoteHostInfo) }

    /// Non-nil while the connection to a remote core is down, carrying the reason.
    /// A remote core going away has to be visible: the panes it was feeding just
    /// stop, and a frozen terminal that explains nothing is the worst outcome.
    var coreConnectionDown: String?
    /// Runs when the core's connection comes back: pushes sent during the gap were missed.
    @ObservationIgnored var onCoreReconnect: (() -> Void)?

    var sessions: [SessionMeta] = [] {
        // A failure acknowledgement lasts only while that failure does (juancode-l4im.8).
        didSet {
            // An in-place patch (`applyMetaPatch`) touched one row: judge only its acknowledgement
            // and skip the project fold, which cannot change (same id, same cwd/worktreePath).
            // Otherwise every ~1.8 Hz sessionMeta frame re-folded all sessions (juancode-znj8.8).
            if !acknowledgedFailures.isEmpty {
                let standing = MapExit.standingAcknowledgements(
                    acknowledgedFailures, sessions: inPlacePatch.map { [$0] } ?? sessions)
                if standing != acknowledgedFailures { acknowledgedFailures = standing }
            }
            followHandoff()
            if inPlacePatch == nil { refreshDesignProjects() }
            refreshResultSessions()
        }
    }
    /// Set by `applyMetaPatch` around a write that keeps the row's id, cwd and worktreePath.
    @ObservationIgnored private var inPlacePatch: SessionMeta?
    /// The Designs tab's project folders (`computeDesignProjects`), kept here and refreshed when
    /// `sessions` or `worktreeRepoRoots` change, so views read it instead of re-folding every
    /// session per body (juancode-m3mt.30). Assigned only when it differs.
    private(set) var designProjects: [String] = []
    private func refreshDesignProjects() {
        let next = computeDesignProjects()
        if next != designProjects { designProjects = next }
    }
    /// Every SessionMeta seen this run, keyed by id and NOT purged by the retention
    /// cap. Lets `reactivate` revive a session whose db row the cap deleted out from
    /// under an open pane — re-inserting from the last-known meta instead of failing
    /// with "not found".
    private var metaCache: [String: SessionMeta] = [:]
    var activities: [String: SessionActivity] = [:]
    var selection: String? {
        willSet { if !clearingSelectionBehindMap { beginNavigationChange() } }
        didSet {
            defer { if !clearingSelectionBehindMap { endNavigationChange() } }
            // A session past the load limit, opened by id (search, deep link, ⌘-click).
            if let sel = selection { ensureLoaded([sel]) }
            // Viewing a session clears its pending turn-end notification (and the
            // Dock badge count it contributed).
            if let sel = selection { clearUnread(sel) }
            // Synchronously, so the pane pool already contains the new selection
            // when SwiftUI renders this switch — the previous pane hides instead
            // of unmounting, and the new one mounts (or is revealed) in the same
            // frame (juancode-073).
            if let sel = selection { noteLivePaneVisible(sel) }
            // Also synchronously, so the first frame after the click already shows the
            // loading card: the auto-revive runs from SessionContainer's `.task`, a
            // frame or two later, and until it lands the pane would paint a raw
            // scrollback replay of a dead CLI's TUI — the garble this flag suppresses
            // (juancode-p6tw).
            if let sel = selection { markPaneOpening(sel) }
            // Leaving a row before its pane's `.task` ran means no revive will ever
            // clear its flag, so the row would spin forever.
            if let old = oldValue, old != selection, !panesReviving.contains(old) {
                activatingSessions.remove(old)
            }
            // Navigating to a session (jump palette, notification click-through,
            // "Go to session", search hits) dismisses the GitHub overlay — every
            // landing path routes through this setter (juancode-2t6).
            if !clearingSelectionBehindMap {
                showingGitHub = false
                showingBeads = false
                showingBrief = false
                showingAgentMap = false
                // Any session navigation dismisses the review, including selecting the
                // session already underneath a PR review.
                showingDiffReview = false
            }
            if selection != oldValue { rememberLastFocused(selection) }
            // The open pane is never a reap candidate — and the pane you just left
            // becomes one again.
            applyReaperProtection()
        }
    }
    @ObservationIgnored private var clearingSelectionBehindMap = false
    /// Drop a session that closed from the terminal view. Not a navigation while Agents at
    /// work covers it: the owner stays where they are.
    private func clearSelection() {
        clearingSelectionBehindMap = showingAgentMap
        defer { clearingSelectionBehindMap = false }
        selection = nil
    }

    /// The one session shortcuts, menus and background work act on: the
    /// session panel's on Agents at work, `selection` in the terminal view. Nil with no panel
    /// open, or while the Assistant, Tickets, a design, a saved output or the chain view covers
    /// it; never the covered `selection`.
    var currentSessionId: String? {
        guard showingAgentMap else { return selection }
        return mapPanelCovered ? nil : mapPanelSessionId
    }

    private var mapPanelCovered: Bool {
        guard savedOutputId == nil, !chainCoversMap else { return true }
        return switch agentMapActivePanel {
        case .assistant, .tickets, .designs: true
        case .prs, nil: false
        }
    }

    /// The session Agents at work's panel draws, covered or not: a predecessor opens as its successor.
    private var mapPanelSessionId: String? {
        agentMapLastSession.map { sessionOnAgentMap($0)?.id ?? $0 }
    }

    private func clearUnreadOnMap() {
        if showingAgentMap, let id = currentSessionId { clearUnread(id) }
    }

    /// Remember the session for the next launch to revive first (`restorePlan.focus`).
    private func rememberLastFocused(_ id: String?) {
        guard let id, pendingCreate(id) == nil else { return }
        UserDefaults.standard.set(id, forKey: lastFocusedSessionKey)
    }
    @ObservationIgnored lazy var workspaceEntry = WorkspaceEntryModel(
        worktreeDefault: { [weak self] project in self?.worktreeDefault(forProject: project) ?? false },
        rememberedProvider: { [weak self] in
            NewSessionChoice.lastProvider(among: self?.pickableProviders ?? ProviderId.pickable)
        })
    var showingNewSession = false

    /// A session the user asked for whose `core.create` hasn't returned yet. Worktree
    /// cutting plus the spawn takes seconds here, and with nothing on screen in the
    /// meantime the click looked ignored, so a selected create shows a placeholder
    /// row and pane under this id until the real session replaces it.
    struct PendingCreate: Identifiable, Equatable {
        let id: String
        let provider: ProviderId
        let cwd: String
        let isolateWorktree: Bool
        /// The session that was open when the create started. Its container stays
        /// mounted under the placeholder so the keep-alive panes aren't torn down.
        let backdrop: String?
    }
    private(set) var pendingCreates: [PendingCreate] = []
    func pendingCreate(_ id: String) -> PendingCreate? {
        guard id.hasPrefix(Self.pendingCreatePrefix) else { return nil }
        return pendingCreates.first { $0.id == id }
    }
    private static let pendingCreatePrefix = "pending-create:"

    /// Sessions whose exited pane is currently being resumed (async `reactivate` in
    /// flight), so the sidebar row can show a spinner instead of the idle dot until
    /// the pty is back. Set/cleared by `openPersistedPane`.
    private(set) var activatingSessions: Set<String> = []
    func isActivating(_ id: String) -> Bool { activatingSessions.contains(id) }
    /// Ids with an `openPersistedPane` actually in flight, as opposed to merely marked.
    @ObservationIgnored private var panesReviving: Set<String> = []
    /// Bumped whenever `selection` targets a non-live owned session so `SessionContainer`'s
    /// `.task` re-runs `openPersistedPane` even if `selection` already held the same id.
    private(set) var paneOpenToken = 0

    /// Mark a pane as opening the moment its row is selected, ahead of the async
    /// `openPersistedPane` that clears it. Only for our own not-yet-live sessions:
    /// externals never mount a pane (nothing would ever clear the flag), and a live
    /// one has nothing to wait for.
    private func markPaneOpening(_ id: String) {
        guard !isLive(id), !isExternal(id), sessions.contains(where: { $0.id == id }) else { return }
        activatingSessions.insert(id)
        if !panesReviving.contains(id) { paneOpenToken &+= 1 }
    }

    /// Live sessions whose pty has emitted at least one byte, so their pane has
    /// actually painted. A brand-new `claude`/`codex` spawn is a black rectangle for a
    /// second or two before its TUI draws — `SessionPanePhase.booting` floats a hint
    /// over that gap instead of leaving it looking dead (juancode-p6tw).
    private(set) var drawnPanes: Set<String> = []
    /// First-byte subscription cancels for panes still waiting to paint.
    @ObservationIgnored private var firstOutputCancels: [String: () -> Void] = [:]

    func hasPaneDrawn(_ id: String) -> Bool { drawnPanes.contains(id) }

    /// What `id`'s pane should render right now (pure decision in `SessionPaneState`).
    func panePhase(_ id: String) -> SessionPanePhase {
        SessionPaneState.phase(isLive: isLive(id), hasDrawn: hasPaneDrawn(id),
                               isActivating: isActivating(id), isStopped: isStoppedPane(id))
    }

    /// Watch a newly-live session for its first output byte. A resumed session is
    /// seeded with its prior scrollback, so it counts as painted immediately — only a
    /// genuinely blank pty waits.
    private func watchFirstPaneOutput(_ s: any LiveSession) {
        firstOutputCancels.removeValue(forKey: s.id)?()
        if !s.getScrollback().isEmpty {
            drawnPanes.insert(s.id)
            return
        }
        drawnPanes.remove(s.id)
        firstOutputCancels[s.id] = s.subscribeOutput(replay: false) { [weak self] _ in
            Task { @MainActor in self?.notePaneDrawn(s.id) }
        }
        // The scrollback read above and the subscription take the session's lock
        // separately, so a byte landing between them reaches neither. Re-read now
        // that the listener is registered — otherwise a pane that painted inside
        // that gap waits on a next byte a settled CLI may never send.
        if !s.getScrollback().isEmpty { notePaneDrawn(s.id) }
    }

    private func notePaneDrawn(_ id: String) {
        firstOutputCancels.removeValue(forKey: id)?()
        guard !drawnPanes.contains(id) else { return }
        drawnPanes.insert(id)
    }

    /// Reconcile first-byte bookkeeping with the sessions that are live now, so a
    /// pane that dies mid-boot doesn't hold its subscription (or a stale "drawn" flag
    /// that would suppress the hint on its next spawn) — and a pane that came BACK
    /// gets its watch armed again. Called from `refresh`, which every registry change
    /// routes through, including the one `reactivate` does after a revive.
    ///
    /// The re-arm is what a revive needs: the rust core reuses the handle it already
    /// holds for the id, so no `onSessionCreated` fires and `watch` — where the watch
    /// is normally armed — never runs for the revived pty. Its previous watch went
    /// when it exited, so nothing was left to mark the pane painted and the
    /// "Starting …" hint stayed up over a session that was already streaming.
    private func syncDrawnPanes(live: [any LiveSession]) {
        let plan = SessionPaneState.firstOutputWatches(
            live: Set(live.map(\.id)),
            watched: Set(firstOutputCancels.keys),
            drawn: drawnPanes)
        for id in plan.cancel { firstOutputCancels.removeValue(forKey: id)?() }
        if !plan.forget.isEmpty { drawnPanes.subtract(plan.forget) }
        for s in live where plan.arm.contains(s.id) { watchFirstPaneOutput(s) }
    }

    /// Sessions whose agent was killed from the UI this run (juancode-x46x). Their
    /// pane shows a stopped card instead of a raw scrollback replay until they're
    /// revived. See `killSession` / `isStoppedPane`.
    private var stoppedPanes: Set<String> = []

    /// Live window content width, published by `RootView`. Drives the screen-size-
    /// proportional *default* widths of the sidebar / Changes panel / Oracle dock —
    /// only until the user drags a panel edge, after which the persisted manual
    /// width wins (see `PanelAutoSize`).
    var windowWidth: CGFloat = 0
    var workspaceWidth: CGFloat = 0
    /// The app's main `NSWindow`, resolved by `WindowBackground`. Used to grow the
    /// window on its bottom edge when the terminal panel opens, so the agent's
    /// terminal keeps its exact height instead of being squeezed (and reflowed).
    weak var hostWindow: NSWindow?

    // MARK: Keyboard navigation
    // Explicit panel requests transfer first responder to a panel-local key host.
    let panelNavigation = PanelNavigation()
    @ObservationIgnored var consumedPanelFocusSerial: Int?
    var panelNavigationActive: Bool { panelNavigation.target != nil }

    /// Session IDs in the order they appear in the sidebar, top-to-bottom (folders
    /// flattened, externals excluded). Published by `SidebarView`; drives j/k.
    var navOrder: [String] = []
    /// Bumped to request the live terminal grab focus (Enter / l / ⌃L). Threaded into
    /// `SwiftTermLive.focusToken`.
    var terminalFocusToken = 0
    /// Bumped to request the sidebar list grab focus (⌃H). Drives a `@FocusState`.
    var sidebarFocusToken = 0
    /// The latest ⌘⇧ panel-focus request (juancode-2wp), nil until the first one.
    /// The target panel's view watches it and takes the keyboard when it changes.
    private(set) var panelFocusRequest: PanelFocusRequest?
    /// Bumped to request the sidebar's "Filter sessions…" field grab focus (⌘F).
    /// Drives a `@FocusState` in `SidebarView`.
    var sessionSearchFocusToken = 0
    /// True while the Changes panel's diff pane owns the keyboard (j/k/n/p/space/v).
    /// The window key monitor bails when set, so the panel's own `.onKeyPress` sees
    /// the plain keys instead of them being swallowed as sidebar nav.
    var changesKeyboardActive = false
    /// A one-shot request for the Changes diff pane to grab keyboard focus, carrying
    /// the session it targets (juancode-qce.3). Only the explicit "open changes" paths
    /// (⌥⌘C, the review badge/banner) set it; a plain panel re-appear (e.g. switching
    /// sessions with the panel open) does NOT, so the diff pane never steals focus from
    /// the terminal on a session switch. The panel consumes and clears it.
    var changesFocusRequest: String?
    /// A one-shot git-action request from the diff pane's single keys (`c` = commit,
    /// shift-P = push+PR). GitActionsView watches it and opens the matching flow for
    /// its session, so acting on a review needs no mouse.
    struct GitFlowRequest: Equatable { let token: Int; let session: String; let flow: GitFlow }
    enum GitFlow: Equatable { case commit, pr }
    private var gitFlowToken = 0
    var gitFlowRequest: GitFlowRequest?

    /// Ask the diff pane for `session` to take keyboard focus on its next appear /
    /// change. Paired with the explicit open paths only.
    func requestChangesFocus(_ session: String) { changesFocusRequest = session }

    /// Fire a commit (`c`) or push+PR (shift-P) flow for `session` from the diff pane.
    func requestGitFlow(_ session: String, _ flow: GitFlow) {
        gitFlowToken &+= 1
        gitFlowRequest = GitFlowRequest(token: gitFlowToken, session: session, flow: flow)
    }
    /// Bumped to request the live terminal re-measure its bounds and force a genuine
    /// SIGWINCH — the manual "recalculate geometry" escape hatch for when a resize
    /// left the pane mis-sized (black margins / clipped render) and the automatic
    /// resync was missed. Threaded into `GhosttyLive`/`SwiftTermLive.resyncToken`.
    var terminalResyncToken = 0
    /// Bumped to force a full terminal repaint: folded into the live terminal view's
    /// SwiftUI `.id`, so a change tears the view down and recreates it, which
    /// re-subscribes with `replay: true` and repaints the whole scrollback from
    /// scratch. The "hard refresh" escape hatch for a pane that's visually corrupted
    /// (garbled glyphs, half-drawn TUI, frozen render) — stronger than a geometry
    /// resync, which only re-asserts the grid size.
    var terminalRefreshToken = 0
    /// Keep-alive pool of main terminal panes (juancode-073): the surfaces of the
    /// most recently viewed live sessions stay MOUNTED (hidden, rendering
    /// suspended) across session switches, so returning to one never replays raw
    /// scrollback — the root of the replay-garble bug class. Capped small: each
    /// mounted pane holds a Metal surface. Evicted panes fall back to
    /// teardown+replay. Rendered by `SessionContainer.terminal` (Ghostty only).
    var livePanes = LivePanePool<AnyObject>(cap: 5) {
        // An evicted or dead pane's parked surface goes with it, whichever view is up.
        didSet {
            if livePanes.entries.map(\.id) != oldValue.entries.map(\.id) {
                GhosttySurfacePool.forModel(self).pruneUnused()
            }
        }
    }
    /// While true (sidebar is being keyboard-navigated) a freshly-shown terminal must
    /// not auto-grab focus on appear, or each j/k would yank focus back into the pty.
    var suppressTerminalAutoFocus = false
    /// Top command-bar sheets (juancode-6sw / q6q / 38z).
    var showingWorktrees = false { didSet { if showingWorktrees, !oldValue { LocalAnalytics.track("sheet.worktrees") } } }
    /// Tracked Linear issues panel (juancode-7sa).
    var showingTrackedIssues = false { didSet { if showingTrackedIssues, !oldValue { LocalAnalytics.track("sheet.trackedIssues") } } }
    /// First-class GitHub view (juancode-2t6): overlays the detail area with all
    /// open PRs per project. NOT a sheet — the session content stays mounted
    /// underneath (juancode-073); `selection.didSet` auto-dismisses it so every
    /// navigation path lands back on the session.
    var showingGitHub = false {
        willSet { beginNavigationChange() }
        didSet {
            defer { endNavigationChange() }
            if showingGitHub, !oldValue { LocalAnalytics.track("panel.github") }
            if showingGitHub { showingBeads = false; showingDiffReview = false; showingBrief = false; showingAgentMap = false }
        }
    }
    /// The app-wide Beads view (BeadsView.swift): the same kind of overlay as the
    /// GitHub view, and never both at once.
    var showingBeads = false {
        willSet { beginNavigationChange() }
        didSet {
            defer { endNavigationChange() }
            if showingBeads, !oldValue { LocalAnalytics.track("panel.beads") }
            if showingBeads { showingGitHub = false; showingDiffReview = false; showingBrief = false; showingAgentMap = false }
        }
    }
    /// The Assistant brief chat (BriefChatView.swift): the same kind of overlay as Beads,
    /// and never with another one (juancode-kpnx).
    var showingBrief = false {
        willSet { beginNavigationChange() }
        didSet {
            defer { endNavigationChange() }
            if showingBrief, !oldValue { LocalAnalytics.track("panel.brief") }
            if showingBrief { showingGitHub = false; showingBeads = false; showingDiffReview = false; showingAgentMap = false }
        }
    }
    /// The Agents at work map (AgentMapView.swift, juancode-l4im.4): the same kind of
    /// overlay as Beads, and never with another one.
    var showingAgentMap = false {
        willSet { beginNavigationChange() }
        didSet {
            defer { endNavigationChange() }
            if showingAgentMap, !oldValue { LocalAnalytics.track("panel.agentMap") }
            if showingAgentMap {
                showingGitHub = false; showingBeads = false; showingBrief = false; showingDiffReview = false
                clearUnreadOnMap()
            } else {
                agentMapHoveredSession = nil
                // The chain view lives on the map, so leaving the map leaves it.
                if chainView != nil { chainView = nil }
            }
        }
    }
    /// The full-width diff-review panel (DiffReviewPanel.swift, juancode-a5j): the
    /// same kind of overlay as the GitHub and Beads views, and never with either.
    /// Like them, a session switch dismisses it (`selection.didSet`); its comments
    /// live in `diffReview` and are still there when it is reopened.
    var showingDiffReview = false {
        willSet { beginNavigationChange() }
        didSet {
            defer { endNavigationChange() }
            if showingDiffReview, !oldValue { LocalAnalytics.track("panel.diffReview") }
            // A review opened over the map keeps the map mounted underneath, so closing it
            // returns to the same camera, selection and open session (juancode-l4im.9).
            if showingDiffReview {
                showingGitHub = false; showingBeads = false; showingBrief = false
            } else { diffReviewPrId = nil }
        }
    }
    /// The PR review id (`DiffReviewModel.prReviewId`) while the panel reviews a pull
    /// request opened from the GitHub view; nil while it reviews the session.
    var diffReviewPrId: String? {
        willSet { beginNavigationChange() }
        didSet { endNavigationChange() }
    }
    /// The session the review was opened over when it is not a PR's. On Agents at work
    /// that is the panel's session, not `selection`. Kept after closing: the map reads it
    /// to hand the keyboard back to the terminal.
    var diffReviewSessionId: String?
    /// Comments, bases and loaded diffs behind the diff-review panel.
    let diffReview = DiffReviewModel()
    /// The Worktree viewer's navigation per checkout (WorktreeViewModel.swift).
    let worktreeViews = WorktreeViewModel()
    /// Bumped to ask the diff-review panel to take the keyboard back.
    var diffReviewFocusToken = 0
    let beadsBoard = BeadsBoardModel()
    /// The right rail's Designs tab and the frame it draws large (DesignsPanel.swift).
    let designs = DesignsStore()
    /// Selection + per-PR detail caches for the GitHub view (see GitHubPanel.swift).
    let github = GitHubModel()
    /// Session-health panel (juancode-0me pillar 3 / juancode-02k).
    var showingSessionHealth = false { didSet { if showingSessionHealth, !oldValue { LocalAnalytics.track("sheet.sessionHealth") } } }
    /// Recurring-tasks create/manage panel (juancode-46g).
    var showingRecurringTasks = false { didSet { if showingRecurringTasks, !oldValue { LocalAnalytics.track("sheet.recurringTasks") } } }
    /// Heavy-command queue panel (juancode-ik11).
    var showingHeavyQueue = false { didSet { if showingHeavyQueue, !oldValue { LocalAnalytics.track("sheet.heavyQueue") } } }
    /// Read-only DAG of the work in flight (juancode-wn64): ticket → dispatch →
    /// session → branch → PR/CI.
    var showingDispatchGraph = false { didSet { if showingDispatchGraph, !oldValue { LocalAnalytics.track("sheet.dispatchGraph") } } }
    /// ⌘⇧K prompt-template palette (juancode-2vd): quick-insert saved prompts.
    var showingPromptPalette = false { didSet { if showingPromptPalette, !oldValue { LocalAnalytics.track("sheet.promptPalette") } } }
    /// ⌘K session jump palette (juancode-dr0): fuzzy-find and switch sessions.
    var showingJumpPalette = false { didSet { if showingJumpPalette, !oldValue { LocalAnalytics.track("sheet.jumpPalette") } } }
    /// ⌘⇧O Quick Open palette: fuzzy-find a file in the selected session's worktree.
    var showingQuickOpen = false { didSet { if showingQuickOpen, !oldValue { LocalAnalytics.track("sheet.quickOpen") } } }
    /// ⌘F in-pane find bar (juancode-972): search the visible session's scrollback.
    /// Scoped to `selection`; the bar overlays that session's terminal pane.
    var showingFindBar = false { didSet { if showingFindBar, !oldValue { LocalAnalytics.track("panel.findBar") } } }
    /// Bumped to (re)focus the find bar's text field — lets a second ⌘F while the
    /// bar is already open pull focus back to it instead of no-opping.
    var findFocusToken = 0
    /// Bumped on a "teleport" landing (⌘K jump palette, notification click-through,
    /// sidebar keyboard-nav open) to flash the visible pane's rim so the eye finds
    /// the right pane (juancode-vz1). NOT bumped on plain mouse clicks or routine
    /// sidebar mouse switching — only the paths where visual context may be lost.
    /// A repeated bump restarts the fade cleanly (see `FocusRimFlash`).
    var focusRimFlashToken = 0
    /// Saved prompt templates, loaded from `UserDefaults` on launch. Mutated through
    /// `addTemplate`/`updateTemplate`/`deleteTemplate`, which persist on every change.
    var promptTemplates: [PromptTemplate] = []
    /// Session presets (juancode-a2r): saved launch configs (agent + folder + knobs
    /// + optional seed prompt) that spawn one or many sessions at once. Mutated
    /// through `addSessionTemplate`/`updateSessionTemplate`/`deleteSessionTemplate`,
    /// which persist on every change. The launcher sheet binds to this array.
    var sessionTemplates: [SessionTemplate] = []
    /// Controls the session-template launcher/manager sheet.
    var showingSessionTemplates = false { didSet { if showingSessionTemplates, !oldValue { LocalAnalytics.track("sheet.sessionTemplates") } } }
    /// Controls the Kill Port utility sheet — find and free a stuck local dev port.
    var showingKillPort = false { didSet { if showingKillPort, !oldValue { LocalAnalytics.track("sheet.killPort") } } }
    /// Controls the Compress Video utility sheet — shrink a screen recording for Slack.
    var showingCompressVideo = false { didSet { if showingCompressVideo, !oldValue { LocalAnalytics.track("sheet.compressVideo") } } }
    /// The open Start Loop sheet (juancode-8oa5.13), nil when closed.
    var startLoopSeed: StartLoopSeed? { didSet { if startLoopSeed != nil, oldValue == nil { LocalAnalytics.track("sheet.startLoop") } } }
    /// Auth & MCP status sheet — lifted off the sidebar toolbar into the top-bar
    /// Tools popover (juancode-tciz), so it lives on the model rather than local
    /// sidebar @State.
    var showingStatus = false { didSet { if showingStatus, !oldValue { LocalAnalytics.track("sheet.status") } } }
    /// 'Ask AI to change my settings' sheet (juancode-bdlq) — a small prompt that
    /// runs a headless `claude -p` turn and previews a settings patch to confirm.
    var showingSettingsAI = false { didSet { if showingSettingsAI, !oldValue { LocalAnalytics.track("sheet.settingsAI") } } }
    var errorMessage: String?
    /// Sessions whose handoff to a fresh session is under way (juancode-u5q) — see
    /// `SessionHandoff.swift`. The row menu reads it to offer the action once.
    var handoffsInFlight: Set<String> = []
    /// The last handoff outcome per source session this launch (juancode-npx3.5), shown
    /// on the source as a card. A relaunch falls back to the recorded chain handoff.
    var handoffOutcomes: [String: SessionHandoffOutcome] = [:] {
        didSet {
            for (id, outcome) in handoffOutcomes where oldValue[id] != outcome {
                if case let .succeeded(successor, _) = outcome { handoffFollow.watch(source: id, target: successor) }
            }
            followHandoff()
        }
    }
    @ObservationIgnored var handoffFollow = HandoffFollow()
    /// A create waiting on "delete this session to free its worktree slot?".
    var pendingReclaim: PendingReclaim?
    struct PendingReclaim: Identifiable {
        var id: String { confirm.sessionId }
        let confirm: WorktreeReclaimConfirm
        let retry: @MainActor () async -> Void
    }
    /// The file currently open in the floating editor overlay, if any. A single
    /// overlay at a time; hosted at the window root by `EditorHost`.
    var editing: EditorTarget?
    /// Which sessions have an in-place editor tab, and which tab is in front. The
    /// ptys themselves are in `editorPtys`, keyed by the pty id this records.
    var editorTabs = SessionEditorTabs()
    /// Sessions shown two to a pane, made by dragging a sidebar session onto the open
    /// one (juancode-8rk). Ghostty only: the SwiftTerm fallback has no pane pool to
    /// show two live panes from.
    var sessionPairs = SessionPairs()
    @ObservationIgnored private var editorPtys: [String: EphemeralPty] = [:]
    /// Bumped to pull the keyboard into the visible in-place editor.
    var editorFocusToken = 0
    /// The Diff rail's open-from-the-row flourish (`EditorSpawnOverlay`).
    let editorSpawn = EditorSpawnCenter()
    /// Each project's remembered agent | editor split, persisted as JSON.
    var paneLayouts = ProjectPaneLayouts.decode(UserDefaults.standard.data(forKey: AppModel.paneLayoutsKey)) {
        didSet { UserDefaults.standard.set(paneLayouts.encoded(), forKey: AppModel.paneLayoutsKey) }
    }
    nonisolated static let paneLayoutsKey = "session.paneLayouts"

    /// Open-PR lists per folder cwd, loaded lazily by `FolderHeader` and refreshed
    /// in the background. Mirrors the web's per-folder `useQuery(["prs", cwd])`.
    var prsByCwd: [String: PrListResult] = [:] { didSet { repoFolderCache.removeAll() } }
    /// The triage answer for each folder, as the core decided it: which of that
    /// folder's PRs want the viewer, and why. Kept beside the list rather than
    /// recomputed from it, because "is this waiting on me" is four rules with a
    /// priority between them and the phone reads the same answer off the same route.
    var needsYouByCwd: [String: [NeedsYouRow]] = [:]
    /// cwds with a PR fetch in flight, so a refresh doesn't stampede.
    private var prsLoading: Set<String> = []
    func isLoadingPrs(_ cwd: String) -> Bool { prsLoading.contains(cwd) }
    /// Per-cwd debounce tasks for the PR popover's background scoped re-query.
    private var prsBackfillTasks: [String: Task<Void, Never>] = [:]
    /// The resolved `gh` search qualifiers for each cwd's currently-active scoped
    /// backfill (Mine/Assigned/text), or absent when no filter is active. Kept so a
    /// `loadPrs` refresh can re-apply it in the same pass — otherwise the firehose
    /// reload lands last and clobbers the backfilled matches, snapping the count
    /// back to the newest-100 subset (e.g. "Mine (6)" instead of "Mine (13)").
    private var prsBackfillIntent: [String: String] = [:]
    /// Per-branch PR lookups that couldn't be answered from `prsByCwd` because that
    /// folder's list came back at the firehose cap and so may be truncated. Keyed by
    /// `branchPrKey(cwd:branch:)`. A `nil` pr is a resolved "this branch has no open
    /// PR" and is kept like any other answer, so a branch without one isn't
    /// re-queried on every row appear; the timestamp bounds how stale an answer can
    /// get before an ask re-runs it (a PR opened meanwhile shows up within the TTL).
    private var branchPrs: [String: BranchPrAnswer] = [:]
    private struct BranchPrAnswer { var pr: PullRequest?; var at: Date }
    /// How long a per-branch answer is trusted before the next ask re-queries gh.
    private static let branchPrTTL: TimeInterval = 120
    /// Branch lookups in flight, so scrolling a folder's rows doesn't stampede gh.
    private var branchPrsLoading: Set<String> = []
    /// Branches asked about before their folder's PR list had loaded, re-decided
    /// once it does (the list itself answers most of them).
    private var branchPrPending: [String: Set<String>] = [:]
    /// Per repo root, the head branches of its recently merged PRs and when they
    /// were fetched: what makes a dead session "done" in the sidebar (juancode-i2hv.5).
    private var mergedBranchesByRoot: [String: (branches: Set<String>, at: Date)] = [:]
    /// Bumped with every `mergedBranchesByRoot` write, which isn't Equatable, so the
    /// sidebar's grouping cache can tell `prMerged` may have moved.
    private(set) var mergedBranchesVersion = 0
    @ObservationIgnored private var mergedBranchesLoading: Set<String> = []

    private var activityCancels: [String: () -> Void] = [:]
    private var metaCancels: [String: () -> Void] = [:]

    /// Shared FSEvents watchers, one stream per worktree path, so an open Changes
    /// panel refreshes on external edits without a manual Refresh. Consumers (open
    /// panels) hold `changesWatchTokens`; the stream is torn down when the last is
    /// released, so idle CPU stays at zero with many worktrees open.
    let worktreeWatchers = WorktreeWatcherRegistry()
    /// sessionId → live worktree-watch subscription while its Changes panel is open.
    private var changesWatchTokens: [String: WorktreeWatchToken] = [:]

    /// Latest whole-tree `git status --porcelain` snapshot per worktree path,
    /// refreshed by the watcher. Groundwork for a file-tree sidebar / Quick Open
    /// index; the ChangesPanel itself reads the richer `diffBySession`.
    private(set) var worktreeStatusByPath: [String: [WorktreeStatusEntry]] = [:]

    /// The watched change snapshot for `path` (empty until first refresh).
    func worktreeStatus(_ path: String) -> [WorktreeStatusEntry] {
        worktreeStatusByPath[path] ?? []
    }

    // MARK: - Quick Open file index (juancode-dlr)

    /// Per-worktree `git ls-files` cache backing the ⌘⇧O Quick Open palette, invalidated
    /// by the shared FSEvents watcher. `@ObservationIgnored` — the view observes the
    /// published `quickOpenFiles` snapshot, not the cache.
    @ObservationIgnored private var fileIndex = FileIndex()
    /// worktree path → live watch subscription that invalidates the file index on change.
    @ObservationIgnored private var fileIndexWatchTokens: [String: WorktreeWatchToken] = [:]
    /// The worktree the Quick Open palette is currently indexing.
    private(set) var quickOpenCwd: String?
    /// The session Quick Open was opened for; its actions act on it.
    private(set) var quickOpenSessionId: String?
    /// The file list the palette matches against (cached snapshot for `quickOpenCwd`).
    private(set) var quickOpenFiles: [String] = []
    /// True while a fresh `git ls-files` for the palette is in flight.
    private(set) var quickOpenLoading = false

    // MARK: - File-tree sidebar (Files side-panel tab)

    /// Full worktree file tree per path — the gitignore-aware `git ls-files` listing
    /// folded into nested nodes for the Files tab. Shares the Quick Open `fileIndex`
    /// cache; the shared FSEvents watcher invalidates and rebuilds it live.
    private(set) var fileTreeByPath: [String: [FileTreeNode]] = [:]
    /// Worktree paths with a tree (re)list in flight.
    private(set) var fileTreeLoading: Set<String> = []
    /// Expanded directory ids per worktree path. In-memory only — survives tab and
    /// session switches within a run, resets on relaunch.
    var fileTreeExpandedByPath: [String: Set<String>] = [:]
    /// sessionId → live worktree-watch subscription while its Files tab is open.
    @ObservationIgnored private var fileTreeWatchTokens: [String: WorktreeWatchToken] = [:]

    /// OS-notification plumbing for background sessions (juancode-bao). The
    /// should-notify decision is the pure `agentNotificationEffect`; this only
    /// delivers, coalesces per session, and routes a click back to the session.
    let agentNotifier = AgentNotifier()

    /// sessionId → active "restored from disk" banner phase (juancode-mya), or absent
    /// when hidden. Keyed by id so switching sessions never leaks one pane's banner
    /// onto another; the SwiftUI overlay reads only the visible pane's entry.
    private(set) var restoredBanners: [String: SessionRestoredBanner.Phase] = [:]

    /// Sessions persisted (and not live) at app launch — the disk-restore candidates
    /// whose first auto-revive this run gets the banner. A cold restart empties the
    /// pty registry, so this is every persisted session that isn't already running.
    private let launchRestoredIds: Set<String>

    /// Each persisted session's `updatedAt` as it stood at launch — the sidebar's
    /// resting recency, so a folder opens ordered by what you last worked in rather
    /// than by what was created most recently.
    ///
    /// A snapshot, deliberately: a running session's `updatedAt` advances on every
    /// scrollback flush, so reading the live value here would reorder the folder
    /// under the cursor all day (the churn juancode-05u/2n0 removed). Frozen for the
    /// run, it buys cross-restart recency at no cost to in-run stillness.
    @ObservationIgnored private let launchRecency: [String: Int]

    /// Resting recency for one session: its launch `updatedAt`, or its `createdAt`
    /// for rows this run created or discovered. Both are epoch-ms so they compare
    /// directly — and a session born this run outranks every snapshot, which is what
    /// keeps a fresh spawn at the top of its tier.
    func restingRecency(_ meta: SessionMeta) -> Int {
        launchRecency[meta.id] ?? meta.createdAt
    }

    /// Sessions with a `--resume` in flight right now, so the launch sweep and a click
    /// on the same row can't spawn two ptys for one session. See `reactivate`.
    private(set) var revivingIds: Set<String> = []

    /// The launch sweep that brings every previously-open session back (`reviveLaunchPlan`).
    @ObservationIgnored private var launchReviveTask: Task<Void, Never>?

    /// The sweep's parallel lanes. Unstructured, so `cancelLaunchRevive` has to cancel
    /// them itself — cancelling `launchReviveTask` alone wouldn't reach them.
    @ObservationIgnored private var launchReviveLanes: [Task<Void, Never>] = []

    /// The global play sweep (`resumeAllSessions`). Internal, not private: the pause
    /// actions live in `SessionSleepActions`.
    @ObservationIgnored var globalResumeTask: Task<Void, Never>?

    /// Its parallel lanes. Unstructured, so `cancelGlobalResume` cancels them itself —
    /// cancelling the parent task alone wouldn't reach them.
    @ObservationIgnored var globalResumeLanes: [Task<Void, Never>] = []
    /// Cancel handle for the paused-set watch that repaints the toolbar when the
    /// phone pauses or plays.
    @ObservationIgnored private var pausedBookWatch: (() -> Void)?

    /// Restore candidates already revived once this run, so re-opening one within the
    /// same run (after it exits again, say) doesn't re-announce a restore.
    private var revivedRestoresThisRun: Set<String> = []

    /// Crash orphans (running when the previous process died) not yet revived this
    /// run — the sidebar keeps these in their live resting spots instead of sinking
    /// them with old dead sessions. Emptied per-id as sessions come back live.
    private(set) var pendingCrashOrphans: Set<String>

    /// The launch restore plan (juancode restore): which previously-live sessions come
    /// back as restored rows, which single one gets focus (and therefore a pty), and
    /// which were mid-turn. Computed once in `init`, before anything revives.
    @ObservationIgnored private let restorePlan: SessionRestorePlan

    /// Restored sessions whose "Continue" offer has been taken or dismissed, so the
    /// chip never returns for the same restore. Taking or dismissing one also lifts
    /// its reaper protection (juancode-ldby).
    private var handledContinueOffers: Set<String> = [] {
        didSet { if handledContinueOffers != oldValue { applyReaperProtection() } }
    }

    /// Whether `id` is a still-unrevived crash orphan (drives the sidebar sort).
    func isCrashOrphan(_ id: String) -> Bool { pendingCrashOrphans.contains(id) }

    /// Live-output subscription cancels for restored panes awaiting their first live
    /// byte — the auto-dismiss hook for the `.resuming` banner.
    private var restoreOutputCancels: [String: () -> Void] = [:]

    init(core: any CoreClient, degradedReason: String? = nil, corruptDbPath: String? = nil,
         coreSelection: CoreSelection = CoreSelection(
            databasePath: Config.mirrorDatabasePath, rustCoreURL: Config.rustCoreBaseURL),
         dismissalsDefaults: UserDefaults = .standard,
         runCommandsMirrorPath: String? = nil) {
        self.core = core
        self.runCommandsMirrorPath = runCommandsMirrorPath
        self.needsYouDismissalsDefaults = dismissalsDefaults
        self.needsYouDismissals = NeedsYouDismissals.load(from: dismissalsDefaults)
        self.openedSessions = OpenedSessions.load(from: dismissalsDefaults, now: nowMs())
        // The GitHub panel reads the PR surface off the core over HTTP, so it needs the
        // route and — on a core that advertises no `github` — the sentence saying why
        // there is none. Handed over once: `core` never changes for the life of a run.
        self.github.reads = core.github
        self.github.readsUnavailable = core.unavailableReason(.github)
        LocalAnalytics.current = core.analytics
        // Settings of the removed List/Map toggle and map filters (juancode-jx9m.2, .16).
        for key in ["agentMap.denseList", "agentMap.followSidebar", "agentMap.originTethers.v2"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        self.degradedReason = degradedReason
        self.corruptDbPath = corruptDbPath
        self.coreSelection = coreSelection
        // Snapshot the disk-restore candidates before anything revives: persisted
        // sessions not already live in the (post-restart, usually empty) registry.
        let persistedAtLaunch = LaunchClock.step("AppModel full list") { core.sessions() }
        let liveAtLaunch = Set(core.liveSessions().map(\.id))
        self.launchRestoredIds = Set(persistedAtLaunch.map(\.id)).subtracting(liveAtLaunch)
        self.launchRecency = Dictionary(persistedAtLaunch.map { ($0.id, $0.updatedAt) },
                                        uniquingKeysWith: { a, _ in a })
        self.pendingCrashOrphans = core.crashOrphanIds
        self.restorePlan = SessionRestorePlan.make(
            previouslyLive: core.crashOrphanIds,
            metas: persistedAtLaunch,
            lastFocused: UserDefaults.standard.string(forKey: lastFocusedSessionKey),
            midTurnIds: core.midTurnOrphanIds)
        core.onSessionCreated { [weak self] s in
            Task { @MainActor in
                guard let self else { return }
                // Once a crash orphan is live again it's an ordinary session; let
                // it sort (and later sink) normally.
                self.pendingCrashOrphans.remove(s.id)
                self.watch(s)
                self.pruneSessionsPerProject()
                self.scheduleRefresh()
            }
        }
        for s in core.liveSessions() { watch(s) }
        watchCoreConnection()
        github.willNavigate = { [weak self] in self?.beginNavigationChange() }
        github.didNavigate = { [weak self] in self?.endNavigationChange() }
        beadsBoard.willNavigate = { [weak self] in self?.beginNavigationChange() }
        beadsBoard.didNavigate = { [weak self] in self?.endNavigationChange() }
        LaunchClock.step("AppModel first refresh") { refresh() }
        restoreLaunchSelection() // land back on the pane you were in (juancode restore)
        // ...under Agents at work, the view the app opens on (juancode-l4im.30); Back returns to that pane.
        showingAgentMap = true
        reviveLaunchPlan()       // ...and bring every other open session back with it
        // Route a clicked agent notification back to its session (juancode-bao):
        // activate the app and select that pane (an assistant chat opens in the
        // main pane). Same landing path as the ⌘K jump palette.
        agentNotifier.onSelect = { [weak self] id in
            Task { @MainActor in
                // An approval toast is answered from its own Approve/Deny buttons; a click
                // only brings the app forward and leaves the view alone (Today's badge
                // counts it). Swapping to Today here lost the owner's place.
                if id.hasPrefix(AssistantModel.approvalToastPrefix) {
                    NSApp.activate(ignoringOtherApps: true)
                    self?.openApprovalSheet?(String(id.dropFirst(AssistantModel.approvalToastPrefix.count)))
                }
                else if id.hasPrefix(AgentNotifier.routerPrefix) {
                    if let session = self?.agentNotifier.routerSession(id) { self?.revealSession(session) }
                    else { NSApp.activate(ignoringOtherApps: true) }
                } else { self?.revealSession(id) }
            }
        }
        agentNotifier.start()
        startRouterNoticeLoop()
        // The desktop's own pause becomes THE pause for this launch: a `pauseAll`
        // arriving over /ws from the phone runs this code, not a second
        // implementation of the same rule that could drift from it.
        core.globalPause.driver = DesktopGlobalPause(model: self)
        // ...and a pause taken remotely has to reach the toolbar button, which reads
        // the book through `isGloballyPaused`.
        pausedBookWatch = core.globalPause.onChange { _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        subscribeTrackedMirror()
        subscribeChainsMirror()
        attentionCancel = core.subscribeAttention { [weak self] items in
            Task { @MainActor in
                guard let self else { return }
                self.attentionItems = items
                if let items {
                    self.savedResults = AttentionItem.savedResults(items)
                    self.readFocusedOutputs()
                }
            }
        }
        subscribeHandoffsMirror()
        restoreTrackedIssues()
        restoreRecurringTasks()
        restorePromptTemplates()
        restoreSessionTemplates()
        startHealthLoop() // periodic sweep for dead/stale sessions (juancode-0me pillar 3)
        applyReaperWindow() // the user's idle window (not the boot default) drives the reaper
        startWorkAtRiskLoop() // event-driven dirty/unpushed tracking (juancode-rxu, -78c4)
        startViewerPrLoop() // your PRs + reviews you owe, for the Tools row's count
        runStoreMaintenance() // reclaim freelist + compact the FTS index (juancode-hv06)
        applyKeepAwake() // honour a persisted "keep awake" state on launch
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let window = notification.object as? NSWindow else { return }
            MainActor.assumeIsolated { self?.observeOutputFocus(in: window) }
        }
        // Returning to the app clears the badge for whatever session you land on,
        // and marks the desktop active so the phone-push gate stays quiet (juancode-2zp).
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.core.markDesktopActive()
                if let id = self.currentSessionId { self.clearUnread(id) }
            }
        }
        // Stepping away records one final stamp so `lastActiveMs` reflects exactly when
        // the desktop went background (juancode-2zp).
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.core.markDesktopActive() }
        }
        // Seed presence at launch when the app starts frontmost (the usual case: the
        // AppDelegate promotes to a regular foreground app and activates). `NSApp` is
        // still nil this early in `App.main()`, so chain optionally — if it's not up
        // yet the didBecomeActive observer above stamps presence the moment it is.
        if NSApp?.isActive == true { core.markDesktopActive() }
        // Refresh the agents' copy of the run commands from what is saved, in case it
        // was deleted or predates a command (the didSet only fires on a change).
        writeRunCommandsMirror()
        _ = mapStore // first build here, not inside some view's body
        if coreSelection.remoteHost != nil, let rust = core as? RustCoreClient {
            Task { @MainActor [weak self] in self?.remoteHostInfo = await rust.hostInfo() }
        }
    }

    // MARK: - Turn-end notifications (Dock bounce + unread badge)

    /// Sessions that now need input while you weren't watching them (finished turns
    /// live in `unseenCompletions`, not here). Their count drives the Dock badge; clearing happens when you view the
    /// session or return to the app.
    private(set) var unreadSessions: Set<String> = []

    /// Sessions whose agent finished a turn (busy → idle) while they weren't the
    /// current selection — drives the sidebar's green "done since you last looked"
    /// check (juancode-t9p). Cleared through the same choke point as unread
    /// (`clearUnread`: selection, app re-activation, delete) and when a new turn
    /// starts. Deliberately independent of `notifyOnTurnEnd`: muting Dock bounces
    /// shouldn't hide the sidebar state vocabulary.
    private(set) var unseenCompletions: Set<String> = []

    /// Unread sessions surfaced in the notification list / bell — excludes Oracle's own
    /// sessions (handled by the dock) since they aren't selectable from the sidebar.
    var unreadSessionMetas: [SessionMeta] {
        sessions.filter { unreadSessions.contains($0.id) && $0.cwd != OraclePaths.controlDir }
    }

    /// When the owner last had each session open; what keeps finished work nobody saw in Active.
    private(set) var openedSessions: OpenedSessions {
        didSet { if openedSessions != oldValue { openedSessions.save(to: needsYouDismissalsDefaults) } }
    }

    /// The owner has `id` in front of them.
    private func clearUnread(_ id: String) {
        openedSessions.open([id], at: nowMs())
        clearUnreadMarks(id)
    }

    private func clearUnreadMarks(_ id: String) {
        let hadUnseen = unseenCompletions.contains(id)
        unseenCompletions.remove(id)
        // A cleared done-unseen check drops the row out of the bubbled tier.
        if hadUnseen { syncSidebarOrder() }
        // Drop any lingering OS notification so a seen session doesn't leave a stale
        // ding in Notification Center (juancode-bao).
        agentNotifier.clear(sessionId: id)
        guard unreadSessions.remove(id) != nil else { return }
        updateDockBadge()
    }

    /// Clear every "look at me" colour a set of sessions is carrying: the red unread
    /// dot, the green done-since-you-last-looked check, their OS notifications, and
    /// their work-at-risk notices. The header's risk badges are deliberately left
    /// alone — those count real uncommitted/unpushed work, not something you've seen.
    /// Drives the project row's "Mark read" (juancode), which exists because a day of
    /// background sessions leaves a sidebar that is all colour and therefore no signal.
    func markRead(sessionIds: [String]) {
        let ids = Set(sessionIds)
        openedSessions.open(ids, at: nowMs())
        for id in ids { clearUnreadMarks(id) }
        markResultsRead(sessionIds: ids)
        workAtRiskNotices.removeAll { ids.contains($0.sessionId) }
    }

    /// How many of these sessions currently carry a clearable colour — the count the
    /// "Mark read" menu item shows, and what decides whether it's offered at all.
    func unreadOrNoticed(sessionIds: [String]) -> Int {
        let ids = Set(sessionIds)
        var hits = ids.filter { unreadSessions.contains($0) || unseenCompletions.contains($0) }
        hits.formUnion(unreadResults.map(\.sessionId).filter { ids.contains($0) })
        for notice in workAtRiskNotices where ids.contains(notice.sessionId) {
            hits.insert(notice.sessionId)
        }
        return hits.count
    }

    /// Clear the colours on every visible session at once — the bell's "Mark all read".
    func markAllRead() {
        markResultsRead(sessionIds: Set(unreadResults.map(\.sessionId)))
        openedSessions = OpenedSessions(since: nowMs())
        for id in Set(sessions.map(\.id)).union(unreadSessions) { clearUnreadMarks(id) }
    }

    /// Is this one of Oracle's own sessions (rooted in its control dir)?
    func isOracleSession(_ id: String) -> Bool {
        if let live = liveSession(id) { return MapProjects.isControlPath(live.meta.cwd, controlDir: OraclePaths.controlDir) }
        return oracleSessionIds.contains(id)
    }

    /// Reflect the unread count on the Dock tile — a number badge, hidden at zero.
    private func updateDockBadge() {
        NSApp.dockTile.badgeLabel = unreadSessions.isEmpty ? nil : "\(unreadSessions.count)"
    }

    /// Persisted sessions (incl. exited), with live registry meta preferred for
    /// running ones so status/title/usage reflect the live pty.
    func refresh() {
        refreshGate.noteSynchronousRefresh()
        let load = core.recentSessions(perProject: Config.sessionsLoadedPerProject,
                                       olderProjects: olderProjects, alsoIds: alwaysLoadedIds)
        applyOlderCounts(load.olderCounts)
        applyRefresh(persisted: load.sessions)
    }

    /// Project keys (`projectCwd`) whose older sessions the user asked for with
    /// "show older" (juancode-bknf). Loaded until relaunch.
    private(set) var olderProjects: Set<String> = []
    /// Project key → sessions past the load limit, not loaded. Drives "show older".
    private(set) var olderSessionCounts: [String: Int] = [:]
    /// Sessions past the load limit that were opened by id, kept loaded from then on.
    @ObservationIgnored private var openedOlderIds: Set<String> = []

    /// Rows that load whatever their age: opened by id, pinned, or in an active chain.
    private var alwaysLoadedIds: Set<String> {
        var ids = openedOlderIds.union(pinnedSessions)
        for chain in chains.active { for m in chain.members where m.kind == .session { ids.insert(m.ref) } }
        return ids
    }

    private func applyOlderCounts(_ counts: [String: Int]) {
        if olderSessionCounts != counts { olderSessionCounts = counts }
    }

    /// Load the older sessions of the projects `cwds` belong to ("show older").
    func showOlderSessions(cwds: some Sequence<String>) {
        let keys = Set(cwds.map { projectCwd(for: $0) }).intersection(olderSessionCounts.keys)
        guard !keys.isSubset(of: olderProjects) else { return }
        olderProjects.formUnion(keys)
        refresh()
    }

    /// Put sessions past the load limit into `sessions` (and keep them there), so a
    /// session opened by id works whatever its age. Unknown ids are skipped.
    func ensureLoaded(_ ids: some Sequence<String>) {
        let loaded = Set(sessions.map(\.id))
        for id in ids where !loaded.contains(id) {
            guard let meta = core.session(id) else { continue }
            openedOlderIds.insert(id)
            insertLiveRow(meta)
        }
    }

    /// Orders `scheduleRefresh`'s off-main reads against synchronous rebuilds and
    /// meta patches (juancode-kelq.1).
    @ObservationIgnored private var refreshGate = SessionRefreshGate()

    /// `refresh()` for the session-start path, where several triggers land within
    /// moments: they fold into one pass on a ~100 ms trailing edge, and the store read
    /// (all rows, ~35 ms on a large store) runs off the main actor. The snapshot is
    /// dropped if a synchronous refresh landed meanwhile, and rows patched during the
    /// read keep their patch.
    func scheduleRefresh() {
        guard refreshGate.request() else { return }
        Task { @MainActor [weak self] in
            await Nap.ms(100)
            guard let self else { return }
            let read = self.refreshGate.beginRead()
            let core = self.core
            let (older, also) = (self.olderProjects, self.alwaysLoadedIds)
            let load = await Task.detached(priority: .userInitiated) {
                core.recentSessions(perProject: Config.sessionsLoadedPerProject,
                                    olderProjects: older, alsoIds: also)
            }.value
            guard let rows = self.refreshGate.finishRead(read, persisted: load.sessions) else { return }
            self.applyOlderCounts(load.olderCounts)
            self.applyRefresh(persisted: rows)
        }
    }

    /// Show a live session's row now, ahead of the scheduled refresh that reconciles
    /// the whole list, so a fresh session never blinks out between its placeholder
    /// and that refresh.
    private func insertLiveRow(_ meta: SessionMeta) {
        guard !sessions.contains(where: { $0.id == meta.id }) else { return }
        sessions.append(meta)
        metaCache[meta.id] = meta
        Self.indexWorkAtRisk(meta, into: &workAtRiskSessionIdsByRoot) // the nudge pass reads sessions through it
        refreshGate.notePatch(meta)
    }

    private func applyRefresh(persisted: [SessionMeta]) {
        let liveSessions = core.liveSessions()
        let live = Dictionary(liveSessions.map { ($0.id, $0.meta) }, uniquingKeysWith: { a, _ in a })
        var merged = persisted.map { live[$0.id] ?? $0 }
        // Live sessions the store doesn't hold — editor sessions aren't persisted
        // (see `SessionKind.editor`) yet must still show in the sidebar while open.
        let persistedIds = Set(persisted.map(\.id))
        merged.append(contentsOf: liveSessions.map(\.meta).filter { !persistedIds.contains($0.id) })
        if sessions != merged { sessions = merged }
        for m in sessions { metaCache[m.id] = m }
        // A conversation we now own must stop being a discovered row: the core keys
        // a session by its CLI session id, so the two lists would carry the same id
        // and the sidebar would draw the session twice.
        dropOwnedExternals()
        rebuildWorkAtRiskSessionIndex()
        // Liveness just changed for someone (this is the create/exit/adopt path), which
        // is exactly what the sidebar's sink/bubble order keys off.
        syncSidebarOrder()
        // Drop activity boxes for sessions that are gone, so a long run doesn't
        // accumulate one per deleted session.
        let known = Set(sessions.map(\.id))
        if activityBoxes.contains(where: { !known.contains($0.key) }) {
            activityBoxes = activityBoxes.filter { known.contains($0.key) }
        }
        // Every registry change routes through here (create / exit / swap), so this
        // is where pooled keep-alive panes whose session died or was replaced get
        // unmounted rather than lingering hidden on a dead pty subscription.
        livePanes.prune { [core] in core.pooledSession($0) }
        syncDrawnPanes(live: liveSessions)
        refreshWorktreeMap()
        resolveRepoIdentitiesIfActive()
        // Every create/exit/adopt lands here, so this is where the at-risk watch set
        // follows the sessions we're actually driving (juancode-78c4).
        reconcileWorkAtRiskWatches()
    }

    /// Apply a single live session's meta change (title/usage poll, rename, archive)
    /// in place instead of rebuilding the whole list from `store.list()` — so
    /// SwiftUI re-renders only the changed row (juancode-5qw.8). The incoming `meta`
    /// is the live registry meta `refresh()` would itself prefer, so patching with
    /// it matches a full rebuild without the DB round-trip, prune, or worktree scan.
    /// An id not in the current list yet (an unseen create/adopt) gets its row at once
    /// and a coalesced full refresh (`scheduleRefresh`).
    func applyMetaPatch(_ meta: SessionMeta) {
        switch metaPatchOutcome(for: meta, in: sessions) {
        case .patch(let idx):
            let moved = sessions[idx].cwd != meta.cwd
                || sessions[idx].worktreePath != meta.worktreePath
            inPlacePatch = moved ? nil : meta
            sessions[idx] = meta
            inPlacePatch = nil
            metaCache[meta.id] = meta
            refreshGate.notePatch(meta)
            // Title/usage patches don't touch the folder, so the at-risk index only
            // needs rebuilding on the rare patch that relocates a session.
            if moved { rebuildWorkAtRiskSessionIndex() }
        case .noChange:
            break
        case .fullRefresh:
            // An unseen create/adopt: its row now, the full reconcile coalesced.
            insertLiveRow(meta)
            scheduleRefresh()
        }
    }

    /// Compact the store once per launch, well off the startup path: the retention cap
    /// deletes rows on every launch but nothing ever gave the pages back or merged the
    /// FTS index's tombstones (juancode-hv06). Utility QoS and fire-and-forget — it
    /// takes a write lock for seconds on a large file, so nothing waits on it, and a
    /// failure is logged rather than surfaced (a db that won't vacuum still works).
    private func runStoreMaintenance() {
        let core = core
        Task.detached(priority: .utility) {
            do {
                let report = try core.performMaintenance()
                storeMaintenanceLog.info(
                    """
                    db maintenance: freelist \(report.freelistPagesBefore, privacy: .public) pages before, \
                    \(report.pageCountAfter, privacy: .public) pages after, \
                    vacuumed=\(report.vacuumed, privacy: .public)
                    """)
            } catch {
                storeMaintenanceLog.error("db maintenance failed: \(error, privacy: .public)")
            }
        }
    }

    /// Enforce the per-project session retention cap (juancode-477): hard-delete the
    /// oldest persisted sessions once a project exceeds `Config.sessionsPerProjectCap`.
    /// Uses the runtime worktree→repo map (same folding as the sidebar) so linked
    /// worktrees share their repo's cap, and never prunes a live pty, the session
    /// currently selected, or one whose pane is mid-resume — so an exited session you
    /// have open can't be deleted out from under its pane.
    private func pruneSessionsPerProject() {
        var keep = Set(core.liveSessions().map(\.id))
        keep.formUnion([selection, mapPanelSessionId].compactMap { $0 })
        keep.formUnion(activatingSessions)
        let repoRoots = worktreeRepoRoots
        core.enforceSessionCap(
            projectKey: { repoRoots[$0] ?? projectCwd(for: $0) },
            keepIds: keep
        )
    }

    // MARK: - Worktree → repo grouping

    /// Authoritative map from any git worktree path to its repo's main worktree
    /// path, so the sidebar nests linked worktrees under their project — even ones
    /// whose dir doesn't follow the `<repo>-worktrees/` naming (a plain
    /// `git worktree add ../styx`). Built by shelling `git worktree list` per
    /// distinct session cwd; populated async, so grouping refines once it lands.
    var worktreeRepoRoots: [String: String] = [:] { didSet { repoFolderCache.removeAll(); refreshDesignProjects() } }
    /// cwds already scanned (incl. non-git ones that returned nothing) so we don't
    /// re-shell git for them on every refresh.
    private var scannedWorktreeCwds: Set<String> = []
    private var worktreeScanInFlight = false

    /// Scan any not-yet-seen session cwd for its repo's worktrees and record each
    /// `worktree → main` mapping. Cached + guarded so refresh() can call it freely.
    func refreshWorktreeMap() {
        let cwds = Set(sessions.map(\.cwd) + sessions.compactMap(\.worktreePath))
            .subtracting(scannedWorktreeCwds)
        guard !cwds.isEmpty, !worktreeScanInFlight else { return }
        worktreeScanInFlight = true
        Task {
            let listed = await Self.listWorktrees(core, folders: cwds, knownRoots: worktreeRootByFolder)
            worktreeRootByFolder.merge(listed.roots) { _, new in new }
            for (main, trees) in listed.byRepo { for t in trees { worktreeRepoRoots[t.path] = main } }
            scannedWorktreeCwds.formUnion(cwds)
            worktreeScanInFlight = false
            resolveRepoIdentitiesIfActive()
            // New sessions may have arrived mid-scan; pick them up (no-op if none).
            refreshWorktreeMap()
        }
    }

    func activity(_ id: String) -> SessionActivity? { activities[id] }

    /// The observable box carrying `id`'s activity, or nil for a session that hasn't
    /// run this launch. Sidebar rows read this instead of `activities` so one session's
    /// flip doesn't invalidate every other row (see `SessionActivityBox`).
    func activityBox(_ id: String) -> SessionActivityBox? { activityBoxes[id] }

    /// Single writer for a session's activity: patches the shared dictionary (the
    /// palettes, the Oracle bridge) and the per-session box (the sidebar row), each
    /// only on a real change — `@Observable` notifies on equal writes too.
    func setActivity(_ id: String, _ state: SessionActivity?) {
        if state != .waitingInput, needsYouDismissals.isWaitingIgnored(id) {
            needsYouDismissals.clearWaiting(sessionId: id)
        }
        if activities[id] != state {
            if state == .waitingInput { waitingSince[id] = Date() }
            else if activities[id] == .waitingInput {
                waitingSince[id] = nil
                // Answered anywhere, the phone included: its "waiting" banner is stale (juancode-spvz.4).
                agentNotifier.clear(sessionId: id)
            }
            activities[id] = state
        }
        if let box = activityBoxes[id] {
            if box.activity != state { box.activity = state }
        } else {
            activityBoxes[id] = SessionActivityBox(state)
        }
    }

    /// Activity boxes by session id. The dictionary changes only when a session first
    /// runs or is dropped, so a row's dependency on it is structural, not per-tick.
    private var activityBoxes: [String: SessionActivityBox] = [:]

    // MARK: - Sidebar order projection (juancode-2n0)

    /// Per-session order bucket the sidebar's within-project sort reads, kept apart
    /// from `activities` so the grouping/sorting pass depends only on state that can
    /// actually move a row. Busy↔idle is collapsed out (`sidebarOrderAttention`), so
    /// an agent working — the typing path — leaves this untouched.
    private(set) var sidebarOrder: [String: SessionAttention] = [:]

    /// Live agents right now, and how many are mid-turn — what the pause button
    /// shows. Stored rather than derived in the view: a toolbar body that read
    /// `activities` would re-render on every keystroke echo in every session
    /// (juancode-2n0). It lands in the same sweep the sidebar order does, since the
    /// paths that move either are the same ones.
    private(set) var runningTally: GlobalPause.RunningTally = .empty

    /// Live agents waiting on you, longest first — what the waiting-input badge shows.
    /// Stored for the same reason as `runningTally`, and changes only when a session
    /// enters or leaves `.waitingInput`, so a busy↔idle edge never touches it.
    private(set) var waitingSessions: [WaitingSessions.Entry] = []

    /// When each session entered `.waitingInput`. Ignored by observation: only
    /// `waitingSessions` is read by views, and it already carries the timestamp.
    @ObservationIgnored private var waitingSince: [String: Date] = [:]

    /// `id`'s order bucket, defaulting to a resting live session for anything not yet
    /// projected. Every create/exit routes through `refresh`, which re-sweeps.
    func orderAttention(_ id: String) -> SessionAttention { sidebarOrder[id] ?? .idle }

    /// Re-project every known session's order bucket, publishing only on a real
    /// change. Called from each path that can move a row: registry create/exit
    /// (`refresh`), activity edges, unread/unseen clears, and external discovery.
    private func syncSidebarOrder() {
        let live = Set(core.liveSessions().map(\.id))
        var next: [String: SessionAttention] = [:]
        next.reserveCapacity(sessions.count + externalSessions.count)
        func project(_ id: String) {
            let effective = needsYouDismissals.isWaitingIgnored(id) && activities[id] == .waitingInput
                ? SessionActivity.idle : activities[id]
            next[id] = sidebarOrderAttention(live: live.contains(id), activity: effective,
                                             unseenDone: unseenCompletions.contains(id),
                                             crashOrphan: pendingCrashOrphans.contains(id))
        }
        for meta in sessions { project(meta.id) }
        for meta in externalSessions where next[meta.id] == nil { project(meta.id) }
        if next != sidebarOrder { sidebarOrder = next }
        let candidates = pauseCandidates()
        let tally = GlobalPause.tally(candidates,
                                      busy: Set(activities.filter { $0.value == .busy }.keys))
        if tally != runningTally { runningTally = tally }
        let waiting = WaitingSessions.project(candidates, activities: activities,
                                              since: waitingSince,
                                              ignored: needsYouDismissals.waitingSessions)
        if waiting != waitingSessions { waitingSessions = waiting }
    }

    /// Whether the active core implements `capability`. The one question every
    /// gated affordance asks, so a button and its tooltip cannot disagree.
    func supports(_ capability: CoreCapability) -> Bool { core.supports(capability) }

    /// The sentence to show on an affordance the active core cannot back, or nil
    /// when it can.
    func unavailable(_ capability: CoreCapability) -> String? {
        core.unavailableReason(capability)
    }

    /// Watch a remote core's connection so the badge can go red and the user is
    /// told once, rather than staring at panes that quietly stopped moving.
    func watchCoreConnection() {
        guard let rust = core as? RustCoreClient else { return }
        // Boot paints from the persisted mirror and no longer waits for the daemon's
        // list (juancode-zzwl.8); each snapshot that lands refreshes the sidebar.
        rust.onBackfill { [weak self] in
            Task { @MainActor in self?.scheduleRefresh() }
        }
        rust.onConnectionChange { [weak self] up, reason in
            Task { @MainActor in
                guard let self else { return }
                let wasDown = self.coreConnectionDown != nil
                self.coreConnectionDown = up ? nil : (reason ?? "the connection dropped")
                if up, wasDown { self.onCoreReconnect?() }
                if !up, !wasDown {
                    self.errorMessage = "Lost the connection to the rust core at "
                        + "\(self.coreSelection.rustCoreURL): \(reason ?? "unknown reason"). "
                        + "Sessions keep running in the daemon; reconnecting."
                }
            }
        }
    }

    func isLive(_ id: String) -> Bool { core.liveSession(id) != nil }
    /// Every id `isLive` is true for, in one pass.
    func liveSessionIds() -> Set<String> { Set(core.liveSessions().map(\.id)) }

    func liveSession(_ id: String) -> (any LiveSession)? { core.liveSession(id) }

    /// Whether `id` is an in-app editor pane (nvim etc.), across live + cached metas.
    func isEditorSession(_ id: String) -> Bool {
        (liveSession(id)?.meta.kind ?? metaCache[id]?.kind) == .editor
    }

    /// Move the sidebar selection by `delta` rows within `navOrder` (clamped). With
    /// nothing selected, jumps to the first (down) or last (up) row.
    func moveSelection(by delta: Int) {
        guard !navOrder.isEmpty else { return }
        if let cur = selection, let idx = navOrder.firstIndex(of: cur) {
            selection = navOrder[max(0, min(navOrder.count - 1, idx + delta))]
        } else {
            selection = delta >= 0 ? navOrder.first : navOrder.last
        }
    }

    func selectFirst() { if let f = navOrder.first { selection = f } }
    func selectLast() { if let l = navOrder.last { selection = l } }

    /// A destination includes the content covering the selected terminal. Keeping
    /// review ids preserves the PR's cached diff, comments and delivery target.
    private struct NavigationDestination: Equatable {
        var session: String?
        var github: Bool
        var githubRow: GitHubModel.PrNavRow?
        var githubScope: String?
        var beads: Bool
        var review: Bool
        var reviewId: String?
        var reviewSession: String?
        var chain: ChainViewState?
        var beadsProject: String?
        var beadsTicket: String?
        var brief = false
        var agentMap = false
        var agentMapSession: String?
        var design: ShownDesignFrame?
    }

    private var navigationDestination: NavigationDestination {
        NavigationDestination(session: showingAgentMap ? nil : selection, github: showingGitHub,
                              githubRow: showingGitHub && github.selectedKey != nil
                                ? github.selectedRow : nil,
                              githubScope: showingGitHub ? githubScope : nil,
                              beads: showingBeads, review: showingDiffReview,
                              reviewId: showingDiffReview ? diffReviewPrId : nil,
                              reviewSession: showingDiffReview ? diffReviewSessionId : nil,
                              chain: chainView,
                              beadsProject: showingBeads ? beadsBoard.project : nil,
                              beadsTicket: showingBeads ? beadsBoard.ticket : nil,
                              brief: showingBrief, agentMap: showingAgentMap,
                              agentMapSession: showingAgentMap ? agentMapLastSession : nil,
                              design: designs.shown)
    }

    func openBrief() { showingBrief = true }

    /// Shows the Agents at work map over the detail area; asked for while a chain view
    /// covers it, the chain view closes.
    func openAgentMap() {
        beginNavigationChange()
        defer { endNavigationChange() }
        chainView = nil
        showingAgentMap = true
    }

    private var navHistory = NavigationHistory<NavigationDestination>()
    @ObservationIgnored private var navigatingHistory = false
    @ObservationIgnored private var navigationChangeDepth = 0
    @ObservationIgnored private var navigationBeforeChange: NavigationDestination?

    /// Group nested property changes into one visit, including mutually exclusive
    /// overlays and selection's automatic dismissals.
    func beginNavigationChange() {
        if navigationChangeDepth == 0 { navigationBeforeChange = navigationDestination }
        designs.shown = nil // any navigation leaves the design frame, like the overlays
        navigationChangeDepth += 1
    }

    func endNavigationChange() {
        navigationChangeDepth -= 1
        guard navigationChangeDepth == 0 else { return }
        defer { navigationBeforeChange = nil }
        let current = navigationDestination
        guard !navigatingHistory, let previous = navigationBeforeChange,
              previous != current else { return }
        // The empty startup window is not a destination to revisit.
        guard previous.session != nil || previous.github || previous.beads || previous.brief || previous.agentMap
                || previous.review || previous.chain != nil || previous.design != nil else { return }
        // Opening a session from the plain map overview (e.g. startup or after closing a panel)
        // skips pushing the empty overview between session visits so Back steps session-to-session.
        if previous.agentMap && current.agentMap
            && previous.agentMapSession == nil && !previous.review && previous.design == nil && previous.chain == nil
            && current.agentMapSession != nil {
            navHistory.recordSkippingPrevious(entering: current)
            return
        }
        navHistory.record(leaving: previous)
    }

    var canGoBack: Bool {
        let current = navigationDestination
        return navHistory.back.reversed().contains { $0 != current && navigationDestinationExists($0) }
    }
    var canGoForward: Bool {
        let current = navigationDestination
        return navHistory.forward.reversed().contains { $0 != current && navigationDestinationExists($0) }
    }

    private func navigationDestinationExists(_ target: NavigationDestination) -> Bool {
        if let id = target.session, !sessionExists(id) { return false }
        if let id = target.agentMapSession, !sessionExists(id) && sessionOnAgentMap(id) == nil { return false }
        if let chain = target.chain, chains[chain.slug] == nil { return false }
        if let id = target.reviewId, diffReview.prTarget(id) == nil { return false }
        return true
    }

    func goBack(clearingSelectionIfExhausted: Bool = false) {
        if let previous = navHistory.goBack(from: navigationDestination, exists: navigationDestinationExists) {
            navigate(to: previous)
        } else if clearingSelectionIfExhausted {
            selection = nil
        }
    }

    func goForward() {
        navigate(to: navHistory.goForward(from: navigationDestination, exists: navigationDestinationExists))
    }

    private func navigate(to target: NavigationDestination?) {
        guard let target else { return }
        navigatingHistory = true
        defer { navigatingHistory = false }
        if !target.agentMap { selection = target.session }
        chainView = target.chain
        if let row = target.githubRow { github.select(cwd: row.cwd, pr: row.pr) }
        else { github.selectedKey = nil }
        githubScope = target.githubScope
        showingGitHub = target.github
        showingBeads = target.beads
        showingBrief = target.brief
        showingAgentMap = target.agentMap
        if target.agentMap {
            agentMapLastSession = target.agentMapSession
            if let id = target.agentMapSession {
                savedOutputId = nil
                noteLivePaneVisible(id)
            }
            agentMapNavigationToken &+= 1
        }
        beadsBoard.project = target.beadsProject
        beadsBoard.ticket = target.beadsTicket
        diffReviewPrId = target.reviewId
        diffReviewSessionId = target.reviewSession
        showingDiffReview = target.review
        designs.shown = target.design
        if target.review, let id = diffReviewTargetId {
            loadDiffReview(id)
            diffReviewFocusToken &+= 1
        } else if target.agentMap {
            if target.agentMapSession != nil { focusTerminal() }
        } else if !(target.session.map(isOracleSession) ?? false) {
            // An assistant chat focuses its own composer.
            focusTerminal()
        }
        flashFocusRim()
    }

    /// Does this id still have a row to land on? Externals count — selecting one is
    /// how they get imported.
    private func sessionExists(_ id: String) -> Bool {
        sessions.contains { $0.id == id }
    }

    /// Move keyboard focus to the sidebar (⌃H): suppress terminal auto-focus so j/k
    /// don't bounce focus back into the pty, and nudge the list to become first responder.
    func focusSidebar() {
        suppressTerminalAutoFocus = true
        if selection == nil, !showingAgentMap { selectFirst() }
        sidebarFocusToken &+= 1
    }

    /// Reveal a panel and ask it for the keyboard (⌘⇧S). It claims the keyboard
    /// through the shared panel host.
    func requestPanelFocus(_ target: PanelFocusTarget) {
        projectsSidebarVisible = true
        suppressTerminalAutoFocus = true
        panelFocusRequest = PanelFocusRequest(target: target, serial: (panelFocusRequest?.serial ?? 0) &+ 1)
    }

    /// Move keyboard focus to the sidebar's session filter field (⌘F), so you can
    /// start typing a find query without reaching for the mouse.
    func focusSessionSearch() {
        projectsSidebarVisible = true
        suppressTerminalAutoFocus = true
        sessionSearchFocusToken &+= 1
    }

    /// Move keyboard focus into the live terminal (Enter / l / ⌃L).
    func focusTerminal() {
        consumedPanelFocusSerial = panelFocusRequest?.serial
        panelNavigation.end()
        suppressTerminalAutoFocus = false
        shellFocusPending = false
        // The map can host a different PTY from the covered Sessions destination.
        if showingAgentMap {
            if !chainCoversMap { agentMapPanelKeys?.handle(.focusTerminal) }
            return
        }
        if let selection {
            switch editorTabs.activeTab(for: selection) {
            case .editor: editorFocusToken &+= 1; return
            case .terminal(let id): sessionTerminalFocusTokens[id, default: 0] &+= 1; return
            case .agent: break
            }
        }
        terminalFocusToken &+= 1
    }

    /// An unchanged map selection does not remount its panel or trigger its autofocus.
    func refocusMapSession(_ id: String) {
        guard showingAgentMap, agentMapPanelKeys?.session == id else { return }
        focusTerminal()
    }

    /// Flash the visible pane's rim (juancode-vz1). Called from the teleport paths
    /// only — the ⌘K jump palette, a clicked notification's `revealSession`, and the
    /// sidebar keyboard-nav open — so the eye lands on the pane the jump chose. Each
    /// call restarts the fade from full opacity (see `FocusRimFlash`).
    func flashFocusRim() {
        focusRimFlashToken &+= 1
    }

    /// Open (or refocus) the in-pane find bar over the visible session (⌘F,
    /// juancode-972). Idempotent when already open — the token bump pulls focus
    /// back to the field so a repeat ⌘F re-arms it.
    func showFindBar() {
        showingFindBar = true
        findFocusToken &+= 1
    }

    /// Close the find bar and return keyboard focus to the terminal (Esc).
    func closeFindBar() {
        guard showingFindBar else { return }
        showingFindBar = false
        focusTerminal()
    }

    /// Manually re-measure the live terminal and force a SIGWINCH — recovers a pane
    /// left mis-sized by a resize the automatic resync missed. Wired to the toolbar
    /// and the View menu (⌃⇧R).
    func resyncTerminalGeometry() {
        terminalResyncToken &+= 1
    }

    /// Hard-refresh the live terminal: rebuild the view so it replays the full
    /// scrollback and repaints cleanly. Recovers a pane whose render is corrupted
    /// (garbled glyphs / half-drawn TUI) — a geometry resync can't fix that.
    ///
    /// The replay alone can't heal the visible screen: scrollback is raw bytes
    /// recorded at whatever widths the session lived through, so after a resize
    /// the tail re-renders just as mis-wrapped — and re-sending an unchanged grid
    /// is a no-op SIGWINCH the CLI never hears, so it never repaints ("refresh
    /// just breaks it"). Chase the replay with a geometry resync — a genuine
    /// SIGWINCH — so the CLI redraws the live screen at the current grid; history
    /// above stays best-effort. Delayed because the recreated view seeds its
    /// resync-token cache at creation: a bump before it exists is invisible, so
    /// wait out view recreation + surface attach + replay.
    func refreshTerminal() {
        terminalRefreshToken &+= 1
        // Re-key only the visible pooled pane: its SwiftUI identity folds the
        // token, so the bump recreates just that pane (fresh subscribe + full
        // replay) while the hidden keep-alive panes stay mounted untouched.
        if let sel = selection { livePanes.bumpRefresh(sel, to: terminalRefreshToken) }
        Task { @MainActor [weak self] in
            await Nap.duration(.milliseconds(600))
            self?.terminalResyncToken &+= 1
        }
    }

    /// Deep refresh (the toolbar Refresh button): restart the CLI process behind
    /// the selected pane and `--resume` its conversation, WITHOUT re-seeding the
    /// recorded scrollback. The CLI reprints the transcript itself from its own
    /// session file, so the whole pane repaints clean at the current grid.
    ///
    /// This is the refresh that actually heals resize garble: the damage lives in
    /// the recorded byte stream (frames emitted mid-resize), so `refreshTerminal`'s
    /// rebuild+replay faithfully reproduces it ("refresh does nothing"). Only a
    /// transcript reprint discards those bytes. Cost: any in-flight reply is
    /// dropped — this is an explicit repair action, not a routine one.
    func deepRefreshSelectedTerminal() {
        guard let id = currentSessionId else { return }
        Task { @MainActor [weak self] in _ = await self?.deepRefresh(id) }
    }

    /// Kill `id`'s live pty (if any), wait for the exit to finalize, then resume
    /// its conversation at the same grid with a clean pane (no scrollback seed).
    /// Falls back to the rebuild+replay refresh — and returns false — when the
    /// session has no resumable conversation (a resume there would boot a FRESH
    /// conversation and genuinely lose the pane's content).
    @discardableResult
    func deepRefresh(_ id: String, grid: (cols: Int, rows: Int)? = nil) async -> Bool {
        // Already restarting: a second kill would hit the CLI that is just coming back.
        guard !isActivating(id) else { return false }
        guard let meta = core.session(id) ?? metaCache[id],
              meta.cliSessionId != nil, !resumeNeedsFreshStart(meta) else {
            if showingAgentMap { mapStore.refreshTerminal(id) }
            else if selection == id { refreshTerminal() }
            return false
        }
        activatingSessions.insert(id)
        defer { activatingSessions.remove(id) }
        var g = grid
        if let live = liveSession(id) {
            g = g ?? live.appliedGrid()
            live.kill()
            // Wait for handleExit to land (persist + registry unregister) —
            // `reactivate` no-ops while the session still reads as live. Bounded:
            // kill() escalates SIGTERM→SIGKILL itself, so a wedged CLI still exits.
            var waitedMs = 0
            while isLive(id), waitedMs < 6000 {
                await Nap.duration(.milliseconds(100))
                waitedMs += 100
            }
        }
        return await reactivate(id, grid: g, seedPrior: false)
    }

    /// The detail view is showing session `id` live: make sure the keep-alive pane
    /// pool has its entry at the MRU front (juancode-073). Called synchronously
    /// from the `selection` setter for ordinary switches, and again from the
    /// detail view once a reactivation or a permissions flip mints a new live
    /// `Session` behind the same id.
    func noteLivePaneVisible(_ id: String) {
        // A paired session's partner is on screen too, so it must not be the one the
        // pool evicts. Noted first, so `id` still ends up at the MRU front.
        if let partner = sessionPair(for: id)?.partner(of: id) {
            livePanes.noteVisible(partner, refresh: terminalRefreshToken) { [core] in
                core.pooledSession($0)
            }
        }
        livePanes.noteVisible(id, refresh: terminalRefreshToken) { [core] in
            core.pooledSession($0)
        }
    }

    /// The pair `id` is shown in, if any.
    func sessionPair(for id: String) -> SessionPair? {
        TerminalBackend.shared.useGhostty ? sessionPairs.pair(for: id) : nil
    }

    /// A sidebar session was dropped on `target`'s pane in `zone`: show both, with
    /// `target` keeping the keyboard. An in-place editor split on either gives way
    /// (its editor stays open as a tab, back once the pair ends).
    func splitSession(_ target: String, with dropped: String, zone: SessionDropZone) {
        guard TerminalBackend.shared.useGhostty, target != dropped,
              sessions.contains(where: { $0.id == target && $0.kind != .editor }),
              let meta = sessions.first(where: { $0.id == dropped }),
              meta.kind != .editor
        else { return }
        if showingAgentMap {
            splitOnAgentMap(target, with: dropped, zone: zone)
            if currentSessionId != target { openOnAgentMap(target) }
            return
        }
        LayoutTransitionGate.shared.begin()
        for id in [target, dropped] where editorTabs.splitAxis(for: id) != nil {
            editorTabs.unsplit(for: id, keeping: .agent)
        }
        if editorTabs.activeTab(for: target) == .editor { editorTabs.select(.agent, for: target) }
        editorTabs.select(.agent, for: dropped)
        sessionPairs.split(target, with: dropped, zone: zone)
        if selection != target { selection = target }
        noteLivePaneVisible(target)
        markPaneOpening(dropped)
        applyReaperProtection()
        focusTerminal()
    }

    /// Back to one session in the pane, `keeping` it. The other keeps running, like
    /// any session not on screen.
    func closeSessionSplit(keeping: String) {
        guard sessionPairs.pair(for: keeping) != nil else { return }
        LayoutTransitionGate.shared.begin()
        sessionPairs.remove(session: keeping)
        if selection != keeping { selection = keeping }
        applyReaperProtection()
        focusTerminal()
    }

    func splitTarget(for id: String) -> String? {
        guard TerminalBackend.shared.useGhostty,
              let target = currentSessionId,
              target != id, sessionPair(for: target)?.contains(id) != true,
              [target, id].allSatisfy({ candidate in
                  !isExternal(candidate) && sessions.contains { $0.id == candidate && $0.kind != .editor }
              }) else { return nil }
        return target
    }

    func openInSplit(_ id: String) {
        guard let target = splitTarget(for: id) else { return }
        if showingAgentMap { return splitOnAgentMap(target, with: id) }
        let zone: SessionDropZone = sessionPair(for: target)?.second == target ? .leading : .trailing
        selectSidebarSession(target)
        splitSession(target, with: id, zone: zone)
    }

    /// Swap a pair's two panes.
    func swapSessionSplit(_ id: String) {
        guard sessionPairs.pair(for: id) != nil else { return }
        LayoutTransitionGate.shared.begin()
        sessionPairs.swap(for: id)
    }

    /// A pair's divider drag settled. Called once on release, like `setSplitFraction`.
    func setSessionPairFraction(_ fraction: Double, for id: String) {
        sessionPairs.setFraction(fraction, for: id)
    }

    /// Make the paired pane the user clicked into the selection, so the header,
    /// the right rail and the shortcuts follow the keyboard. No focus bump: the click
    /// already gave it the keyboard.
    func activatePairedPane(_ id: String) {
        guard selection != id, sessionPair(for: id)?.contains(selection ?? "") == true else { return }
        selection = id
    }

    /// Whether the projects (sessions-by-folder) sidebar column is visible. RootView
    /// binds NavigationSplitView's columnVisibility to this, so the ⌃S shortcut can
    /// show/hide it programmatically while the native toolbar toggle stays in sync.
    /// The didSet is the one choke point both paths share: NavigationSplitView
    /// animates the collapse, bursting intermediate grids into the terminal resize
    /// path, so mark it a layout transition — the coordinators hold the intermediate
    /// grids and settle once. 500ms spans the split-view slide plus both settle
    /// windows, matching the bottom-terminal toggle.
    /// Bumped by `revealInSidebar` so the sidebar re-expands and scrolls to the selection
    /// even when it did not change (an `onChange` of `selection` would not fire).
    var sidebarRevealToken = 0
    /// Remembered across launches; hidden, the window keeps the collapsed icon rail.
    var projectsSidebarVisible = UserDefaults.standard.object(forKey: "sidebar.projectsVisible") as? Bool ?? true {
        didSet {
            guard oldValue != projectsSidebarVisible else { return }
            UserDefaults.standard.set(projectsSidebarVisible, forKey: "sidebar.projectsVisible")
            if projectsSidebarVisible { LocalAnalytics.track("panel.projectsSidebar") }
            LayoutTransitionGate.shared.begin(for: .milliseconds(500))
        }
    }

    func toggleProjectsSidebar() {
        projectsSidebarVisible.toggle()
    }

    /// ⌘C: the session's diff review (⌘⇧D), closed when it already shows.
    func toggleChangesPanel() {
        LocalAnalytics.track("panel.changes")
        toggleDiffReview()
    }

    func scrollback(_ id: String) -> [UInt8] {
        core.liveSession(id)?.getScrollback() ?? core.storedScrollback(id) ?? []
    }

    private func watch(_ s: any LiveSession) {
        setActivity(s.id, s.activity)
        // Every session reaches here exactly once per pty (registry `onCreate`, plus a
        // sweep at init), which is also the right moment to start waiting for its
        // first painted byte.
        watchFirstPaneOutput(s)
        // Editor sessions (nvim etc.) aren't agent turns — their screen churn must
        // never ding a notification, bump the Dock badge, or set the sidebar's
        // "done" check. Their activity is still tracked for the spinner.
        let isEditor = s.meta.kind == .editor
        // A relaunch never sees the busy → idle edge of a turn that already ended.
        if !isEditor, s.activity == .idle { readProseQuestion(s.id, restored: true) }
        activityCancels[s.id]?()
        activityCancels[s.id] = s.onActivity { [weak self] st, notify in
            Task { @MainActor in
                guard let self else { return }
                let prev = self.activities[s.id]
                // Assign only on a real change. This handler runs on the typing path —
                // a keystroke echoes, the detector re-evaluates, and an `@Observable`
                // write notifies even when the value is identical, re-running the
                // sidebar on the main thread while the echo waits to paint (juancode-2n0).
                self.setActivity(s.id, st)
                if isEditor {
                    // An editor pane's activity still feeds its row glyph, and .editor
                    // sessions sort with the rest, so the projection follows even though
                    // none of the turn-end bookkeeping below applies to them.
                    self.syncSidebarOrder()
                    return
                }
                // A turn that ends in front of the owner is seen work.
                if prev != st, st != .busy, self.isWatchingSession(s.id) {
                    self.openedSessions.open([s.id], at: nowMs())
                }
                // Sidebar "done since you last looked" check (juancode-t9p): set on
                // a turn finishing off-screen, dropped when a new turn starts.
                switch unseenCompletionEffect(prev: prev, next: st, notify: notify,
                                              isSelected: self.currentSessionId == s.id) {
                // Set/Set insert and remove both go through the observable setter even
                // when the membership doesn't change, so both are guarded too.
                case .set: if !self.unseenCompletions.contains(s.id) { self.unseenCompletions.insert(s.id) }
                case .clear: if self.unseenCompletions.contains(s.id) { self.unseenCompletions.remove(s.id) }
                case .none: break
                }
                // Both inputs the sidebar order reads (activity bucket, done-unseen) have
                // settled for this edge; re-project once. A no-op unless a row moved.
                self.syncSidebarOrder()
                // `notify` marks a real turn boundary (the agent finished or now
                // needs you). Bounce the Dock + bump the badge so background work is
                // noticeable. See `notifyTurnEnd`.
                if notify, !(st == .waitingInput && self.needsYouDismissals.isWaitingIgnored(s.id)) {
                    self.notifyTurnEnd(sessionId: s.id, state: st)
                }
                self.trackProseQuestion(s.id, prev: prev, next: st)
                // Same edge, off-device surfacing: an OS notification for a session
                // that isn't the one you're watching (juancode-bao). The pure
                // `agentNotificationEffect` owns the suppression (watched session,
                // teardown resets, non-boundary edges).
                if let kind = agentNotificationEffect(
                    prev: prev, next: st, notify: notify,
                    isSelected: self.isWatchingSession(s.id), appActive: NSApp.isActive,
                    hasOrchestrator: ProseQuestionRouting.requiresOrchestrator(s.id, chains: self.chains, sessions: self.sessions)),
                   !(kind == .waitingForInput && self.needsYouDismissals.isWaitingIgnored(s.id)) {
                    self.postAgentNotification(sessionId: s.id, kind: kind)
                }
                // The agent stays `busy` through a turn (including any file edits) and
                // flips to idle / waiting-input when it finishes — so a busy → non-busy
                // transition is the moment the working tree has settled. Re-diff then so
                // the Changes panel reflects the agent's edits without a manual Refresh.
                // Scoped to sessions whose diff is already cached (panel has been opened)
                // or the selected one, to avoid shelling out to git for every background
                // session on every turn.
                if prev == .busy, st != .busy,
                   self.diffBySession[s.id] != nil || self.currentSessionId == s.id {
                    self.loadChanges(s.id)
                }
                // Review nudge: on that same settle edge, compute a cheap change
                // summary for every agent session so a dirty tree surfaces a badge
                // (sidebar) + banner even for background work no panel has opened.
                if shouldComputeChangeBadge(prev: prev, next: st, notify: notify, isEditor: isEditor) {
                    self.refreshChangeStat(s.id)
                }
            }
        }
        s.onExit { [weak self] _ in Task { @MainActor in
            guard let self else { return }
            // An editor pane (nvim) that quits (:q) is gone from the list; if it was
            // selected, land back on the session it was opened from instead of an
            // empty (black) detail pane, and refocus that terminal.
            if s.meta.kind == .editor, self.selection == s.id,
               let parent = s.meta.parentSessionId, !self.showingAgentMap {
                self.selection = parent
                self.refresh()
                self.focusTerminal()
                return
            }
            self.refresh()
        } }
        // A CLI-derived title / usage landing from the title poll (or a rename /
        // archive) mutates the live meta without a turn edge. Patch that one row in
        // place rather than rebuilding the whole list from `store.list()` every 4s
        // per running session (juancode-5qw.8) — so the sidebar leaves the
        // "Claude Code · <project>" fallback without re-deriving every row.
        metaCancels[s.id]?()
        metaCancels[s.id] = s.onMetaChange { [weak self] meta in
            Task { @MainActor in self?.applyMetaPatch(meta) }
        }
    }

    /// Whether a session reaching a turn boundary notifies you (Dock bounce + badge).
    /// Persisted; on by default. Toggle from the View menu (or `defaults write`).
    var notifyOnTurnEnd: Bool = UserDefaults.standard.object(forKey: notifyDefaultsKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(notifyOnTurnEnd, forKey: notifyDefaultsKey) }
    }

    /// Outbound notification webhook URL (juancode-xac). When set, a turn-end /
    /// needs-input event POSTs a Slack-compatible JSON body here so background work
    /// reaches you off-device. Empty = off. Nothing is ever sent without this URL.
    /// Edited from Settings → Sessions.
    ///
    /// The POST itself is the DAEMON's now (juancode-52e8.14.7), so this field is a
    /// view onto the daemon's own config file rather than the source of truth: it
    /// seeds from `notify.json` and writes every edit straight back there. The
    /// `UserDefaults` copy is kept only so a fresh install that has never had a daemon
    /// still shows what was typed. That is the whole point of the move — a webhook the
    /// app fired stopped firing the moment you quit the app, which is exactly when you
    /// need it.
    var notifyWebhookUrl: String = NotifyConfig.webhookURL()
        ?? UserDefaults.standard.string(forKey: notifyWebhookUrlKey) ?? "" {
        didSet {
            UserDefaults.standard.set(notifyWebhookUrl, forKey: notifyWebhookUrlKey)
            NotifyConfig.setWebhookURL(notifyWebhookUrl)
        }
    }

    /// Light / dark / follow-system appearance (juancode light/dark toggle). Persisted;
    /// drives the SwiftUI `preferredColorScheme` (RootView) and the AppKit window chrome
    /// (`applyAppearance`). Defaults to dark to preserve the app's pure-black look.
    var themePreference: ThemePreference = .persisted {
        didSet {
            UserDefaults.standard.set(themePreference.rawValue, forKey: ThemePreference.defaultsKey)
            applyAppearance()
        }
    }

    /// Push `themePreference` to the AppKit layer (title bar, menus, scrollers). The
    /// SwiftUI content tree follows via RootView's `preferredColorScheme`. `nil`
    /// appearance means "follow the system" (the `.system` choice).
    func applyAppearance() {
        NSApp.appearance = themePreference.nsAppearance
    }

    /// While on, hold a power assertion that blocks the Mac from idle-sleeping, so a
    /// long-running prompt isn't cut off when you step away (the app already opts out
    /// of App Nap in `AppDelegate`, but that variant still permits idle system sleep —
    /// this is the stronger, user-controlled version). Persisted; on by default so a
    /// walked-away Mac never idle-sleeps mid-prompt unless you opt out.
    /// Toggle from the top toolbar (cup, next to the bell) or the View menu (⌃⇧A).
    var keepAwake: Bool = (UserDefaults.standard.object(forKey: keepAwakeDefaultsKey) as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(keepAwake, forKey: keepAwakeDefaultsKey)
            applyKeepAwake()
        }
    }

    /// The held idle-sleep assertion, when `keepAwake` is on. `nil` means the Mac is
    /// free to idle-sleep as usual.
    @ObservationIgnored private var keepAwakeToken: NSObjectProtocol?

    /// Sessions the global pause put to sleep, so play knows exactly which rows to
    /// bring back. Persisted: quitting while paused is common (that is half of why
    /// you paused), and losing the set would strand every one of them asleep with no
    /// way to tell them from a session you slept yourself.
    ///
    /// The set itself lives on `core.globalPause`, not here (juancode-tnxx). It used
    /// to be a `Set` on this model behind `UserDefaults`, which made it desktop-only:
    /// a `pauseAll` from the phone had nowhere to record what it slept, and a play
    /// from the phone had no set to revive. One book per launch, and the `/ws`
    /// surface publishes it as `pauseState`, so both surfaces read the same thing.
    ///
    /// Non-empty *is* the paused state — see `isGloballyPaused`.
    var pausedSessionIds: Set<String> { core.globalPause.paused }

    /// True while a global pause is in effect. Drives the toolbar button's pause/play
    /// face and its badge count.
    var isGloballyPaused: Bool { !pausedSessionIds.isEmpty }

    /// Acquire or release the idle-system-sleep assertion to match `keepAwake`.
    /// Idempotent: re-applying the current state is a no-op.
    private func applyKeepAwake() {
        if keepAwake {
            guard keepAwakeToken == nil else { return }
            keepAwakeToken = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled],
                reason: "Keep Awake: running prompts must not be interrupted by sleep")
        } else if let token = keepAwakeToken {
            ProcessInfo.processInfo.endActivity(token)
            keepAwakeToken = nil
        }
    }

    /// Idle window (minutes) after which the core's reaper puts a session to
    /// sleep: it kills the CLI process tree to free RAM once the session has been
    /// *verifiably* idle for this long, leaving a dormant, resumable tile. `0`
    /// means never — reaping is off. Persisted and edited from Settings → Sessions
    /// (⌘,); pushed into the reaper live via `applyReaperWindow`.
    var autoCloseIdleMinutes: Int = UserDefaults.standard.object(forKey: autoCloseIdleMinutesKey) as? Int ?? 60 {
        didSet {
            UserDefaults.standard.set(autoCloseIdleMinutes, forKey: autoCloseIdleMinutesKey)
            applyReaperWindow()
        }
    }

    /// Push the effective idle window into the reaper. `JUANCODE_REAP_IDLE_MINUTES`
    /// wins when set (the usual env-beats-config precedence); otherwise the user's
    /// Settings value rules, including `0` = disabled.
    private func applyReaperWindow() {
        let minutes = Config.reapIdleMinutesOverride ?? autoCloseIdleMinutes
        Task { [core] in await core.setReaperIdleWindow(minutes: minutes) }
    }

    /// The Oracle session showing in the dock's chat, mirrored from
    /// `OracleModel.oracleSessionId` (which owns it) so the reaper-protection set
    /// can name it. Oracle sessions are never the sidebar `selection`, so without
    /// this the one you are talking to is as reapable as any background pane.
    var activeOracleSessionId: String? {
        didSet {
            if activeOracleSessionId != oldValue { applyReaperProtection() }
        }
    }

    /// Last set pushed to the reaper, so the periodic re-push is a no-op when
    /// nothing moved.
    @ObservationIgnored private var pushedProtectedIds: Set<String>?

    /// Tell the reaper which sessions must never be slept: the pane you have open,
    /// the active Oracle, the sessions marked Keep Alive, and restored sessions whose
    /// Continue offer is still pending: a revived mid-turn agent sits idle at its
    /// prompt, and the live cap would otherwise sleep it before anyone continues the
    /// work it died in. Called from every path that can change either (the
    /// `selection` setter, the Oracle's session switch) and again on the health
    /// tick, so a navigation path added later can't silently leave the set stale.
    func applyReaperProtection() {
        let open = [selection, mapPanelSessionId].compactMap { $0 }
        let partners = open.compactMap { sessionPair(for: $0)?.partner(of: $0) }
        let ids = Set(open + partners + [activeOracleSessionId].compactMap { $0 })
            .union(keepAliveSessions)
            .union(restorePlan.midTurn.subtracting(handledContinueOffers))
        guard ids != pushedProtectedIds else { return }
        pushedProtectedIds = ids
        Task { [core] in await core.setReaperProtectedIds(ids) }
    }

    /// Estimated-cost budget in USD (juancode-qoc). `0` = off. When set, the sidebar
    /// total turns amber past the warn threshold and red at/over budget. Compared
    /// against summed `SessionUsage.costUsd`. Persisted; edited from Settings → Sessions.
    var costBudgetUsd: Double = UserDefaults.standard.object(forKey: costBudgetUsdKey) as? Double ?? 0 {
        didSet { UserDefaults.standard.set(costBudgetUsd, forKey: costBudgetUsdKey) }
    }
    /// Percent-of-budget at which the total goes amber (default 80). Persisted.
    var costBudgetWarnPercent: Int = UserDefaults.standard.object(forKey: costBudgetWarnPercentKey) as? Int ?? 80 {
        didSet { UserDefaults.standard.set(costBudgetWarnPercent, forKey: costBudgetWarnPercentKey) }
    }

    /// Evaluate a spend figure against the current budget (juancode-qoc). `.off`
    /// when no budget is set. Used by the sidebar total footer.
    func budgetStatus(forSpend spentUsd: Double?) -> BudgetStatus {
        evaluateBudget(spentUsd: spentUsd, budgetUsd: costBudgetUsd, warnPercent: costBudgetWarnPercent)
    }

    /// User's custom sidebar project order (folder cwds). Folders not listed here
    /// fall back to alphabetical, after the ordered ones. Persisted; driven by
    /// drag-and-drop on the folder headers.
    var projectOrder: [String] = (UserDefaults.standard.array(forKey: projectOrderKey) as? [String]) ?? [] {
        didSet { UserDefaults.standard.set(projectOrder, forKey: projectOrderKey) }
    }

    /// Projects the user removed from the sidebar (folder cwds). Purely a display
    /// filter: the sessions stay alive and reachable (jump palette, Telegram), and
    /// starting a new session in the folder brings it back. Persisted.
    var hiddenProjects: Set<String> = Set(
        (UserDefaults.standard.array(forKey: hiddenProjectsKey) as? [String]) ?? []
    ) {
        didSet {
            repoFolderCache.removeAll()
            UserDefaults.standard.set(Array(hiddenProjects), forKey: hiddenProjectsKey)
        }
    }

    func isProjectHidden(_ cwd: String) -> Bool { hiddenProjects.contains(cwd) }

    /// Hide one project's folder from the sidebar. Animated so the section slides
    /// out instead of vanishing mid-frame.
    func hideProject(_ cwd: String) {
        withAnimation(.easeOut(duration: 0.18)) { _ = hiddenProjects.insert(cwd) }
    }

    /// Bring a removed project back. Also called on session creation, so a folder
    /// you start work in can never stay invisible.
    func unhideProject(_ cwd: String) {
        guard hiddenProjects.contains(cwd) else { return }
        withAnimation(.easeOut(duration: 0.18)) { _ = hiddenProjects.remove(cwd) }
    }

    /// User's manual within-project session order: project cwd → ordered session
    /// ids. Sessions not listed rest where the default sort puts them; sessions
    /// needing attention bubble above this order temporarily without rewriting it
    /// (see `manualWithBubblePrecedes`). Persisted; driven by drag-and-drop on
    /// the sidebar's session rows.
    var sessionOrder: [String: [String]] = (UserDefaults.standard.dictionary(forKey: sessionOrderKey) as? [String: [String]]) ?? [:] {
        didSet { UserDefaults.standard.set(sessionOrder, forKey: sessionOrderKey) }
    }

    /// Sessions the user pinned to the top of their project's list. A pinned row
    /// sorts above everything else in its folder (including one waiting on a reply)
    /// without touching `sessionOrder`, so unpinning drops it back where it was.
    /// Persisted.
    var pinnedSessions: Set<String> = Set(
        (UserDefaults.standard.array(forKey: pinnedSessionsKey) as? [String]) ?? []
    ) {
        didSet { UserDefaults.standard.set(Array(pinnedSessions), forKey: pinnedSessionsKey) }
    }

    func isPinned(_ id: String) -> Bool { pinnedSessions.contains(id) }

    /// Sessions the user told the idle reaper never to sleep — e.g. one waiting on
    /// subscribed alerts it would otherwise miss while dormant. Merged into the
    /// reaper's protected set, which also exempts them from the live-session cap.
    /// Persisted.
    var keepAliveSessions: Set<String> = Set(
        (UserDefaults.standard.array(forKey: keepAliveSessionsKey) as? [String]) ?? []
    ) {
        didSet {
            UserDefaults.standard.set(Array(keepAliveSessions), forKey: keepAliveSessionsKey)
            applyReaperProtection()
        }
    }

    func isKeptAlive(_ id: String) -> Bool { keepAliveSessions.contains(id) }

    func toggleKeepAlive(_ id: String) {
        LocalAnalytics.track("sessionAction.keepAlive", sessionId: id)
        if keepAliveSessions.contains(id) { keepAliveSessions.remove(id) } else { keepAliveSessions.insert(id) }
    }

    /// Pin/unpin one session. Animated so the row slides to (or back from) the top
    /// instead of teleporting.
    func togglePinned(_ id: String) {
        LocalAnalytics.track("sessionAction.pin", sessionId: id)
        withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
            if pinnedSessions.contains(id) {
                pinnedSessions.remove(id)
            } else {
                pinnedSessions.insert(id)
            }
        }
    }

    /// Per-project default for the folder "+" button: when a project's cwd is
    /// mapped to `true`, a new session started from its header lands on a fresh
    /// git worktree instead of the project checkout. Keyed by project cwd, same
    /// pattern as `sessionOrder`. Persisted.
    var worktreeByProject: [String: Bool] = (UserDefaults.standard.dictionary(forKey: worktreeByProjectKey) as? [String: Bool]) ?? [:] {
        didSet { UserDefaults.standard.set(worktreeByProject, forKey: worktreeByProjectKey) }
    }

    /// App-wide default behind `worktreeByProject`: what a project that has never
    /// been switched either way does. Settings → Sessions edits this one, so a user
    /// who always wants isolation sets it once instead of per project. Persisted.
    var worktreeDefaultAll: Bool = UserDefaults.standard.bool(forKey: worktreeDefaultAllKey) {
        didSet { UserDefaults.standard.set(worktreeDefaultAll, forKey: worktreeDefaultAllKey) }
    }

    /// Whether the folder "+" should isolate new sessions onto a worktree for `cwd`:
    /// the project's own setting when it has one, else the app-wide default.
    func worktreeDefault(forProject cwd: String) -> Bool {
        worktreeByProject[cwd] ?? worktreeDefaultAll
    }

    /// Flip the per-project worktree default, dropping the entry when it agrees with
    /// the app-wide default so the blob doesn't accumulate stale project keys — and
    /// so a project left alone keeps following that default when it later changes.
    func setWorktreeDefault(_ on: Bool, forProject cwd: String) {
        var next = worktreeByProject
        if on == worktreeDefaultAll { next[cwd] = nil } else { next[cwd] = on }
        worktreeByProject = next
    }

    let tiltRuntime = TiltRuntimeMonitor()

    /// Per-project run commands behind the play buttons, keyed by project cwd.
    /// Persisted; a project without a main command shows its play button as "set up".
    var runCommandsByProject: [String: RunCommand.Pair] =
        (UserDefaults.standard.dictionary(forKey: runCommandByProjectKey) ?? [:])
            .mapValues { RunCommand.Pair(plist: $0) } {
        didSet {
            UserDefaults.standard.set(runCommandsByProject.mapValues(\.plist), forKey: runCommandByProjectKey)
            writeRunCommandsMirror()
        }
    }

    /// Nil unless the app passes it, so a test's model never overwrites the owner's mirror.
    @ObservationIgnored private let runCommandsMirrorPath: String?

    private func writeRunCommandsMirror() {
        guard let runCommandsMirrorPath else { return }
        RunCommand.writeMirror(runCommandsByProject, to: runCommandsMirrorPath)
    }

    /// The prompt "Address comments" sends, as last edited; the built-in one until then.
    var addressCommentsTemplate: String =
        UserDefaults.standard.string(forKey: addressCommentsTemplateKey)
            ?? PrAddressComments.defaultTemplate {
        didSet {
            // The default is not stored, so an improved built-in reaches everyone who
            // never customised it.
            if addressCommentsTemplate == PrAddressComments.defaultTemplate {
                UserDefaults.standard.removeObject(forKey: addressCommentsTemplateKey)
            } else {
                UserDefaults.standard.set(addressCommentsTemplate, forKey: addressCommentsTemplateKey)
            }
        }
    }

    /// Per repo, the comment that re-triggers its reviewer (`/review` in luma-core).
    var addressCommentsReviewCommands: [String: String] =
        UserDefaults.standard.dictionary(forKey: addressCommentsReviewCommandKey)
            as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(addressCommentsReviewCommands, forKey: addressCommentsReviewCommandKey) }
    }

    /// The saved trigger, else the one the repo's checkout declares in its workflows.
    func addressCommentsReviewCommand(forRepo repo: String) -> String {
        if let saved = addressCommentsReviewCommands[repo.lowercased()] { return saved }
        guard let root = folder(forRepo: repo) else { return "" }
        if let hit = detectedReviewCommands[root] { return hit }
        // shortcut: read once per checkout per app run; a workflow added later needs a relaunch.
        let found = PrAddressComments.detectedReviewCommand(repoRoot: root) ?? ""
        detectedReviewCommands[root] = found
        return found
    }

    @ObservationIgnored private var detectedReviewCommands: [String: String] = [:]

    func setAddressCommentsReviewCommand(_ command: String, forRepo repo: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        var next = addressCommentsReviewCommands
        next[repo.lowercased()] = trimmed.isEmpty ? nil : trimmed
        addressCommentsReviewCommands = next
    }

    /// The saved run commands for project `cwd` (empty when none are set).
    func runCommands(forProject cwd: String) -> RunCommand.Pair {
        runCommandsByProject[cwd] ?? .init()
    }

    /// Save the run commands for project `cwd`, dropping the entry when both are blank.
    func setRunCommands(_ pair: RunCommand.Pair, forProject cwd: String) {
        var next = runCommandsByProject
        next[cwd] = pair.isEmpty ? nil : pair
        runCommandsByProject = next
    }

    /// The command a session's ▶ runs: its project's worktree command when the
    /// session is on a worktree (falling back to the main one), else the main one.
    func runCommand(forSession meta: SessionMeta) -> String? {
        let project = repoRoot(forSession: meta)
        return runCommands(forProject: project).command(inWorktree: meta.cwd != project)
    }

    /// Persist a new manual order for one project, pruning ids of deleted
    /// sessions (and emptied projects) across the whole blob while we're writing.
    func setSessionOrder(_ ids: [String], forProject cwd: String) {
        var next = sessionOrder
        next[cwd] = ids
        let valid = Set((sessions + externalSessions).map(\.id))
        sessionOrder = prunedSessionOrder(next, keeping: valid)
        // A reconnect or discovery refresh can leave this snapshot incomplete.
        // Only explicit deletion removes pins, so absent sessions keep their pin.
    }

    /// Custom dev ports the user saved in the Kill Port utility, added on top of the
    /// built-in suggestions. Persisted; kept sorted and unique.
    var savedPorts: [Int] = (UserDefaults.standard.array(forKey: savedPortsKey) as? [Int]) ?? [] {
        didSet { UserDefaults.standard.set(savedPorts, forKey: savedPortsKey) }
    }

    /// Save a custom port (no-op if out of range or already saved/suggested).
    func addSavedPort(_ port: Int) {
        guard (1...65535).contains(port), !savedPorts.contains(port) else { return }
        savedPorts = (savedPorts + [port]).sorted()
    }

    /// Forget a saved custom port.
    func removeSavedPort(_ port: Int) {
        savedPorts.removeAll { $0 == port }
    }

    /// At a turn boundary — background work finishing or now needing your reply —
    /// bounce the Dock icon and bump the unread badge count instead of chiming.
    /// `.criticalRequest` bounces until you focus the app (the agent is blocked on
    /// you); `.informationalRequest` bounces once (it's just done). Skipped for the
    /// one session you're already watching (app frontmost + selected).
    private func notifyTurnEnd(sessionId: String, state: SessionActivity) {
        guard notifyOnTurnEnd else { return }
        if state == .idle, ProseQuestionRouting.requiresOrchestrator(sessionId, chains: chains, sessions: sessions) { return }
        if isWatchingSession(sessionId) { return }
        // Only a session blocked on you goes in the bell/unread list; a finished turn keeps
        // just its green done-unseen check (`unseenCompletions`).
        if state == .waitingInput {
            unreadSessions.insert(sessionId)
            updateDockBadge()
        }
        NSApp.requestUserAttention(state == .waitingInput ? .criticalRequest : .informationalRequest)
    }

    func enableNativeNotifications() {
        notifyOnTurnEnd = true
        agentNotifier.enableNotifications()
    }

    /// Deliver (or replace) the OS notification for a background session at a turn
    /// boundary (juancode-bao). Whether to fire at all is already decided by
    /// `agentNotificationEffect` at the call site; this only builds the copy, applies
    /// the same global mute (`notifyOnTurnEnd`) the Dock bounce respects, and hands off to the thin `AgentNotifier`.
    private func postAgentNotification(sessionId: String, kind: AgentNotificationKind, body: String? = nil) {
        guard notifyOnTurnEnd else { return }
        let meta = (sessions + externalSessions).first { $0.id == sessionId }
        let folder = meta.map { ($0.cwd as NSString).lastPathComponent } ?? ""
        agentNotifier.post(
            sessionId: sessionId,
            title: meta?.title ?? "Agent",
            subtitle: folder,
            body: body ?? (kind == .waitingForInput ? "Waiting for your input" : "Finished a turn"),
            critical: kind == .waitingForInput)
    }

    /// Land on the session a clicked notification points at (juancode-bao): bring the
    /// app forward and select that pane, or open an assistant chat in the main pane.
    /// Selection clears the pending unread + OS notification
    /// through `clearUnread`.
    func revealSession(_ id: String) {
        NSApp.activate(ignoringOtherApps: true)
        if isOracleSession(id) {
            openAssistantChat?(id)
        } else if showingAgentMap {
            // On the map: open it in the session panel rather than swap the map for the pane.
            agentNotifier.clear(sessionId: id)
            openOnAgentMap(id)
        } else {
            selection = id
            flashFocusRim() // land the eye on the pane the notification pointed at
        }
    }

    /// Ids of every ticket the Beads boards have loaded.
    var knownTicketIds: [String] { beadsByCwd.flatMap { $1.issues.map(\.id) } }

    /// Ticket id → title across the loaded boards.
    var knownTicketTitles: [String: String] {
        Dictionary(beadsByCwd.flatMap { $1.issues.map { ($0.id, $0.title) } }, uniquingKeysWith: { a, _ in a })
    }

    /// ⌘-click on a word in any terminal pane (the Assistant dock included): a session
    /// id reveals that session, a chain slug opens the chain, a ticket id opens it in
    /// Beads with its actions. False when the word is none of those, so the click
    /// falls through to path / normal handling.
    func openTerminalRef(_ word: String) -> Bool {
        let tickets = beadsByCwd.flatMap { cwd, result in result.issues.map { (id: $0.id, cwd: cwd) } }
        // An id past the load limit still resolves: ask the store for that one word.
        let token = word.trimmingCharacters(in: CharacterSet(charactersIn: "`'\"()[]{}<>.,:;!?").union(.whitespaces))
        let older = token.isEmpty ? [] : core.session(token.lowercased()).map { [$0.id] } ?? []
        let ref = TerminalRefLink.resolve(word, sessionIds: sessions.map(\.id) + older,
                                          chainSlugs: chains.chains.map(\.slug),
                                          ticketIds: tickets.map(\.id))
        switch ref {
        case let .session(id)?:
            revealSession(id)
        case let .chain(slug)?:
            openChain(slug: slug)
        case let .ticket(id)?:
            guard let cwd = tickets.first(where: { $0.id == id })?.cwd else { return false }
            openTicket(id, cwd: cwd)
        case nil:
            return false
        }
        return true
    }

    /// The most recently-created live session rooted in `cwd`, if any. Used to find
    /// the pinned Oracle agent session by its unique control-dir cwd.
    func liveSession(inCwd cwd: String) -> (any LiveSession)? {
        core.liveSessions()
            .filter { $0.meta.cwd == cwd }
            .max { $0.meta.createdAt < $1.meta.createdAt }
    }

    /// All persisted (incl. exited) sessions rooted in `cwd`. Used to find/clean up
    /// the pinned Oracle agent's prior sessions.
    func persistedSessions(inCwd cwd: String) -> [SessionMeta] {
        core.sessions().filter { $0.cwd == cwd }
    }

    @discardableResult
    func create(provider: ProviderId, cwd: String, skipPermissions: Bool,
                isolateWorktree: Bool, initialInput: String? = nil, select: Bool = false,
                cols: Int? = nil, rows: Int? = nil, model: String? = nil, orchestrator: Bool = false,
                worktreeName: String? = nil, dispatchId: String? = nil,
                fromSessionId: String? = nil, role: String? = nil, ticket: String? = nil,
                reclaimSlot: Bool = false, checkout: WorkspaceCheckout? = nil, chain: String? = nil,
                onCreated: (() -> Void)? = nil) async -> (any LiveSession)? {
        // A folder you're starting work in must not stay hidden — the new session
        // would land in a section nobody can see.
        unhideProject(cwd)
        unhideProject(projectCwd(for: cwd))
        // A new session lands on Agents at work as a selected pebble with its terminal in the
        // side panel, never the full-screen pane.
        if select {
            openAgentMap()
            // Typing during the spawn must not land in whatever terminal had focus.
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
        do {
            var worktree: SessionWorktree? = nil
            if isolateWorktree {
                // The core cuts it, from the repo root: a tree this app cut and
                // passed off as a plain `cwd` left the daemon's row with no
                // `worktreePath`, so closing the session reaped nothing and the
                // directory stayed on disk (juancode-asnn).
                worktree = .requested(name: worktreeName
                    ?? String(UUID().uuidString.prefix(8)).lowercased(), reclaimSlot: reclaimSlot)
            }
            // Spawn off the main actor: this resolves the CLI via a login shell and
            // forkpty()s — work that must never block the UI run loop.
            let core = core
            let cwdToUse = cwd
            let wt = worktree
            // Spawn at the given size, else the last on-screen terminal size, so the
            // CLI's alt-screen boots matching the view it'll render in (fixes "fresh
            // session opens short" / the Oracle dock garble). Oracle passes its dock
            // size explicitly since the dock is narrower than the main window.
            let grid: (cols: Int, rows: Int) = (cols != nil && rows != nil) ? (cols!, rows!) : TerminalGrid.spawn
            // The opening prompt goes ON the create, so the core delivers it with its
            // own verified paste-then-Enter (the daemon's `deliver_seed`). Seeding the
            // returned session from here instead would reach a blind paste plus a CR
            // 120ms later, so a dispatched agent sat with its prompt typed into a
            // still-booting TUI and never ran it.
            let seed: String?
            if let text = initialInput, !text.isEmpty {
                seed = orchestrator ? NewSessionDraft.orchestratorInstruction + "\n\n" + text : text
            } else {
                seed = nil
            }
            let effectiveRole = role ?? (orchestrator ? "orchestrator" : nil)
            let s = try await Task.detached(priority: .userInitiated) { [weak self] in
                try core.create(
                    provider: provider, cwd: cwdToUse, cols: grid.cols, rows: grid.rows,
                    opts: SpawnOptions(skipPermissions: skipPermissions, model: model, workspaceCheckout: checkout), worktree: wt,
                    dispatchId: dispatchId, initialInput: seed,
                    fromSessionId: fromSessionId, role: effectiveRole, ticket: ticket,
                    // A prompt that never reached the agent is said out loud: the
                    // failure mode being guarded against is a session that looks
                    // started and is silently idle.
                    onSeedFailure: { sessionId, reason in
                        Task { @MainActor in
                            guard let self else { return }
                            let title = self.core.session(sessionId)?.title ?? "the session"
                            self.errorMessage = "Couldn't deliver the prompt to \(title): \(reason)"
                        }
                    })
            }.value
            insertLiveRow(s.meta)
            if let chain { await setChain(chain, for: .session, ref: s.id) }
            scheduleRefresh()
            onCreated?()
            // The map's session panel focuses its terminal itself, as a pebble click does.
            if select { Task { await focusAgentMapWhenPlaced(s.id) } }
            return s
        } catch let confirm as WorktreeReclaimConfirm {
            pendingReclaim = PendingReclaim(confirm: confirm) { [weak self] in
                await self?.create(provider: provider, cwd: cwd, skipPermissions: skipPermissions,
                                   isolateWorktree: isolateWorktree, initialInput: initialInput,
                                   select: select, cols: cols, rows: rows, model: model, orchestrator: orchestrator,
                                   worktreeName: worktreeName, dispatchId: dispatchId,
                                   fromSessionId: fromSessionId, role: role, ticket: ticket,
                                   reclaimSlot: true, checkout: checkout, chain: chain, onCreated: onCreated)
            }
            return nil
        } catch {
            errorMessage = "Failed to start \(provider.rawValue): \(error)"
            return nil
        }
    }

    /// Fan one opening prompt across `count` parallel sessions, each in its OWN fresh
    /// git worktree, so their results can be compared side by side (the "Parallel
    /// Worktrees" flow). Every variant shares a random branch stem with a distinct
    /// letter suffix (`<stem>-a`, `<stem>-b`, …) and a pinned `"<stem> · A"`-style
    /// title so the group reads as one family in the sidebar. Worktree isolation is
    /// mandatory here — the same checkout can't back N concurrent agents — so callers
    /// only reach this when the worktree toggle is on. Keeps every session that
    /// starts and surfaces a single aggregate error for any that don't; selects the
    /// first success. Returns the sessions that started (possibly fewer than `count`).
    @discardableResult
    func createFanOut(provider: ProviderId, cwd: String, skipPermissions: Bool,
                      count: Int, initialInput: String?, model: String?, titlePrompt: String,
                      orchestrator: Bool = false) async -> [any LiveSession] {
        let letters = FanOut.letters(count: count)
        let branchStem = String(UUID().uuidString.prefix(6)).lowercased()
        let titleStem = FanOut.titleStem(for: titlePrompt)
        var created: [any LiveSession] = []
        for (i, letter) in letters.enumerated() {
            let s = await create(
                provider: provider, cwd: cwd, skipPermissions: skipPermissions,
                isolateWorktree: true, initialInput: initialInput, select: i == 0, model: model, orchestrator: orchestrator,
                worktreeName: FanOut.worktreeName(stem: branchStem, letter: letter))
            if let s {
                s.setTitle(FanOut.groupTitle(stem: titleStem, letter: letter))
                created.append(s)
            }
        }
        let failures = letters.count - created.count
        if failures > 0 {
            errorMessage = created.isEmpty
                ? "Fan-out failed: couldn't start any of \(letters.count) sessions."
                : "Fan-out: started \(created.count) of \(letters.count) sessions; \(failures) failed."
        }
        refresh()
        return created
    }

    /// Start a new session directly in a given folder + provider, bypassing the
    /// NewSessionView sheet. Mirrors the web sidebar's per-folder "+" agent menu
    /// (accept-all off). Both callers — the folder "+" popover and ⌘N
    /// (`quickNewSession`) — are explicit "give me a new session" gestures, so it
    /// opens selected on Agents at work, its terminal in the side panel.
    /// Honors the project's worktree default unless a caller overrides it.
    func createInFolder(provider: ProviderId, cwd: String, isolateWorktree: Bool? = nil) {
        let worktree = isolateWorktree ?? worktreeDefault(forProject: cwd)
        Task {
            await create(provider: provider, cwd: cwd, skipPermissions: true, isolateWorktree: worktree,
                         select: true)
        }
    }

    /// ⌘N: start the selected session's agent again in its project, no picker.
    /// Nothing selected → the New Session sheet. `from` clones that session instead
    /// (the map's open terminal, `mapNewSession`).
    func cloneSelectedSession(from id: String? = nil) {
        LocalAnalytics.track("sessionAction.clone")
        guard let t = newSessionTarget(sessionId: id) else { showingNewSession = true; return }
        NewSessionChoice.rememberProvider(t.provider)
        createInFolder(provider: t.provider, cwd: t.cwd, isolateWorktree: t.isolateWorktree)
    }

    /// ⌘⇧N: open the new-session popover on the selected session's project header.
    /// The request is held until that header (mounted, scrolled to, or revealed by
    /// the sidebar) claims it; if none does, the New Session sheet opens instead so
    /// ⌘⇧N is never a silent no-op. Nothing selected → the sheet straight away.
    func quickNewSession() {
        guard let sel = currentSessionId,
              let meta = (sessions + externalSessions).first(where: { $0.id == sel }) else {
            showingNewSession = true
            return
        }
        openNewSessionPopover(project: repoRoot(forSession: meta))
    }

    /// Ask `project`'s header for its popover; the New Session sheet if none claims it.
    func openNewSessionPopover(project: String) {
        unhideProject(project)
        projectsSidebarVisible = true
        let id = newSessionPopover.ask(project: project)
        Task { @MainActor in
            await Nap.ms(700)
            if newSessionPopover.expire(id) { workspaceEntry.open(.launcher, project: project) }
        }
    }

    /// The chain panel's "New session in chain": `NewSessionPopover` with Chain preset and
    /// `parent` (a session id) as the session it hangs under. Shown as a sheet by RootView.
    var newSessionInChain: NewSessionInChain?
    /// The map's work composer (AgentMapWorkComposer.swift), shown as a sheet by RootView.
    var mapComposer: MapComposerTarget?

    func openNewSessionInChain(chain: Chain, parent: String) {
        guard let meta = sessions.first(where: { $0.id == parent }) else { return }
        newSessionInChain = NewSessionInChain(chainSlug: chain.slug, parent: parent, project: repoRoot(forSession: meta))
    }

    /// A chain card's "+" and a map chain cell's "New session in this chain" (juancode-l4im.58):
    /// a loose member in the chain's project, its first live session member's repo.
    func openNewSessionInChain(slug: String) {
        guard let chain = chains.active.first(where: { $0.slug == slug }) else { return }
        let member = chain.members.lazy.filter { $0.kind == .session }
            .compactMap { m in self.sessions.first { $0.id == m.ref } }.first
        let project = member.map { repoRoot(forSession: $0) }
            ?? newSessionTarget().map { projectCwd(for: $0.cwd) } ?? Config.defaultCwd
        newSessionInChain = NewSessionInChain(chainSlug: slug, parent: nil, project: project)
    }

    /// The pending ⌘N ask for a project's popover; see `NewSessionPopoverSlot`.
    var newSessionPopover = NewSessionPopoverSlot()
    /// A popover prompt carried to Start chain and handed back on Cancel (juancode-hd99.7),
    /// by project; the popover takes it when it next opens there.
    var newSessionDrafts: [String: String] = [:]

    /// Where a new session cloning the selection lands: its agent (or `provider`)
    /// in its project, honoring the project's worktree default. nil with nothing
    /// selected. Shared by ⌘N and the ⌘⇧N provider chooser.
    ///
    /// The worktree default is keyed by project root (the sidebar toggle writes
    /// `group.cwd`), while `meta.cwd` is where the pty runs — the worktree dir for an
    /// isolated session — so the root is resolved before the flag is looked up, else
    /// a clone off a worktree session misses it and lands in that checkout.
    func newSessionTarget(provider: ProviderId? = nil, sessionId: String? = nil) -> NewSessionTarget? {
        guard let sel = sessionId ?? currentSessionId,
              let meta = (sessions + externalSessions).first(where: { $0.id == sel }) else {
            return nil
        }
        return .cloning(provider: provider ?? meta.provider, sessionCwd: meta.cwd,
                        repoRoot: repoRoot(forSession: meta),
                        worktreeDefault: { worktreeDefault(forProject: $0) })
    }

    /// Create alongside the selected agent, leaving it visible during the spawn.
    private(set) var creatingSplit = false

    func quickNewSplitSession() {
        guard TerminalBackend.shared.useGhostty else {
            errorMessage = "Session splits require the Ghostty terminal backend."
            return
        }
        guard !creatingSplit else { return }
        guard let target = currentSessionId,
              let meta = sessions.first(where: { $0.id == target && $0.kind != .editor }) else {
            showingNewSession = true
            return
        }
        creatingSplit = true
        let root = repoRoot(forSession: meta)
        let worktree = worktreeDefault(forProject: root)
        Task {
            defer { creatingSplit = false }
            guard let created = await create(provider: meta.provider,
                                             cwd: worktree ? root : meta.cwd,
                                             skipPermissions: true,
                                             isolateWorktree: worktree) else { return }
            // A completed spawn must not pull the user away from another session.
            guard currentSessionId == target, sessions.contains(where: { $0.id == target }) else { return }
            splitSession(target, with: created.id, zone: .trailing)
            if showingAgentMap { agentMapLastSession = created.id } else { selection = created.id }
            focusTerminal()
        }
    }

    /// Open the user's editor (`JUANCODE_EDITOR`, default nvim) IN PLACE for
    /// `sessionId`: a second tab beside its agent, rooted in the session's effective
    /// working directory (its worktree when isolated, else its cwd), so the editor
    /// lands in the same checkout the agent edits. The pty goes through
    /// `core.openEditorPty`, so on the rust core the daemon owns it. `file` (inside
    /// that directory) and `line` go to a fresh editor as its argv; reopening focuses
    /// the existing tab instead of spawning a second editor, and sends it to `file`
    /// when one is given (`retargetSessionEditor`). Selects the session so a row's
    /// menu lands on its pane. No-op for an unknown session or one that is itself a
    /// legacy editor session.
    ///
    /// `root` overrides the directory the editor is rooted in (and `file` is
    /// confined to) — the rail's Diff tab opens the main checkout's files beside a
    /// session that may be standing in a worktree.
    func openEditorSession(_ sessionId: String, file: String? = nil, line: Int? = nil,
                           root: String? = nil) {
        LocalAnalytics.track("panel.editor", sessionId: sessionId)
        if let reason = unavailable(.editor) {
            errorMessage = "Can't open an editor. \(reason)"
            return
        }
        guard let parent = core.liveSession(sessionId)?.meta
                ?? sessions.first(where: { $0.id == sessionId }),
              parent.kind != .editor else { return }
        let base = root ?? parent.effectiveCwd
        if selection != sessionId { selection = sessionId }
        leaveSessionPairForEditor(sessionId)
        if editorTabs.hasEditor(sessionId) {
            if let file { retargetSessionEditor(sessionId, root: base, file: file, line: line) }
            showSessionTab(.editor, for: sessionId)
            return
        }
        let grid = TerminalGrid.spawn
        let pty: EphemeralPty
        do {
            pty = try core.openEditorPty(cwd: base, file: file ?? ".", line: line,
                                         cols: grid.cols, rows: grid.rows)
        } catch EphemeralPtyError.outsideWorkingDir {
            errorMessage = "Couldn't open the editor: the file is outside the session's working directory."
            return
        } catch {
            errorMessage = "Couldn't open the editor: \(error)"
            return
        }
        editorPtys[pty.id] = pty
        let layout = paneLayouts.layout(for: parent.cwd)
        if layout.split { LayoutTransitionGate.shared.begin() }
        if let replaced = editorTabs.opened(pty.id, for: sessionId, split: layout.split ? layout.axis : nil) {
            editorPtys.removeValue(forKey: replaced)?.kill()
        }
        let editorId = pty.id
        pty.onExit { [weak self] _ in
            Task { @MainActor in self?.sessionEditorExited(editorId) }
        }
        editorFocusToken &+= 1
    }

    /// Send `sessionId`'s running editor to `file` (confined to `root`, like a fresh
    /// open) at `line`, by typing a `:drop` into it. Only a vim-family editor can be
    /// driven that way; any other is left on its file and the caller just focuses it.
    /// The editor is judged by the configured command's name, which is the one the
    /// core spawned unless the daemon was started with a different environment.
    private func retargetSessionEditor(_ sessionId: String, root: String, file: String, line: Int?) {
        guard let pty = sessionEditorPty(sessionId) else { return }
        guard let path = EditorRouting.confined(file, to: root) else {
            errorMessage = "Couldn't open the file: it is outside the session's working directory."
            return
        }
        guard EditorRouting.canRetarget(command: editorCommandString()),
              let keys = EditorRouting.retargetKeys(path: path, line: line) else { return }
        pty.write(keys)
    }

    /// The in-place editor pty for `sessionId`, if one is open.
    func sessionEditorPty(_ sessionId: String) -> EphemeralPty? {
        editorTabs.editorId(for: sessionId).flatMap { editorPtys[$0] }
    }

    /// Every open in-place editor with its pty, so the pane keeps each one mounted
    /// across session switches (a remount would come up blank until nvim redraws).
    var sessionEditorPanes: [(entry: SessionEditorTabs.Entry, pty: EphemeralPty)] {
        editorTabs.entries.compactMap { e in editorPtys[e.editorId].map { (e, $0) } }
    }

    /// Shells opened in the session header are owned by that session, not its folder.
    private var sessionTerminalPtys: [String: EphemeralPty] = [:]
    var sessionTerminalFocusTokens: [String: Int] = [:]

    var sessionTerminalPanes: [(sessionId: String, pty: EphemeralPty)] {
        sessions.flatMap { session in
            editorTabs.terminalIds(for: session.id).compactMap { id in
                sessionTerminalPtys[id].map { (session.id, $0) }
            }
        }
    }

    func openSessionTerminal(_ sessionId: String, split: SessionSplitAxis? = nil) {
        guard let parent = core.liveSession(sessionId)?.meta
                ?? sessions.first(where: { $0.id == sessionId }) else { return }
        do {
            let pty = try core.openTerminalPty(cwd: parent.effectiveCwd, cols: 80, rows: 24)
            let previous = editorTabs.activeTab(for: sessionId)
            if split != nil { leaveSessionPairForEditor(sessionId) }
            else { activatePairedPane(sessionId) }
            sessionTerminalPtys[pty.id] = pty
            editorTabs.openedTerminal(pty.id, for: sessionId)
            if let split {
                LayoutTransitionGate.shared.begin()
                editorTabs.select(previous, for: sessionId)
                editorTabs.splitWith(.terminal(pty.id), axis: split, for: sessionId)
            }
            let id = pty.id
            pty.onExit { [weak self] _ in
                Task { @MainActor in self?.closeSessionTerminal(id, for: sessionId) }
            }
            sessionTerminalFocusTokens[pty.id, default: 0] &+= 1
        } catch {
            errorMessage = "Couldn't open a terminal: \(error.localizedDescription)"
        }
    }

    func closeSessionTerminal(_ id: String, for sessionId: String) {
        guard editorTabs.closedTerminal(id, for: sessionId) else { return }
        LayoutTransitionGate.shared.begin()
        sessionTerminalPtys.removeValue(forKey: id)?.kill()
        sessionTerminalFocusTokens[id] = nil
        if selection == sessionId { showSessionTab(editorTabs.activeTab(for: sessionId), for: sessionId) }
    }

    private func removeSessionTerminals(_ sessionId: String) {
        for id in editorTabs.removeTerminals(for: sessionId) {
            sessionTerminalPtys.removeValue(forKey: id)?.kill()
            sessionTerminalFocusTokens[id] = nil
        }
    }

    func splitSessionTab(_ tab: SessionPaneTab, for sessionId: String, axis: SessionSplitAxis) {
        LayoutTransitionGate.shared.begin()
        leaveSessionPairForEditor(sessionId)
        if editorTabs.splitWith(tab, axis: axis, for: sessionId) { showSessionTab(tab, for: sessionId) }
    }

    /// Bring `tab` to the front of `sessionId`'s pane and give it the keyboard.
    func showSessionTab(_ tab: SessionPaneTab, for sessionId: String) {
        guard editorTabs.select(tab, for: sessionId) else { return }
        if tab == .editor { leaveSessionPairForEditor(sessionId) }
        else { activatePairedPane(sessionId) }
        switch tab {
        case .agent: focusTerminal()
        case .editor: editorFocusToken &+= 1
        case .terminal(let id): sessionTerminalFocusTokens[id, default: 0] &+= 1
        }
    }

    /// ⌃Tab: flip the selected session between its agent and its editor. False
    /// when there is nothing to flip, so the key stays the pty's.
    @discardableResult
    func toggleSessionTabForSelection() -> Bool {
        guard let sel = selection, editorTabs.tabs(for: sel).count > 1 else { return false }
        let next = editorTabs.toggle(for: sel)
        showSessionTab(next, for: sel)
        return true
    }

    /// A pane shows a session pair or the session's editor, never both: bringing the
    /// editor up ends the pair, keeping `sessionId`.
    private func leaveSessionPairForEditor(_ sessionId: String) {
        guard sessionPairs.pair(for: sessionId) != nil else { return }
        LayoutTransitionGate.shared.begin()
        sessionPairs.remove(session: sessionId)
        applyReaperProtection()
    }

    /// Close `sessionId`'s editor tab by killing its pty; the exit drops the tab.
    func closeSessionEditor(_ sessionId: String) {
        sessionEditorPty(sessionId)?.kill()
    }

    /// The project whose remembered split `sessionId` follows.
    private func paneLayoutProject(_ sessionId: String) -> String? {
        (core.liveSession(sessionId)?.meta ?? sessions.first(where: { $0.id == sessionId }))?.cwd
    }

    /// The split layout `sessionId`'s project remembers (axis and divider position
    /// apply even while it shows tabs, so the next split lands where the last was).
    func paneLayout(for sessionId: String) -> SessionPaneLayout {
        paneLayoutProject(sessionId).map { paneLayouts.layout(for: $0) } ?? .standard
    }

    /// ⌘\ and the header's split button: show `sessionId`'s agent and editor side
    /// by side (or stacked, if that is what its project last used), opening the
    /// editor first when there is none; in a split, go back to tabs with the
    /// focused pane in front. The project remembers the choice.
    func toggleSplitEditor(_ sessionId: String) {
        if editorTabs.splitAxis(for: sessionId) != nil {
            closeSplit(for: sessionId, keeping: editorTabs.activeTab(for: sessionId))
        } else {
            LocalAnalytics.track("panel.splitEditor", sessionId: sessionId)
            splitEditor(sessionId, axis: paneLayout(for: sessionId).axis)
        }
    }

    /// Split `sessionId` along `axis` (re-laying out an existing split), opening its
    /// editor straight into the split when it has none.
    func splitEditor(_ sessionId: String, axis: SessionSplitAxis) {
        guard let meta = core.liveSession(sessionId)?.meta ?? sessions.first(where: { $0.id == sessionId }),
              meta.kind != .editor else { return }
        paneLayouts.update(meta.cwd) { $0.split = true; $0.axis = axis }
        leaveSessionPairForEditor(sessionId)
        guard editorTabs.tabs(for: sessionId).count > 1 else {
            openEditorSession(sessionId)
            return
        }
        // The divider move is one reflow for each pane; the gate makes each coordinator
        // push one settled grid instead of the relayout's intermediate ones.
        LayoutTransitionGate.shared.begin()
        editorTabs.split(axis, for: sessionId)
    }

    /// Leave the split with `keeping` alone on screen. Closing the agent's side
    /// only hides it (it keeps streaming, like a background tab); the editor's side
    /// is closed with the editor itself (`closeSessionEditor`).
    func closeSplit(for sessionId: String, keeping: SessionPaneTab) {
        guard editorTabs.splitAxis(for: sessionId) != nil else { return }
        if let project = paneLayoutProject(sessionId) {
            paneLayouts.update(project) { $0.split = false }
        }
        LayoutTransitionGate.shared.begin()
        editorTabs.unsplit(for: sessionId, keeping: keeping)
        showSessionTab(keeping, for: sessionId)
    }

    /// A divider drag settled: persist where it landed. Called once on release,
    /// never per drag tick, so each pane reflows exactly once.
    func setSplitFraction(_ fraction: Double, for sessionId: String) {
        guard let project = paneLayoutProject(sessionId) else { return }
        paneLayouts.update(project) { $0.fraction = fraction }
    }

    /// The editor exited (`:q`, or the force close): drop its tab, return to the
    /// agent, and refresh the diff the editor may have changed. A split ends with
    /// it, and the agent reflows back to the full pane.
    private func sessionEditorExited(_ editorId: String) {
        editorPtys[editorId] = nil
        if let owner = editorTabs.entries.first(where: { $0.editorId == editorId })?.sessionId,
           editorTabs.splitAxis(for: owner) != nil {
            LayoutTransitionGate.shared.begin()
        }
        guard let sessionId = editorTabs.exited(editorId) else { return }
        loadChanges(sessionId)
        if selection == sessionId { focusTerminal() }
    }

    /// Open the in-place editor for the current selection (⌘E). No-op
    /// when nothing suitable is selected.
    func openEditorForSelection() {
        guard let sel = selection else { return }
        openEditorSession(sel)
    }

    // MARK: - External (terminal) sessions

    /// claude/codex conversations found on disk that juancode didn't create —
    /// surfaced in the sidebar behind the "Show terminal sessions" toggle as
    /// synthesized exited metas (id == CLI session id) you can resume by selecting.
    var externalSessions: [SessionMeta] = []
    /// Whether more terminal sessions exist beyond the loaded window (drives "Load more").
    var externalHasMore = false
    /// Ids in `externalSessions`, for O(1) "is this row external?" checks.
    @ObservationIgnored private var externalIds: Set<String> = []
    @ObservationIgnored private var externalLoading = false
    /// How many terminal sessions are currently loaded; grows by `externalPageSize`
    /// on "Load more" so we never read every transcript at once.
    @ObservationIgnored private var externalLimit = 0
    private let externalPageSize = 25

    /// True if `id` is a not-yet-imported terminal session (vs. one of ours).
    func isExternal(_ id: String) -> Bool { externalIds.contains(id) }

    /// Every session a list may draw: the ones we own, then the discovered terminal
    /// conversations, with one row per id. `dropOwnedExternals` keeps the overlap
    /// empty as sessions are adopted; this is the last word on it, because a list
    /// that draws one id twice draws one session twice (see `dedupedSessionIds`).
    var sidebarUniverse: [SessionMeta] {
        dedupedSessionIds(resultSessions + externalSessions, id: \.id)
    }

    // MARK: - "Continue existing" picker (new-session flow, juancode-g4c)

    /// Resumable CLI conversations for the cwd currently shown in the new-session
    /// sheet, newest first — the per-workdir "Continue existing" list. Reloaded
    /// whenever that cwd changes; empty when none are available.
    private(set) var resumableSessions: [ResumableSession] = []
    /// Whether a `loadResumableSessions` scan is in flight (drives a spinner).
    private(set) var resumableLoading = false
    /// The cwd the latest load was issued for, so a slower in-flight scan can drop
    /// its result once the user has moved on to a different folder.
    @ObservationIgnored private var resumableCwd: String?

    /// Load the resumable external CLI conversations for `cwd` to back the
    /// new-session "Continue existing" picker (juancode-g4c). Uses the cheap,
    /// cwd-scoped header lookup (`listExternalSessions`), drops any conversation
    /// juancode already owns (`usedCliSessionIds`), then derives a display title per
    /// hit. Debounced so typing a path doesn't scan on every keystroke, and stale
    /// results (cwd changed mid-load) are discarded.
    func loadResumableSessions(for cwd: String) {
        let target = cwd.trimmingCharacters(in: .whitespaces)
        resumableCwd = target
        guard !target.isEmpty else {
            resumableSessions = []
            resumableLoading = false
            return
        }
        resumableLoading = true
        resumableSessions = []
        Task {
            // Debounce keystrokes in the directory field before touching disk.
            await Nap.duration(.milliseconds(300))
            guard resumableCwd == target else { return }
            let used = core.usedCliSessionIds()
            let rows = await Task.detached(priority: .utility) { () -> [ResumableSession] in
                let hits = listExternalSessions(cwd: target)
                    .filter { !used.contains($0.cliSessionId) }
                var out: [ResumableSession] = []
                for hit in hits {
                    let title = await deriveSessionTitle(hit.provider, hit.cliSessionId)
                    out.append(ResumableSession(
                        provider: hit.provider, cliSessionId: hit.cliSessionId,
                        startMs: hit.startMs,
                        title: title ?? (target as NSString).lastPathComponent))
                }
                return out
            }.value
            guard resumableCwd == target else { return }  // a newer load superseded us
            resumableSessions = rows
            resumableLoading = false
        }
    }

    /// Adopt + resume the chosen "Continue existing" conversation via the T2 path
    /// (`adoptExternal`), then drop it from the picker list. Returns the new
    /// session's id, or nil if juancode already owned this conversation.
    @discardableResult
    func adoptResumable(_ session: ResumableSession, cwd: String) -> String? {
        let meta = adoptExternal(provider: session.provider, cliSessionId: session.cliSessionId,
                                 cwd: cwd.trimmingCharacters(in: .whitespaces), startMs: session.startMs)
        if meta != nil { resumableSessions.removeAll { $0.id == session.id } }
        return meta?.id
    }

    /// (Re)load the most recent terminal sessions, deduped against the sessions
    /// juancode already owns. Starts at one page; resets the window each call.
    func loadExternalSessions() {
        externalLimit = externalPageSize
        fetchExternal()
    }

    /// Grow the window by one page (the "Load more" action).
    func loadMoreExternalSessions() {
        externalLimit += externalPageSize
        fetchExternal()
    }

    private func fetchExternal() {
        // These are transcripts on THIS Mac's disk; on a remote host they would be the wrong Mac's.
        guard !externalLoading, coreSelection.remoteHost == nil else { return }
        externalLoading = true
        let used = core.usedCliSessionIds()
        let limit = externalLimit
        Task {
            let result = await Task.detached(priority: .utility) {
                await discoverExternalSessions(limit: limit, excluding: used)
            }.value
            // Ask again for what we own, now that the scan is back. The set read
            // before it is a snapshot from before an await that reads every
            // transcript on disk: a session adopted or created while it ran — or,
            // at launch, one whose mirror row had not landed yet — is not in it, and
            // a discovered row for a conversation we already own is a second row
            // with the SAME id (the core keys a session by its CLI session id), which
            // the sidebar renders twice.
            let ownedIds = Set(sessions.map(\.id)).union(core.usedCliSessionIds())
            let discovered = result.sessions
                .filter { !ownedIds.contains($0.id) }
                .map { ext in
                    SessionMeta(id: ext.id, provider: ext.provider, cwd: ext.cwd, title: ext.title,
                                status: .exited, exitCode: nil, createdAt: ext.lastActiveMs,
                                updatedAt: ext.lastActiveMs, cliSessionId: ext.id,
                                skipPermissions: true, worktreePath: nil, usage: nil)
                }
            // Re-discovery usually returns the same transcripts. Assigning regardless
            // notified observers and re-ran the sidebar for nothing (`@Observable` fires
            // on equal writes), so only publish a real change.
            if discovered != externalSessions {
                externalSessions = discovered
                externalIds = Set(discovered.map(\.id))
                syncSidebarOrder()
                resolveRepoIdentitiesIfActive()
            }
            if externalHasMore != result.hasMore { externalHasMore = result.hasMore }
            externalLoading = false
        }
    }

    /// Drop discovered rows for conversations this app already owns. Called from
    /// `refresh()`, so every create / adopt / exit reconciles the two lists rather
    /// than waiting for the next discovery pass — which may never come, since
    /// discovery runs on the sidebar's `onAppear` and on "Load more".
    private func dropOwnedExternals() {
        guard !externalSessions.isEmpty else { return }
        let ownedIds = Set(sessions.map(\.id))
        let ownedCli = Set(sessions.compactMap(\.cliSessionId))
        let kept = externalSessions.filter { !ownedIds.contains($0.id) && !ownedCli.contains($0.id) }
        guard kept.count != externalSessions.count else { return }
        externalSessions = kept
        externalIds = Set(kept.map(\.id))
    }

    /// Import a discovered terminal session: register it as a real juancode session
    /// (fresh internal id, same CLI conversation) and resume its CLI conversation.
    func importExternalSession(_ id: String) {
        guard let ext = externalSessions.first(where: { $0.id == id }) else { return }
        let meta = insertExternal(ext)
        selection = meta.id
        Task {
            do {
                let grid = TerminalGrid.spawn
                _ = try await offMain { [core, meta] in
                    try core.resume(meta, cols: grid.cols, rows: grid.rows, priorScrollback: [])
                }
                refresh()
            } catch {
                errorMessage = "Couldn't resume terminal session: \(error)"
            }
        }
    }

    /// Register a discovered conversation as one of our rows. Spawns nothing.
    private func insertExternal(_ ext: SessionMeta) -> SessionMeta {
        var meta = ext
        meta.id = UUID().uuidString // our own key; `cliSessionId` still points at the conversation
        core.insertSession(meta)
        externalSessions.removeAll { $0.id == ext.id }
        externalIds.remove(ext.id)
        refresh()
        return meta
    }

    /// Adopt an external CLI conversation identified directly by
    /// `(provider, cliSessionId, cwd, startMs)` — the in-process twin of the
    /// server's `.adoptExternal` wire path, and the lower-level entry behind
    /// `listExternalSessions`-driven UI (juancode-iqi). Persists a juancode row
    /// pointing at the conversation and resumes it live with no prior scrollback
    /// (the CLI reprints its own context). No-op when we already own this
    /// `cliSessionId`. Title + usage derive once the resumed session polls its
    /// transcript. Returns the new meta (nil if skipped).
    @discardableResult
    func adoptExternal(provider: ProviderId, cliSessionId: String, cwd: String, startMs: Int,
                       select: Bool = true) -> SessionMeta? {
        guard !core.usedCliSessionIds().contains(cliSessionId) else { return nil }
        let meta = SessionMeta.adopting(provider: provider, cliSessionId: cliSessionId,
                                        cwd: cwd, startMs: startMs)
        core.insertSession(meta)
        refresh()
        if select { selection = meta.id }
        Task {
            do {
                let grid = TerminalGrid.spawn
                _ = try await offMain { [core, meta] in
                    try core.resume(meta, cols: grid.cols, rows: grid.rows, priorScrollback: [])
                }
                refresh()
            } catch {
                errorMessage = "Couldn't resume terminal session: \(error)"
            }
        }
        return meta
    }

    // MARK: - Open pull requests (per-folder PR popover)

    /// The cached PR list for `cwd`, if loaded yet.
    func prs(_ cwd: String) -> PrListResult? { prsByCwd[cwd] }

    /// Load (or refresh) the open PRs for `cwd` off the core's `github` capability.
    /// Coalesces concurrent calls for the same cwd. A core that cannot answer, and a
    /// `gh` that could not, both land as `available: false`, so the popover trigger
    /// just stays hidden.
    func loadPrs(_ cwd: String) {
        guard !prsLoading.contains(cwd) else { return }
        guard let reads = core.github else {
            let none = PrListResult(available: false, prs: [], error: core.unavailableReason(.github))
            if prsByCwd[cwd] != none { prsByCwd[cwd] = none }
            return
        }
        prsLoading.insert(cwd)
        let scoped = prsBackfillIntent[cwd]
        Task {
            let body = await reads.prs(cwd: cwd)
            var result = body?.listResult
                ?? PrListResult(available: false, prs: [], error: "The core did not answer")
            // Fold any active scoped filter (Mine/Assigned/text) into the same pass
            // so the reload publishes the full set at once — matches beyond the
            // newest-100 firehose stay in, and the count doesn't flash back down.
            if result.available, let scoped {
                let found = await reads.searchPrs(cwd: cwd, query: scoped) ?? []
                if !found.isEmpty { result.prs = mergePrLists(result.prs, found) }
            }
            // Only on a change: rows reload on every scroll-into-view, and a same-value
            // write still invalidates the whole sidebar mid-scroll.
            if prsByCwd[cwd] != result { prsByCwd[cwd] = result }
            let needsYou = body?.needsYou ?? []
            if needsYouByCwd[cwd] != needsYou { needsYouByCwd[cwd] = needsYou }
            prsLoading.remove(cwd)
            resolveRepoIdentitiesIfActive()
            // Settle anything asked while the list was loading — most branches are
            // answered by the list itself, so this rarely reaches gh.
            let pending = branchPrPending.removeValue(forKey: cwd) ?? []
            for branch in pending { resolveBranchPr(cwd: cwd, branch: branch) }
        }
    }

    /// Debounced, repo-scoped `gh pr list --search` backing the PR popover's
    /// Mine/Assigned/text filters. The popover filters the cached set instantly for
    /// responsiveness; this runs in the background and unions in matches that fall
    /// beyond the newest-`MAX_PRS` firehose the initial `loadPrs` caps at (e.g. your
    /// own older PRs, or an old PR matched by the query). Nothing to scope (no
    /// query, no Mine/Assigned) → no-op, since the base list already covers that
    /// view. Coalesces rapid keystrokes/toggles via a per-cwd cancellable task.
    func backfillPrs(_ cwd: String, mine: Bool, assigned: Bool, query: String) {
        prsBackfillTasks[cwd]?.cancel()
        guard let qualifiers = prBackfillQuery(
            mine: mine, assigned: assigned, query: query,
            viewer: prsByCwd[cwd]?.viewer ?? "") else {
            // Filter cleared (or nothing to scope): drop the intent so a later
            // refresh doesn't re-apply a stale Mine/Assigned search.
            prsBackfillIntent[cwd] = nil
            return
        }
        // Remember the active scope so a firehose reload re-applies it in one pass.
        prsBackfillIntent[cwd] = qualifiers
        prsBackfillTasks[cwd] = Task { [qualifiers] in
            await Nap.duration(.milliseconds(300))
            if Task.isCancelled { return }
            guard let reads = core.github else { return }
            let found = await reads.searchPrs(cwd: cwd, query: qualifiers) ?? []
            if Task.isCancelled || found.isEmpty { return }
            guard var existing = prsByCwd[cwd], existing.available else { return }
            let merged = mergePrLists(existing.prs, found)
            // The client-side filter already re-rendered the list from cache; only
            // republish when the backfill actually surfaced PRs beyond the firehose.
            // Reassigning an equivalent list just re-renders the pane — the flash
            // you'd otherwise see when toggling Mine/Assigned.
            guard merged != existing.prs else { return }
            existing.prs = merged
            prsByCwd[cwd] = existing
        }
    }

    /// Spawn a Claude session in the PR's folder seeded with a prompt that asks the
    /// agent to review the PR and its diff — mirrors the web "Work on" action.
    /// Always uses the folder's cwd (not a worktree) so the branch context lines up.
    func workOnPr(_ pr: PullRequest, cwd: String) {
        Task {
            await create(provider: .claude, cwd: cwd, skipPermissions: true,
                         isolateWorktree: false, initialInput: prPrompt(pr))
        }
    }

    // MARK: - GitHub view (juancode-2t6)

    /// The project folders the GitHub view lists: the trackable project roots of
    /// the current sessions unioned with every folder a PR list was already
    /// loaded for, so a folder doesn't vanish from the view once its sessions
    /// close.
    var githubFolders: [String] {
        Array(Set(trackableFolders).union(prsByCwd.keys)).sorted()
    }

    /// GitHub view scope: nil = every folder (the global view), else a single
    /// cwd whose PRs are shown alone. Set by the per-project GitHub button.
    var githubScope: String?

    /// A branch whose open PR should be auto-selected once the scoped folder's
    /// PRs finish loading — the per-project button's deep-link when the PR
    /// wasn't cached yet at click time. Cleared once resolved or on a plain open.
    var githubPendingBranchSelect: PendingBranchSelect?
    struct PendingBranchSelect: Equatable { var cwd: String; var branch: String }

    /// Folders the GitHub view lists: just the scoped one, or all of them.
    var githubScopedFolders: [String] {
        if let s = githubScope { return [s] }
        return githubFolders
    }

    /// The repo root behind the current session — the "current" project; the map's project
    /// filter with no session open there.
    /// The GitHub view sorts this folder's section to the top and accents it, so the
    /// PRs for what you're actually working on lead the list.
    var activeProjectFolder: String? {
        guard let id = currentSessionId,
              let meta = liveSession(id)?.meta ?? core.session(id) else { return mapProjectDefault }
        return repoRoot(forSession: meta)
    }

    /// Total open PRs across every loaded folder — the sidebar GitHub row badge.
    var openPrTotal: Int {
        prsByCwd.values.filter(\.available).reduce(0) { $0 + $1.prs.count }
    }

    /// Whether any tracked PR has an unresolved decision — the sidebar row's
    /// orange dot.
    var trackedPrNeedsAttention: Bool {
        tracked.values.contains { !$0.notifications.isEmpty }
    }

    /// Open the GitHub view and kick a PR refresh. `scope` nil = every folder
    /// (the global view); a cwd shows that project alone.
    func openGitHub(scope: String? = nil) {
        beginNavigationChange()
        defer { endNavigationChange() }
        githubScope = scope
        showingGitHub = true
        if let scope { loadPrs(scope) }
    }

    /// The global GitHub shortcut toggles the map's PRs panel.
    func toggleGitHubView() { openViewerPrQueue() }

    func openViewerPrQueue() {
        showingGitHub = false
        agentMap(.prs)
        refreshViewerPrs()
    }

    // MARK: - viewer PR queue (the toolbar's GitHub badge)

    /// Your open PRs plus the reviews you owe, across every repo — one GitHub
    /// search, not the per-folder `gh pr list` the rest of the view uses.
    private(set) var viewerPrs = ViewerPrResult(available: false)
    /// When the queue last landed, nil until the first successful fetch. Drives the
    /// freshness policy and the "updated …" stamp.
    private(set) var viewerPrsFetchedAt: Date?
    /// Set while a queue fetch is in flight, so the tick, the toolbar badge and the
    /// view's refresh button can't stampede one `gh` search into three.
    private(set) var viewerPrsLoading = false
    @ObservationIgnored private var viewerPrLoop: Task<Void, Never>?
    /// PRs closed from here. GitHub's search index lags a close by seconds to
    /// minutes, so a refetch can still list one; it stays filtered out until a
    /// fetch stops returning it.
    @ObservationIgnored private var viewerPrsClosedUrls: Set<String> = []

    /// Drop a PR being closed from here off the queue now, without waiting on the
    /// close or a refetch. Returns what was removed so a failed close can put it back.
    @discardableResult
    func forgetViewerPr(url: String) -> [(index: Int, row: ViewerPr)] {
        viewerPrsClosedUrls.insert(url)
        let removed = viewerPrs.rows.enumerated()
            .filter { $0.element.pr.url == url }
            .map { (index: $0.offset, row: $0.element) }
        viewerPrs.rows.removeAll { $0.pr.url == url }
        return removed
    }

    /// Undo `forgetViewerPr` after a close that failed, at the rows' old positions.
    func restoreViewerPr(url: String, _ removed: [(index: Int, row: ViewerPr)]) {
        viewerPrsClosedUrls.remove(url)
        for (index, row) in removed where !viewerPrs.rows.contains(where: { $0.id == row.id }) {
            viewerPrs.rows.insert(row, at: min(index, viewerPrs.rows.count))
        }
    }

    /// Rows in the queue — the toolbar badge's count.
    var viewerPrCount: Int { viewerPrs.rows.count }

    /// Rows in the queue that actually want something from you, for the badge's
    /// tint (a long queue is not the same as an urgent one).
    var viewerPrsNeedingYouCount: Int { viewerPrsNeedingYou(viewerPrs) }

    /// Fetch the queue when the freshness policy says it's due. Every trigger goes
    /// through here — the tick, opening the badge, opening the view — so the floor
    /// holds across all of them.
    func refreshViewerPrs(force: Bool = false) {
        if force { repoNwoAttempted.removeAll() }
        guard !viewerPrsLoading else { return }
        guard viewerPrRefreshDue(lastFetched: viewerPrsFetchedAt, now: Date(),
                                 focused: NSApp.isActive, force: force) else {
            // No identity rescan on a no-op tick: new folders resolve via resolveRepoIdentitiesIfActive.
            return
        }
        guard let reads = core.github else {
            viewerPrs.error = core.unavailableReason(.github)
            return
        }
        viewerPrsLoading = true
        Task {
            var result = await reads.viewerPrs()
                ?? ViewerPrResult(available: false, error: "The core did not answer")
            if result.available {
                let listed = Set(result.rows.map(\.pr.url))
                viewerPrsClosedUrls.formIntersection(listed)
                result.rows.removeAll { viewerPrsClosedUrls.contains($0.pr.url) }
            }
            // A failed search keeps the last good queue on screen rather than
            // blanking the count on one flaky round trip; the error still lands so
            // the view can say what went wrong.
            // Equal writes still wake every observer (the map body among them): write on change.
            if result.available || !viewerPrs.available { if viewerPrs != result { viewerPrs = result } }
            else if viewerPrs.error != result.error { viewerPrs.error = result.error }
            if result.available { viewerPrsFetchedAt = Date() }
            viewerPrsLoading = false
            resolveRepoIdentities()
        }
    }

    /// The ticking loop behind the queue. Short tick, cheap body: the policy decides
    /// whether a fetch actually happens, so regaining focus refreshes within a tick
    /// instead of at the next background-interval edge.
    private func startViewerPrLoop() {
        guard viewerPrLoop == nil else { return }
        viewerPrLoop = Task { [weak self] in
            while !Task.isCancelled {
                self?.refreshViewerPrs()
                await Nap.duration(.seconds(30))
            }
        }
    }

    /// Repo identity (`owner/name`) per project folder, resolved once per launch.
    /// This is what maps a queue row — which knows a repo, not a path — back onto a
    /// local checkout, so a row in a repo you have open gets the full tracked/detail
    /// path instead of only "open on GitHub".
    private(set) var repoNwoByCwd: [String: String] = [:] { didSet { repoFolderCache.removeAll() } }
    @ObservationIgnored private var repoNwoResolving: Set<String> = []
    /// Folders queried via `reads.repoNwo(cwd:)` that returned nil, so reactive calls
    /// to `resolveRepoIdentities()` don't re-shell `gh repo view` on non-git folders.
    @ObservationIgnored private var repoNwoAttempted: Set<String> = []
    @ObservationIgnored private var repoIdentitiesActive = false

    /// Every project, checkout and worktree root `AppModel` knows about — including
    /// sidebar projects with no live session or loaded PR list — folded to canonical
    /// repo roots for `resolveRepoIdentities()`.
    var knownRepoFolders: [String] {
        var raw: [String] = []
        raw.reserveCapacity(
            sessions.count + externalSessions.count + prsByCwd.count + tracked.count
                + projectOrder.count + olderSessionCounts.count + worktreeRepoRoots.count
        )
        for s in sessions {
            raw.append(s.cwd)
            if let wt = s.worktreePath { raw.append(wt) }
        }
        for s in externalSessions {
            raw.append(s.cwd)
            if let wt = s.worktreePath { raw.append(wt) }
        }
        raw.append(contentsOf: prsByCwd.keys)
        raw.append(contentsOf: tracked.values.map(\.cwd))
        raw.append(contentsOf: trackedIssues.values.map(\.cwd))
        raw.append(contentsOf: projectOrder)
        raw.append(contentsOf: olderSessionCounts.keys)
        raw.append(contentsOf: worktreeRepoRoots.keys)
        raw.append(contentsOf: worktreeRepoRoots.values)
        raw.append(contentsOf: worktreeRootByFolder.values)
        raw.append(contentsOf: worktreeGroups.map(\.main.path))
        raw.append(contentsOf: worktreeByProject.keys)
        raw.append(contentsOf: runCommandsByProject.keys)
        raw.append(contentsOf: pendingCreates.map(\.cwd))
        raw.append(contentsOf: gitStateByCwd.keys)
        raw.append(contentsOf: beadsByCwd.keys)
        raw.append(contentsOf: repoNwoByCwd.keys)
        return collectKnownRepoFolders(rawFolders: raw, worktreeRepoRoots: worktreeRepoRoots)
    }

    /// The local checkout a queue row belongs to, when juancode knows one.
    /// Answered from resolved repo identities across every known project/worktree
    /// folder, falling back to tracked PRs and already-cached PR lists.
    func folder(forRepo nwo: String) -> String? {
        // Row bodies call this several times each; the scan + path standardizing showed up
        // in the live Time Profiler. Cleared by didSet on each of the five inputs.
        let key = nwo.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let hit = repoFolderCache[key] { return hit }
        let folder = resolveRepoFolder(
            forRepo: nwo,
            repoNwoByCwd: repoNwoByCwd,
            tracked: Array(tracked.values),
            prsByCwd: prsByCwd,
            worktreeRepoRoots: worktreeRepoRoots,
            hiddenProjects: hiddenProjects
        )
        repoFolderCache[key] = .some(folder)
        return folder
    }
    @ObservationIgnored private var repoFolderCache: [String: String?] = [:]

    /// Resolve the repo identity of every known project/worktree folder we haven't
    /// checked yet, one `gh repo view` each, once per launch. Kicked when the queue
    /// lands or the PRs panel appears — keeping it off the boot path — and then kept
    /// up to date as sessions, worktrees and tracked PRs arrive.
    func resolveRepoIdentities() {
        repoIdentitiesActive = true
        for cwd in knownRepoFolders { resolveRepoIdentity(for: cwd) }
    }

    private func resolveRepoIdentitiesIfActive() {
        guard repoIdentitiesActive else { return }
        for cwd in knownRepoFolders { resolveRepoIdentity(for: cwd) }
    }

    /// Resolve a single folder's `owner/name` once, used by `resolveRepoIdentities()`
    /// and when the PRs tab scopes to a project whose identity has not been fetched yet.
    func resolveRepoIdentity(for cwd: String) {
        let path = (cwd.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).standardizingPath
        guard !path.isEmpty, path != (OraclePaths.controlDir as NSString).standardizingPath,
              repoNwoByCwd[path] == nil, !repoNwoResolving.contains(path), !repoNwoAttempted.contains(path),
              let reads = core.github else { return }
        repoNwoResolving.insert(path)
        Task {
            if let nwo = await reads.repoNwo(cwd: path) {
                repoNwoByCwd[path] = nwo
            } else {
                repoNwoAttempted.insert(path)
            }
            repoNwoResolving.remove(path)
        }
    }

    /// Verify that `cwd` is a local checkout of `expectedRepo` (`owner/name`) and
    /// register it so `folder(forRepo:)` resolves immediately. Returns nil on success,
    /// or a short reason why the chosen folder cannot be used.
    func openCheckout(_ cwd: String, forRepo expectedRepo: String) async -> String? {
        let path = (cwd as NSString).standardizingPath
        guard !path.isEmpty else { return "Choose a local checkout folder." }
        let nwo: String?
        if let reads = core.github {
            nwo = await reads.repoNwo(cwd: path)
            if let nwo {
                repoNwoAttempted.remove(path)
                repoNwoByCwd[path] = nwo
            }
        } else if let cached = repoNwoByCwd[path] {
            nwo = cached
        } else {
            return core.unavailableReason(.github) ?? "This core cannot verify GitHub checkouts."
        }
        let result = matchCheckoutRepo(actual: nwo, expected: expectedRepo)
        guard case .matched = result else { return result.errorMessage }
        unhideProject(path)
        unhideProject(projectCwd(for: path))
        loadPrs(path)
        return nil
    }

    /// Per-PR check-run cache for the PRs tab's decision card, keyed by
    /// `TrackedPr.key(cwd:number:)`. Reads only `/api/pr/checks` so the panel does not
    /// pay for full timeline fetches just to name failing checks.
    private(set) var prCheckRuns: [String: [PrCheckRow]] = [:]
    private(set) var prCheckRunsStale: Set<String> = []
    @ObservationIgnored private var prCheckRunsFetchedAt: [String: Date] = [:]
    @ObservationIgnored private var prCheckRunsVersion: [String: String] = [:]
    @ObservationIgnored private var prCheckRunsLoading: Set<String> = []

    /// The freshest check runs we hold for `(cwd, number)` from either this cache or
    /// the GitHub detail pane's `github.checks`.
    func checkRuns(cwd: String, number: Int) -> [PrCheckRow]? {
        let key = TrackedPr.key(cwd: cwd, number: number)
        let panel = github.checks[key]
        let cached = prCheckRuns[key]
        if let panel, let cached {
            let panelAt = github.fetchedAt[key] ?? .distantPast
            let cachedAt = prCheckRunsFetchedAt[key] ?? .distantPast
            return panelAt >= cachedAt ? panel : cached
        }
        return cached ?? panel
    }

    /// Fetch check runs for a PR when missing, flagged stale by the tracked-PR poller,
    /// or when the queue's check summary (`version`) moved. Coalesced per PR.
    func loadPrCheckRuns(cwd: String, number: Int, version: String = "") {
        let key = TrackedPr.key(cwd: cwd, number: number)
        let hasCached = checkRuns(cwd: cwd, number: number) != nil
        let versionChanged = hasCached && prCheckRunsVersion[key] != nil && prCheckRunsVersion[key] != version
        if hasCached && prCheckRunsVersion[key] == nil { prCheckRunsVersion[key] = version }
        let stale = prCheckRunsStale.contains(key) || versionChanged
        guard stale || !hasCached else { return }
        guard !prCheckRunsLoading.contains(key), let reads = core.github else { return }
        prCheckRunsLoading.insert(key)
        prCheckRunsStale.remove(key)
        Task {
            if let runs = await reads.checks(cwd: cwd, number: number) {
                prCheckRuns[key] = runs
                prCheckRunsFetchedAt[key] = Date()
                prCheckRunsVersion[key] = version
            }
            prCheckRunsLoading.remove(key)
            if prCheckRunsStale.contains(key) { loadPrCheckRuns(cwd: cwd, number: number, version: version) }
        }
    }

    /// The per-project GitHub button: open the view scoped to `cwd`, and when
    /// that folder's current branch has an open PR, deep-link straight into it.
    /// Selects from cache immediately when possible; otherwise records a pending
    /// branch so `resolvePendingBranchSelect` picks it up once PRs load.
    func openGitHubForFolder(_ cwd: String) {
        let branch = folderGitState(cwd)?.branch
        githubPendingBranchSelect = nil
        if let branch, let pr = prs(cwd)?.prs.first(where: { $0.branch == branch }) {
            github.select(cwd: cwd, pr: pr)
        } else {
            github.selectedKey = nil
            if let branch { githubPendingBranchSelect = PendingBranchSelect(cwd: cwd, branch: branch) }
        }
        openGitHub(scope: cwd)
    }

    /// Open the GitHub view scoped to a tracked PR's folder and select it — the
    /// in-app alternative to opening the PR on github.com from its session-row
    /// capsule. Selects from cache immediately when that folder's PRs are loaded;
    /// otherwise defers via the pending branch select, resolved once PRs load.
    func openGitHubForTrackedPr(_ t: TrackedPr) {
        githubPendingBranchSelect = nil
        if let pr = prs(t.cwd)?.prs.first(where: { $0.number == t.number }) {
            github.select(cwd: t.cwd, pr: pr)
        } else {
            github.selectedKey = TrackedPr.key(cwd: t.cwd, number: t.number)
            githubPendingBranchSelect = PendingBranchSelect(cwd: t.cwd, branch: t.branch)
        }
        openGitHub(scope: t.cwd)
    }

    /// The repo root backing a session: its worktree's main checkout when isolated,
    /// else the project root of its cwd. PRs are keyed here (the GitHub view scopes
    /// by project, not per worktree), matching `trackableFolders`.
    func repoRoot(forSession meta: SessionMeta) -> String {
        worktreeRepoRoots[meta.cwd] ?? projectCwd(for: meta.cwd)
    }

    /// The open PR whose head branch matches this session's branch, if one is loaded.
    /// `meta.cwd` is where the pty runs (the worktree dir for isolated sessions), so
    /// its folder git state carries the session's branch; the PR list lives under the
    /// repo root. Drives the session header's "Open PR" button visibility.
    func openPr(forSession meta: SessionMeta) -> PullRequest? {
        guard let branch = folderGitState(meta.cwd)?.branch else { return nil }
        let root = repoRoot(forSession: meta)
        if let hit = prs(root)?.prs.first(where: { $0.branch == branch }) { return hit }
        // Not in the folder's list — which on a busy repo means "not in the newest
        // 100", not "doesn't exist". `loadSessionPrContext` resolves that case by
        // asking gh for the branch directly; this is where the answer lands.
        return branchPrs[branchPrKey(cwd: root, branch: branch)]?.pr
    }

    private func branchPrKey(cwd: String, branch: String) -> String { "\(cwd)\n\(branch)" }

    /// Whether this session's branch has a merged PR. Off the main checkout's default
    /// branch only: a session that ran on `main` never "merged" anything.
    func prMerged(forSession meta: SessionMeta) -> Bool {
        guard let git = folderGitState(meta.cwd), let branch = git.branch,
              branch != git.defaultBranch,
              let merged = mergedBranchesByRoot[repoRoot(forSession: meta)] else { return false }
        return merged.branches.contains(branch)
    }

    /// Fetch what `prMerged` reads for one project: its merged branches (one gh call,
    /// trusted for the PR TTL) and the branch of each of `sessions` not yet known.
    func loadMergedContext(root: String, sessions: [SessionMeta]) {
        for meta in sessions where folderGitState(meta.cwd) == nil { loadFolderGitState(meta.cwd) }
        let fresh = mergedBranchesByRoot[root].map { Date().timeIntervalSince($0.at) < Self.branchPrTTL } ?? false
        guard !fresh, !mergedBranchesLoading.contains(root), let reads = core.github else { return }
        mergedBranchesLoading.insert(root)
        Task {
            if let found = await reads.mergedBranches(cwd: root) {
                mergedBranchesByRoot[root] = (Set(found), Date())
                mergedBranchesVersion += 1
            }
            mergedBranchesLoading.remove(root)
        }
    }

    /// Load the git state + PR list a session header needs to decide whether its
    /// branch has an open PR. Coalesced downstream; safe to call on every appear.
    func loadSessionPrContext(_ meta: SessionMeta) {
        loadFolderGitState(meta.cwd)
        let root = repoRoot(forSession: meta)
        loadPrs(root)
        resolveBranchPr(cwd: root, branch: folderGitState(meta.cwd)?.branch)
    }

    /// Ask gh for this branch's open PR when the folder's cached list can't settle
    /// the question — i.e. the list is loaded, available, came back at the firehose
    /// cap (so it may be truncated), and doesn't contain the branch. On a repo whose
    /// open PRs fit under the cap the list is authoritative and this never fires, so
    /// the common case still costs zero extra `gh` calls. One lookup per branch:
    /// both a hit and a miss are cached, and a refresh clears them.
    private func resolveBranchPr(cwd: String, branch: String?) {
        guard let branch, !branch.isEmpty else { return }
        // The list is still loading: remember the branch and decide once it lands,
        // otherwise the first call (a header `.task`, which fires before the fetch
        // returns) would be the only one and the question would stay unanswered.
        guard let list = prs(cwd) else {
            branchPrPending[cwd, default: []].insert(branch)
            return
        }
        guard list.available, list.prs.count >= ghPrListLimit,
              !list.prs.contains(where: { $0.branch == branch }) else { return }
        let key = branchPrKey(cwd: cwd, branch: branch)
        let fresh = branchPrs[key].map { Date().timeIntervalSince($0.at) < Self.branchPrTTL } ?? false
        guard !fresh, !branchPrsLoading.contains(key) else { return }
        guard let reads = core.github else { return }
        branchPrsLoading.insert(key)
        Task {
            let found = await reads.prForBranch(cwd: cwd, branch: branch)
            branchPrs[key] = BranchPrAnswer(pr: found, at: Date())
            branchPrsLoading.remove(key)
        }
    }

    /// Open the in-app GitHub view for this session's branch PR (the session-header
    /// button). Scopes to the session's repo root and deep-links the branch's open
    /// PR, deferring the select via `githubPendingBranchSelect` when the list hasn't
    /// loaded yet. Uses `meta.cwd`'s branch (the worktree's) with the repo root's PRs.
    func openGitHubForSession(_ meta: SessionMeta) {
        let root = repoRoot(forSession: meta)
        let branch = folderGitState(meta.cwd)?.branch
        githubPendingBranchSelect = nil
        if let branch, let pr = prs(root)?.prs.first(where: { $0.branch == branch }) {
            github.select(cwd: root, pr: pr)
        } else {
            github.selectedKey = nil
            if let branch { githubPendingBranchSelect = PendingBranchSelect(cwd: root, branch: branch) }
        }
        openGitHub(scope: root)
    }

    /// Resolve a pending branch deep-link once the folder's PRs have loaded.
    /// Called by the view when the scoped folder's PR list changes.
    func resolvePendingBranchSelect() {
        guard let pending = githubPendingBranchSelect,
              let pr = prs(pending.cwd)?.prs.first(where: { $0.branch == pending.branch })
        else { return }
        github.select(cwd: pending.cwd, pr: pr)
        githubPendingBranchSelect = nil
    }

    /// Prefer refreshed list data, retaining the clicked row when it is absent
    /// from the scoped lists (for example, a PR opened from the viewer queue).
    var selectedGitHubPr: (String, PullRequest)? {
        guard let key = github.selectedKey else { return nil }
        for cwd in githubScopedFolders {
            guard let r = prs(cwd), r.available else { continue }
            if let pr = r.prs.first(where: { TrackedPr.key(cwd: cwd, number: $0.number) == key }) {
                return (cwd, pr)
            }
        }
        if let row = github.selectedRow, row.id == key {
            return (row.cwd, row.pr)
        }
        return nil
    }

    /// "Open diff" from the GitHub view: select the PR and show its detail on the
    /// Diff tab.
    func openPrDiff(_ pr: PullRequest, cwd: String) {
        beginNavigationChange()
        defer { endNavigationChange() }
        github.select(cwd: cwd, pr: pr)
        github.detailWantsDiff = true
        showingGitHub = true
    }

    // MARK: - Full-text transcript search (juancode-wx9)

    /// Full-text search over session bodies (the core's transcript store), for the
    /// sidebar filter's body toggle. Queries under 2 chars answer nothing. Runs off
    /// the main actor because `CoreClient.searchSessions` blocks on the daemon.
    func searchSessionBodies(_ query: String) async -> [SearchHit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return [] }
        let core = core
        return await Task.detached(priority: .userInitiated) {
            core.searchSessions(q, limit: 50)
        }.value
    }

    // MARK: - Beads issues (per-folder issue picker — juancode-sfh)

    /// bd issue listings per folder cwd, loaded lazily by `FolderHeader` and
    /// refreshed in the background. Mirrors `prsByCwd`. `available: false` (no
    /// tracker / bd missing) keeps the popover trigger hidden.
    var beadsByCwd: [String: BeadsResult] = [:]
    /// cwds with an issue fetch in flight, so a refresh doesn't stampede.
    private var beadsLoading: Set<String> = []

    /// The cached issue listing for `cwd`, if loaded yet.
    func beads(_ cwd: String) -> BeadsResult? { beadsByCwd[cwd] }

    /// Load (or refresh) the bd issues for `cwd` via the real `bd` CLI. Runs off
    /// the main actor since it shells out, then publishes the result. Coalesces
    /// concurrent calls for the same cwd. Mirrors `loadPrs`.
    func loadBeads(_ cwd: String) {
        guard !beadsLoading.contains(cwd) else { return }
        beadsLoading.insert(cwd)
        Task {
            let result = await Task.detached(priority: .utility) { await getBeads(cwd) }.value
            if beadsByCwd[cwd] != result { beadsByCwd[cwd] = result }  // see loadPrs
            beadsLoading.remove(cwd)
        }
    }

    // MARK: - Per-folder / per-worktree branch (sidebar labels)

    /// Working-tree git state keyed by folder cwd, backing the sidebar's project
    /// branch label (main checkout) and the worktree-session row branch. Distinct
    /// from `gitStateBySession` (keyed by session id, loaded by the ChangesPanel):
    /// this one is cheap, folder-scoped, and refreshed on header/row appear.
    var gitStateByCwd: [String: GitState] = [:]
    /// cwds with a folder git-state fetch in flight, so appears don't stampede.
    private var gitStateCwdLoading: Set<String> = []
    /// When a folder's git-state ask last failed to answer, so the next appear can
    /// try again without every appear re-asking a core that is busy or down.
    @ObservationIgnored private var gitStateFailedAt: [String: Date] = [:]
    /// How long a failed folder git-state ask is left alone before a retry. Short:
    /// the cost of asking again is one HTTP round trip, and the cost of never asking
    /// again is a project stuck without its branch label, its GitHub button and its
    /// "New worktree" switch until the app is relaunched.
    private static let gitStateRetryAfter: TimeInterval = 20

    /// The cached branch/state for `cwd`, if loaded yet.
    func folderGitState(_ cwd: String) -> GitState? { gitStateByCwd[cwd] }

    /// Load (or refresh) the git state for `cwd` from the core. Coalesces concurrent
    /// calls. A non-git folder — and a core with no `changes` capability — resolve to
    /// `git: false`, so the label just stays hidden. Mirrors `loadPrs`/`loadBeads`.
    ///
    /// A core that *failed* to answer is not an answer, and caching `.unknown` for it
    /// was: `git: false` is the shape of "not a repo", so one timed-out ask (the
    /// daemon's `git status` on a big dirty repo is seconds, and a launch asks for
    /// every visible folder at once) left the project with no branch label, no GitHub
    /// button and no "New worktree" switch for the rest of the run. A failure now
    /// keeps whatever was known and lets the next appear re-ask.
    func loadFolderGitState(_ cwd: String) {
        guard !gitStateCwdLoading.contains(cwd) else { return }
        if let failedAt = gitStateFailedAt[cwd],
           Date().timeIntervalSince(failedAt) < Self.gitStateRetryAfter { return }
        gitStateCwdLoading.insert(cwd)
        Task {
            do {
                let state = try await core.gitState(cwd: cwd)
                if gitStateByCwd[cwd] != state { gitStateByCwd[cwd] = state }  // see loadPrs
                gitStateFailedAt[cwd] = nil
            } catch is CoreCapabilityError {
                // The one durable "no": this core cannot answer for any folder, and
                // asking again next appear would only repeat the same refusal.
                gitStateByCwd[cwd] = .unknown
            } catch {
                gitStateFailedAt[cwd] = Date()
            }
            gitStateCwdLoading.remove(cwd)
        }
    }

    /// "Work on" a bd issue: compose `Work on <id>: <title>\n\n<description>` and
    /// inject it into the focused/live session as if typed. The issue's status is
    /// left untouched (side-effect-free, per juancode-sfh).
    ///
    /// If the folder has a live focused session it lands there; otherwise we fall
    /// back to the folder's most-recent live session, and if none exists we spawn a
    /// fresh Claude session seeded with the prompt (mirrors `workOnPr`). The bd
    /// `show` lookup (for the full description) runs off the main actor.
    func workOnIssue(_ issue: BeadsIssue, cwd: String) {
        Task {
            let id = issue.id
            let description = await Task.detached(priority: .utility) {
                await getBeadsDescription(cwd, id: id)
            }.value
            let prompt = issuePrompt(id: id, title: issue.title, description: description)
            if let session = focusedLiveSession(in: cwd) {
                // Submit it as if typed: idle → runs now, busy → queued by the CLI.
                // Bracketed paste + separate Enter so the multi-line prompt isn't
                // misread as a literal paste and left sitting unsent in the input.
                session.submit(prompt)
            } else {
                // No live session for this folder — start one seeded with the prompt.
                await create(provider: .claude, cwd: cwd, skipPermissions: true,
                             isolateWorktree: false, initialInput: prompt)
            }
        }
    }

    /// The live session to inject an issue into for `cwd`: the current selection if
    /// it's live and rooted in `cwd`, else the most recently-created live session
    /// in that folder. `nil` when the folder has no live session.
    private func focusedLiveSession(in cwd: String) -> (any LiveSession)? {
        if let sel = currentSessionId, let s = liveSession(sel), s.meta.cwd == cwd { return s }
        return core.liveSessions()
            .filter { $0.meta.cwd == cwd }
            .max { $0.meta.createdAt < $1.meta.createdAt }
    }

    // MARK: - Tracked PRs (juancode-it5)

    /// PRs under continuous watch, keyed by `TrackedPr.key(cwd:number:)`. A
    /// read-only mirror of `PrTrackingEngine` — the single owner of the watch
    /// list, poll loop, and persistence (juancode-b4m) — kept fresh via
    /// `subscribeTrackedMirror()` so badges/panels observe it like local state.
    private(set) var tracked: [String: TrackedPr] = [:] { didSet { repoFolderCache.removeAll() } }
    /// The engine's last list, before the optimistic layer below is laid over it.
    @ObservationIgnored private var trackedFromEngine: [TrackedPr] = []
    /// Tracks clicked but not yet in an engine list: a track spawns a worktree and a
    /// CLI, so the list takes seconds, and the eye must not wait for it. A
    /// placeholder has an empty `sessionId` until the real entry replaces it.
    @ObservationIgnored private var pendingTracks: [String: TrackedPr] = [:]
    /// Untracks sent but not yet reflected in an engine list.
    @ObservationIgnored private var pendingUntracks: Set<String> = []
    /// Untracked while still pending: undone once the engine reports the track.
    @ObservationIgnored private var cancelledTracks: Set<String> = []
    /// Linear issues under continuous watch, keyed by `TrackedIssue.key(cwd:identifier:)`
    /// (juancode-z4v). The same poll loop diffs each one's Linear activity and feeds
    /// next-step prompts into its agent session — the Linear twin of `tracked`.
    var trackedIssues: [String: TrackedIssue] = [:]
    /// How often the poll loop revisits every tracked Linear issue.
    private let trackPollInterval: Duration = .seconds(120)
    private var trackLoop: Task<Void, Never>?

    /// While tracking is live, hold an idle-system-sleep assertion so the poll loop
    /// keeps fetching PR/issue activity and driving fixes in the background even when
    /// the Mac would otherwise idle-sleep. `.idleSystemSleepDisabled` lets the display
    /// sleep (the screen can turn off) while keeping the system awake — the caffeinated
    /// tracker the user asked for. Acquired with the loop, released when nothing is
    /// tracked, so it never pins the machine awake longer than needed. Independent of
    /// the user's manual Keep Awake toggle (`keepAwakeToken`), which serves a different
    /// purpose and may be off.
    @ObservationIgnored private var trackKeepAwakeToken: NSObjectProtocol?

    /// Look up a tracked PR by folder + number (for the "Track / Tracking" toggle).
    func trackedPr(cwd: String, number: Int) -> TrackedPr? {
        tracked[TrackedPr.key(cwd: cwd, number: number)]
    }

    /// The tracked PR whose agent session is `id`, if any — drives the PR label on a
    /// session row (juancode-kxy).
    func trackedPr(forSession id: String) -> TrackedPr? {
        tracked.values.first { $0.sessionId == id }
    }

    /// All tracked PRs, most recently polled first, for the global panel (juancode-38z).
    var trackedList: [TrackedPr] {
        tracked.values.sorted {
            ($0.lastPolledAt ?? 0, $0.number) > ($1.lastPolledAt ?? 0, $1.number)
        }
    }

    /// The tracked Linear issue whose agent session is `id`, if any.
    func trackedIssue(forSession id: String) -> TrackedIssue? {
        trackedIssues.values.first { $0.sessionId == id }
    }

    /// All tracked issues, most recently polled first, for the global panel.
    var trackedIssuesList: [TrackedIssue] {
        trackedIssues.values.sorted {
            ($0.lastPolledAt ?? 0) != ($1.lastPolledAt ?? 0)
                ? ($0.lastPolledAt ?? 0) > ($1.lastPolledAt ?? 0)
                : $0.identifier > $1.identifier
        }
    }

    /// Start tracking a PR — forwarded to `PrTrackingEngine`, the single owner
    /// (juancode-b4m). The eye shows at once and the agent spawns in the
    /// background, the way a dispatch does: the selection stays where you are, so
    /// you can keep tracking down the list. The mirror updates via the subscription.
    func trackPr(_ pr: PullRequest, cwd: String) {
        if let reason = unavailable(.trackedPrs) {
            errorMessage = "Can't track PR #\(pr.number). \(reason)"
            return
        }
        trackInBackground([pr], cwd: cwd)
    }

    /// Whether `t` is still waiting for the engine to spawn its agent.
    func isTrackPending(_ t: TrackedPr) -> Bool { t.sessionId.isEmpty }

    private func trackInBackground(_ prs: [PullRequest], cwd: String) {
        let prs = prs.filter { trackedPr(cwd: cwd, number: $0.number) == nil }
        guard !prs.isEmpty else { return }
        for pr in prs {
            let placeholder = TrackedPr(number: pr.number, title: pr.title, branch: pr.branch,
                                        url: pr.url, cwd: cwd, sessionId: "")
            pendingTracks[placeholder.id] = placeholder
            pendingUntracks.remove(placeholder.id)
            cancelledTracks.remove(placeholder.id)
        }
        rebuildTracked()
        let grid = TerminalGrid.spawn
        Task {
            for pr in prs {
                let key = TrackedPr.key(cwd: cwd, number: pr.number)
                if cancelledTracks.remove(key) != nil { continue }
                let entry = await core.trackPr(pr, cwd: cwd, cols: grid.cols, rows: grid.rows)
                pendingTracks[key] = nil
                // Untracked while it was still spawning: let the track land, then undo it.
                if cancelledTracks.remove(key) != nil, entry != nil {
                    await core.untrackPr(key)
                }
                // nil can also mean the list just has not landed yet; the mirror
                // shows it whenever it does.
                rebuildTracked()
            }
        }
    }

    /// Land on the agent session watching `t`. Its folder is unhidden first, or the
    /// selection would point at a row nobody can see; a session the store no longer
    /// has (reaped, or deleted by hand) says so instead of selecting nothing.
    func openTrackingSession(_ t: TrackedPr) {
        if isTrackPending(t) { return }
        ensureLoaded([t.sessionId])
        guard let meta = sessions.first(where: { $0.id == t.sessionId }) else {
            errorMessage = "PR #\(t.number)'s tracking session is gone. Untrack and track it again to start a new one."
            return
        }
        unhideProject(meta.cwd)
        unhideProject(projectCwd(for: meta.cwd))
        revealSession(meta.id)
        focusTerminal()
    }

    /// Track several PRs of one checkout at once — the queue's per-repo Track all.
    func trackPrs(_ prs: [PullRequest], cwd: String) {
        if let reason = unavailable(.trackedPrs) {
            errorMessage = "Can't track PRs. \(reason)"
            return
        }
        trackInBackground(prs, cwd: cwd)
    }

    /// Whether an agent started by "Address comments" is still alive on this PR.
    func isAddressingComments(repo: String, number: Int) -> Bool {
        addressingSession(repo: repo, number: number) != nil
    }

    /// The live agent "Address comments" started on this PR, if any.
    func addressingSession(repo: String, number: Int) -> SessionMeta? {
        let prefix = PrAddressComments.dispatchIdPrefix(repo: repo, number: number)
        return sessions.first { meta in
            meta.dispatchId?.hasPrefix(prefix) == true && meta.kind == .agent && isActiveAgent(meta)
        }
    }

    /// Still running and not closed: a session that can take a PR's work. A closed
    /// (exited, dormant, archived) one must not block starting a new one.
    func isActiveAgent(_ meta: SessionMeta) -> Bool {
        meta.status != .exited && !meta.dormant && !meta.archived && isLive(meta.id)
    }

    /// Whether `t`'s watching session can still be asked: pending (about to start) or active.
    func trackingSessionIsActive(_ t: TrackedPr) -> Bool {
        isTrackPending(t) || sessions.first { $0.id == t.sessionId }.map(isActiveAgent) == true
    }

    /// How a batch of "Address comments" would be split right now — what the sheet shows
    /// and `addressComments` then acts on, from the same rules.
    func addressCommentsPlan(_ prs: [PullRequest], repo: String, cwd: String) -> PrAddressComments.Plan {
        PrAddressComments.plan(
            numbers: prs.map(\.number),
            isAddressing: { isAddressingComments(repo: repo, number: $0) },
            isTracked: { trackedPr(cwd: cwd, number: $0).map(trackingSessionIsActive) == true })
    }

    /// One agent per PR, each on its own worktree and seeded with the filled-in prompt.
    /// They start in the background — the selection stays where it is, like a dispatch —
    /// and the ones the plan leaves out are named, not dropped silently.
    func addressComments(_ prs: [PullRequest], repo: String, cwd: String,
                         template: String, reviewCommand: String,
                         provider: ProviderId, model: String?) {
        addressCommentsTemplate = template
        setAddressCommentsReviewCommand(reviewCommand, forRepo: repo)
        let plan = addressCommentsPlan(prs, repo: repo, cwd: cwd)
        let byNumber = Dictionary(prs.map { ($0.number, $0) }, uniquingKeysWith: { a, _ in a })
        let known = prs + viewerPrs.rows.map(\.pr)
        if !plan.skipped.isEmpty {
            errorMessage = "Skipped " + plan.skipped.map { "#\($0.number) (\($0.why.label))" }
                .joined(separator: ", ") + "."
        }
        guard !plan.start.isEmpty else { return }
        Task {
            for number in plan.start {
                guard let pr = byNumber[number] else { continue }
                let siblings = PrStack.containing(pr, in: known)?.numbers.filter { $0 != number } ?? []
                let prompt = PrAddressComments.prompt(
                    template: template, pr: pr, repo: repo,
                    reviewCommand: reviewCommand, stackSiblings: siblings)
                let nonce = String(UUID().uuidString.prefix(8)).lowercased()
                _ = await create(
                    provider: provider, cwd: cwd, skipPermissions: true, isolateWorktree: true,
                    initialInput: prompt, select: false, model: model,
                    worktreeName: "pr-\(number)-comments-\(nonce.prefix(4))",
                    dispatchId: PrAddressComments.dispatchId(repo: repo, number: number, nonce: nonce))
            }
        }
    }

    /// Track a PR **in a session that already exists** — the session-row context
    /// menu's "Track PR #N in This Session". The usual Track spawns a dedicated
    /// agent on its own worktree; here the session is already standing on the
    /// branch that opened the PR, so it adopts the watch contract instead and the
    /// poll loop drives that conversation from then on.
    func trackPrInSession(_ pr: PullRequest, cwd: String, sessionId: String) {
        // Two gates, because a core can watch PRs perfectly well and still have no way
        // to put the watch into a session that already exists. Reading only `trackedPrs`
        // is what made this menu item enabled everywhere and fail on the click, with the
        // real reason nowhere on screen (juancode-jlhz).
        if let reason = unavailable(.trackedPrs) ?? unavailable(.trackPrInSession) {
            errorMessage = "Can't track PR #\(pr.number) in this session. \(reason)"
            return
        }
        let grid = TerminalGrid.spawn
        Task {
            guard await core.trackPr(pr, cwd: cwd, cols: grid.cols, rows: grid.rows,
                                     adoptSessionId: sessionId) != nil else {
                errorMessage = "Couldn't track PR #\(pr.number) in that session."
                return
            }
            // The watch lands seconds later: on Agents at work the owner stays where they are.
            guard !showingAgentMap else { return }
            selection = sessionId
            focusTerminal()
        }
    }

    /// Stop tracking a PR (forwarded to the engine). Leaves its agent session
    /// alone (the user may still want it); just drops it from the watch list.
    func untrackPr(_ id: String) {
        if pendingTracks.removeValue(forKey: id) != nil {
            // Not tracked yet: `trackInBackground` undoes it once the track lands.
            cancelledTracks.insert(id)
            rebuildTracked()
            return
        }
        pendingUntracks.insert(id)
        rebuildTracked()
        Task {
            await core.untrackPr(id)
            // The engine never confirms an untrack except by a new list; if none
            // comes, stop pretending and show what it last said.
            await Nap.duration(.seconds(15))
            if pendingUntracks.remove(id) != nil { rebuildTracked() }
        }
    }

    /// Queue a prompt into a session's message queue and kick it — the same
    /// idle-edge delivery `submitReview` uses, so a "Send to agent" never
    /// interrupts the agent mid-turn. A session that isn't live is resumed so the
    /// message goes in; if it can't be, the queue holds it for the next revival and
    /// `errorMessage` says so.
    ///
    /// Returns false when the core did not confirm the write, having already put the
    /// reason in `errorMessage`. Nothing was queued in that case, so a caller that
    /// clears a basket or flashes a confirmation must do it only on true: under the
    /// rust core this whole path used to report success over a message the daemon had
    /// never heard of (juancode-rzl7).
    @discardableResult
    func queuePrompt(sessionId: String, text: String) async -> Bool {
        if let reason = unavailable(.queue) {
            // One gate for every "send to agent" path: pasting straight into the pty
            // instead would deliver mid-turn, which is exactly what the queue exists
            // to avoid.
            errorMessage = "Can't queue that message. \(reason)"
            return false
        }
        do {
            _ = try await core.queueMessageConfirmed(sessionId, text: text)
        } catch {
            errorMessage = "Nothing was sent to the agent: \(error.localizedDescription)."
            return false
        }
        if !isLive(sessionId), !(await reactivate(sessionId, quiet: true)) {
            errorMessage = "Queued, but \(core.session(sessionId)?.title ?? "the session") could not be resumed: "
                + "the message goes in when you reopen it."
        }
        liveSession(sessionId)?.kickQueue()
        return true
    }

    /// "Track & send" from the GitHub view: start tracking the PR (the engine
    /// spawns + seeds the agent session and returns the entry synchronously),
    /// then queue the prompt on that session. Unlike `trackPr` this does NOT
    /// jump to the spawned session — the user is reading the PR conversation
    /// and just handed one comment off. Returns false when nothing was queued,
    /// whether because tracking failed to spawn the session or because the core did
    /// not confirm the queue write; `errorMessage` carries which.
    func trackPrAndQueue(_ pr: PullRequest, cwd: String, prompt: String) async -> Bool {
        if let reason = unavailable(.trackedPrs) {
            errorMessage = "Can't track PR #\(pr.number). \(reason)"
            return false
        }
        let grid = TerminalGrid.spawn
        if let entry = await core.trackPr(pr, cwd: cwd, cols: grid.cols, rows: grid.rows) {
            return await queuePrompt(sessionId: entry.sessionId, text: prompt)
        }
        // `track` returns nil when already tracked (e.g. raced with another
        // surface) — fall back to the mirror's session.
        if let t = trackedPr(cwd: cwd, number: pr.number) {
            return await queuePrompt(sessionId: t.sessionId, text: prompt)
        }
        return false
    }

    /// Mirror the engine-owned tracked-PR watch list into `tracked`. The engine
    /// hands the current snapshot synchronously on subscribe, so the mirror also
    /// seeds itself at launch (including a restored watch list). Needs-decision
    /// escalations ride the same subscription and surface as OS notifications.
    private func subscribeTrackedMirror() {
        let core = core
        Task {
            _ = await core.subscribeTrackedPrs { [weak self] event in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch event {
                    case .trackedPrs(let list):
                        self.applyTrackedMirror(list)
                    case let .trackNotification(trackedId, prNumber, notification):
                        self.notifyTrackedPrDecision(
                            trackedId: trackedId, prNumber: prNumber, notification: notification)
                    }
                }
            }
        }
    }

    /// Surface an engine needs-decision escalation as an OS notification keyed by
    /// the PR's agent session, so the existing click-through (`AgentNotifier` →
    /// `revealSession`) lands on the session — and `selection`'s didSet dismisses
    /// the GitHub view on the way.
    private func notifyTrackedPrDecision(trackedId: String, prNumber: Int,
                                         notification: TrackNotification) {
        // The mirror still holds the entry at notification time (the engine
        // broadcasts `.tracked` after per-poll notifications).
        guard let entry = tracked[trackedId] else { return }
        agentNotifier.post(
            sessionId: entry.sessionId,
            title: "PR #\(prNumber) needs a decision",
            subtitle: (entry.cwd as NSString).lastPathComponent,
            body: notification.message,
            critical: true)
    }

    private func applyTrackedMirror(_ list: [TrackedPr]) {
        // A poll pass that advanced a PR's baseline saw real movement (new comments,
        // reviews, or a CI status change), so anything the GitHub view is showing for
        // that PR is stale. Flag it rather than refetch here: only the open detail
        // pane cares, and it acts on the flag on its next tick (juancode-zp29).
        // `lastPolledAt` is deliberately NOT the signal — it advances on every pass,
        // movement or not.
        for entry in list where entry.snapshot != tracked[entry.id]?.snapshot {
            github.notePollerActivity(entry.id)
            prCheckRunsStale.insert(entry.id)
        }
        trackedFromEngine = list
        let ids = Set(list.map(\.id))
        for id in pendingTracks.keys where ids.contains(id) { pendingTracks[id] = nil }
        pendingUntracks.formIntersection(ids)
        rebuildTracked()
    }

    /// The engine's list with the clicks it has not caught up with laid over it.
    private func rebuildTracked() {
        var next = Dictionary(trackedFromEngine.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        for id in pendingUntracks { next[id] = nil }
        for (id, placeholder) in pendingTracks where next[id] == nil { next[id] = placeholder }
        if next != tracked { tracked = next }
        resolveRepoIdentitiesIfActive()
        updateTrackKeepAwake()
    }

    /// Stop the Linear-issues poll loop once no issue is being watched. (The PR
    /// loop lives in `PrTrackingEngine`; only the keep-awake assertion is shared.)
    private func stopTrackLoopIfIdle() {
        if trackedIssues.isEmpty {
            trackLoop?.cancel(); trackLoop = nil
        }
        updateTrackKeepAwake()
    }

    /// Hold the background-tracking keep-awake assertion while anything — a
    /// mirrored tracked PR (engine-owned poll) or a tracked Linear issue (local
    /// loop) — is under watch; release it when both are empty.
    private func updateTrackKeepAwake() {
        if tracked.isEmpty && trackedIssues.isEmpty {
            releaseTrackKeepAwake()
        } else {
            acquireTrackKeepAwake()
        }
    }

    /// Acquire the background-tracking idle-sleep assertion. Idempotent.
    private func acquireTrackKeepAwake() {
        guard trackKeepAwakeToken == nil else { return }
        trackKeepAwakeToken = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled],
            reason: "Tracking PRs/issues in the background")
    }

    /// Release the background-tracking idle-sleep assertion. Idempotent.
    private func releaseTrackKeepAwake() {
        if let token = trackKeepAwakeToken {
            ProcessInfo.processInfo.endActivity(token)
            trackKeepAwakeToken = nil
        }
    }

    /// Dismiss a surfaced decision once the user has dealt with it (forwarded to
    /// the engine; the mirror updates via the subscription).
    func resolveNotification(prId: String, notificationId: String) {
        Task { await core.resolveTrackNotification(trackedId: prId, notificationId: notificationId) }
    }

    /// Start tracking a Linear issue: fetch it (for title/url + an initial baseline so
    /// existing comments/state aren't replayed), spawn a dedicated Claude session seeded
    /// with the issue context + do-or-escalate contract, register it, and ensure the
    /// poll loop is running. No-op if already tracked. The Linear twin of `trackPr`.
    func trackIssue(identifier: String, cwd: String) {
        let key = TrackedIssue.key(cwd: cwd, identifier: identifier)
        guard trackedIssues[key] == nil else { return }
        Task {
            guard let activity = await Task.detached(priority: .utility, operation: {
                await getIssueActivity(identifier)
            }).value else {
                errorMessage = linearToken() == nil
                    ? "Set LINEAR_API_KEY (or JUANCODE_LINEAR_TOKEN) in your environment to track Linear issues."
                    : "Couldn't fetch Linear issue \(identifier)."
                return
            }
            let seed = trackIssueSeedPrompt(identifier: activity.identifier,
                                            title: activity.title, url: activity.url)
            // Isolate the tracked work on its own worktree (branch juancode/<id>) so it
            // never fights the shared checkout other sessions live-edit. A short suffix
            // avoids colliding with a lingering branch/dir from a prior track/untrack.
            let worktreeName = "\(activity.identifier.lowercased())-\(String(UUID().uuidString.prefix(4)).lowercased())"
            guard let session = await create(provider: .claude, cwd: cwd, skipPermissions: true,
                                             isolateWorktree: true, initialInput: seed,
                                             model: "opus", worktreeName: worktreeName) else { return }
            // Baseline from the activity we already fetched, so the first poll doesn't
            // fire events for comments/state that predate tracking.
            let baseline = classifyIssueActivity(prev: IssueTrackSnapshot(), activity: activity).snapshot
            trackedIssues[key] = TrackedIssue(
                identifier: activity.identifier, title: activity.title, url: activity.url,
                cwd: cwd, sessionId: session.id, snapshot: baseline,
                lastPolledAt: nowMs(), lastStateName: activity.stateName)
            persistTrackedIssues()
            startTrackLoop()
        }
    }

    /// Stop tracking an issue. Leaves its agent session alone; just drops it from the
    /// watch list. Stops the loop when nothing (PR or issue) remains.
    func untrackIssue(_ id: String) {
        trackedIssues[id] = nil
        persistTrackedIssues()
        stopTrackLoopIfIdle()
    }

    /// Dismiss a surfaced issue decision once the user has dealt with it.
    func resolveIssueNotification(issueId: String, notificationId: String) {
        trackedIssues[issueId]?.notifications.removeAll { $0.id == notificationId }
        persistTrackedIssues()
    }

    /// The viewer's assigned Linear issues, for the "pick from assigned issues" picker
    /// when starting tracking (juancode-7sa). Loaded lazily on demand.
    var assignedIssues: [IssueSummary] = []
    var assignedIssuesLoading = false

    /// Load the viewer's assigned issues into `assignedIssues` for the tracking picker.
    /// Surfaces the same missing-token hint as `trackIssue` when no key is set.
    func loadAssignedIssues() {
        guard linearToken() != nil else {
            errorMessage = "Set LINEAR_API_KEY (or JUANCODE_LINEAR_TOKEN) in your environment to track Linear issues."
            return
        }
        assignedIssuesLoading = true
        Task {
            let issues = await Task.detached(priority: .utility, operation: {
                await getAssignedIssues()
            }).value
            assignedIssues = issues
            assignedIssuesLoading = false
        }
    }

    /// Distinct project roots among the current in-workspace sessions, sorted — the
    /// folder choices when starting to track a Linear issue (the agent runs there).
    var trackableFolders: [String] {
        let cwds = (sessions + externalSessions)
            .map { worktreeRepoRoots[$0.cwd] ?? projectCwd(for: $0.cwd) }
            .filter { Config.isUnderWorkspaceRoot($0) && $0 != OraclePaths.controlDir }
        return Array(Set(cwds)).sorted()
    }

    // Tracked issues survive an app restart via UserDefaults — the watch list +
    // diff baseline are restored, so the loop doesn't replay history. The driving
    // session may be exited after a restart; prompts resume injecting once it's
    // reactivated, while the badge/state keep working in the meantime. (Tracked
    // PRs moved to SQLite, owned by `PrTrackingEngine` — juancode-b4m.)
    private static let trackedIssuesDefaultsKey = "juancode.trackedIssues.v1"

    private func persistTrackedIssues() {
        let list = Array(trackedIssues.values)
        if let data = try? JSONEncoder().encode(list) {
            // Polled on a timer: skip an identical write (each one re-renders every @AppStorage view).
            if UserDefaults.standard.data(forKey: Self.trackedIssuesDefaultsKey) != data {
                UserDefaults.standard.set(data, forKey: Self.trackedIssuesDefaultsKey)
            }
        } else {
            UserDefaults.standard.removeObject(forKey: Self.trackedIssuesDefaultsKey)
        }
    }

    private func restoreTrackedIssues() {
        if let data = UserDefaults.standard.data(forKey: Self.trackedIssuesDefaultsKey),
           let list = try? JSONDecoder().decode([TrackedIssue].self, from: data) {
            for issue in list { trackedIssues[issue.id] = issue }
        }
        if !trackedIssues.isEmpty { startTrackLoop() }
    }

    private func startTrackLoop() {
        guard trackLoop == nil else { return }
        acquireTrackKeepAwake()
        trackLoop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollTrackedIssuesOnce()
                await Nap.duration(self?.trackPollInterval ?? .seconds(20))
            }
        }
    }

    /// One pass over every tracked Linear issue: fetch its activity off the main actor,
    /// classify what changed, inject next-step prompts into the agent session, and raise
    /// notifications for changes that need a human decision. The Linear twin of
    /// `PrTrackingEngine.pollOnce`.
    func pollTrackedIssuesOnce() async {
        for (key, issue) in trackedIssues {
            let identifier = issue.identifier
            guard let activity = await Task.detached(priority: .utility, operation: {
                await getIssueActivity(identifier)
            }).value else { continue }

            // The entry may have been untracked while we were off-actor.
            guard var entry = trackedIssues[key] else { continue }
            let result = classifyIssueActivity(prev: entry.snapshot, activity: activity)
            entry.snapshot = result.snapshot
            entry.lastPolledAt = nowMs()
            entry.lastStateName = activity.stateName
            entry.title = activity.title  // keep the cached title fresh

            var reasons: [String] = []
            for event in result.events {
                switch event {
                case .autoFix(let reason):
                    reasons.append(reason)
                case .needsDecision(let reason):
                    entry.notifications.append(IssueTrackNotification(
                        id: UUID().uuidString, issueIdentifier: identifier,
                        message: reason, createdAt: nowMs()))
                case .closed:
                    break  // issue classifier never emits this; PR-only terminal event
                }
            }
            if !reasons.isEmpty {
                let prompt = issueActivityPrompt(identifier: identifier, reasons: reasons)
                await deliverIssuePrompt(prompt, to: &entry)
            }
            // The entry may have been untracked while the delivery above was off-actor
            // (a revive or respawn awaits); writing it back would resurrect it.
            guard trackedIssues[key] != nil else { continue }
            trackedIssues[key] = entry
        }
        persistTrackedIssues()
    }

    /// Hand a poll's prompt to the issue's agent, bringing the session back when it
    /// isn't live — the delivery chain `PrTrackingEngine.apply` runs for tracked PRs.
    /// A dead session used to make the prompt vanish: the baseline had already
    /// advanced past that activity, so it was never replayed and the issue stayed on
    /// the list, polling forever, acting never. Closing the driving session from the
    /// sidebar was enough to do it.
    ///
    /// Live → paste into the conversation. Exited but on record → resume it and seed.
    /// Gone (closed, or nothing resumable) → open a replacement and rebind tracking to
    /// it. Nothing worked → escalate, so the panel shows the work is stuck rather than
    /// dropping it.
    private func deliverIssuePrompt(_ prompt: String, to entry: inout TrackedIssue) async {
        if let session = liveSession(entry.sessionId) {
            // Bracketed paste + separate Enter (via `submit`), not a raw
            // `"\(prompt)\r"` burst — the CLI reads that burst as a paste and
            // keeps the CR literal, so the prompt lands but never submits.
            session.submit(prompt)
            return
        }
        // Quiet: a poll tick runs unattended, so a failed resume falls through to the
        // respawn below instead of raising a modal error the user never asked for.
        if await reactivate(entry.sessionId, quiet: true), let session = liveSession(entry.sessionId) {
            // A just-revived session hasn't repainted its TUI yet, so the prompt needs
            // the verified settle-paste-Enter engine rather than a straight-in paste.
            session.autoSubmit(prompt)
            return
        }
        if let fresh = await respawnIssueAgent(entry, prompt: prompt) {
            entry.sessionId = fresh.id
            return
        }
        entry.notifications = appendingAgentOfflineNotice(
            entry.notifications, identifier: entry.identifier,
            id: UUID().uuidString, now: nowMs())
    }

    /// Open a replacement agent for a tracked issue whose session can't be revived,
    /// on its own fresh worktree exactly as `trackIssue`'s original spawn did. The
    /// contract and the pending prompt go in as ONE opening prompt: `create` delivers
    /// that through whichever core is running and its verified paste-then-Enter, where
    /// two back-to-back sends would race each other into a still-booting TUI.
    /// Nil when the spawn itself fails.
    private func respawnIssueAgent(_ entry: TrackedIssue, prompt: String) async -> (any LiveSession)? {
        let seed = trackIssueSeedPrompt(identifier: entry.identifier, title: entry.title,
                                        url: entry.url) + "\n\n" + prompt
        // Short suffix: the predecessor's worktree may still be on disk under the
        // plain identifier (removing it is best-effort when a session closes).
        let worktreeName = "\(entry.identifier.lowercased())-\(String(UUID().uuidString.prefix(4)).lowercased())"
        guard let fresh = await create(provider: .claude, cwd: entry.cwd, skipPermissions: true,
                                       isolateWorktree: true, initialInput: seed,
                                       model: "opus", worktreeName: worktreeName) else { return nil }
        core.logSessionEvent("trackIssueRespawn", sessionId: fresh.id, project: entry.cwd,
                             fields: ["issue": entry.identifier, "replaces": entry.sessionId])
        return fresh
    }

    /// Revive an exited session (mirrors the WS `reactivate` path). Returns whether
    /// the prior CLI conversation actually resumed; `false` means it couldn't (no
    /// id, spawn failed, or the resume died fast — see `confirmResumeSucceeded`), so
    /// callers like the Oracle dock can fall back to a fresh spawn. `grid` overrides
    /// the spawn size — the Oracle dock passes its own narrow grid so the resumed CLI
    /// boots at the dock's width instead of the wide main-window `TerminalGrid.spawn`,
    /// which otherwise wraps the TUI into garbage inside the drawer.
    /// `seedPrior: false` resumes WITHOUT replaying the recorded scrollback into
    /// the fresh pty — the deep-refresh path (`deepRefresh`), where that history
    /// is exactly the damage being repaired; the CLI's own `--resume` transcript
    /// reprint becomes the pane's whole content. The pre-resume scrollback is
    /// still captured for `invalidateFailedResume`'s rollback, so a failed resume
    /// never costs the stored history.
    /// `settleMs` shortens how long this call waits before reporting success — the
    /// launch sweep uses it to move on to the next session early while the full
    /// grace keeps watching in the background (see `confirmResumeSucceeded`).
    /// Why the last wake of a session failed (absent: none did). `reactivate`'s result in
    /// words, for any surface that shows or reports it.
    private(set) var resumeFailures: [String: String] = [:]

    @discardableResult
    func reactivate(_ id: String, grid: (cols: Int, rows: Int)? = nil,
                    seedPrior: Bool = true, quiet: Bool = false,
                    settleMs: Int = ResumeGrace.fullMs) async -> Bool {
        if isLive(id) { resumeFailures[id] = nil; return true }
        // Someone else is already spawning this pty — the launch sweep and a click on
        // the same row, most often. Wait that revive out instead of racing it: both
        // callers reach `core.resume` before either sees `isLive`, and two
        // `--resume` processes for one session is a duplicated agent, not a faster one.
        if revivingIds.contains(id) {
            while revivingIds.contains(id) { await Nap.ms(100) }
            return isLive(id)
        }
        revivingIds.insert(id)
        defer { revivingIds.remove(id) }
        resumeFailures[id] = nil
        // The pane states an Assistant chat's failure itself, so no global alert.
        let quiet = quiet || isOracleSession(id)
        // The db row can be gone if the retention cap pruned it after this pane was
        // opened; fall back to the run-lifetime meta cache and re-insert so opening
        // an old session revives it instead of failing with "not found" (juancode).
        guard var meta = core.session(id) ?? metaCache[id] else {
            resumeFailures[id] = "This session is no longer in the session store."
            return false
        }
        if core.session(id) == nil { core.insertSession(meta) }
        if meta.cliSessionId == nil {
            if let recovered = await recoverCliSessionId(
                meta.provider, cwd: meta.cwd, createdAtMs: meta.createdAt,
                excludeIds: core.usedCliSessionIds()) {
                core.setCliSessionId(id, cliSessionId: recovered)
                meta.cliSessionId = recovered
            }
        }
        guard meta.cliSessionId != nil else {
            resumeFailures[id] = "No prior CLI conversation could be found to resume this session."
            if !quiet {
                errorMessage = "No prior CLI conversation could be found to resume this session."
            }
            core.logSessionEvent("reviveFailed", sessionId: id, project: meta.cwd,
                                 fields: ["reason": "unresumable"])
            return false
        }
        // A pinned-id session that booted but never got a turn has no transcript to
        // resume — `--resume` would just fast-exit and churn scrollback. Detect that
        // up front (shared with the WS revive path) and report unresumable so
        // callers boot a fresh session in place instead.
        if resumeNeedsFreshStart(meta) {
            resumeFailures[id] = "The CLI saved no transcript for it, so there is nothing to resume."
            return false
        }
        do {
            let started = ContinuousClock.now
            // `RustCoreClient.resume` ignores `priorScrollback`; keep building the seed
            // only for cores that consume it, and read `prior` off main before spawning
            // so a fast-exit `apply(exitCode:)` cannot overwrite the mirror before rollback.
            let needsSeed = seedPrior && !(core is RustCoreClient)
            // No caller grid (the sidebar's open-persisted-pane path): resume at the
            // size this session's own surface last measured — the dock's for an
            // Oracle, a main pane's for everything else. See `resumeGrid(for:)`.
            let g = grid ?? resumeGrid(for: meta)
            let (session, prior) = try await offMain { [core, meta] in
                let prior = core.storedScrollback(id) ?? []
                let seed: [UInt8] = (prior.isEmpty || !needsSeed)
                    ? [] : prior + Array("\r\n\u{1B}[2m── session resumed ──\u{1B}[0m\r\n".utf8)
                let session = try core.resume(meta, cols: g.cols, rows: g.rows, priorScrollback: seed)
                return (session, prior)
            }
            let resumeMs = Int(started.duration(to: .now) / .milliseconds(1))
            applyMetaPatch(session.meta)
            scheduleRefresh()
            let ok = await confirmResumeSucceeded(session, sessionId: id, priorScrollback: prior,
                                                  settleMs: settleMs)
            let totalMs = Int(started.duration(to: .now) / .milliseconds(1))
            reactivateLog.debug(
                "reactivate id=\(id, privacy: .public) ok=\(ok) resumeMs=\(resumeMs) totalMs=\(totalMs) settleMs=\(settleMs)"
            )
            return ok
        } catch {
            resumeFailures[id] = "\(error)"
            if !quiet { errorMessage = "Failed to resume: \(error)" }
            core.logSessionEvent("reviveFailed", sessionId: id, project: meta.cwd,
                                 fields: ["reason": "\(error)"])
            return false
        }
    }

    /// How long a resumed pty is watched for a fast exit, and how often.
    enum ResumeGrace {
        /// The full window a `--resume` gets to prove it stayed up.
        static let fullMs = 5000
        /// Long enough that a stale `--resume` (which quits near-instantly) has already
        /// died, short enough that the launch sweep isn't mostly sleeping.
        static let settleMs = 1200
        static let pollMs = 150
    }

    /// Verify a just-resumed pty actually attached to its prior conversation. A
    /// `<cli> --resume <staleId>` against a transcript the CLI no longer has exits
    /// almost immediately (`claude` prints "No conversation found with session ID:
    /// …" and quits); a genuine resume keeps the pty alive with its TUI up. So treat
    /// a fast exit as a failed resume and `invalidateFailedResume` — otherwise the
    /// banner + the CLI's "No conversation found" error get persisted into scrollback
    /// and re-seeded on every load, stacking "── session resumed ──" copies forever.
    ///
    /// `settleMs` below the full grace reports success as soon as the pty has survived
    /// that much — the launch sweep's lever for not spending 5s of pure waiting per
    /// session. The watch itself still runs to the full grace, detached, so a resume
    /// that dies in second four is invalidated exactly as before; the caller just
    /// isn't held up for it.
    private func confirmResumeSucceeded(_ session: any LiveSession, sessionId: String,
                                        priorScrollback: [UInt8],
                                        settleMs: Int = ResumeGrace.fullMs) async -> Bool {
        let settle = min(settleMs, ResumeGrace.fullMs)
        guard await watchResume(session, sessionId: sessionId, priorScrollback: priorScrollback,
                                untilMs: settle) else { return false }
        guard settle < ResumeGrace.fullMs else { return session.isRunning }
        Task { @MainActor [weak self] in
            _ = await self?.watchResume(session, sessionId: sessionId,
                                        priorScrollback: priorScrollback,
                                        untilMs: ResumeGrace.fullMs - settle)
        }
        return session.isRunning
    }

    /// Poll a resumed pty for `untilMs`, invalidating (and reporting false) the moment
    /// it exits. True means it was still alive the whole window.
    @discardableResult
    private func watchResume(_ session: any LiveSession, sessionId: String,
                             priorScrollback: [UInt8], untilMs: Int) async -> Bool {
        var elapsed = 0
        while elapsed < untilMs {
            if !session.isRunning {
                invalidateFailedResume(sessionId, priorScrollback: priorScrollback)
                return false
            }
            await Nap.duration(.milliseconds(ResumeGrace.pollMs))
            elapsed += ResumeGrace.pollMs
        }
        if !session.isRunning {
            invalidateFailedResume(sessionId, priorScrollback: priorScrollback)
            return false
        }
        return true
    }

    /// Mark a session whose resume died fast as unresumable: drop the stale
    /// `cliSessionId` (so the next load spawns fresh instead of re-running the doomed
    /// `--resume`) and roll the persisted scrollback back to its pre-resume state
    /// (dropping the `── session resumed ──` banner + the CLI's failure output, so
    /// nothing stacks across reloads).
    private func invalidateFailedResume(_ sessionId: String, priorScrollback: [UInt8]) {
        guard core.liveSession(sessionId)?.isRunning != true else { return }
        guard var meta = core.session(sessionId) else { return }
        core.logSessionEvent("resumeInvalidated", sessionId: sessionId, project: meta.cwd)
        resumeFailures[sessionId] = "The CLI quit right after resuming it."
        // An Assistant chat keeps its id so it can be tried again: nothing replaces it.
        if !isOracleSession(sessionId) { meta.cliSessionId = nil }
        meta.status = .exited
        core.updateSession(meta, scrollback: priorScrollback)
        refresh()
    }

    // MARK: - Session-restored banner (juancode-mya)

    /// The "restored from disk" banner phase for `id`, or nil when hidden.
    func restoredBannerPhase(_ id: String) -> SessionRestoredBanner.Phase? { restoredBanners[id] }

    /// Auto-revive a pane opened from the sidebar, announcing a "restored from disk"
    /// banner when this is the first revival of a session that was persisted (and not
    /// live) at launch. The banner distinguishes a booting resume (`.resuming`, which
    /// auto-dismisses on the first live byte or after a short grace) from a pane that
    /// couldn't be resumed (`.unresumable`, dismissible with its X). Non-restore opens
    /// (already live, or revived earlier this run) just fall through to `reactivate`.
    func openPersistedPane(_ id: String) async {
        // The launch sweep can revive the restored selection before its pane mounts;
        // the selection setter's mark must still be cleared.
        guard !isLive(id) else {
            if !panesReviving.contains(id) { activatingSessions.remove(id) }
            return
        }
        // Both views can be mounted with a Resume button; one click's worth of work at a time.
        guard !panesReviving.contains(id) else { return }
        // Reopening a killed pane resumes it, so its stopped card has served its
        // purpose — drop the flag now so the revived pty renders, not the card.
        stoppedPanes.remove(id)
        // Drive a per-row spinner while the (async, ~1.2s settle) resume is in flight, so
        // clicking an exited session gives immediate "working on it" feedback.
        activatingSessions.insert(id)
        panesReviving.insert(id)
        defer {
            activatingSessions.remove(id)
            panesReviving.remove(id)
        }
        if await reviveAnnouncing(id) { return }
        // Couldn't resume the prior conversation (most often: the session never
        // completed a turn, so Claude wrote no transcript). Rather than leave a dead
        // replay-only pane, boot a fresh live session in place — re-pinning the same
        // id means the first completed turn writes a transcript and future revives
        // resume cleanly. Clear any resume error first.
        errorMessage = nil
        await startFreshInPlace(id)
    }

    /// `reactivate` for a pane being opened, with the "restored from disk" banner on a
    /// restored session's first revival this run.
    private func reviveAnnouncing(_ id: String) async -> Bool {
        let announce = launchRestoredIds.contains(id) && !revivedRestoresThisRun.contains(id)
        if announce {
            revivedRestoresThisRun.insert(id)
            applyRestoredBannerEvent(id, .restoreBegan)
        }
        let resumed = await reactivate(id, settleMs: ResumeGrace.settleMs)
        if announce {
            if resumed {
                watchFirstLiveOutput(id)
                scheduleRestoreGrace(id)
            } else {
                applyRestoredBannerEvent(id, .dismissed)
            }
        }
        return resumed
    }

    /// Boot a fresh CLI conversation for an exited session that couldn't be resumed,
    /// keeping its juancode id and pane (see `CoreClient.restartFresh`). No-op
    /// if it's already live or its meta is gone.
    /// Run a blocking core call off the main actor. `resume`/`restartFresh` wait on a
    /// semaphore for the daemon's answer (up to 60s, queued behind any in-flight
    /// create), and doing that on the main actor froze the whole app (juancode-m3cz).
    nonisolated private func offMain<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: work).value
    }

    private func startFreshInPlace(_ id: String) async {
        // Never for an Assistant chat: an empty CLI conversation in place of the owner's.
        guard !isLive(id), !isOracleSession(id) else { return }
        guard let meta = core.session(id) ?? metaCache[id] else { return }
        if core.session(id) == nil { core.insertSession(meta) }
        do {
            _ = try await offMain { [core] in
                try core.restartFresh(meta, cols: TerminalGrid.spawn.cols,
                                      rows: TerminalGrid.spawn.rows)
            }
            refresh()
        } catch {
            errorMessage = "Couldn't start a fresh session: \(error)"
        }
    }

    /// Dismiss the restored banner for `id` (the overlay's X — the only way to clear
    /// the replay-only `.unresumable` case).
    func dismissRestoredBanner(_ id: String) { applyRestoredBannerEvent(id, .dismissed) }

    // MARK: - Launch restore (juancode restore)

    /// Select the pane the last run ended on, so a crash-restart puts you back where
    /// you were. Only the selection is restored — mounting that one pane is what
    /// revives it (`openPersistedPane` from `SessionContainer`), so exactly one CLI
    /// spawns at launch no matter how many sessions were open. The rest of
    /// `restorePlan.reopen` stay surfaced as sleeping rows and revive when opened.
    ///
    /// No-op when the user is already somewhere (a deep link that beat us here) or the
    /// planned session vanished between the plan and now.
    private func restoreLaunchSelection() {
        guard selection == nil, let focus = restorePlan.focus,
              sessions.contains(where: { $0.id == focus }) else { return }
        selection = focus
    }

    /// Pacing for the launch sweep.
    private enum LaunchRevive {
        /// How many resumes may be in flight at once. Each one is a real CLI process,
        /// so this is what bounds the launch RAM/pty burst; a single lane bounded it
        /// too, but at ~1.5s per session that put the last of ~40 sessions minutes out.
        static let lanes = 4
        /// Gap between one session's resume settling and the next one starting in the
        /// same lane — breathing room, not the throttle (`lanes` is).
        static let gapMs = 150
    }

    /// Bring back every session that was open when the last run ended, not just the one
    /// you were looking at.
    ///
    /// `restorePlan.reopen` is that list: sessions whose pty was alive at the last exit,
    /// whether the app crashed (`markOrphansDormant` sweeps rows left `running`) or quit
    /// cleanly (`shutdownGracefully` sleeps them and records the ids). A session you
    /// killed yourself isn't running at that point, so it stays out — open sessions come
    /// back, killed ones stay dead, with no second list to keep in step.
    ///
    /// The focused pane goes first and alone, then the rest come back over a few
    /// bounded lanes. Each resume is a real `claude --resume` process, so firing ~40 at
    /// once is the RAM spike and pty burst the one-pane restore was written to avoid —
    /// but a single lane is the other extreme: at ~1.5s of settle apiece the last row
    /// of a big restore was still dead a minute in, which reads as nothing having
    /// persisted. `LaunchRevive.lanes` keeps the peak to a handful of concurrent spawns
    /// while everything lands in seconds. `reactivate(quiet:)` keeps a session that
    /// can't be resumed from flashing an error banner per row — it just stays a sleeping
    /// row and resumes properly when clicked.
    private func reviveLaunchPlan() {
        let focus = restorePlan.focus
        let ordered = (focus.map { [$0] } ?? []) + restorePlan.reopen.filter { $0 != focus }
        guard !ordered.isEmpty else { return }
        launchReviveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // The pane you're looking at gets the first slot to itself, so it's live
            // before the other lanes start competing for CPU.
            await self.reviveAtLaunch(ordered[0])
            let rest = Array(ordered.dropFirst())
            guard !rest.isEmpty, !Task.isCancelled else { return }
            var lanes: [[String]] = Array(repeating: [], count: min(LaunchRevive.lanes, rest.count))
            for (i, id) in rest.enumerated() { lanes[i % lanes.count].append(id) }
            // Unstructured tasks (a task group can't express a @MainActor child here),
            // so they're tracked and cancelled explicitly by `cancelLaunchRevive`.
            self.launchReviveLanes = lanes.map { lane in
                Task { @MainActor [weak self] in
                    for id in lane {
                        guard !Task.isCancelled, let self else { return }
                        await self.reviveAtLaunch(id)
                        await Nap.ms(LaunchRevive.gapMs)
                    }
                }
            }
            for lane in self.launchReviveLanes { await lane.value }
            self.launchReviveLanes = []
        }
    }

    /// Resume one session for the launch sweep: quiet (no per-row error banners) and on
    /// the short settle, so the lane moves on as soon as this pty has proven it stayed up.
    private func reviveAtLaunch(_ id: String) async {
        guard let meta = sessions.first(where: { $0.id == id }), !isLive(id) else { return }
        let revived = await reactivate(id, quiet: true, settleMs: ResumeGrace.settleMs)
        core.logSessionEvent("launchRevive", sessionId: id, project: meta.cwd,
                             fields: ["revived": "\(revived)"])
    }

    /// Stop the launch sweep — nothing half-revived should keep spawning ptys once the
    /// app is on its way out.
    func cancelLaunchRevive() {
        launchReviveTask?.cancel()
        launchReviveTask = nil
        for lane in launchReviveLanes { lane.cancel() }
        launchReviveLanes = []
    }

    /// Whether `id`'s restored pane should offer to continue the turn it died in.
    /// Reads live activity, so a resume that picked the work back up on its own shows
    /// nothing (see `SessionContinueOffer`).
    func offersContinue(_ id: String) -> Bool {
        SessionContinueOffer.shouldOffer(wasMidTurn: restorePlan.midTurn.contains(id),
                                        isLive: isLive(id),
                                        activity: activities[id],
                                        handled: handledContinueOffers.contains(id))
    }

    /// Take the Continue offer: submit the nudge into the revived CLI and retire the
    /// chip. Goes through `Session.submit`, the same insert-then-Enter path the prompt
    /// palette uses, so a busy composer or a slow TUI is handled for us.
    func continueRestoredSession(_ id: String) {
        // Two mounted views can both deliver the click; send the prompt once.
        guard handledContinueOffers.insert(id).inserted, let session = liveSession(id) else { return }
        session.submit(SessionContinueOffer.prompt)
        if showingAgentMap { focusTerminal() } else { terminalFocusToken += 1 }
    }

    /// Dismiss the Continue offer without sending anything.
    func dismissContinueOffer(_ id: String) { handledContinueOffers.insert(id) }

    /// Fold an event through the pure banner machine and reflect the result: a nil
    /// phase clears the entry and tears down any pending live-output watch.
    private func applyRestoredBannerEvent(_ id: String, _ event: SessionRestoredBanner.Event) {
        let next = SessionRestoredBanner.reduce(restoredBanners[id], on: event)
        if let next {
            restoredBanners[id] = next
        } else {
            restoredBanners.removeValue(forKey: id)
            cancelRestoreOutputWatch(id)
        }
    }

    /// Auto-dismiss the `.resuming` banner on the first LIVE (non-replay) pty byte —
    /// the moment the resumed CLI proves it's driving the pane, not just showing
    /// replayed history.
    private func watchFirstLiveOutput(_ id: String) {
        guard let session = liveSession(id) else { return }
        cancelRestoreOutputWatch(id)
        restoreOutputCancels[id] = session.subscribeOutput(replay: false) { [weak self] _ in
            Task { @MainActor in self?.applyRestoredBannerEvent(id, .liveOutput) }
        }
    }

    private func cancelRestoreOutputWatch(_ id: String) {
        restoreOutputCancels.removeValue(forKey: id)?()
    }

    /// Backstop the live-output dismiss: a resumed-but-idle agent may emit nothing, so
    /// fold the banner away after the grace window regardless.
    private func scheduleRestoreGrace(_ id: String) {
        Task { @MainActor [weak self] in
            await Nap.duration(.seconds(SessionRestoredBanner.resumeGraceSeconds))
            self?.applyRestoredBannerEvent(id, .graceElapsed)
        }
    }

    /// Rename a session. Trims the input; an empty name is ignored. Updates the
    /// live pty's meta when running (which persists + pins the title against the
    /// CLI-title poll), otherwise writes straight to the store.
    func rename(_ id: String, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let s = core.liveSession(id) {
            s.setTitle(trimmed)
        } else {
            core.setTitle(id, title: trimmed)
        }
        refresh()
    }

    /// Archive or unarchive a session. Persists the flag (via the live session
    /// when running) and clears the selection when hiding the selected one. Archiving is
    /// refused, on every path, while the session has an open question or an unacknowledged
    /// failure (`MapExit.archiveRefusal`, juancode-l4im.8); false when it was.
    @discardableResult
    func setArchived(_ id: String, _ archived: Bool) -> Bool {
        if archived, let refusal = archiveRefusal(id) {
            let title = sessions.first { $0.id == id }?.title ?? id
            errorMessage = "\(title) stays visible. \(refusal.reason)."
            return false
        }
        if let s = core.liveSession(id) {
            s.setArchived(archived)
        } else {
            core.setArchived(id, archived: archived)
        }
        if archived, selection == id { clearSelection() }
        refresh()
        return true
    }

    // MARK: - Exit lifecycle on the map (juancode-l4im.8)

    /// Failures the owner acknowledged: they settle into a shell and may be archived.
    /// Persisted, and pruned once a failure clears (`sessions.didSet`).
    var acknowledgedFailures: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "agentMap.acknowledgedFailures") ?? []) {
        didSet { UserDefaults.standard.set(acknowledgedFailures.sorted(), forKey: "agentMap.acknowledgedFailures") }
    }

    /// Sessions the Needs you panel lists a question from (chain_ask or prose).
    var openQuestionAskers: Set<String> {
        Set(assistantQuestions.compactMap(\.source.sessionId)).union(proseQuestions.keys)
    }

    /// Why `id` may not be archived now, nil when it may. The one rule every archive path asks.
    func archiveRefusal(_ id: String) -> MapExit.Refusal? {
        MapExit.archiveRefusal(sessions.first { $0.id == id }, openQuestion: openQuestionAskers.contains(id),
                               failureAcknowledged: acknowledgedFailures.contains(id))
    }

    /// Finished sessions the owner brought back onto the map from History (juancode-l4im.28).
    var mapPinned: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "agentMap.pinned") ?? []) {
        didSet { UserDefaults.standard.set(mapPinned.sorted(), forKey: "agentMap.pinned") }
    }

    func acknowledgeFailure(_ id: String) {
        guard MapExit.failed(sessions.first { $0.id == id }) else { return }
        acknowledgedFailures.insert(id)
    }

    /// The last archive done from the map, offered back for 8 seconds.
    var mapArchiveUndo: (id: String, title: String)?

    /// Archive from the map or its History panel: an owner action, with Undo.
    func archiveFromMap(_ id: String) {
        guard setArchived(id, true) else { return }
        let title = sessions.first { $0.id == id }?.title ?? id
        mapArchiveUndo = (id, title)
        Task { [weak self] in
            await Nap.ms(8000)
            if self?.mapArchiveUndo?.id == id { self?.mapArchiveUndo = nil }
        }
    }

    func undoMapArchive() {
        guard let undo = mapArchiveUndo else { return }
        mapArchiveUndo = nil
        setArchived(undo.id, false)
    }

    /// Stop the agent (if running) and hide the row; scrollback and worktree are kept.
    /// The row's × and ⌘W.
    func closeKeepingHistory(_ id: String) {
        LocalAnalytics.track("sessionAction.closeKeepingHistory", sessionId: id)
        killSession(id)
        // Closing it yourself acknowledges its failure, which the kill itself may have caused
        // (a killed chat exits -1); the archive refusal then only guards an open question.
        acknowledgedFailures.insert(id)
        setArchived(id, true)
    }

    // MARK: - Recurring tasks (juancode-dgp)

    /// Recurring tasks, keyed by `RecurringTask.id`. A fixed-interval tick spawns a
    /// fresh agent session in each due task's folder with its prompt as initial input.
    var recurringTasks: [String: RecurringTask] = [:]
    /// How often the scheduler wakes to check for due tasks. Bounds fire precision —
    /// fine for the minutes-plus cadence recurring tasks are meant for.
    private let scheduleTickInterval: Duration = .seconds(30)
    private var scheduleLoop: Task<Void, Never>?

    /// All recurring tasks, soonest-to-fire first, for the future management UI.
    var recurringTasksList: [RecurringTask] {
        recurringTasks.values.sorted { $0.nextFireAt < $1.nextFireAt }
    }

    /// Register a recurring task and ensure the scheduler is running. Returns the
    /// created task. First run is one interval out (we don't fire on creation).
    @discardableResult
    func addRecurringTask(title: String, cwd: String, provider: ProviderId, prompt: String,
                          intervalSeconds: Int, skipPermissions: Bool = true) -> RecurringTask {
        let now = nowMs()
        let task = RecurringTask(
            title: title, cwd: cwd, provider: provider, prompt: prompt,
            intervalSeconds: intervalSeconds, skipPermissions: skipPermissions,
            createdAt: now, nextFireAt: initialFireTime(createdAt: now, intervalSeconds: intervalSeconds))
        recurringTasks[task.id] = task
        persistRecurringTasks()
        startScheduleLoop()
        return task
    }

    /// Stop and forget a recurring task. Stops the scheduler when none remain.
    func removeRecurringTask(_ id: String) {
        recurringTasks[id] = nil
        persistRecurringTasks()
        if recurringTasks.isEmpty { scheduleLoop?.cancel(); scheduleLoop = nil }
    }

    /// Pause or resume a recurring task without losing it.
    func setRecurringTaskEnabled(_ id: String, enabled: Bool) {
        guard var task = recurringTasks[id] else { return }
        task.enabled = enabled
        // Resuming a task that's overdue shouldn't fire a backlog — reschedule from now.
        if enabled, task.nextFireAt <= nowMs() {
            task.nextFireAt = nextRecurringFireTime(
                firedAt: nowMs(), intervalSeconds: task.intervalSeconds, now: nowMs())
        }
        recurringTasks[id] = task
        persistRecurringTasks()
        if enabled { startScheduleLoop() }
    }

    /// Fire a recurring task right now (the "Run now" action), then reschedule its
    /// next run one interval out from this moment — a manual run shouldn't double up
    /// with the slot that was already pending. Unlike the scheduler, this *selects*
    /// the spawned session: a Run-now is an explicit request to see the result.
    func runRecurringTaskNow(_ id: String) async {
        guard let task = recurringTasks[id] else { return }
        _ = await create(provider: task.provider, cwd: task.cwd,
                         skipPermissions: task.skipPermissions, isolateWorktree: false,
                         initialInput: task.prompt, select: true)
        let now = nowMs()
        if var t = recurringTasks[id] {
            t.lastFiredAt = now
            t.nextFireAt = nextRecurringFireTime(
                firedAt: now, intervalSeconds: t.intervalSeconds, now: now)
            recurringTasks[id] = t
            persistRecurringTasks()
        }
    }

    private static let recurringTasksDefaultsKey = "juancode.recurringTasks.v1"

    private func persistRecurringTasks() {
        let list = Array(recurringTasks.values)
        if let data = try? JSONEncoder().encode(list) {
            // The scheduler tick persists every pass; skip an identical write.
            if UserDefaults.standard.data(forKey: Self.recurringTasksDefaultsKey) != data {
                UserDefaults.standard.set(data, forKey: Self.recurringTasksDefaultsKey)
            }
        } else {
            UserDefaults.standard.removeObject(forKey: Self.recurringTasksDefaultsKey)
        }
    }

    private func restoreRecurringTasks() {
        guard let data = UserDefaults.standard.data(forKey: Self.recurringTasksDefaultsKey),
              let list = try? JSONDecoder().decode([RecurringTask].self, from: data) else { return }
        for task in list { recurringTasks[task.id] = task }
        if recurringTasks.values.contains(where: \.enabled) { startScheduleLoop() }
    }

    // MARK: - Prompt templates (juancode-2vd)
    //
    // Saved, reusable prompts surfaced through the ⌘K palette. Persisted to
    // UserDefaults as a JSON-encoded array (mirroring tracked PRs / recurring
    // tasks). CRUD goes through the helpers below, each of which re-persists; the
    // palette UI binds to `promptTemplates` and calls insert/submit.

    private static let promptTemplatesDefaultsKey = "juancode.promptTemplates.v1"

    private func persistPromptTemplates() {
        if let data = try? JSONEncoder().encode(promptTemplates) {
            UserDefaults.standard.set(data, forKey: Self.promptTemplatesDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.promptTemplatesDefaultsKey)
        }
    }

    private func restorePromptTemplates() {
        guard let data = UserDefaults.standard.data(forKey: Self.promptTemplatesDefaultsKey),
              let list = try? JSONDecoder().decode([PromptTemplate].self, from: data) else { return }
        promptTemplates = list
    }

    /// Create a new template and persist. Returns the stored value.
    @discardableResult
    func addTemplate(title: String, body: String) -> PromptTemplate {
        let now = nowMs()
        let t = PromptTemplate(title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                               body: body, createdAt: now, updatedAt: now)
        promptTemplates.append(t)
        persistPromptTemplates()
        return t
    }

    /// Edit an existing template's title/body in place (bumps `updatedAt`) and persist.
    func updateTemplate(_ id: String, title: String, body: String) {
        guard let i = promptTemplates.firstIndex(where: { $0.id == id }) else { return }
        promptTemplates[i].title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        promptTemplates[i].body = body
        promptTemplates[i].updatedAt = nowMs()
        persistPromptTemplates()
    }

    func deleteTemplate(_ id: String) {
        promptTemplates.removeAll { $0.id == id }
        persistPromptTemplates()
    }

    /// The folder the palette acts in: the current session's cwd, else the default.
    private var promptPaletteCwd: String {
        if let sel = currentSessionId,
           let meta = (sessions + externalSessions).first(where: { $0.id == sel }) {
            return meta.cwd
        }
        return mapProjectDefault ?? Config.defaultCwd
    }

    /// Insert a template's body into the active session's composer without sending,
    /// so the user can tweak it first. Falls back to seeding a fresh Claude session
    /// when the current folder has no live session (mirrors `workOnIssue`).
    func insertTemplate(_ template: PromptTemplate) {
        applyTemplate(template, submit: false)
    }

    /// Insert a template's body and submit it immediately.
    func submitTemplate(_ template: PromptTemplate) {
        applyTemplate(template, submit: true)
    }

    /// Shared insert/submit path. A live session in the resolved folder receives the
    /// body (pasted, optionally with the submitting Enter), on Agents at work only the one
    /// in the open panel, so a prompt never lands in a session out of sight; otherwise a fresh Claude
    /// session is spawned, seeded with the prompt as its initial input.
    private func applyTemplate(_ template: PromptTemplate, submit: Bool) {
        let body = template.body
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let cwd = promptPaletteCwd
        if let session = showingAgentMap ? currentSessionId.flatMap { liveSession($0) } : focusedLiveSession(in: cwd) {
            if submit { session.submit(body) } else { session.insert(body) }
            if showingAgentMap {
                focusTerminal()
            } else {
                selection = session.id
                terminalFocusToken += 1
            }
            return
        }
        // No live session in this folder — seed a fresh Claude session with the
        // prompt as its initial input. A brand-new session has no composer to
        // insert-without-sending into, so this path always submits (matches
        // `workOnIssue`'s fallback).
        Task {
            await create(provider: .claude, cwd: cwd, skipPermissions: true,
                         isolateWorktree: false, initialInput: body)
        }
    }

    // MARK: - Session templates (juancode-a2r)
    //
    // Saved launch presets surfaced through the templates sheet. Persisted to
    // UserDefaults as a JSON-encoded array (mirroring prompt templates / tracked
    // PRs). CRUD goes through the helpers below, each of which re-persists; the
    // sheet binds to `sessionTemplates` and calls `launchSessionTemplate`.

    private static let sessionTemplatesDefaultsKey = "juancode.sessionTemplates.v1"

    private func persistSessionTemplates() {
        if let data = try? JSONEncoder().encode(sessionTemplates) {
            UserDefaults.standard.set(data, forKey: Self.sessionTemplatesDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.sessionTemplatesDefaultsKey)
        }
    }

    private func restoreSessionTemplates() {
        guard let data = UserDefaults.standard.data(forKey: Self.sessionTemplatesDefaultsKey),
              let list = try? JSONDecoder().decode([SessionTemplate].self, from: data) else { return }
        sessionTemplates = list
    }

    /// Create a new session template and persist. Returns the stored value.
    @discardableResult
    func addSessionTemplate(name: String, provider: ProviderId, cwd: String,
                            skipPermissions: Bool, isolateWorktree: Bool,
                            initialPrompt: String) -> SessionTemplate {
        let now = nowMs()
        let t = SessionTemplate(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            provider: provider, cwd: cwd.trimmingCharacters(in: .whitespaces),
            skipPermissions: skipPermissions, isolateWorktree: isolateWorktree,
            initialPrompt: initialPrompt, createdAt: now, updatedAt: now)
        sessionTemplates.append(t)
        persistSessionTemplates()
        return t
    }

    /// Edit an existing template in place (bumps `updatedAt`) and persist.
    func updateSessionTemplate(_ id: String, name: String, provider: ProviderId, cwd: String,
                               skipPermissions: Bool, isolateWorktree: Bool, initialPrompt: String) {
        guard let i = sessionTemplates.firstIndex(where: { $0.id == id }) else { return }
        sessionTemplates[i].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        sessionTemplates[i].provider = provider
        sessionTemplates[i].cwd = cwd.trimmingCharacters(in: .whitespaces)
        sessionTemplates[i].skipPermissions = skipPermissions
        sessionTemplates[i].isolateWorktree = isolateWorktree
        sessionTemplates[i].initialPrompt = initialPrompt
        sessionTemplates[i].updatedAt = nowMs()
        persistSessionTemplates()
    }

    func deleteSessionTemplate(_ id: String) {
        sessionTemplates.removeAll { $0.id == id }
        persistSessionTemplates()
    }

    /// Spawn `count` sessions from a template. Each is a normal `create` — same
    /// spawn path a hand-made session takes — seeded with the template's prompt (if
    /// any). Only the first is selected (so a fan-out of N doesn't thrash focus);
    /// worktree isolation is honoured per session, so N copies land in N worktrees.
    func launchSessionTemplate(_ template: SessionTemplate, count: Int = 1) {
        let n = max(1, count)
        let seed = template.initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            for i in 0..<n {
                await create(provider: template.provider, cwd: template.cwd,
                             skipPermissions: template.skipPermissions,
                             isolateWorktree: template.isolateWorktree,
                             initialInput: seed.isEmpty ? nil : seed,
                             select: i == 0)
            }
        }
    }

    // MARK: - Database recovery (juancode-4zk)

    /// Move the unopenable on-disk database aside so a fresh one is created on the
    /// next launch, preserving the old file (and its `-wal`/`-shm` siblings) as a
    /// timestamped `.corrupt-<ms>` backup for forensics. Returns the backup path on
    /// success. Only meaningful in the degraded (in-memory-fallback) state.
    @discardableResult
    func resetCorruptDatabase() -> String? {
        guard let path = corruptDbPath else { return nil }
        let fm = FileManager.default
        let stamp = String(nowMs())
        let backup = "\(path).corrupt-\(stamp)"
        var movedMain = false
        for suffix in ["", "-wal", "-shm"] {
            let src = path + suffix
            guard fm.fileExists(atPath: src) else { continue }
            do {
                try fm.moveItem(atPath: src, toPath: backup + suffix)
                if suffix.isEmpty { movedMain = true }
            } catch {
                errorMessage = "Couldn't move aside \(src): \(error)"
                return nil
            }
        }
        // If the main file didn't exist at all, the open failure was the directory
        // itself (permissions / disk) — nothing to reset; tell the caller.
        return movedMain ? backup : nil
    }

    private func startScheduleLoop() {
        guard scheduleLoop == nil else { return }
        scheduleLoop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.fireDueRecurringTasksOnce()
                await Nap.duration(self?.scheduleTickInterval ?? .seconds(30))
            }
        }
    }

    /// One scheduler pass: spawn a fresh session for every due task and reschedule it.
    func fireDueRecurringTasksOnce() async {
        let now = nowMs()
        for task in dueRecurringTasks(Array(recurringTasks.values), now: now) {
            // The task may have been removed/paused while we were off-actor.
            guard let current = recurringTasks[task.id], current.enabled else { continue }
            // Spawn a fresh session in the project, seeded with the prompt. Don't steal
            // focus — recurring runs are unattended background work.
            _ = await create(provider: current.provider, cwd: current.cwd,
                             skipPermissions: current.skipPermissions, isolateWorktree: false,
                             initialInput: current.prompt, select: false)
            if var t = recurringTasks[task.id] {
                t.lastFiredAt = now
                t.nextFireAt = nextRecurringFireTime(
                    firedAt: now, intervalSeconds: t.intervalSeconds, now: now)
                recurringTasks[task.id] = t
            }
        }
        persistRecurringTasks()
    }

    // MARK: - Periodic health checks (juancode-0me pillar 3 / juancode-02k)

    /// Unhealthy sessions surfaced by the latest health sweep, keyed by session id.
    /// Drives the Session Health panel + its toolbar badge. Only sessions we've seen
    /// live this run are considered, so the pile of historical exited sessions in the
    /// store doesn't flood it — we flag the ones the orchestration loops were actually
    /// driving when they died or stalled.
    var sessionHealth: [String: SessionHealthReport] = [:]

    /// Health alerts the user has dismissed this run, so the sweep doesn't keep
    /// re-raising them. Cleared for a session once it recovers (so a later re-failure
    /// surfaces again).
    @ObservationIgnored private var dismissedHealth: Set<String> = []
    /// Health states already written to the activity log, so a still-unhealthy
    /// session isn't re-logged every 30s sweep — only edges land in the file.
    @ObservationIgnored private var loggedHealthStates: [String: SessionHealthState] = [:]
    /// Session ids we've observed live at least once this run — the set the sweep is
    /// allowed to flag. A session must have come up before we'll report it dead/stale.
    @ObservationIgnored private var everLive: Set<String> = []
    /// How often the health sweep runs. Coarse — sessions dying/stalling is a
    /// minutes-scale concern, and `onExit` already handles the live UI refresh.
    private let healthTickInterval: Duration = .seconds(30)
    @ObservationIgnored private var healthLoop: Task<Void, Never>?
    @ObservationIgnored private var routerNoticeLoop: Task<Void, Never>?

    /// Banners for the sidecar router's open items (juancode-spvz.4). Polled: the router is
    /// the record, so a missed poll only delays a banner or its withdrawal. A sidecar that
    /// does not answer changes nothing.
    private func startRouterNoticeLoop() {
        guard routerNoticeLoop == nil else { return }
        routerNoticeLoop = Task { [weak self] in
            while !Task.isCancelled {
                if let items = await Self.fetchRouterNotices(), let self {
                    self.agentNotifier.reconcileRouter(items) { item in
                        guard let id = item.sessionId,
                              let meta = (self.sessions + self.externalSessions).first(where: { $0.id == id })
                        else { return (item.title, "") }
                        return (meta.title, item.title)
                    }
                }
                await Nap.duration(.seconds(10))
            }
        }
    }

    private static func fetchRouterNotices() async -> [RouterNotice]? {
        struct List: Decodable { let items: [RouterNotice] }
        let url = NativeAssistantClient.ownerLocalURL.appendingPathComponent("api/notifications")
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(List.self, from: data).items
    }

    /// Unhealthy sessions, newest-failing-id first, for the health panel + badge.
    var unhealthySessions: [SessionHealthReport] {
        sessionHealth.values.sorted { $0.id < $1.id }
    }

    private func startHealthLoop() {
        guard healthLoop == nil else { return }
        healthLoop = Task { [weak self] in
            while !Task.isCancelled {
                self?.runHealthCheckOnce()
                await Nap.duration(self?.healthTickInterval ?? .seconds(30))
            }
        }
    }

    /// One health pass: reconcile the store against the live registry and republish
    /// the set of dead/stale sessions. Idempotent and cheap, so the tracked-PR /
    /// reactivate paths can call it directly to refresh the panel without waiting for
    /// the next tick.
    func runHealthCheckOnce() {
        let now = nowMs()
        // Cheap re-assert of the reaper's never-sleep set (a no-op unless it moved):
        // the 30s tick is well inside the sweep interval, so even a change path that
        // forgets to push can't lose the open pane or the active Oracle.
        applyReaperProtection()
        // Remember anything currently live so we only ever flag sessions we were
        // actually driving — not the backlog of long-dead history.
        for meta in sessions where isLive(meta.id) { everLive.insert(meta.id) }
        let inputs: [SessionHealthInput] = sessions.compactMap { meta in
            guard everLive.contains(meta.id) else { return nil }
            return SessionHealthInput(
                id: meta.id, status: meta.status, isLive: isLive(meta.id),
                activity: activity(meta.id), lastOutputMs: meta.updatedAt,
                resumable: meta.cliSessionId != nil, dormant: meta.dormant)
        }
        let reports = SessionHealth.sweep(inputs, nowMs: now)
        // Durable trail: log each report once per state change, not on every sweep.
        for r in reports where loggedHealthStates[r.id] != r.state {
            core.logSessionEvent("health", sessionId: r.id,
                                 project: sessions.first { $0.id == r.id }?.cwd ?? "",
                                 fields: ["state": r.state.rawValue])
        }
        loggedHealthStates = Dictionary(uniqueKeysWithValues: reports.map { ($0.id, $0.state) })
        // Keep dismissals only for sessions that are still unhealthy; a recovered one
        // drops its dismissal so a future failure re-alerts.
        dismissedHealth.formIntersection(Set(reports.map(\.id)))
        sessionHealth = Dictionary(
            uniqueKeysWithValues: reports
                .filter { !dismissedHealth.contains($0.id) }
                .map { ($0.id, $0) })
    }

    /// Reactivate a dead session from the health panel, then re-sweep so its alert
    /// clears (or, if it couldn't be resumed, stays with an error surfaced).
    func reactivateUnhealthy(_ id: String) {
        Task {
            await reactivate(id)
            runHealthCheckOnce()
        }
    }

    /// Dismiss a health alert. It won't re-raise unless the session recovers and then
    /// fails again (see `runHealthCheckOnce`).
    func dismissHealth(_ id: String) {
        dismissedHealth.insert(id)
        sessionHealth[id] = nil
    }

    // MARK: - Changes panel (working-tree diff + inline comments + git actions) — juancode-3bq

    /// Per-session working-tree diff cache, loaded lazily by the ChangesPanel and
    /// refreshed on demand. Mirrors the web's per-session `useQuery(["diff", …])`.
    var diffBySession: [String: DiffResult] = [:]
    /// Per-session git state (branch / ahead / dirty / remote) backing the git CTAs.
    var gitStateBySession: [String: GitState] = [:]
    /// Per-session inline review comments. Held in-memory (in-process, no server
    /// round-trip) — they're a staging area pasted into the agent on "submit".
    var commentsBySession: [String: [DiffComment]] = [:]
    /// Per-session archive of comment batches already sent to the agent (juancode-qce.3).
    /// A sent review no longer silently vanishes — it moves here so it stays retrievable
    /// (restore re-stages it) instead of being dropped on submit.
    private(set) var archivedCommentsBySession: [String: [DiffComment]] = [:]
    /// Sessions whose diff is currently loading, so the panel can show a spinner.
    var diffLoading: Set<String> = []
    /// A transient git-action status line per session (commit/push result or error).
    var gitNoteBySession: [String: GitNote] = [:]

    private var diffInFlight: Set<String> = []

    /// Cheapest whole-tree change summary per session, recomputed when the agent
    /// settles a turn in a dirty tree. Drives the sidebar review badge + the
    /// session-view banner. Nil / absent ⇒ clean, no badge.
    private(set) var changeStatBySession: [String: ChangeStat] = [:]
    /// The change signature each session's Changes panel last showed — the debounce
    /// key. A badge appears only while the latest stat differs from this.
    private var viewedChangeSignatureBySession: [String: String] = [:]

    /// Per-session 'Review with Claude' result (juancode-7ha). The last AI review
    /// pass over the working-tree diff, cached so findings stay overlaid until the
    /// next run — the native analogue of the web's `useQuery(["review", …])`.
    var reviewBySession: [String: ReviewResult] = [:]
    /// Sessions whose review pass is currently running, so the panel can show a
    /// "Reviewing…" spinner and disable the button.
    var reviewRunning: Set<String> = []

    /// What the ChangesPanel is diffing for a session (juancode-49w): the working
    /// tree (default), the current branch vs its base, or an existing PR. Held per
    /// session so the choice survives view rebuilds and `Refresh`.
    enum ChangesSource: Equatable, Sendable {
        case workingTree
        /// Current branch vs its base/merge-base (base inferred when nil).
        case base
        /// An existing PR's diff, loaded via `gh pr diff`.
        case pr(PullRequest)
        /// A single commit's diff (juancode-5u2). Full sha + subject for labels.
        case commit(sha: String, subject: String)
    }
    /// Per-session diff source. Absent ⇒ `.workingTree`.
    var changesSourceBySession: [String: ChangesSource] = [:]
    /// The base ref a `.base` diff resolved to (e.g. `origin/main`), for the header.
    var changesBaseBySession: [String: String] = [:]
    /// A per-session diff-load error (base/PR fetch failures), shown in the panel.
    var changesErrorBySession: [String: String] = [:]
    /// Per-session failing-CI logs for the PR currently shown in its ChangesPanel
    /// (juancode-49w), read from the core already parsed into steps and folds.
    ///
    /// The core reads and parses it, not this process (juancode-52e8.14.6). A red
    /// build is exactly the thing somebody wants to ask about from a phone, and a
    /// phone cannot shell out to `gh run view`.
    var prCiLogsBySession: [String: ActionsLog] = [:]
    /// Sessions whose CI-log fetch is in flight (for the banner spinner).
    private var prCiLogsLoading: Set<String> = []
    /// Recent commits for the ChangesPanel's commit picker (juancode-5u2), per session.
    var recentCommitsBySession: [String: [RecentCommit]] = [:]
    /// Sessions whose commit-list fetch is in flight (for the picker spinner).
    private var recentCommitsLoading: Set<String> = []

    struct GitNote: Equatable { var ok: Bool; var text: String }

    func diff(_ id: String) -> DiffResult? { diffBySession[id] }
    func gitState(_ id: String) -> GitState? { gitStateBySession[id] }
    func comments(_ id: String) -> [DiffComment] { commentsBySession[id] ?? [] }
    func review(_ id: String) -> ReviewResult? { reviewBySession[id] }
    func isReviewing(_ id: String) -> Bool { reviewRunning.contains(id) }
    func changesSource(_ id: String) -> ChangesSource { changesSourceBySession[id] ?? .workingTree }
    func changesBaseLabel(_ id: String) -> String? { changesBaseBySession[id] }
    func changesError(_ id: String) -> String? { changesErrorBySession[id] }
    func prCiLogs(_ id: String) -> ActionsLog? { prCiLogsBySession[id] }
    func isLoadingPrCiLogs(_ id: String) -> Bool { prCiLogsLoading.contains(id) }
    func recentCommits(_ id: String) -> [RecentCommit] { recentCommitsBySession[id] ?? [] }
    func isLoadingRecentCommits(_ id: String) -> Bool { recentCommitsLoading.contains(id) }

    /// Load (or refresh) the last ~50 commits for the ChangesPanel's commit picker
    /// (juancode-5u2). Off the main actor; coalesces concurrent requests.
    func loadRecentCommits(_ id: String) {
        guard let cwd = gitCwd(of: id), !recentCommitsLoading.contains(id) else { return }
        recentCommitsLoading.insert(id)
        Task {
            let commits = (try? await core.recentCommits(cwd: cwd, limit: 50)) ?? []
            recentCommitsBySession[id] = commits
            recentCommitsLoading.remove(id)
        }
    }

    /// Fetch the failing-step CI logs for a PR shown in a session's ChangesPanel,
    /// already parsed into steps and folds by the core. Coalesces.
    ///
    /// An empty log is an answer and is stored as one: a green PR has no failing
    /// build, and the panel says so rather than spinning. A core with no `github`
    /// capability stores nothing, and the banner reads the reason off the capability.
    func loadPrCiLogs(_ id: String, number: Int) {
        guard let cwd = cwd(of: id), !prCiLogsLoading.contains(id) else { return }
        guard let reads = core.github else { return }
        prCiLogsLoading.insert(id)
        Task {
            let log = await reads.actionsLog(cwd: cwd, number: number)
            prCiLogsBySession[id] = log ?? ActionsLog()
            prCiLogsLoading.remove(id)
        }
    }

    /// The cwd a session's changes panel operates on (its own working directory).
    private func cwd(of id: String) -> String? {
        liveSession(id)?.meta.cwd ?? core.session(id)?.cwd
    }

    /// The working folder of a session — for the ChangesPanel's PR picker and CI
    /// affordances (open PRs are keyed by folder cwd).
    func sessionCwd(_ id: String) -> String? { cwd(of: id) }

    // MARK: - Agent-created worktrees (juancode-0sw)

    /// Worktrees the agent inside a pty created for itself (Claude Code's
    /// EnterWorktree → `<repo>/.claude/worktrees/<name>`), detected by matching the
    /// session's child pid against worktree lock reasons. Kept out of
    /// `meta.worktreePath` deliberately: that field means "juancode owns this
    /// worktree" and drives removal on session close, while these belong to the
    /// agent. Survives session exit so a finished session's diff stays reviewable.
    private var agentWorktreeBySession: [String: String] = [:]

    /// The agent-created worktree a session is working in, if one was detected.
    func agentWorktree(_ id: String) -> String? { agentWorktreeBySession[id] }

    /// The directory git operations for a session should run in: the worktree its
    /// agent entered when one is detected, else the session cwd. Every diff-rooted
    /// action (diff, commit, push, PR, revert, review, editor) resolves through
    /// this so the panel follows the tree the agent actually edits.
    func gitCwd(of id: String) -> String? {
        agentWorktreeBySession[id] ?? cwd(of: id)
    }

    /// Re-detect the session's agent-created worktree, off the main actor. Cheap
    /// (one `git worktree list`), so callers run it on every diff/badge refresh —
    /// the agent can enter or leave a worktree at any point mid-session. Only
    /// resolvable while the session runs (the pid match needs a live child);
    /// afterwards the last known value is kept.
    func resolveAgentWorktree(_ id: String) async {
        guard let session = liveSession(id), let pid = session.childPid else { return }
        let cwd = session.meta.cwd
        let detected = try? await core.agentWorktree(cwd: cwd, childPid: pid)
        let previous = agentWorktreeBySession[id]
        agentWorktreeBySession[id] = detected
        // The diff watcher is rooted at gitCwd — re-arm it when that just moved.
        if detected != previous, changesWatchTokens[id] != nil {
            stopWatchingChanges(id)
            startWatchingChanges(id)
        }
    }

    /// Switch what a session's ChangesPanel diffs and reload. No-op when the source
    /// is unchanged. Clears the stale diff so the panel shows a spinner, not the
    /// previous source's files, while the new one loads.
    func setChangesSource(_ id: String, _ source: ChangesSource) {
        guard changesSource(id) != source else { return }
        changesSourceBySession[id] = source
        diffBySession[id] = nil
        changesErrorBySession[id] = nil
        prCiLogsBySession[id] = nil
        loadChanges(id)
    }

    /// The effective working directory an agent edits in — its linked worktree when
    /// it runs in one, else its cwd. What the change badge measures.
    private func effectiveCwd(of id: String) -> String? {
        liveSession(id)?.meta.effectiveCwd ?? core.session(id)?.effectiveCwd
    }

    /// The review badge for a session: the latest change summary, but only while it
    /// differs from what its Changes panel last showed (else nil — cleared/clean).
    func changeBadge(_ id: String) -> ChangeStat? {
        let stat = changeStatBySession[id]
        guard changeBadgeVisible(latest: stat, viewedSignature: viewedChangeSignatureBySession[id])
        else { return nil }
        return stat
    }

    /// Recompute a session's change summary off the main actor (the busy → settled
    /// edge). If its Changes panel is already open on the working tree, mark the
    /// result seen so a session you're actively reviewing never re-badges itself.
    private func refreshChangeStat(_ id: String) {
        guard effectiveCwd(of: id) != nil else { return }
        Task {
            await resolveAgentWorktree(id)
            guard let cwd = agentWorktreeBySession[id] ?? effectiveCwd(of: id) else { return }
            let stat = (try? await core.changeStat(cwd: cwd)) ?? ChangeStat.empty
            changeStatBySession[id] = stat.isEmpty ? nil : stat
            if !stat.isEmpty, isChangesPanelOpen(for: id) {
                viewedChangeSignatureBySession[id] = stat.signature
            }
        }
    }

    /// Whether the user is already looking at `id`'s diff in the review.
    private func isChangesPanelOpen(for id: String) -> Bool {
        showingDiffReview && diffReviewTargetId == id
    }

    /// Record that a session's changes have been viewed — clears its badge by taking
    /// the latest signature as seen. Called when the Changes panel appears.
    func markChangesViewed(_ id: String) {
        viewedChangeSignatureBySession[id] = changeStatBySession[id]?.signature ?? ""
    }

    /// Open the diff review for a session and clear its review badge. The action behind the sidebar badge, the session banner, and
    /// the "Open Changes for current session" shortcut.
    ///
    /// In the terminal view it lands on the session first (`openDiffReview` selects it);
    /// on Agents at work the review goes over the map and nothing underneath moves.
    func openChanges(for id: String) {
        if !showingDiffReview || diffReviewTargetId != id { openDiffReview(id) }
        markChangesViewed(id)
    }

    /// Load (or refresh) the diff + git state for a session, off the main actor
    /// (both shell out). The diff source (working tree / base branch / PR) is read
    /// from `changesSource`. Coalesces concurrent calls. Mirrors `loadPrs`.
    func loadChanges(_ id: String) {
        guard cwd(of: id) != nil, !diffInFlight.contains(id) else { return }
        // A core with no working tree to read is said out loud, once, in the panel's
        // own error slot — rather than by an empty diff, which reads as "the agent
        // changed nothing" and is the one wrong thing this panel can say.
        if let reason = core.unavailableReason(.changes) {
            changesErrorBySession[id] = reason
            diffLoading.remove(id)
            return
        }
        let source = changesSource(id)
        diffInFlight.insert(id)
        diffLoading.insert(id)
        Task {
            // The agent may have entered (or left) its own worktree since the last
            // load — re-resolve so the diff follows the tree it actually edits.
            await resolveAgentWorktree(id)
            guard let cwd = gitCwd(of: id) else {
                diffLoading.remove(id); diffInFlight.remove(id); return
            }
            let loaded = await loadDiffForSource(core, cwd, source)
            let state = (try? await core.gitState(cwd: cwd)) ?? GitState.unknown
            if let d = loaded.diff { diffBySession[id] = d }
            if let base = loaded.base { changesBaseBySession[id] = base }
            changesErrorBySession[id] = loaded.error
            gitStateBySession[id] = state
            diffLoading.remove(id)
            diffInFlight.remove(id)
        }
    }

    /// Begin live-watching a session's worktree while its Changes panel is open, so
    /// external edits (the agent mid-turn, an embedded editor, the user) refresh the
    /// diff within ~1s without a manual Refresh. Shares one FSEvents stream per
    /// worktree path across sessions; idempotent per session.
    func startWatchingChanges(_ id: String) {
        guard changesWatchTokens[id] == nil, let cwd = gitCwd(of: id) else { return }
        let token = worktreeWatchers.watch(path: cwd) { [weak self] in
            Task { @MainActor in self?.onWorktreeChanged(sessionId: id, path: cwd) }
        }
        if let token { changesWatchTokens[id] = token }
    }

    /// Stop live-watching a session's worktree (its Changes panel closed or the
    /// session went away). Idempotent.
    func stopWatchingChanges(_ id: String) {
        changesWatchTokens.removeValue(forKey: id)?.cancel()
    }

    private func onWorktreeChanged(sessionId: String, path: String) {
        // A base/PR/commit diff isn't moved by local edits — only re-diff when the
        // panel is showing the working tree, so background sources don't re-shell git.
        if case .workingTree = changesSource(sessionId) {
            loadChanges(sessionId)
        }
        refreshWorktreeStatus(path)
    }

    private func refreshWorktreeStatus(_ path: String) {
        Task {
            let entries = (try? await core.worktreeStatus(cwd: path)) ?? []
            worktreeStatusByPath[path] = entries
        }
    }

    // MARK: - Quick Open (⌘⇧O) — fuzzy file open scoped to the session's worktree

    /// Open the Quick Open palette for the current session, scoped to its effective
    /// worktree. Serves the cached file list instantly (a 10k-file repo opens with no
    /// wait), refreshes the dirty snapshot so the reveal-in-Changes action is accurate,
    /// re-indexes in the background on a cold cache, and starts an FSEvents watch that
    /// keeps the index fresh while the tree changes underneath.
    func openQuickOpen() {
        guard let sel = currentSessionId, let cwd = effectiveCwd(of: sel) else { return }
        quickOpenSessionId = sel
        quickOpenCwd = cwd
        quickOpenFiles = fileIndex.files(for: cwd) ?? []
        watchFileIndex(cwd)
        refreshWorktreeStatus(cwd)
        if !fileIndex.isCached(cwd) { loadFileIndex(cwd) }
        showingQuickOpen = true
    }

    /// (Re)index a worktree with `git ls-files` off the main actor, then publish the
    /// snapshot if the palette is still on that worktree. Coalesces trivially: a change
    /// burst re-arms via the watcher's debounce, not per event.
    private func loadFileIndex(_ path: String) {
        quickOpenLoading = true
        Task {
            let files = (try? await core.trackedFiles(cwd: path, limit: 20_000)) ?? []
            fileIndex.store(files, for: path)
            if quickOpenCwd == path { quickOpenFiles = files }
            quickOpenLoading = false
        }
    }

    /// Subscribe once per worktree to the shared FSEvents watcher: on change, drop the
    /// cached list and re-index while the palette is open on that path (debounced by the
    /// watcher). Idempotent — a second Quick Open on the same worktree reuses the token.
    private func watchFileIndex(_ path: String) {
        guard fileIndexWatchTokens[path] == nil else { return }
        let token = worktreeWatchers.watch(path: path) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.fileIndex.invalidate(path)
                if self.showingQuickOpen, self.quickOpenCwd == path { self.loadFileIndex(path) }
            }
        }
        if let token { fileIndexWatchTokens[path] = token }
    }

    /// Whether a Quick Open result has uncommitted changes — drives the "reveal in
    /// Changes" affordance. Reads the watched porcelain snapshot for the palette's
    /// worktree; `path` is worktree-relative, matching `WorktreeStatusEntry.path`.
    func quickOpenIsDirty(_ path: String) -> Bool {
        guard let cwd = quickOpenCwd else { return false }
        return worktreeStatus(cwd).contains { $0.path == path }
    }

    /// Open a Quick Open result in the session's editor pane (nvim/$EDITOR), rooted in
    /// its worktree with the file open. Routes through the file-taking editor path.
    func quickOpenInEditor(_ path: String) {
        guard let sel = quickOpenSessionId else { return }
        // On Agents at work the editor tab would leave the map, so it floats instead.
        if showingAgentMap {
            openEditorOverlay(sel, file: path, root: quickOpenCwd)
        } else {
            openEditorSession(sel, file: path)
        }
        showingQuickOpen = false
    }

    /// Reveal a (dirty) Quick Open result in the Changes panel — opens the working-tree
    /// diff for the selected session and clears its review badge.
    func quickOpenReveal(_ path: String) {
        guard let sel = quickOpenSessionId else { return }
        openChanges(for: sel)
        showingQuickOpen = false
    }

    /// Insert a Quick Open result's worktree-relative path into the selected session's
    /// prompt (no submit), so the user can reference the file in their next message.
    func quickOpenCopyPath(_ path: String) {
        guard let sel = quickOpenSessionId, let session = liveSession(sel) else { return }
        session.insert(path)
        if !showingAgentMap { selection = sel }
        focusTerminal()
        showingQuickOpen = false
    }

    // MARK: - File tree (Files side-panel tab)

    /// Ensure a worktree's file tree is loaded and live-refresh it while a session's
    /// Files tab is open: on change the shared per-path FSEvents stream invalidates
    /// the Quick Open file index, re-lists, refolds the tree, and refreshes the
    /// change snapshot the rows decorate from. Idempotent per session.
    func startWatchingFileTree(_ id: String, path: String) {
        if fileTreeByPath[path] == nil { loadFileTree(path) }
        refreshWorktreeStatus(path)
        guard fileTreeWatchTokens[id] == nil else { return }
        let token = worktreeWatchers.watch(path: path) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.fileIndex.invalidate(path)
                self.loadFileTree(path)
                self.refreshWorktreeStatus(path)
            }
        }
        if let token { fileTreeWatchTokens[id] = token }
    }

    /// Stop live-refreshing a session's file tree (its Files tab closed or the
    /// session went away). The built tree stays cached for an instant re-open.
    func stopWatchingFileTree(_ id: String) {
        fileTreeWatchTokens.removeValue(forKey: id)?.cancel()
    }

    /// (Re)list a worktree — through the shared Quick Open file index so the two
    /// surfaces never shell out twice for the same snapshot — and fold the flat
    /// list into the directory tree off the main actor.
    private func loadFileTree(_ path: String) {
        fileTreeLoading.insert(path)
        Task {
            let files: [String]
            if let cached = fileIndex.files(for: path) {
                files = cached
            } else {
                files = (try? await core.trackedFiles(cwd: path, limit: 20_000)) ?? []
                fileIndex.store(files, for: path)
            }
            let tree = await Task.detached(priority: .userInitiated) {
                buildPathTree(files)
            }.value
            fileTreeByPath[path] = tree
            fileTreeLoading.remove(path)
        }
    }

    /// Spawn the user's real editor (`$VISUAL`/`$EDITOR`, default nvim) on `file`,
    /// confined to the session's cwd, via an ephemeral pty. Returns the live pty for
    /// the overlay to render + drive, or nil if there's no cwd or the spawn/path
    /// check fails (a status note is set on failure). Mirrors the web `openEditor`
    /// handshake — the native overlay renders the returned pty directly (no WS hop).
    func openEditor(_ id: String, file: String, cols: Int, rows: Int, root: String? = nil) -> EphemeralPty? {
        let fallback = file == "." ? (liveSession(id)?.meta ?? core.session(id))?.effectiveCwd : gitCwd(of: id)
        guard let cwd = root ?? fallback else {
            gitNoteBySession[id] = GitNote(ok: false, text: "No working directory for this session.")
            return nil
        }
        do {
            return try core.openEditorPty(cwd: cwd, file: file, line: nil, cols: cols, rows: rows)
        } catch {
            let text: String
            switch error {
            case EphemeralPtyError.outsideWorkingDir: text = "File is outside the working directory."
            case EphemeralPtyError.spawnFailed: text = "Couldn't launch the editor."
            default: text = String(describing: error)
            }
            gitNoteBySession[id] = GitNote(ok: false, text: text)
            return nil
        }
    }

    /// Open `file` in the user's real editor as the floating overlay (`EditorHost`).
    /// Spawns the ephemeral pty now so the overlay binds a live pty; no-op if one's
    /// already open or the spawn fails (`openEditor` sets a git note). The overlay
    /// resizes the pty to its real grid on appear, so the seed cols/rows are nominal.
    func openEditorOverlay(_ sessionId: String, file: String, root: String? = nil) {
        guard editing == nil else { return }
        if let pty = openEditor(sessionId, file: file, cols: 80, rows: 24, root: root) {
            editing = EditorTarget(sessionId: sessionId, file: file, pty: pty)
        } else if showingAgentMap {
            errorMessage = gitNoteBySession[sessionId]?.text
        }
    }

    /// Dismiss the editor overlay (idempotent) and refresh the session's diff, since
    /// the editor may have changed the file. Mirrors the web `onClose` → refetch.
    func closeEditorOverlay(_ id: UUID) {
        guard let target = editing, target.id == id else { return }
        editing = nil
        loadChanges(target.sessionId)
        refocusMapSession(target.sessionId)
    }

    // MARK: - Bottom terminal panel (per-workdir)

    /// VS Code-style bottom shell terminals, keyed by FOLDER cwd (not session id):
    /// every session in a folder shares the same set of terminals, so switching
    /// between sessions in one folder keeps the terminals alive and identical. The
    /// pure tab/pane layout lives in `TerminalPanelModel`; the live shell ptys are
    /// held alongside it, keyed by pane id. (Cross-session-switch persistence
    /// niceties are tracked separately in juancode-iwi.)
    var terminalPanels: [String: TerminalPanelModel] = [:]
    /// Live shell ptys for every open pane, keyed by pane id. Shared across all
    /// folders; entries are removed + killed when their pane closes.
    private var shellPtys: [TerminalPaneID: EphemeralPty] = [:]

    /// Whether the bottom shell-terminal panel is shown. Global (shared across all
    /// sessions) and persisted under the key the session header used, so it survives
    /// restarts. Toggled from the header CTA or the ⌃T global shortcut.
    var bottomTerminalShown: Bool = UserDefaults.standard.bool(forKey: "session.bottomPanel.shown") {
        didSet { UserDefaults.standard.set(bottomTerminalShown, forKey: "session.bottomPanel.shown") }
    }

    /// Bumped whenever the panel is shown, to pull keyboard focus into its active
    /// shell pane. First open focuses on spawn; a keep-alive re-show has no new view
    /// to auto-focus, so the pane watches this token and grabs focus instead (juancode).
    var shellFocusToken: Int = 0
    /// True from an explicit ask for a shell until one has the keyboard, so a pane that mounts
    /// for any other reason (a session switch) leaves it with the agent.
    @ObservationIgnored var shellFocusPending = false

    private func requestShellFocus() {
        shellFocusPending = true
        shellFocusToken &+= 1
    }

    /// Toggle the bottom terminal panel. The window is NOT resized: the session
    /// terminal translates UP by the panel's height and the panel slides in over the
    /// freed space, both as pure SwiftUI transforms. An offset moves the layer without
    /// a frame change, so neither the agent's grid nor the shell reflows — the repaint
    /// churn the old window-grow / squeeze paths caused is gone (juancode). Closing
    /// slides everything back into place. Seeding the folder's first shell is handled
    /// by the panel itself (`ensureTerminal`), covering relaunch + folder switches.
    func toggleBottomTerminal() {
        if showingAgentMap { toggleMapShell(); return }
        let willShow = !bottomTerminalShown
        if willShow { LocalAnalytics.track("panel.bottomTerminal") }
        withAnimation(.easeInOut(duration: 0.22)) { bottomTerminalShown = willShow }
        if willShow {
            requestShellFocus()
        } else {
            // The collapsed shell must not keep first-responder status (it would
            // type into an off-screen terminal) — hand focus to the main terminal.
            focusTerminal()
        }
    }

    /// The folder whose shells Agents at work shows instead of the open session's: a project's Run,
    /// a pick from the folder menu, or a shell with no session open. Opening another session clears it.
    private(set) var mapShellFolder: String?

    /// The folder of the shell area on Agents at work; nil with no session open and none asked for.
    var mapShellCwd: String? {
        mapShellFolder ?? mapPanelSessionId.flatMap { storedSession($0)?.cwd }
    }

    /// Every folder with shells, plus the open session's: how a shell whose session is gone is reached.
    var mapShellFolders: [String] {
        let own = mapPanelSessionId.flatMap { storedSession($0)?.cwd }
        return Set(terminalPanels.filter { !$0.value.isEmpty }.keys).union([own].compactMap { $0 }).sorted()
    }

    /// Where a shell opens on Agents at work when no session and no folder says so.
    private var mapShellDefault: String {
        mapShellCwd ?? agentMapSidebarProject ?? agentMapProject ?? mapShellFolders.first ?? NSHomeDirectory()
    }

    private func toggleMapShell() {
        guard bottomTerminalShown, mapShellCwd != nil, !mapPanelCovered, !showingDiffReview else {
            LocalAnalytics.track("panel.bottomTerminal")
            showMapShell(folder: mapShellDefault)
            return
        }
        LayoutTransitionGate.shared.begin()
        bottomTerminalShown = false
        shellFocusPending = false
        // Only onto an agent terminal that is there: on Transcript the tab stays.
        if agentMapTerminalHost != nil { focusTerminal() }
    }

    /// Show `folder`'s shells on Agents at work, uncovered, with the keyboard. The gate makes the
    /// agent's terminal take its new height in one resize.
    func showMapShell(folder: String) {
        LayoutTransitionGate.shared.begin()
        if showingDiffReview { showingDiffReview = false }
        mapShellFolder = folder
        bottomTerminalShown = true
        requestShellFocus()
        agentMap(.showShell)
    }

    /// ⌘T on Agents at work.
    func newMapShellTab() {
        let folder = mapShellDefault
        openTerminalTab(cwd: folder)
        showMapShell(folder: folder)
    }

    /// Ensure `cwd` has at least one shell terminal, opening one if the panel is
    /// empty. Called by the panel whenever it becomes visible for a folder: the
    /// panel is shown globally but terminals are per-folder, so a relaunch (shown
    /// persisted true) or a switch to another folder would otherwise land on an
    /// empty "No terminal" panel (juancode).
    func ensureTerminal(cwd: String) {
        guard terminalPanel(cwd).isEmpty else { return }
        openTerminalTab(cwd: cwd, focus: false)
    }

    /// The terminal panel model for `cwd` (empty if none opened yet).
    func terminalPanel(_ cwd: String) -> TerminalPanelModel { terminalPanels[cwd] ?? .init() }

    /// The live shell pty backing `pane`, if still alive.
    func shellPty(_ pane: TerminalPaneID) -> EphemeralPty? { shellPtys[pane] }

    /// Open a new shell terminal tab in `cwd`. Spawns the user's `$SHELL` (default
    /// zsh, `-i`) in that folder via the ephemeral-pty service and makes it active.
    func openTerminalTab(cwd: String, focus: Bool = true) {
        var panel = terminalPanel(cwd)
        let pane = panel.addTab()
        if spawnShell(for: pane, cwd: cwd) {
            if focus { requestShellFocus() }
            terminalPanels[cwd] = panel
        }
    }

    /// Split the active tab in `cwd` into two side-by-side panes, spawning a shell
    /// for the new pane. No-op if there's no active tab or it's already split.
    func splitActiveTerminal(cwd: String) {
        var panel = terminalPanel(cwd)
        guard let pane = panel.splitActiveTab() else { return }
        if spawnShell(for: pane, cwd: cwd) {
            shellFocusPending = true // the new pane's, so no token: that is the first pane's
            terminalPanels[cwd] = panel
        }
    }

    /// Close a tab in `cwd`, killing its pane ptys.
    func closeTerminalTab(cwd: String, tab: UUID) {
        var panel = terminalPanel(cwd)
        let orphaned = panel.closeTab(tab)
        if !panel.isEmpty { requestShellFocus() }
        terminalPanels[cwd] = panel
        for pane in orphaned { killShell(pane) }
    }

    /// Make `tab` the active terminal in `cwd`.
    func selectTerminalTab(cwd: String, tab: UUID) {
        requestShellFocus()
        var panel = terminalPanel(cwd)
        panel.selectTab(tab)
        terminalPanels[cwd] = panel
    }

    /// Play on a project header: run its command in the main checkout. The tab opens
    /// in the panel you are looking at when the selected session is in this project
    /// (so the output is on screen), else in the panel of one of its sessions,
    /// which gets selected. On Agents at work it is the open session's panel when that session
    /// is in this project, else the project's own.
    func runProject(_ project: String) {
        if showingAgentMap {
            guard let template = runCommands(forProject: project).main else { return }
            let open = mapPanelSessionId.flatMap { storedSession($0) }
            let host = open.flatMap { repoRoot(forSession: $0) == project ? $0.cwd : nil } ?? project
            startRun(template, project: project, checkout: project, host: host)
            return
        }
        let selected = sessions.first { $0.id == selection }
        let host: String
        if let selected, repoRoot(forSession: selected) == project {
            host = selected.cwd
        } else if let member = sessions.first(where: { repoRoot(forSession: $0) == project }) {
            selection = member.id
            host = member.cwd
        } else {
            host = project
        }
        guard let template = runCommands(forProject: project).main else { return }
        startRun(template, project: project, checkout: project, host: host)
    }

    /// Play on a session row: run its command (see `runCommand(forSession:)`) in
    /// that session's checkout, selecting the session so its panel is on screen.
    func runInSession(_ meta: SessionMeta) {
        guard let template = runCommand(forSession: meta) else { return }
        if showingAgentMap { openOnAgentMap(meta.id) } else { selection = meta.id }
        startRun(template, project: repoRoot(forSession: meta), checkout: meta.cwd, host: meta.cwd)
    }

    /// Open a "Run" tab in `host`'s terminal panel, start a shell in `checkout`, and
    /// type `template`, expanded, into it. Typed rather than passed as argv so it
    /// runs in the same interactive shell a terminal would give (rc functions,
    /// aliases) and Ctrl-C leaves a prompt to rerun from. The pty buffers input
    /// until the shell reads it.
    private func startRun(_ template: String, project: String, checkout: String, host: String) {
        Task {
            await tiltRuntime.refresh()
            let others = tiltRuntime.inProject(project).filter {
                $0.checkout != TiltRuntime.canonical(checkout)
            }
            if !others.isEmpty {
                let alert = NSAlert()
                alert.messageText = "Tilt is running in another checkout"
                alert.informativeText = "Running in \(others.map(\.name).joined(separator: ", ")). Starting here may stop or replace that stack."
                alert.addButton(withTitle: "Run Here")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            launchRun(template, project: project, checkout: checkout, host: host)
        }
    }

    private func launchRun(_ template: String, project: String, checkout: String, host: String) {
        let branch = folderGitState(checkout)?.branch ?? RunCommand.currentBranch(at: checkout)
        let line = RunCommand.expand(template, .init(worktree: checkout, branch: branch, project: project))
        var panel = terminalPanel(host)
        let pane = panel.addTab(title: "Run")
        guard spawnShell(for: pane, cwd: checkout) else { return }
        terminalPanels[host] = panel
        shellPtys[pane]?.write(line + "\n")
        if showingAgentMap { showMapShell(folder: host) }
        else if !bottomTerminalShown { toggleBottomTerminal() } else { requestShellFocus() }
    }

    /// Spawn a shell pty for `pane` in `cwd`; returns false (and notes nothing) if
    /// the spawn fails so the caller can skip persisting the pane.
    private func spawnShell(for pane: TerminalPaneID, cwd: String) -> Bool {
        do {
            shellPtys[pane] = try core.openTerminalPty(cwd: cwd, cols: 80, rows: 24)
            return true
        } catch {
            // A core without the `terminal` capability throws here, and a panel that
            // just never appears would read as a bug in the panel.
            errorMessage = "Couldn't open a terminal: \(error.localizedDescription)"
            return false
        }
    }

    private func killShell(_ pane: TerminalPaneID) {
        shellPtys.removeValue(forKey: pane)?.kill()
    }

    /// Add an inline comment to a session's staging area. `quote` is the annotated
    /// diff line(s) captured from the rendered diff (with +/- markers) so the review
    /// composer can quote exactly what was highlighted (juancode-ck4).
    func addComment(_ id: String, file: String, side: CommentSide, line: Int, endLine: Int,
                    body: String, quote: String? = nil) {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var c = DiffComment(
            id: UUID().uuidString, sessionId: id, file: file, side: side,
            line: min(line, endLine), endLine: max(line, endLine),
            body: trimmed, createdAt: Int(Date().timeIntervalSince1970 * 1000), quote: quote)
        // Comments staged on a commit diff point at that commit (juancode-5u2), so
        // the review composer can label them and the panel can scope rendering.
        if case let .commit(sha, subject) = changesSource(id) {
            c.commitSha = sha
            c.commitSubject = subject
        }
        commentsBySession[id, default: []].append(c)
    }

    /// Remove a staged inline comment.
    func deleteComment(_ id: String, commentId: String) {
        commentsBySession[id]?.removeAll { $0.id == commentId }
    }

    /// Discard the whole review basket for a session without sending (juancode-ck4).
    func discardComments(_ id: String) {
        commentsBySession[id] = []
    }

    /// A session's archived (already-sent) comment batches (juancode-qce.3).
    func archivedComments(_ id: String) -> [DiffComment] { archivedCommentsBySession[id] ?? [] }

    /// Re-stage a session's archived comments so a sent review can be pulled back and
    /// edited/resent — the "not silently vanishing" retrieval path.
    func restoreArchivedComments(_ id: String) {
        let archived = archivedCommentsBySession[id] ?? []
        guard !archived.isEmpty else { return }
        commentsBySession[id, default: []].append(contentsOf: archived)
        archivedCommentsBySession[id] = []
    }

    /// Submit the batched review (juancode-ck4, reworked for juancode-qce.3): compose
    /// the staged line annotations into one deterministic feedback prompt (file:line +
    /// quoted hunk + comment) and deliver it through the per-session MESSAGE QUEUE —
    /// NOT a direct pty paste. The queue flushes on the next idle edge (kicked here in
    /// case the session is already idle), so review feedback never interrupts the agent
    /// mid-turn. The sent batch is archived (retrievable), the basket cleared, the
    /// change badge cleared, and focus returned to the terminal so you watch the agent
    /// respond. No-op without a live session.
    ///
    /// Every one of those happens only AFTER the core has confirmed the
    /// queue write, and none of them if it refuses or if nothing answers (juancode-rzl7):
    /// a cleared basket and archived comments over a review the agent never received is
    /// the worst outcome this surface has, because the work looks filed. On a failure
    /// the note says what the core said and the comments are exactly where they were.
    func submitReview(_ id: String) {
        guard let session = liveSession(id) else {
            gitNoteBySession[id] = GitNote(ok: false, text: "Session isn't live — can't send review.")
            return
        }
        if let reason = unavailable(.queue) {
            gitNoteBySession[id] = GitNote(ok: false, text: reason)
            return
        }
        let staged = comments(id)
        let prompt = composeReviewFeedback(staged)
        guard !prompt.isEmpty else { return }
        Task {
            do {
                _ = try await core.queueMessageConfirmed(id, text: prompt)
            } catch {
                gitNoteBySession[id] = GitNote(
                    ok: false,
                    text: "Review not sent: \(error.localizedDescription). Your comments are still staged.")
                return
            }
            session.kickQueue()
            // Archive instead of dropping, so a sent review stays retrievable.
            if !staged.isEmpty { archivedCommentsBySession[id, default: []].append(contentsOf: staged) }
            // By id, not by clearing the basket: the confirmation is a round trip, and a
            // comment staged while it was in flight was never in this batch.
            let sent = Set(staged.map(\.id))
            commentsBySession[id]?.removeAll { sent.contains($0.id) }
            markChangesViewed(id)
            focusTerminal()
        }
    }

    /// Turn one AI review finding into a staged inline comment and drop it from the
    /// overlay (juancode-qce.3) — the "accept" half of the per-finding treatment.
    func acceptFinding(_ id: String, _ finding: ReviewFinding) {
        let line = finding.line ?? 1
        let body: String
        if finding.title.isEmpty { body = finding.note }
        else if finding.note.isEmpty { body = finding.title }
        else { body = "\(finding.title)\n\(finding.note)" }
        addComment(id, file: finding.file, side: finding.side, line: line, endLine: line, body: body)
        dismissFinding(id, finding)
    }

    /// Drop one AI review finding from the overlay without acting on it — "dismiss".
    func dismissFinding(_ id: String, _ finding: ReviewFinding) {
        guard var r = reviewBySession[id] else { return }
        r.findings.removeAll { $0 == finding }
        reviewBySession[id] = r
    }

    /// Accept every finding on `file` as comments (the selected-file batch key).
    func acceptFindings(_ id: String, file: String) {
        for f in (reviewBySession[id]?.findings ?? []).filter({ $0.file == file }) {
            acceptFinding(id, f)
        }
    }

    /// Dismiss every finding on `file` (the selected-file batch key).
    func dismissFindings(_ id: String, file: String) {
        guard var r = reviewBySession[id] else { return }
        r.findings.removeAll { $0.file == file }
        reviewBySession[id] = r
    }

    /// Whether `file` currently has any AI review findings — gates the finding keys.
    func hasFindings(_ id: String, file: String) -> Bool {
        (reviewBySession[id]?.findings ?? []).contains { $0.file == file }
    }

    /// Discard the uncommitted changes to one file (juancode-qce.3) — destructive, so
    /// the UI gates it behind an explicit confirm. Runs the scoped `git checkout` off
    /// the main actor and refreshes the diff.
    func revertFile(_ id: String, path: String) async {
        guard let cwd = gitCwd(of: id) else { return }
        do {
            let r = try await core.revert(sessionId: id, cwd: cwd, path: path, hunkIndex: nil)
            gitNoteBySession[id] = GitNote(ok: true, text: "Reverted \(r.path)")
            loadChanges(id)
        } catch {
            gitNoteBySession[id] = GitNote(ok: false, text: gitErrorText(error))
        }
    }

    /// Discard one hunk of a file's uncommitted change (juancode-qce.3) — destructive,
    /// confirm-gated. Reverse-applies exactly that hunk off the main actor.
    func revertHunk(_ id: String, path: String, hunkIndex: Int) async {
        guard let cwd = gitCwd(of: id) else { return }
        do {
            let r = try await core.revert(sessionId: id, cwd: cwd, path: path,
                                         hunkIndex: hunkIndex)
            gitNoteBySession[id] = GitNote(ok: true, text: "Reverted a hunk in \(r.path)")
            loadChanges(id)
        } catch {
            gitNoteBySession[id] = GitNote(ok: false, text: gitErrorText(error))
        }
    }

    /// Run an AI review pass over the session's working-tree diff (juancode-7ha).
    ///
    /// The pass belongs to the core now (juancode-52e8.14.6): it reads the tree, builds
    /// the prompt and launches the user's own `claude` with their environment untouched
    /// — the same promise this app made when it ran the pass itself, kept by the
    /// process that outlives the app rather than by the app. What changes here is who
    /// can ask: a review started from the phone lands in the same cached row.
    ///
    /// The staged basket is pushed across first. The core reviews the comments IT
    /// holds, which is the only arrangement in which the phone and the desktop are
    /// steering the same pass; leaving them here would mean a review that silently
    /// ignored what the reviewer had already written down.
    ///
    /// Coalesces concurrent runs. A core with no `github` capability surfaces the
    /// capability's own sentence rather than running nothing and saying nothing.
    func runReview(_ id: String) {
        guard gitCwd(of: id) != nil, !reviewRunning.contains(id) else { return }
        let staged = comments(id)
        reviewRunning.insert(id)
        Task {
            do {
                try await pushStagedComments(id, staged)
                let pass = try await core.review(sessionId: id, refresh: true)
                reviewBySession[id] = pass.map(Self.reviewResult(from:))
            } catch {
                reviewBySession[id] = ReviewResult(
                    status: .error, findings: [], summary: nil,
                    createdAt: Int(Date().timeIntervalSince1970 * 1000),
                    error: error.localizedDescription)
            }
            reviewRunning.remove(id)
        }
    }

    /// Replace the core's staged comments with this session's basket.
    ///
    /// Replace rather than merge: the basket here is the one the reviewer is looking
    /// at, and a merge would re-add comments they had already unstaged.
    private func pushStagedComments(_ id: String, _ staged: [DiffComment]) async throws {
        try await core.removeDiffComments(sessionId: id, commentId: nil)
        for c in staged {
            try await core.addDiffComment(
                sessionId: id, file: c.file, side: c.side.rawValue, line: c.line,
                endLine: c.endLine, body: c.body, quote: c.quote,
                commitSha: c.commitSha, commitSubject: c.commitSubject)
        }
    }

    /// One review pass off the wire, in the shape the diff overlay already renders.
    ///
    /// A mapping rather than a shared type because the two are owned by different
    /// sides: `ReviewResult` is what this app's panels are written against, and
    /// `ReviewPass` is what the core serves to every client including the phone.
    private static func reviewResult(from pass: ReviewPass) -> ReviewResult {
        let status: ReviewResult.Status
        switch pass.status {
        case .ok: status = .ok
        case .empty: status = .empty
        case .error: status = .error
        }
        return ReviewResult(
            status: status,
            findings: pass.findings.map { f in
                ReviewFinding(
                    file: f.file,
                    side: f.side == "old" ? .old : .new,
                    line: f.line,
                    severity: ReviewSeverity(rawValue: f.severity.rawValue) ?? .info,
                    title: f.title, note: f.note)
            },
            summary: pass.summary,
            createdAt: pass.createdAt,
            error: pass.error)
    }

    /// Stage everything and commit, off the main actor. Refreshes the diff + git
    /// state and surfaces a status note on success/failure. Mirrors the web commit
    /// mutation in GitActions.
    func commit(_ id: String, message: String) async {
        guard let cwd = gitCwd(of: id) else { return }
        let msg = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !msg.isEmpty else { return }
        do {
            let r = try await core.commitAll(sessionId: id, cwd: cwd, message: msg)
            gitNoteBySession[id] = GitNote(ok: true, text: "Committed \(r.sha) · \(r.subject)")
            loadChanges(id)
        } catch {
            gitNoteBySession[id] = GitNote(ok: false, text: gitErrorText(error))
        }
    }

    /// Push the current branch, off the main actor.
    func push(_ id: String) async {
        guard let cwd = gitCwd(of: id) else { return }
        do {
            let r = try await core.push(sessionId: id, cwd: cwd)
            gitNoteBySession[id] = GitNote(ok: true, text: "Pushed \(r.branch).")
            loadChanges(id)
        } catch {
            gitNoteBySession[id] = GitNote(ok: false, text: gitErrorText(error))
        }
    }

    /// Open a PR for the session's branch (pushes first via gh), off the main actor.
    /// Returns the result for the UI to show the URL, or nil on failure (note set).
    func createPullRequest(_ id: String, title: String, body: String, draft: Bool) async -> PrCreateResult? {
        guard let cwd = gitCwd(of: id) else { return nil }
        guard let reads = core.github else {
            gitNoteBySession[id] = GitNote(ok: false, text: core.unavailableReason(.github)
                                           ?? "This core cannot open pull requests.")
            return nil
        }
        do {
            let r = try await reads.createPr(cwd: cwd, title: title, body: body, draft: draft)
            gitNoteBySession[id] = GitNote(
                ok: true, text: r.created ? "Pull request created." : "A PR already exists for this branch.")
            loadChanges(id)
            if let cwd = liveSession(id)?.meta.cwd ?? core.session(id)?.cwd { loadPrs(cwd) }
            return r
        } catch {
            gitNoteBySession[id] = GitNote(ok: false, text: gitErrorText(error))
            return nil
        }
    }

    /// Draft a commit message with Claude for the session's current diff, off the
    /// main actor. Returns the message, or nil on failure (note set).
    func generateCommitMessage(_ id: String) async -> String? {
        guard let cwd = gitCwd(of: id) else { return nil }
        do {
            // Drafted from the diff the CORE reads, not the one this panel happens to
            // be holding: a message written against a snapshot taken a minute ago
            // describes changes that may no longer be there.
            return try await core.draftCommitMessage(sessionId: id, cwd: cwd)
        } catch {
            gitNoteBySession[id] = GitNote(ok: false, text: gitErrorText(error))
            return nil
        }
    }

    /// First useful line of any git/gh/commit error, for a clean status note.
    private func gitErrorText(_ error: Error) -> String {
        if let e = error as? GitHubError { return e.message }
        if let e = error as? ChangesError { return e.reason }
        return String(describing: error)
    }

    // MARK: - Auth & MCP status (provider + MCP server health) — juancode-daw

    /// Per-provider auth + MCP-server health, loaded in-process via `getAllStatus`
    /// (which shells into the real `claude`/`codex` CLIs). The native analogue of
    /// the web `useQuery(["status"])`. `nil` until first loaded.
    var providerStatus: [ProviderStatus]?
    /// True while a status check is in flight (the CLIs health-check every server,
    /// so this can take a few seconds). Backs the panel's "checking…" affordance.
    var statusLoading = false

    /// Load (or refresh) provider + MCP status off the main actor. Coalesces
    /// concurrent calls. Mirrors `loadPrs`/`loadBeads`. `getAllStatus` never
    /// throws — unavailable providers come back with `available: false`.
    func loadStatus() {
        guard !statusLoading else { return }
        statusLoading = true
        Task {
            let result = await Task.detached(priority: .utility) { await getAllStatus() }.value
            providerStatus = result
            statusLoading = false
        }
    }

    // MARK: - Shared attention inbox (juancode-01n)

    private(set) var attentionItems: [AttentionItem]?
    /// Kept across a temporary disconnect; authoritative snapshots replace it on reconnect.
    private(set) var savedResults: [AttentionItem] = [] {
        didSet {
            savedResultSessionIds = Set(savedResults.map(\.sessionId))
            unreadResultSessionIds = Set(savedResults.lazy.filter(\.isUnreadResult).map(\.sessionId))
            refreshResultSessions()
        }
    }
    private(set) var savedResultSessionIds: Set<String> = []
    private(set) var unreadResultSessionIds: Set<String> = []
    var unreadResults: [AttentionItem] { savedResults.filter(\.isUnreadResult) }
    var unreadResultCount: Int { unreadResults.count }
    func result(id: String) -> AttentionItem? { savedResults.first { $0.id == id } }
    /// Rendering a saved result never restores a daemon row. Only an explicit open can.
    /// Stored, refreshed only when `sessions` or `savedResults` change: views and
    /// `isOracleSession` read it per body, and rebuilding it per read froze the main
    /// thread with thousands of sessions.
    private(set) var resultSessions: [SessionMeta] = []
    /// `resultSessions` by id, for per-row lookups (Agents at work icons) without a scan.
    private(set) var resultSessionsById: [String: SessionMeta] = [:]
    /// Ids in `resultSessions` rooted in Oracle's control dir, for an O(1) `isOracleSession`.
    private(set) var oracleSessionIds: Set<String> = []
    /// The non-Oracle project folders among `sessions`, for project pickers.
    private(set) var sessionProjects: [String] = []
    private func refreshResultSessions() {
        resultSessions = computeResultSessions()
        resultSessionsById = Dictionary(resultSessions.map { ($0.id, $0) }) { a, _ in a }
        let control = OraclePaths.controlDir
        let oracle = Set(resultSessions.lazy.filter { MapProjects.isControlPath($0.cwd, controlDir: control) }.map(\.id))
        if oracle != oracleSessionIds { oracleSessionIds = oracle }
        let projects = Set(sessions.lazy.filter { !MapProjects.isControlPath($0.cwd, controlDir: control) }.map(\.cwd)).sorted()
        if projects != sessionProjects { sessionProjects = projects }
    }
    private func computeResultSessions() -> [SessionMeta] {
        guard !savedResults.isEmpty else { return sessions }
        let snapshots = savedResults.compactMap { item -> SessionMeta? in
            guard var meta = item.result?.session else { return nil }
            // A retained snapshot is output, even when captured before its PTY closed.
            meta.status = .exited
            meta.archived = false
            return meta
        }
        let unreadIds = unreadResultSessionIds
        return dedupedSessionIds(sessions + snapshots, id: \.id).map { meta in
            guard meta.archived, unreadIds.contains(meta.id) else { return meta }
            var visible = meta
            visible.archived = false
            return visible
        }
    }
    var savedOutputId: String?
    var savedOutput: AttentionItem? { savedOutputId.flatMap { result(id: $0) } }
    func openSavedOutput(id: String) {
        guard result(id: id) != nil else { return }
        savedOutputId = id
    }
    func closeSavedOutput() {
        savedOutputId = nil
        focusTerminal()
    }
    /// Closed result rows must never take the resume/activation path.
    @discardableResult func openClosedResult(sessionId: String) -> Bool {
        guard !isLive(sessionId),
              sessions.first(where: { $0.id == sessionId })?.status != .running,
              let item = savedResults.first(where: { $0.sessionId == sessionId }) else { return false }
        openSavedOutput(id: item.id)
        return true
    }
    func markResultRead(id: String) async throws { try await core.acknowledgeAttention(id) }
    @ObservationIgnored private weak var outputFocusWindow: NSWindow?
    @ObservationIgnored private var outputFocusObserver: NSKeyValueObservation?
    @ObservationIgnored private var readingOutputs: Set<String> = []

    private func observeOutputFocus(in window: NSWindow) {
        outputFocusWindow = window
        outputFocusObserver = window.observe(\.firstResponder, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in self?.readFocusedOutputs() }
        }
    }

    // Selection can be covered by the map or a tool. Only live agent hosts carry an ID.
    private func readFocusedOutputs() {
        guard let window = outputFocusWindow, window.isKeyWindow, let responder = window.firstResponder as? NSView,
              !responder.isHiddenOrHasHiddenAncestor else { return }
        let host = responder.superview
        guard let id = (host as? GhosttyHostView)?.agentSessionID ?? (host as? TerminalHostView)?.agentSessionID,
              window === hostWindow || sessionPopOuts.poppedOut.contains(id) else { return }
        if window === hostWindow {
            guard savedOutputId == nil, workspaceEntry.surface == nil else { return }
            if showingAgentMap {
                guard agentMapTerminalHost == id, agentMapActivePanel == nil || agentMapActivePanel == .prs else { return }
            } else if selection != id { return }
        }
        markResultsRead(sessionIds: [id])
    }

    private func markResultsRead(sessionIds: Set<String>) {
        let ids = unreadResults.filter {
            sessionIds.contains($0.sessionId) && !readingOutputs.contains($0.id)
                && OutputInboxStore.shared.transaction?.contains($0) != true
        }.map(\.id)
        guard !ids.isEmpty else { return }
        readingOutputs.formUnion(ids)
        Task { @MainActor in
            defer { readingOutputs.subtract(ids) }
            do { for id in ids { try await markResultRead(id: id) } }
            catch { errorMessage = error.localizedDescription }
        }
    }
    @ObservationIgnored private var attentionCancel: (@Sendable () -> Void)?
    var showingAttention = false { didSet { if showingAttention, !oldValue { LocalAnalytics.track("sheet.attention") } } }
    var supportsAttention: Bool { core.supports(.attention) }
    var activeAttention: [AttentionItem] { AttentionItem.actionable(attentionItems ?? []) }
    func acknowledgeAttention(_ id: String) async throws { try await core.acknowledgeAttention(id) }

    // MARK: - Chains (juancode-dbo.1)

    /// The daemon's chains, mirrored from the `chains` frames. Read-only here: every
    /// change goes to the core and comes back through this mirror, so two surfaces
    /// tagging at once cannot leave this window disagreeing with the daemon. Empty on
    /// a core with no `chains` capability.
    private(set) var chains = ChainBook()
    @ObservationIgnored private var chainsCancel: (@Sendable () -> Void)?

    var supportsChains: Bool { core.supports(.chains) }

    /// The chain a session (agent or Oracle) is in, if any. Membership is read off the
    /// book rather than off `SessionMeta`, which does not carry it.
    func chain(forSession sessionId: String) -> Chain? {
        chains.chain(forSession: sessionId)
    }

    /// The chain any item is in, if any.
    func chain(of kind: ChainMemberKind, ref: String) -> Chain? {
        chains.chain(of: kind, ref: ref)
    }

    private func subscribeChainsMirror() {
        guard chainsCancel == nil else { return }
        chainsCancel = core.subscribeChains { [weak self] book in
            Task { @MainActor in self?.applyChains(book) }
        }
    }

    /// The daemon's chain handoff history, mirrored read-only from the `handoffs` frames
    /// (capability `chainHandoffs`, juancode-043.1). Empty on an older core; read
    /// `supportsChainHandoffs` to tell "no handoffs" from "this core cannot say".
    private(set) var chainHandoffs = ChainHandoffBook() { didSet { notifyNeedsYouAsks() } }
    @ObservationIgnored private var handoffsCancel: (@Sendable () -> Void)?
    /// Sessions the daemon flags stuck, for the map's Stalled state (juancode-sb15).
    var stuckSessions: Set<String> = []
    @ObservationIgnored private var stuckCancel: (@Sendable () -> Void)?

    var supportsChainHandoffs: Bool { core.supports(.chainHandoffs) }

    @ObservationIgnored private let needsYouDismissalsDefaults: UserDefaults

    /// Client-side Skip / Ignore dismissals for Needs you items (handoff ids + prose
    /// signatures persisted via `UserDefaults`; waiting_input episodes cleared once the
    /// session leaves `.waitingInput`).
    var needsYouDismissals: NeedsYouDismissals {
        didSet {
            if needsYouDismissals.handoffIds != oldValue.handoffIds
                || needsYouDismissals.prose != oldValue.prose {
                needsYouDismissals.save(to: needsYouDismissalsDefaults)
            }
        }
    }

    var activeOpenQuestions: [ChainHandoff] {
        chainHandoffs.openQuestions.filter { !needsYouDismissals.isHandoffIgnored($0.id) }
    }

    /// `slug`'s unanswered chain_ask questions, oldest first (juancode-8oa5.2).
    func openQuestions(in slug: String) -> [ChainHandoff] {
        activeOpenQuestions.filter { $0.chainSlug == slug }
    }

    @ObservationIgnored let questionsWindow = ChainQuestionsWindow()
    /// Sessions popped out of the map panel into their own windows (juancode-l4im.25).
    @ObservationIgnored let sessionPopOuts = SessionPopOuts()

    /// Start the toolbar count fresh once, keeping earlier questions in their chains.
    private let questionBadgeStart: Int = {
        let key = "chainQuestions.toolbarStart"
        let defaults = UserDefaults.standard
        if let start = defaults.object(forKey: key) as? Int { return start }
        let start = nowMs()
        defaults.set(start, forKey: key)
        return start
    }()

    var toolbarQuestions: [ChainHandoff] {
        assistantQuestions.filter { $0.createdAt >= questionBadgeStart }
    }

    var assistantQuestions: [ChainHandoff] {
        let candidates = activeOpenQuestions
        guard !candidates.isEmpty else { return [] }
        let sessionIds = Set(sessions.map(\.id))
        return candidates.filter { question in
            guard let asker = question.source.sessionId else { return false }
            return sessionIds.contains(asker) && chains[question.chainSlug]?.isActive == true
        }
    }

    /// Questions a finished turn asked in prose rather than through chain_ask
    /// (juancode-245v), by session; held until that session starts its next turn.
    /// Rebuilt on relaunch from each idle session's last reply (see `watch`), so nothing is stored.
    var detectedProseQuestions: [String: ProseQuestion] = [:] { didSet { notifyNeedsYouAsks() } }
    @ObservationIgnored private var proseTurnStarts: [String: Int] = [:]

    /// Every map, rail and Needs-you surface reads this same ownership projection.
    var proseQuestions: [String: ProseQuestion] {
        detectedProseQuestions.filter { id, q in
            !needsYouDismissals.isProseIgnored(sessionId: id, questions: q.questions, reply: q.reply) &&
            !ProseQuestionRouting.requiresOrchestrator(id, chains: chains, sessions: sessions) &&
            !ProseQuestionRouting.covered(id, questions: q.questions, since: proseTurnStarts[id],
                                          handoffs: chainHandoffs.handoffs)
        }
    }

    struct ProseQuestion: Equatable {
        var questions: [String]
        var reply: String
        var at: Int
        /// Re-read from an idle session at launch, not newly asked: never announced.
        var restored = false
    }

    /// Owner looking at `id` now: its pane, or its map panel while the map is up.
    func isWatchingSession(_ id: String) -> Bool {
        JuancodeCore.isWatchingSession(id, appActive: NSApp?.isActive ?? false, showingAgentMap: showingAgentMap,
                                       selection: selection, mapPanelSession: currentSessionId)
    }

    @ObservationIgnored private var needsYouNotices = NeedsYouNotices()
    @ObservationIgnored private let launchedAtMs = nowMs()

    /// A banner for each new chain_ask or prose question; cleared once answered
    /// (juancode-needs-you-notify). A waiting_input prompt banners from its activity edge.
    private func notifyNeedsYouAsks() {
        let asks = assistantQuestions.map {
            NeedsYouAsk(sessionId: $0.source.sessionId ?? "", key: $0.id, text: $0.questionText,
                        preexisting: $0.createdAt < launchedAtMs)
        } + sessionProseQuestions.map {
            NeedsYouAsk(sessionId: $0.session.id, key: "prose:\($0.session.id):\($0.question.at)",
                        text: $0.question.questions.first ?? "", preexisting: $0.question.restored)
        }
        let (post, clear) = needsYouNotices.reconcile(asks, isWatched: isWatchingSession)
        for id in clear { agentNotifier.clear(sessionId: id) }
        for ask in post {
            postAgentNotification(sessionId: ask.sessionId, kind: .waitingForInput,
                                  body: ask.text.isEmpty ? nil : String(ask.text.prefix(240)))
        }
    }

    func trackProseQuestion(_ id: String, prev: SessionActivity?, next: SessionActivity) {
        if next == .busy {
            if prev != .busy {
                proseTurnStarts[id] = nowMs()
                if needsYouDismissals.prose[id] != nil {
                    needsYouDismissals.clearProse(sessionId: id)
                }
            }
            if detectedProseQuestions[id] != nil { detectedProseQuestions[id] = nil }
            return
        }
        guard prev == .busy, next == .idle else { return }
        readProseQuestion(id)
    }

    /// Lists `id`'s last reply if it asks something and the session is still idle on it.
    private func readProseQuestion(_ id: String, restored: Bool = false) {
        let since = proseTurnStarts[id]
        Task { @MainActor in
            guard let reply = try? await core.lastReply(sessionId: id),
                  let questions = ProseQuestions.extract(reply),
                  activities[id] == .idle, proseTurnStarts[id] == since else { return }
            guard !ProseQuestionRouting.covered(id, questions: questions, since: since,
                                                handoffs: chainHandoffs.handoffs) else { return }
            if ProseQuestionRouting.requiresOrchestrator(id, chains: chains, sessions: sessions) {
                // The orchestrator's business, not the owner's: retry quietly, never a modal
                // (juancode-jx9m.4). Retries are idempotent receipts on the sidecar.
                for delay in [0, 2_000, 10_000, 30_000] {
                    await Nap.ms(delay)
                    guard activities[id] == .idle, proseTurnStarts[id] == since else { return }
                    do {
                        try await WorkspaceDecisionClient().routeProse(
                            sessionId: id,
                            text: "❓ " + questions.joined(separator: "\n") + "\n\nWorker reply:\n" + reply,
                            since: since ?? 0, restored: restored)
                        return
                    } catch {
                        proseRoutingLog.error("routing \(id, privacy: .public) to its orchestrator failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
                return
            }
            detectedProseQuestions[id] = ProseQuestion(questions: questions, reply: reply, at: nowMs(), restored: restored)
        }
    }

    /// Prose questions from live sessions that have not also asked through chain_ask.
    var sessionProseQuestions: [(session: SessionMeta, question: ProseQuestion)] {
        let askers = Set(assistantQuestions.compactMap { $0.source.sessionId })
        return sessions.compactMap { meta in
            guard !askers.contains(meta.id), let q = proseQuestions[meta.id] else { return nil }
            return (meta, q)
        }.sorted { $0.question.at < $1.question.at }
    }

    /// Answer a prose question by sending the reply into the asking session. Throws, with
    /// the question left open, when the reply could not reach the session now.
    func answerProseQuestion(_ sessionId: String, _ answer: String) async throws {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let reason = await replyBlocker(sessionId) { throw ReplyBlocked(message: reason) }
        _ = try await core.queueMessageConfirmed(sessionId, text: text)
        liveSession(sessionId)?.kickQueue()
        detectedProseQuestions[sessionId] = nil
    }

    struct ReplyBlocked: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Why a typed reply to `id` would not reach it now, or nil once it can: a dormant or
    /// exited session is resumed first, since the daemon only delivers into a running one.
    /// A session at a picker or approval prompt is refused rather than queued: the daemon
    /// holds text there (it would land in the prompt), so the reply would sit unseen.
    func replyBlocker(_ id: String) async -> String? {
        let name = core.session(id)?.title ?? "This session"
        if isLive(id) {
            guard activity(id) == .waitingInput else { return nil }
            return "\(name) is at a terminal prompt that takes keys, not text. Answer it in its terminal, then send again."
        }
        if await reactivate(id, quiet: true) { return nil }
        return "\(name) could not be resumed, so it would never receive this. Open it to start it again."
    }

    var unreadSessionUpdates: [ChainHandoff] {
        chainHandoffs.handoffs.filter { $0.state == .pending && $0.sessionUpdate != nil }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// Whether `id` is currently waiting for terminal input and has not been ignored.
    func isWaitingForNeedsYou(_ id: String) -> Bool {
        activity(id) == .waitingInput && !needsYouDismissals.isWaitingIgnored(id)
    }

    /// Activity map with ignored `.waitingInput` episodes demoted to `.idle` for Needs you surfaces.
    var needsYouActivities: [String: SessionActivity] {
        let ignored = needsYouDismissals.waitingSessions
        guard !ignored.isEmpty else { return activities }
        var filtered = activities
        for id in ignored where filtered[id] == .waitingInput {
            filtered[id] = .idle
        }
        return filtered
    }

    var assistantWaitingSessions: [SessionMeta] {
        let askers = Set(assistantQuestions.compactMap { $0.source.sessionId })
        return sessions.filter {
            $0.status == .running && !$0.dormant && isWaitingForNeedsYou($0.id)
                && !askers.contains($0.id)
        }
    }

    /// Ignore a `chain_ask` handoff question client-side without replying or touching the daemon/PTY.
    func ignoreQuestion(_ handoff: ChainHandoff) {
        ignoreQuestion(id: handoff.id)
    }

    func ignoreQuestion(id: String) {
        guard needsYouDismissals.ignoreHandoff(id, nowMs: nowMs()) else { return }
        notifyNeedsYouAsks()
        mapStore.rebuild()
    }

    /// Ignore a detected prose question client-side without writing to the PTY.
    func ignoreProseQuestion(sessionId: String, questions: [String]? = nil, reply: String? = nil) {
        let current = detectedProseQuestions[sessionId]
        let qs = questions ?? current?.questions ?? []
        let r = reply ?? current?.reply ?? ""
        guard needsYouDismissals.ignoreProse(sessionId: sessionId, questions: qs, reply: r, nowMs: nowMs()) else { return }
        notifyNeedsYouAsks()
        mapStore.rebuild()
    }

    func ignoreQuestion(_ item: QuestionItem) {
        switch item.source {
        case let .handoff(handoff):
            ignoreQuestion(handoff)
        case .prose:
            if let id = item.sessionId {
                ignoreProseQuestion(sessionId: id, questions: item.asks, reply: item.context)
            }
        }
    }

    func ignoreQuestion(_ question: AgentMapQuestion) {
        switch question.kind {
        case let .handoff(handoff):
            ignoreQuestion(handoff)
        case let .prose(sessionId, pq):
            ignoreProseQuestion(sessionId: sessionId, questions: pq.questions, reply: pq.reply)
        }
    }

    /// Ignore the current `.waitingInput` episode for `sessionId` without sending input to the PTY.
    /// Automatically clears once the session leaves `.waitingInput`.
    func ignoreWaitingSession(_ sessionId: String) {
        guard needsYouDismissals.ignoreWaiting(sessionId: sessionId) else { return }
        if !openQuestionAskers.contains(sessionId) {
            agentNotifier.clear(sessionId: sessionId)
        }
        if unreadSessions.remove(sessionId) != nil {
            updateDockBadge()
        }
        syncSidebarOrder()
        mapStore.rebuild()
    }

    /// Answer a question: the daemon closes it and queues the answer to the asker, once,
    /// however many surfaces (this inbox, a Telegram reply) answer it. Throws the core's
    /// refusal so the card can show it; the question stays open until the core confirms.
    func answerQuestion(_ question: ChainHandoff, _ answer: String) async throws {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard question.isQuestion, !text.isEmpty else { return }
        // The daemon queues the answer only to a running asker, so wake it before closing.
        if let asker = question.source.sessionId, let reason = await replyBlocker(asker) {
            throw ReplyBlocked(message: reason)
        }
        try await core.closeHandoff(question.id, reason: text)
    }

    private func subscribeHandoffsMirror() {
        if stuckCancel == nil {
            stuckCancel = core.subscribeStuck { [weak self] set in
                Task { @MainActor in self?.stuckSessions = set }
            }
        }
        guard handoffsCancel == nil else { return }
        handoffsCancel = core.subscribeHandoffs { [weak self] book in
            Task { @MainActor in
                guard let self else { return }
                if self.chainHandoffs != book { self.chainHandoffs = book }
                self.handoffFollow.observe(book.handoffs)
                self.followHandoff()
            }
        }
    }

    /// The explicit non-handoff links between `chain`'s members, read off this app's
    /// own records: a tracked PR's watching session and a tracked Linear ticket's
    /// session. Nothing is inferred from titles or branches.
    /// The sidecar's auto-handoff threshold in percent (`GET /api/auto-handoff`); nil when
    /// it is off, or the sidecar is down or too old to say (juancode-hd99.9).
    var autoHandoffPercent: Int?

    func refreshAutoHandoffPercent() async {
        guard let url = URL(string: "\(SessionHandoff.sidecarBase)/api/auto-handoff") else { return }
        var request = SessionHandoff.sidecarRequest(url)
        request.timeoutInterval = 2
        let body = (try? await URLSession.shared.data(for: request))
            .flatMap { try? JSONSerialization.jsonObject(with: $0.0) as? [String: Any] }
        let next = (body?["percent"] as? NSNumber)?.intValue
        if next != autoHandoffPercent { autoHandoffPercent = next }
    }

    /// The Agents at work map's tree (juancode-l4im.3); seats live apart in `mapSeats`, so
    /// activity never moves a pebble. Read off `mapStore`, which rebuilds it once per main-queue
    /// turn after any input changes (juancode-m3mt.19), so a read compares nothing.
    var agentMap: AgentMap { mapStore.map }

    /// The map and its groups, rebuilt from `sessions`, `activities`, `chains`, `chainHandoffs`,
    /// `tracked`, the askers, `stuckSessions`, `acknowledgedFailures` and `mapPinned`.
    @ObservationIgnored lazy var mapStore = MapStore { [weak self] in
        guard let self else { return nil }
        let map = AgentMap.build(sessions: resultSessions, activities: activities, chains: chains,
                                 handoffs: chainHandoffs.handoffs, trackedPrs: Array(tracked.values),
                                 questionAskers: openQuestionAskers, stuck: stuckSessions,
                                 acknowledgedFailures: acknowledgedFailures, pinned: mapPinned.union(unreadResultSessionIds),
                                 results: attentionItems ?? savedResults,
                                 oracleControlDir: OraclePaths.controlDir,
                                 ignoredWaiting: needsYouDismissals.waitingSessions)
        let groups = agentMapProjectGroups(map)
        // Attach/detach can change liveness without changing the stored session rows.
        _ = runningSessionCount
        return (map, groups, liveOpenSessionIds(in: groups))
    }

    /// Live, non-archived, non-external agent session ids present in `groups` — exact membership
    /// of `runningSessionMetas.filter { !$0.archived }` on the map, without per-session activity reads.
    private func liveOpenSessionIds(in groups: [MapProjects.Group]) -> Set<String> {
        let onMap = Set(groups.lazy.flatMap(\.sessions))
        guard !onMap.isEmpty else { return [] }
        let candidates = sessions.compactMap { meta -> GlobalPause.Candidate? in
            guard onMap.contains(meta.id), !meta.archived, !isExternal(meta.id) else { return nil }
            return .init(id: meta.id, isLive: isLive(meta.id), isAgent: !isEditorSession(meta.id))
        }
        return Set(GlobalPause.targets(candidates))
    }

    /// Each map member's seat, kept across relaunches (juancode-l4im.3).
    let mapSeats = MapSeatStore()

    /// The sidebar's project filter on the map (juancode-l4im.27): a repo root, nil for All
    /// projects. Kept across launches; clears a stale persisted Oracle control-dir value.
    var agentMapProject: String? = {
        let stored = UserDefaults.standard.string(forKey: "agentMap.project")
        return stored.flatMap { MapProjects.isControlPath($0, controlDir: OraclePaths.controlDir) ? nil : $0 }
    }() {
        didSet { UserDefaults.standard.set(agentMapProject, forKey: "agentMap.project") }
    }

    private var mapProjectDefault: String? { showingAgentMap ? agentMapProject : nil }

    /// The repo root of the open session, else of the row last clicked in the sidebar
    /// (excluding Assistant chats).
    var agentMapSidebarProject: String? {
        let id = currentSessionId ?? agentMapSidebarSession
        guard let id, let meta = liveSession(id)?.meta ?? core.session(id),
              !MapProjects.isControlPath(meta.cwd, controlDir: OraclePaths.controlDir) else { return nil }
        let root = repoRoot(forSession: meta)
        return MapProjects.isControlPath(root, controlDir: OraclePaths.controlDir) ? nil : root
    }

    /// The map's top-level groups with their repo projects and Assistant origins, excluding the
    /// Oracle control dir so Assistant chats never attribute descendant repo work to "oracle".
    func agentMapProjectGroups(_ map: AgentMap) -> [MapProjects.Group] {
        let controlDir = OraclePaths.controlDir
        var roots: [String: String] = [:]
        var oracleIds: Set<String> = []
        for s in resultSessions {
            if MapProjects.isControlPath(s.cwd, controlDir: controlDir) {
                oracleIds.insert(s.id)
                continue
            }
            let root = repoRoot(forSession: s)
            if MapProjects.isControlPath(root, controlDir: controlDir) {
                oracleIds.insert(s.id)
            } else {
                roots[s.id] = root
            }
        }
        return MapProjects.groups(map, controlDir: controlDir, isOracle: { oracleIds.contains($0) }) { roots[$0] }
    }

    /// The project a filtered-out pebble belongs to, nil when the active filters show it.
    func agentMapHiddenProject(_ sessionId: String) -> String? {
        guard agentMapProject != nil else { return nil }
        let groups = mapStore.groups
        guard MapProjects.hidden(groups, showing: agentMapProject).contains(sessionId) else { return nil }
        return groups.first { $0.sessions.contains(sessionId) }?.project ?? ""
    }

    /// Reveal (juancode-l4im.27): back to All projects, then travel to the hidden pebble.
    func revealOnAgentMap(_ sessionId: String) {
        agentMapProject = nil
        agentMapFocusRequest = sessionId
    }

    /// The one way to show a session on Agents at work (juancode-givn.3): any session id, or a
    /// discovered CLI conversation's. Says why in `errorMessage` when it cannot; never a silent no-op.
    func openOnAgentMap(_ sessionId: String) {
        var id = sessionId
        // An external conversation we already own opens as that row, so it is never started twice.
        let external = externalSessions.first { $0.id == sessionId }
        let cliId = external?.cliSessionId ?? sessionId
        if external != nil || storedSession(id) == nil,
           let owner = sessions.first(where: { $0.cliSessionId == cliId }) {
            id = owner.id
        } else if let external {
            guard !core.usedCliSessionIds().contains(cliId) else {
                errorMessage = "Can't open this conversation: another juancode session already owns it."
                return
            }
            // Only the row: the panel's own open resumes it, through `reactivate`'s single-flight.
            id = insertExternal(external).id
        }
        guard let pebble = panelSession(id) else {
            errorMessage = "Can't open this session: it is no longer in the session store."
            return
        }
        guard isLive(pebble.id) || storedSession(pebble.id)?.kind != .editor else {
            errorMessage = "This is a closed editor tab from an older version, not an agent session, so there is nothing to show."
            return
        }
        followChain(to: pebble.id)
        if showingAgentMap { closeDiffReview() } // else it would cover the session asked for
        workspaceEntry.surface = nil
        savedOutputId = nil
        if !showingAgentMap { openAgentMap() } // a chain member keeps its chain
        if agentMapHiddenProject(pebble.id) != nil {
            revealOnAgentMap(pebble.id)
        } else {
            agentMapFocusRequest = pebble.id
        }
    }

    /// What the session panel draws for `id`: its card, else the stored row's. Nil for an unknown id.
    func panelSession(_ id: String) -> MapSession? {
        sessionOnAgentMap(id) ?? storedSession(id).map { .offMap($0, activity: activities[$0.id]) }
    }

    private func storedSession(_ id: String) -> SessionMeta? {
        sessions.first { $0.id == id } ?? core.session(id) ?? metaCache[id]
            ?? savedResults.first { $0.sessionId == id }?.result?.session
    }

    /// A session the open map should travel to and select (juancode-l4im.6); the map
    /// consumes it. Set by `focusAgentMap`.
    var agentMapFocusRequest: String?

    /// A sidebar click on a chain card or session row the open map should follow
    /// (juancode-l4im.12); the map consumes it through its own selection and camera.
    var agentMapSidebarRequest: AgentMapSidebarPick?
    /// The session row last clicked while the map was open: Return in the sidebar opens it.
    var agentMapSidebarSession: String?

    /// The map's focus lens (juancode-tsoj.5): set by the map and the sidebar alike, so it
    /// survives the session panel opening and closing.
    var agentMapFocusScope: MapFocusScope?
    /// The chains that lens lights, for the sidebar's synced outline; the map keeps it current.
    var agentMapFocusChains: Set<String> = []

    private func canReopenSavedResult(_ meta: SessionMeta) -> Bool {
        core.info.has("reopenResult") && meta.cliSessionId != nil && meta.worktreePath == nil
    }

    func canOpenMapTerminal(_ id: String) -> Bool {
        guard let target = sessionOnAgentMap(id)?.id else { return false }
        return core.session(target) != nil
            || savedResults.contains { $0.sessionId == target && ($0.result?.session).map(canReopenSavedResult) == true }
    }

    /// True when a closed session can be reopened either from its stored daemon row
    /// or via the daemon's `reopenResult` path (on or off the Agent Map).
    func canReopenSession(_ id: String) -> Bool {
        let target = sessionOnAgentMap(id)?.id ?? id
        return core.session(target) != nil
            || savedResults.contains { $0.sessionId == target && ($0.result?.session).map(canReopenSavedResult) == true }
    }

    /// Reopen a closed session from its saved result viewer, on the map or in Sessions view.
    func reopenSavedResultSession(_ id: String) {
        if showingAgentMap {
            openOnAgentMap(id)
            return
        }
        let target = sessionOnAgentMap(id)?.id ?? id
        savedOutputId = nil
        if core.session(target) != nil {
            beginNavigationChange()
            defer { endNavigationChange() }
            let wasReviewing = showingDiffReview
            chainView = nil
            selection = target
            if wasReviewing { focusTerminal() }
            return
        }
        guard !isLive(target), !isActivating(target),
              let meta = savedResults.first(where: { $0.sessionId == target })?.result?.session,
              canReopenSavedResult(meta) else {
            _ = openClosedResult(sessionId: id)
            return
        }
        stoppedPanes.remove(target)
        activatingSessions.insert(target)
        Task {
            defer { activatingSessions.remove(target) }
            let grid = resumeGrid(for: meta)
            do {
                _ = try await offMain { [core] in
                    try core.reopenResult(target, cols: grid.cols, rows: grid.rows)
                }
                refresh()
                chainView = nil
                selection = target
                focusTerminal()
            } catch {
                errorMessage = "Failed to reopen session: \(error.localizedDescription)"
                _ = openClosedResult(sessionId: id)
            }
        }
    }

    func openSessionFromMap(_ id: String) {
        LocalAnalytics.track("map.openSession", sessionId: id)
        guard isLive(id) else {
            agentMap(.terminal(id))
            return
        }
        selectSidebarSession(id)
        focusTerminal()
    }

    /// Only explicit opens revive a PTY. Browsing the map must not launch agents.
    /// `savedOutput: false` (dense-list cards) keeps a closed, unreopenable session on its terminal panel.
    func openMapSession(_ id: String, savedOutput: Bool = true) -> Bool {
        savedOutputId = nil
        guard !isLive(id), !isActivating(id) else { return true }
        let stored = core.session(id)
        if stored?.status == .running {
            core.attachRunningSession(id)
            return true
        }
        guard let meta = stored ?? savedResults.first(where: { $0.sessionId == id })?.result?.session,
              stored != nil || canReopenSavedResult(meta) else {
            return !(savedOutput && openClosedResult(sessionId: id))
        }
        stoppedPanes.remove(id)
        activatingSessions.insert(id)
        Task {
            defer { activatingSessions.remove(id) }
            if stored != nil {
                if await reviveAnnouncing(id) { return }
                if savedOutput, !isOracleSession(id), openClosedResult(sessionId: id) {
                    errorMessage = nil
                    return
                }
                if core.supports(.restartFresh) {
                    errorMessage = nil
                    await startFreshInPlace(id)
                }
                return
            }
            let grid = resumeGrid(for: meta)
            do {
                _ = try await offMain { [core] in
                    try core.reopenResult(id, cols: grid.cols, rows: grid.rows)
                }
                refresh()
            } catch {
                errorMessage = "Failed to reopen session: \(error.localizedDescription)"
                if savedOutput { _ = openClosedResult(sessionId: id) }
            }
        }
        return true
    }

    func attachRunningMapSession(_ id: String) {
        guard sessions.first(where: { $0.id == id })?.status == .running else { return }
        core.attachRunningSession(id)
    }

    /// Resolve panel/preview identity independently of canvas filters, including saved lineage.
    func sessionOnAgentMap(_ id: String) -> MapSession? {
        let map = agentMap
        func matches(_ s: MapSession) -> Bool { s.id == id || s.predecessors.contains(id) }
        return map.sessions.first(where: matches) ?? map.hidden.first(where: matches)
    }

    /// Hands a sidebar click to the open map. False when the map is closed or does not show
    /// it, so the click routes as before.
    func pickOnAgentMap(_ pick: AgentMapSidebarPick) -> Bool {
        guard showingAgentMap else { return false }
        let map = agentMap
        switch pick {
        case let .session(id):
            // History rows also open in the map panel, without pinning them back onto the canvas.
            guard let pebble = sessionOnAgentMap(id) else { return false }
            followChain(to: pebble.id)
            agentMapSidebarSession = id
            agentMapSidebarRequest = .session(pebble.id)
        case let .chain(slug):
            guard !MapNavigation.members(ofChain: slug, in: map).isEmpty else { return false }
            chainView = nil
            agentMapSidebarRequest = pick
        case let .project(root):
            guard mapStore.groups.contains(where: { $0.project == root }) else { return false }
            chainView = nil
            agentMapSidebarRequest = pick
        }
        return true
    }

    /// A top-bar action the View menu or a routed shortcut asks of the map (juancode-l4im.26);
    /// the map consumes it, opening first if it was closed.
    var agentMapCommand: AgentMapCommand?

    var agentMapActivePanel: MapPanelTab? {
        didSet { if agentMapActivePanel != oldValue { clearUnreadOnMap() } }
    }
    /// Toolbar projection of the map's inbox, nil when the compact Outputs bar owns it.
    var agentMapInboxOpen: Bool?

    func agentMap(_ command: AgentMapCommand) {
        if !showingAgentMap { openAgentMap() }
        closeDiffReview()
        chainView = nil // what the command shows is under the chain view
        agentMapCommand = command
    }

    /// The map's selected pebble and the sessions it took over from (juancode-l4im.15), so
    /// the sidebar's Needs you row for it highlights too. Empty while the map is closed.
    var agentMapSelection: Set<String> = []
    /// The map's selected session panel; stored on the model so Back/Forward history
    /// and leaving/returning to the map restore the visited session.
    var agentMapLastSession: String? {
        willSet { beginNavigationChange() }
        didSet {
            endNavigationChange()
            if agentMapLastSession != oldValue {
                rememberLastFocused(agentMapLastSession)
                mapShellFolder = nil
                shellFocusPending = false
            }
            clearUnreadOnMap()
            applyReaperProtection()
        }
    }
    /// Bumped when Back/Forward navigates to a map destination so `AgentMapView` clears
    /// covering drawers and surfaces the restored session panel.
    var agentMapNavigationToken = 0

    /// Update the map's selected session without recording a history step (handoff
    /// replacement or deleting the currently open map session).
    func replaceAgentMapSession(with id: String?) {
        let wasNavigating = navigatingHistory
        navigatingHistory = true
        defer { navigatingHistory = wasNavigating }
        agentMapLastSession = id
    }

    /// Preview only: never changes selection, camera, terminal ownership or read state.
    var agentMapHoveredSession: String?

    func hoverOnAgentMap(_ id: String?, leaving: String? = nil) {
        let leaving = leaving.map { sessionOnAgentMap($0)?.id ?? $0 }
        guard showingAgentMap, leaving == nil || agentMapHoveredSession == leaving else { return }
        agentMapHoveredSession = id.map { sessionOnAgentMap($0)?.id ?? $0 }
    }

    /// The session whose terminal the map's session panel hosts (juancode-l4im.7). Its
    /// pooled pane stays hidden meanwhile, so one session never has two live surfaces
    /// on its grid.
    var agentMapTerminalHost: String?
    /// Which mounted view set the host and the panel keys: going from one pane to two mounts the new
    /// view before the old one goes, and the old one must not clear what the new one set.
    @ObservationIgnored var agentMapTerminalHostOwner: UUID?
    @ObservationIgnored var agentMapPanelKeysOwner: UUID?
    /// The session in the map's other pane when two are open side by side.
    var agentMapTerminalPartner: String? {
        agentMapTerminalHost.flatMap { sessionPair(for: $0)?.partner(of: $0) }
    }
    /// ⌘F on the Past work page, set while it is up: puts the keyboard in its search field.
    @ObservationIgnored var pastWorkFind: (() -> Void)?

    /// Opens `id` beside `target` on Agents at work; a session beside `target` already gives way.
    func splitOnAgentMap(_ target: String, with id: String, zone: SessionDropZone? = nil) {
        guard TerminalBackend.shared.useGhostty, target != id, openMapSession(id, savedOutput: false) else { return }
        LayoutTransitionGate.shared.begin()
        let zone = zone ?? (sessionPairs.pair(for: target)?.second == target ? .leading : .trailing)
        sessionPairs.split(target, with: id, zone: zone)
        noteLivePaneVisible(target)
        applyReaperProtection()
    }

    /// What ⌘N does on the map: from the Assistant panel a new Assistant chat, from the open
    /// side terminal a clone of its session, else the work composer (juancode-m3mt.44).
    enum MapNewSession: Equatable { case assistantChat, clone(String), composer }
    var mapNewSession: MapNewSession {
        if agentMapActivePanel == .assistant { return .assistantChat }
        return agentMapTerminalHost.map { .clone($0) } ?? .composer
    }

    /// The open session panel's ⌘[ ⌘] ⌘↑ ⌘\ (juancode-l4im.20), tagged with its session.
    /// The window key monitor asks it first: a focused terminal swallows ⌘-keys before any
    /// SwiftUI shortcut sees them.
    @ObservationIgnored var agentMapPanelKeys: (session: String, handle: (AgentMapPanelKey) -> Void)?

    /// Sends the open map to `sessionId`'s pebble (or the pebble its lineage docks on).
    /// False when the map is closed or has no such pebble, so the caller routes as before.
    func focusAgentMap(_ sessionId: String) -> Bool {
        guard showingAgentMap,
              let pebble = agentMap.sessions.first(where: { $0.id == sessionId || $0.predecessors.contains(sessionId) })
        else { return false }
        followChain(to: pebble.id)
        agentMapFocusRequest = pebble.id
        return true
    }

    /// A fresh dispatch (the Feedback panel's Fix): open the map if it is closed and send it
    /// to the new session. Unlike `focusAgentMap` this needs no pebble yet, and it never
    /// falls back to the terminal view (juancode-jx9m.1).
    func revealDispatchedSessionOnMap(_ id: String) {
        NSApp.activate(ignoringOtherApps: true)
        if isOracleSession(id) { openAssistantChat?(id); return }
        if !showingAgentMap { openAgentMap() }
        followChain(to: id)
        agentMapFocusRequest = id
    }

    func chainGraphLinks(_ chain: Chain) -> [ChainGraphLink] {
        // Nested dispatches: each session's recorded dispatcher (`parentSessionId`).
        let dispatched = chain.members.compactMap { member -> ChainGraphLink? in
            guard member.kind == .session,
                  let meta = sessions.first(where: { $0.id == member.ref }), meta.kind == .agent,
                  let parent = meta.parentSessionId else { return nil }
            return ChainGraphLink(from: ChainMemberRef(kind: .session, ref: parent),
                                  to: member.memberRef, kind: .dispatched)
        }
        // Context handovers: each successor's recorded predecessor (juancode-hd99.9).
        let succeeded = chain.members.compactMap { member -> ChainGraphLink? in
            guard member.kind == .session,
                  let old = sessions.first(where: { $0.id == member.ref })?.successorOf else { return nil }
            return ChainGraphLink(from: ChainMemberRef(kind: .session, ref: old),
                                  to: member.memberRef, kind: .succeeded(nil))
        }
        return dispatched + succeeded + chain.members.compactMap { member -> ChainGraphLink? in
            let sessionId: String?
            let kind: ChainGraphEdgeKind
            switch member.kind {
            case .trackedPr:
                sessionId = tracked[member.ref]?.sessionId
                kind = .watchesPr
            case .linear:
                sessionId = trackedIssues.values.first { $0.identifier == member.ref }?.sessionId
                kind = .tracksTicket
            case .session, .beads:
                return nil
            }
            guard let sessionId, !sessionId.isEmpty else { return nil }
            return ChainGraphLink(from: ChainMemberRef(kind: .session, ref: sessionId),
                                  to: member.memberRef, kind: kind)
        }
    }

    /// The chains nested directly under `chain`, each with the session that dispatched
    /// its orchestrator: the daemon records the dispatcher as the dispatched session's
    /// `parentSessionId` (juancode-25kc). An unroled child falls back to its first session.
    func chainGraphSubchains(_ chain: Chain) -> [ChainGraphSubchain] {
        chains.children(of: chain.slug).map { child in
            let sessions = child.members.filter { $0.kind == .session }
            let orchestrator = sessions.first { $0.role == "orchestrator" } ?? sessions.first
            let dispatcher = orchestrator.flatMap { o in self.sessions.first { $0.id == o.ref }?.parentSessionId }
            return ChainGraphSubchain(slug: child.slug, dispatcher: dispatcher)
        }
    }

    private func applyChains(_ book: ChainBook) {
        if chains != book {
            chains = book
            notifyNeedsYouAsks()
            for id in detectedProseQuestions.keys where ProseQuestionRouting.requiresOrchestrator(id, chains: chains, sessions: sessions) {
                detectedProseQuestions[id] = nil
                readProseQuestion(id, restored: true)
            }
        }
        reconcileChainView()
        if let slug = chainDetail, chains[slug] == nil { chainDetail = nil }
    }

    /// The chain writes, each surfacing a refusal on `errorMessage` and answering
    /// whether it landed. The mirror above updates from the core's own broadcast, not
    /// from these returning.
    @discardableResult
    func createChain(_ slug: String) async -> Bool {
        await chainWrite { try await $0.createChain(slug) }
    }

    @discardableResult
    func closeChain(_ slug: String) async -> Bool {
        await chainWrite { try await $0.closeChain(slug) }
    }

    @discardableResult
    func reopenChain(_ slug: String) async -> Bool {
        await chainWrite { try await $0.reopenChain(slug) }
    }

    @discardableResult
    func deleteChain(_ slug: String) async -> Bool {
        await chainWrite { try await $0.deleteChain(slug) }
    }

    /// Rename a chain by hand; blank or unchanged is a no-op. The daemon stores it.
    @discardableResult
    func renameChain(_ slug: String, to name: String) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != chains[slug]?.name else { return false }
        return await chainWrite { try await $0.renameChain(slug, name: trimmed) }
    }

    /// The notes modal, when open, and its last removal while that can still be undone.
    var notesModal: NotesModalTarget?
    var noteRemoval: NoteRemoval?

    /// Chains whose Sonnet rename is running, and each one's last failure, shown beside the
    /// title rather than in the modal error alert (juancode-jx9m.3).
    var chainsNaming: Set<String> = []
    var chainNamingErrors: [String: String] = [:]

    /// Ask Sonnet for a fresh name from the chain's brief, notes and members, then rename.
    /// A failure leaves the old name and records the reason in `chainNamingErrors`.
    func autoNameChain(_ slug: String) async {
        guard let chain = chains[slug], !chainsNaming.contains(slug) else { return }
        chainsNaming.insert(slug)
        chainNamingErrors[slug] = nil
        defer { chainsNaming.remove(slug) }
        let notes = ChainNotes.read(chainId: chain.id)
        let prompt = ChainAutoName.prompt(
            name: chain.name, brief: chain.brief,
            summary: notes.last(where: \.isSummary)?.text,
            notes: notes.filter { !$0.isSummary }.suffix(8).map(\.text),
            members: chainDetailRows(chain).map(\.title))
        do {
            let name = try await ChainAutoName.suggest(prompt: prompt)
            if name != chains[slug]?.name { try await core.renameChain(slug, name: name) }
        } catch {
            chainNamingErrors[slug] = "Could not rename: \(error.localizedDescription)"
        }
    }

    /// Pin (to the end of the sidebar's Pinned section) or unpin a chain.
    @discardableResult
    func setChainPinned(_ slug: String, _ pinned: Bool) async -> Bool {
        let last = chains.active.compactMap(\.pinnedAt).max() ?? 0
        let stamp = max(Int(Date().timeIntervalSince1970 * 1000), last + 1)
        return await chainWrite { try await $0.setChainPinned(slug, pinnedAt: pinned ? stamp : nil) }
    }

    /// Drag order for pinned chains: `dragged` takes `target`'s slot. The pinned_at
    /// stamps already held are handed out again in the new order (bumped where two
    /// tie), so only the moved chains are rewritten.
    func movePinnedChain(_ dragged: String, onto target: String) async {
        let pinned = chains.active.filter { $0.pinnedAt != nil }
            .sorted { ($0.pinnedAt!, $0.slug) < ($1.pinnedAt!, $1.slug) }
        let order = movedOrder(pinned.map(\.slug), moving: dragged, onto: target)
        var stamps = pinned.map { $0.pinnedAt! }
        for i in stamps.indices.dropFirst() where stamps[i] <= stamps[i - 1] { stamps[i] = stamps[i - 1] + 1 }
        for (slug, stamp) in zip(order, stamps) where chains[slug]?.pinnedAt != stamp {
            guard await chainWrite({ try await $0.setChainPinned(slug, pinnedAt: stamp) }) else { return }
        }
    }

    /// Tag an item into `slug` (moving it out of any other chain), or untag it with nil.
    @discardableResult
    func setChain(_ slug: String?, for kind: ChainMemberKind, ref: String,
                  title: String? = nil, url: String? = nil, ticket: String? = nil) async -> Bool {
        await chainWrite {
            try await $0.setChainMember(kind, ref: ref, slug: slug, title: title, url: url, ticket: ticket)
        }
    }

    /// Start a chain named after `session` with it as the only member, so it leads the chain
    /// (juancode-l4im.39). Returns the routing ID, or nil when either write failed.
    @discardableResult
    func startChain(fromSession session: SessionMeta) async -> String? {
        guard let slug = await createChain(named: session.title),
              await setChain(slug, for: .session, ref: session.id) else { return nil }
        return slug
    }

    /// Start an empty UUID chain called `name`. Returns its routing ID, or nil when the write failed.
    func createChain(named name: String) async -> String? {
        let slug = UUID().uuidString.lowercased()
        return await chainWrite({ try await $0.createChain(id: slug, name: name) }) ? slug : nil
    }

    private func chainWrite(_ write: (CoreClient) async throws -> Void) async -> Bool {
        do {
            try await write(core)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Chain view
    //
    // The API every chain entry point calls (the rail panel, the badge, the toolbar,
    // the context menu, the shortcuts): `openChain(slug:member:)`, `exitChain()`,
    // `selectChainMember(_:)`, `stepChainTab(by:)`, and `chainView` to read what is open.
    //
    // The chain view is drawn over Agents at work. Picking a session tab opens it in
    // the map's session panel and uncovers it, so only the panel ever owns its terminal.
    // Every other tab draws over the map. `selection` is never moved by a chain.

    /// The open chain view, if any.
    struct ChainViewState: Equatable {
        let slug: String
        /// Tabs opened during this visit; no selection shows the graph.
        var openedTabs = OpenChainTabs()
        var selected: ChainMemberRef? { openedTabs.selected }
        var tabs: [ChainMemberRef] { openedTabs.members }
        /// Where the owner was when the chain was opened, restored by `exitChain()`.
        let returnTo: ReturnPoint
    }

    struct ReturnPoint: Equatable {
        let onAgentMap: Bool
        /// The session the map's panel had open.
        let mapSession: String?
    }

    /// Non-nil while a chain view is open on Agents at work.
    private(set) var chainView: ChainViewState? {
        willSet { beginNavigationChange() }
        didSet { endNavigationChange() }
    }
    /// Note drafts by chain slug, so switching tabs or chains keeps what was being typed.
    var chainNoteDrafts: [String: String] = [:]

    /// True while the chain view hides the map: everything but a session tab, which
    /// steps aside for the session panel.
    var chainCoversMap: Bool {
        guard let open = chainView, chains[open.slug] != nil else { return false }
        guard let tab = open.selected, tab.kind == .session else { return true }
        return !sessions.contains { $0.id == tab.ref }
    }

    /// Opens an assistant chat in the main pane; set by `OracleModel` (juancode-i2hv.9).
    @ObservationIgnored var openAssistantChat: ((String) -> Void)?
    /// Opens the in-place approval sheet for a trust-gate approval id (set by AssistantPolling).
    @ObservationIgnored var openApprovalSheet: ((String) -> Void)?

    /// Open `slug`'s chain overview, or a requested member tab. A no-op
    /// for a slug the book does not have. Opening another chain over an open one keeps
    /// the first one's way back, so exit always returns to where you started.
    /// `mode` is the overview state it lands on: Overview, unless the entry point says Connections.
    func openChain(slug: String, member: ChainMemberRef? = nil, mode: ChainOverviewMode = .overview) {
        beginNavigationChange()
        defer { endNavigationChange() }
        guard let chain = chains[slug] else { return }
        if chainView == nil { LocalAnalytics.track("panel.chain") }
        ensureLoaded(chain.members.filter { $0.kind == .session }.map(\.ref))
        let returnTo = chainView?.returnTo
            ?? ReturnPoint(onAgentMap: showingAgentMap, mapSession: agentMapLastSession)
        // Also closes GitHub, Beads, the brief and a review, which would cover the chain.
        showingAgentMap = true
        UserDefaults.standard.set(mode.rawValue, forKey: ChainOverviewMode.storageKey)
        chainView = ChainViewState(slug: slug, returnTo: returnTo)
        if let tab = ChainTabs.opening(in: chain, requested: member) {
            selectChainMember(tab)
        }
    }

    /// A sidebar click leaves the chain on the clicked session, even its current tab.
    func selectSidebarSession(_ id: String) {
        if openClosedResult(sessionId: id) { return }
        savedOutputId = nil
        beginNavigationChange()
        defer { endNavigationChange() }
        let wasReviewing = showingDiffReview
        chainView = nil
        selection = id
        if wasReviewing { focusTerminal() }
    }

    /// Close the chain view and go back to where it was opened from (no session panel,
    /// if the one that was open is gone).
    func exitChain() {
        beginNavigationChange()
        defer { endNavigationChange() }
        guard let open = chainView else { return }
        chainView = nil
        guard open.returnTo.onAgentMap else {
            showingAgentMap = false
            focusTerminal()
            return
        }
        let back = open.returnTo.mapSession.flatMap { panelSession($0) == nil ? nil : $0 }
        if agentMapLastSession != back { agentMapLastSession = back }
        if let back { noteLivePaneVisible(back) }
    }

    /// Open and select a member tab for this visit to the chain.
    func selectChainMember(_ member: ChainMemberRef) {
        beginNavigationChange()
        defer { endNavigationChange() }
        guard let open = chainView, let chain = chains[open.slug], chain.contains(member) else { return }
        chainView?.openedTabs.select(member, in: chain)
        guard member.kind == .session else { return }
        if isOracleSession(member.ref) {
            openAssistantChat?(member.ref)
        } else if sessions.contains(where: { $0.id == member.ref }) {
            openOnAgentMap(member.ref)
        }
    }

    /// Return from a member card or pane to the open chain's overview.
    func selectChainOverview() {
        guard chainView != nil else { return }
        chainView?.openedTabs.overview()
    }

    /// The next (`1`) or previous (`-1`) tab, wrapping.
    func stepChainTab(by offset: Int) {
        guard let open = chainView, let chain = chains[open.slug],
              let tab = open.openedTabs.step(in: chain, by: offset)
        else { return }
        selectChainMember(tab)
    }

    /// The chain shortcut: exit an open chain view, else open the current session's.
    func toggleChainForSelection() {
        if chainView != nil {
            exitChain()
        } else if let id = currentSessionId, let chain = chain(forSession: id) {
            openChain(slug: chain.slug)
        }
    }

    /// A session is being opened on the map: a member becomes the chain's tab, anything
    /// else leaves the chain, so the session is never opened out of sight.
    private func followChain(to sessionId: String) {
        guard let open = chainView, let chain = chains[open.slug] else { return }
        let tab = ChainMemberRef(kind: .session, ref: sessionId)
        if chain.contains(tab) {
            chainView?.openedTabs.select(tab, in: chain)
        } else {
            chainView = nil
        }
    }

    /// The book changed under an open chain view: leave a deleted chain, and move off
    /// a tab whose member left.
    private func reconcileChainView() {
        guard let open = chainView else { return }
        guard let chain = chains[open.slug] else {
            exitChain()
            return
        }
        chainView?.openedTabs.reconcile(with: chain)
    }

    // MARK: - Chain detail
    //
    // The expanded view of one chain: every member grouped by kind, with search and
    // row actions, and the chain's own close/reopen/delete. A sheet over the window,
    // so the chain view's header, the rail panel and the toolbar popover all reach it
    // the same way, through `showChainDetail(slug:)`.

    /// The chain whose detail sheet is up, if any. Cleared when that chain is deleted.
    var chainDetail: String? { didSet { if chainDetail != nil, oldValue == nil { LocalAnalytics.track("sheet.chainDetail") } } }

    /// Show `slug`'s detail sheet. A no-op for a slug the book does not have.
    func showChainDetail(slug: String) {
        guard let chain = chains[slug] else { return }
        ensureLoaded(chain.members.filter { $0.kind == .session }.map(\.ref))
        chainDetail = slug
    }

    /// From the detail sheet: close it and open the chain view on `member`'s tab.
    func openChainMemberFromDetail(slug: String, member: ChainMemberRef) {
        chainDetail = nil
        openChain(slug: slug, member: member)
    }

    // MARK: - Heavy command queue (juancode-ik11, moved to the core in juancode-52e8.14.3)

    /// The global `heavy` slot queue — memory-heavy commands (CI, integration tests)
    /// serialized across every Claude session on this Mac.
    ///
    /// Pushed by the core, not read here: the registry belongs to the daemon now, so
    /// this is the last `heavyQueue` frame and nothing in the app touches
    /// `/tmp/claude-heavy-$UID`. A core with no `heavyQueue` capability leaves it
    /// empty and the panel greys itself out with the capability's own sentence.
    var heavyQueue = HeavyQueueSnapshot()
    /// The live subscription's cancel handle, so the watch is dropped when the panel
    /// and the Tools menu are both done with it — the daemon reads the shared
    /// registry only while somebody is subscribed.
    private var heavyQueueCancel: (@Sendable () -> Void)?
    private var heavyQueueWatchers = 0

    /// Start (or join) the watch. Balanced by `releaseHeavyQueue()`: the panel holds
    /// one for as long as it is open, the Tools menu one for as long as it is.
    func watchHeavyQueue() {
        heavyQueueWatchers += 1
        guard heavyQueueCancel == nil, supportsHeavyQueue else { return }
        heavyQueueCancel = core.subscribeHeavyQueue { [weak self] snapshot in
            Task { @MainActor in self?.heavyQueue = snapshot }
        }
    }

    /// Drop this watcher's claim, and the subscription with the last one.
    func releaseHeavyQueue() {
        heavyQueueWatchers = max(0, heavyQueueWatchers - 1)
        guard heavyQueueWatchers == 0, let cancel = heavyQueueCancel else { return }
        heavyQueueCancel = nil
        cancel()
        // Not cleared: the last queue drawn is a better first frame than an empty one
        // the next open would flash before the core answers.
    }

    /// Whether the connected core reads the slot registry at all.
    var supportsHeavyQueue: Bool { core.supports(.heavyQueue) }

    /// Whether the connected core reads the session's git working tree at all. Every
    /// Changes affordance — Commit, Push, Discard, the worktree rail, the at-risk
    /// badges — is the same answer, so they share one question.
    var supportsChanges: Bool { core.supports(.changes) }

    /// Jump a waiting job to the head of the line. The wrapper re-reads its priority
    /// every poll, so it takes effect within a few seconds without signalling it.
    func heavyQueueMoveToFront(_ pid: Int) {
        core.heavySetPriority(pid: pid, prio: heavyQueue.moveToFrontPriority)
    }

    /// Move a waiting job one place up or down the line.
    func heavyQueueNudge(_ pid: Int, up: Bool) {
        for step in heavyQueue.nudgePriorities(pid: pid, up: up) {
            core.heavySetPriority(pid: step.pid, prio: step.prio)
        }
    }

    /// Change how many heavy jobs may run at once.
    func setHeavySlots(_ slots: Int) {
        core.heavySetSlots(slots)
    }

    /// Cancel a queued or running heavy job (SIGTERM to its wrapper, which takes the
    /// command down with it and frees the slot).
    func cancelHeavyJob(_ pid: Int) {
        core.heavyCancel(pid: pid)
    }

    // MARK: - Worktree cleanup (juancode-q6q)

    /// Linked git worktrees discovered across the repos currently in play, grouped
    /// by their repo (project). Each group's `main` worktree is the project root
    /// (kept, not removable); `children` are the linked `juancode/*` worktrees.
    var worktreeGroups: [WorktreeGroup] = []
    var worktreesLoading = false

    /// Scan every distinct session cwd (and any session-owned worktree path) for the
    /// repo's worktrees, grouped per repo and deduped by repo root. Off the main
    /// actor (shells into git).
    func loadWorktrees() {
        guard !worktreesLoading else { return }
        worktreesLoading = true
        let cwds = Set(sessions.map(\.cwd) + sessions.compactMap(\.worktreePath))
        Task {
            // `git worktree list` from any worktree returns the whole repo's set with
            // the main one first, so the main worktree's path is a stable per-repo key.
            let listed = await Self.listWorktrees(core, folders: cwds, knownRoots: worktreeRootByFolder)
            worktreeRootByFolder.merge(listed.roots) { _, new in new }
            var groups: [WorktreeGroup] = []
            for trees in listed.byRepo.values {
                guard let main = trees.first(where: { $0.main }) else { continue }
                let children = trees.filter { !$0.main }
                    .sorted { $0.path.localizedCompare($1.path) == .orderedAscending }
                groups.append(WorktreeGroup(main: main, children: children))
            }
            worktreeGroups = groups.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
            worktreesLoading = false
        }
    }

    /// True if a live session is rooted in `path` — a worktree that's still in use
    /// (removing it would pull the rug from under a running agent).
    func worktreeInUse(_ path: String) -> Bool {
        core.liveSessions().contains { $0.meta.cwd == path || $0.meta.worktreePath == path }
    }

    /// Remove a worktree (and its directory) and refresh the list. Off the main actor.
    func removeWorktreeAt(_ path: String) {
        Task {
            do {
                try await core.removeWorktree(path: path)
            } catch {
                errorMessage = "Couldn't remove worktree: \(gitErrorText(error))"
            }
            loadWorktrees()
        }
    }

    /// Linked worktrees that are safe to remove in one sweep: not the main worktree,
    /// not backing a live session, and holding no uncommitted/unpushed work per the
    /// at-risk scan. These are the leftover `juancode/*` trees whose sessions are gone
    /// and whose work is already committed and pushed.
    var safeToRemoveWorktrees: [Worktree] {
        worktreeGroups.flatMap { $0.children }.filter { wt in
            !wt.main
                && !worktreeInUse(wt.path)
                && workAtRiskByPath[WorkAtRiskScan.normalize(wt.path)] == nil
        }
    }

    /// Remove every safe-to-delete worktree in one batched pass, then refresh. The
    /// "clean up" affordance in the worktrees sheet. Skips in-use/at-risk trees by
    /// construction, so nothing with unsaved work or a live session is touched.
    func cleanupSafeWorktrees() {
        let paths = safeToRemoveWorktrees.map(\.path)
        guard !paths.isEmpty else { return }
        Task {
            var failures = 0
            for path in paths {
                do { try await core.removeWorktree(path: path) } catch { failures += 1 }
            }
            if failures > 0 {
                errorMessage = "Couldn't remove \(failures) of \(paths.count) worktree(s)."
            }
            loadWorktrees()
        }
    }

    /// The row to land on once `id` closes while selected: the nearest surviving
    /// sidebar neighbor (next in nav order, else previous), so closing the focused
    /// session doesn't strand the detail pane on nothing when other sessions exist.
    private func neighborInNavOrder(of id: String, excluding: Set<String>) -> String? {
        guard let idx = navOrder.firstIndex(of: id) else { return nil }
        if let after = navOrder[(idx + 1)...].first(where: { !excluding.contains($0) }) { return after }
        return navOrder[..<idx].reversed().first { !excluding.contains($0) }
    }

    func delete(_ id: String) {
        LocalAnalytics.track("sessionAction.delete", sessionId: id)
        // Editor panes aren't persisted, so their parent link lives only on the live
        // meta — read it before the kill so closing one lands back on its parent.
        let editorParent = core.liveSession(id).flatMap { $0.meta.kind == .editor ? $0.meta.parentSessionId : nil }
        // Resolved before teardown: navOrder still contains the dying row.
        let neighbor = neighborInNavOrder(of: id, excluding: [id])
        let meta = core.session(id)
        core.logSessionEvent("close", sessionId: id, project: meta?.cwd ?? "")
        core.kill(id)
        core.deleteSession(id)
        activityCancels[id]?(); activityCancels[id] = nil
        metaCancels[id]?(); metaCancels[id] = nil
        stopWatchingChanges(id)
        agentWorktreeBySession.removeValue(forKey: id)
        stoppedPanes.remove(id)
        removeSessionTerminals(id)
        if let editorId = editorTabs.remove(session: id) { editorPtys.removeValue(forKey: editorId)?.kill() }
        sessionPairs.remove(session: id)
        pinnedSessions.remove(id)
        if selection == id {
            if showingAgentMap { clearSelection() } else { selection = editorParent ?? neighbor }
        }
        if agentMapLastSession == id { replaceAgentMapSession(with: nil) }
        clearUnreadMarks(id)
        navHistory.prune(keeping: { $0.session != id && $0.agentMapSession != id })
        refresh()
        // Nothing to reap from here: the core that CUT the tree is the core that
        // reaps it, and `deleteSession` removes the directory as part of forgetting
        // the session — that is what the capability promises. A second removal from
        // here would be this process racing the daemon for the same path.
    }

    /// Force-terminate a session's running agent (SIGTERM then SIGKILL via the
    /// pty) while KEEPING the session record, scrollback, and any worktree so it
    /// can be inspected afterwards — the non-destructive counterpart to
    /// `delete(_:)`/`closeSessions(_:)`. Added for stuck/frozen sessions
    /// (juancode-101), e.g. a dispatched ticket whose prompt never submitted.
    /// No-op if the session isn't live. The process exit drives status → .exited
    /// through the normal `handleExit` path.
    /// Killing the SELECTED session hands the pane to a still-running neighbour
    /// (juancode-x46x): the dead pty falls out of the live registry, and the
    /// fallback pane re-feeds raw scrollback into a fresh terminal, which renders
    /// the CLI's TUI escapes at the wrong grid size as a wall of garble. With
    /// nothing else running the selection stays and the pane shows an explicit
    /// stopped card instead (`isStoppedPane`).
    func killSession(_ id: String) {
        guard let session = core.liveSession(id) else { return }
        // Resolved BEFORE the kill: liveness is read off the registry, so after the
        // kill the dying row would look like every other dead row.
        // On Agents at work the panel keeps the killed session and shows its stopped card.
        let landing = selection == id && !showingAgentMap ? landingAfterKill(id) : nil
        session.kill()
        stoppedPanes.insert(id)
        if let landing { selection = landing }
        refresh()
    }

    /// The live session to select after `id`'s agent is killed, or nil to stay put.
    private func landingAfterKill(_ id: String) -> String? {
        let candidate: (String) -> KilledSessionLanding.Candidate? = { [self] sid in
            guard let meta = sessions.first(where: { $0.id == sid }) else { return nil }
            return .init(id: sid, cwd: meta.cwd, live: isLive(sid), isEditor: isEditorSession(sid))
        }
        let visible = navOrder.compactMap(candidate)
        if let target = KilledSessionLanding.landing(after: id, in: visible) { return target }
        // The killed row may not be on screen (collapsed folder, active filter), so
        // `landing` has no anchor — take any running session instead.
        return KilledSessionLanding.anyLive(excluding: id,
                                            in: sessions.compactMap { candidate($0.id) })
    }

    /// Whether `id`'s pane should show the "agent stopped" card rather than a
    /// scrollback replay: its agent was killed from the UI this run and it hasn't
    /// been revived since. Selecting the row revives it (`openPersistedPane`),
    /// which clears the card.
    func isStoppedPane(_ id: String) -> Bool { stoppedPanes.contains(id) && !isLive(id) }

    /// Reveal the rolling session activity log in Finder — the JSONL trail of
    /// spawn/seed/activity/exit events (grep by session id to follow one session).
    /// Falls back to the logs folder before the first event has been written.
    func revealActivityLog() {
        let path = core.flushSessionLog()
        let target = FileManager.default.fileExists(atPath: path)
            ? path : (path as NSString).deletingLastPathComponent
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: target)])
    }

    /// Close (kill + delete) every given session in one pass — the per-project
    /// "close all" action. Same teardown as `delete(_:)`, refreshed once instead of
    /// once per session.
    func closeSessions(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        // Resolved before teardown (navOrder still holds the dying rows): where the
        // selection lands if it's among the closed — nearest surviving neighbor.
        let idSet = Set(ids)
        let fallback = selection.flatMap { sel in
            idSet.contains(sel) ? neighborInNavOrder(of: sel, excluding: idSet) : nil
        }
        for id in ids {
            let editorParent = core.liveSession(id).flatMap { $0.meta.kind == .editor ? $0.meta.parentSessionId : nil }
            let meta = core.session(id)
            core.logSessionEvent("close", sessionId: id, project: meta?.cwd ?? "")
            core.kill(id)
            core.deleteSession(id)
            activityCancels[id]?(); activityCancels[id] = nil
            stopWatchingChanges(id)
            agentWorktreeBySession.removeValue(forKey: id)
            stoppedPanes.remove(id)
            removeSessionTerminals(id)
            if let editorId = editorTabs.remove(session: id) { editorPtys.removeValue(forKey: editorId)?.kill() }
            sessionPairs.remove(session: id)
            pinnedSessions.remove(id)
            if selection == id {
                if showingAgentMap { clearSelection() }
                else { selection = editorParent.flatMap { idSet.contains($0) ? nil : $0 } ?? fallback }
            }
            if agentMapLastSession == id { replaceAgentMapSession(with: nil) }
            clearUnreadMarks(id)
        }
        refresh()
    }

    // MARK: - Work at risk (uncommitted/unpushed scanner) — juancode-rxu

    /// Folders holding uncommitted or unpushed work, keyed by normalized path.
    /// Only at-risk entries are held. Mutate through `publishWorkAtRisk` /
    /// `replaceUnwatchedWorkAtRisk` so the derived list stays in step.
    private(set) var workAtRiskByPath: [String: WorkAtRisk] = [:]

    /// Panel-ready list: session-attached folders first, orphaned worktrees last.
    ///
    /// Stored, not computed: the toolbar reads it every render, and a computed property
    /// re-sorted the whole map (with `localizedCompare`) each time. It changes only when
    /// the map does, which is rarely.
    private(set) var workAtRiskList: [WorkAtRisk] = []

    private func rebuildWorkAtRiskList() {
        workAtRiskList = workAtRiskByPath.values.sorted {
            if $0.orphaned != $1.orphaned { return !$0.orphaned }
            return $0.path.localizedCompare($1.path) == .orderedAscending
        }
    }

    /// Set (or clear, with nil) one folder's entry. No-op when nothing changes, so a
    /// probe that re-confirms the same state doesn't notify observers.
    private func publishWorkAtRisk(_ risk: WorkAtRisk?, for root: String) {
        guard workAtRiskByPath[root] != risk else { return }
        if let risk {
            workAtRiskByPath[root] = risk
        } else {
            workAtRiskByPath.removeValue(forKey: root)
        }
        rebuildWorkAtRiskList()
    }

    /// Swap in the slow sweep's results for the roots it owns (everything not
    /// event-watched), leaving watched roots on their fresher event-driven state.
    private func replaceUnwatchedWorkAtRisk(_ results: [String: WorkAtRisk], watched: Set<String>) {
        var next = workAtRiskByPath.filter { watched.contains($0.key) }
        next.merge(results) { _, new in new }
        guard next != workAtRiskByPath else { return }
        workAtRiskByPath = next
        rebuildWorkAtRiskList()
    }

    /// Memoized `WorkAtRiskScan.normalize` results. `standardizingPath` is a real cost
    /// (it walks the path and touches the filesystem representation), and the sidebar
    /// badge lookup below runs it for every visible session on every body eval. Paths
    /// are immutable strings, so the answer never changes once computed.
    @ObservationIgnored private var normalizedPathCache: [String: String] = [:]

    func normalizedPath(_ path: String) -> String {
        if let hit = normalizedPathCache[path] { return hit }
        let normalized = WorkAtRiskScan.normalize(path)
        normalizedPathCache[normalized] = normalized // a normalized path maps to itself
        normalizedPathCache[path] = normalized
        return normalized
    }

    /// The at-risk entry for a session's folder, if any — the sidebar badge lookup.
    /// Hot: called per visible session per sidebar render.
    func workAtRisk(forSession meta: SessionMeta) -> WorkAtRisk? {
        guard !workAtRiskByPath.isEmpty else { return nil }
        if let wt = meta.worktreePath,
           let hit = workAtRiskByPath[normalizedPath(wt)] { return hit }
        return workAtRiskByPath[normalizedPath(meta.cwd)]
    }

    /// Why deleting this session (and its worktree) must wait, nil when it is safe. Only
    /// a worktree session loses files on delete; a main-checkout one keeps its folder.
    func deleteBlockReason(forSession meta: SessionMeta) -> String? {
        guard meta.worktreePath != nil, let risk = workAtRisk(forSession: meta),
              risk.dirtyFiles > 0 || risk.ahead > 0 else { return nil }
        var parts: [String] = []
        if risk.dirtyFiles > 0 { parts.append("\(risk.dirtyFiles) uncommitted file\(risk.dirtyFiles == 1 ? "" : "s")") }
        if risk.ahead > 0 { parts.append("\(risk.ahead) unpushed commit\(risk.ahead == 1 ? "" : "s")") }
        return "Blocked: its worktree has " + parts.joined(separator: " and ")
    }

    /// What deleting this session actually discards, spelled out in the confirm alert
    /// (the sidebar's and the map's share it).
    func closeWarning(_ meta: SessionMeta) -> String {
        var parts: [String] = []
        if isLive(meta.id) { parts.append("terminate its running agent") }
        parts.append("delete the session and its scrollback")
        if meta.worktreePath != nil { parts.append("remove its worktree") }
        return "This will " + parts.joined(separator: ", ") + "."
    }

    /// A raised "this session's work is about to be forgotten" notice, listed in
    /// the sidebar's unread state until dismissed. One per session at a time.
    struct WorkAtRiskNotice: Identifiable, Equatable, Sendable {
        var id: String { sessionId }
        var sessionId: String
        var title: String
        var path: String
        var createdAt: Int
    }
    var workAtRiskNotices: [WorkAtRiskNotice] = []

    /// Cadence of the *full* sweep — the one that enumerates worktrees to find
    /// orphaned ones (no session references them), which no filesystem event can
    /// announce. Deliberately coarse: the folders you're actually working in are
    /// covered event-driven by `workAtRiskWatchTokens`, so this only has to catch
    /// trees that went stale without any session of ours touching them.
    ///
    /// Was 45s and shelled ~1,100 git processes per pass across all 544 persisted
    /// sessions' folders — ~7 forks/sec sustained, running even when the window was
    /// hidden (juancode-78c4). Now: zero forks while nothing changes on disk.
    private let workAtRiskSweepInterval: Duration = .seconds(600)
    /// Cadence of the nudge re-evaluation. Pure in-memory — it re-reads the cached
    /// at-risk map against session idle times and forks nothing, so it can be
    /// frequent without costing anything. Needed on a timer because the rule is
    /// time-based ("has sat silent for 15 min"), not change-based.
    private let workAtRiskNudgeInterval: Duration = .seconds(60)
    /// How long a non-busy session must sit silent before its at-risk work nudges.
    private let workAtRiskIdleNudgeMs = 15 * 60_000
    @ObservationIgnored private var workAtRiskLoop: Task<Void, Never>?
    @ObservationIgnored private var workAtRiskNudgeLoop: Task<Void, Never>?
    @ObservationIgnored private var workAtRiskScanInFlight = false

    /// One FSEvents subscription per watched root, keyed by normalized path. A root
    /// is watched while a session of ours lives in it; the shared registry means
    /// several sessions in one worktree cost one kernel stream, and an idle stream
    /// costs no CPU at all.
    @ObservationIgnored private var workAtRiskWatchTokens: [String: WorktreeWatchToken] = [:]
    /// Second subscription per *linked* worktree, on the real git dir that its `.git`
    /// file points at (`<main>/.git/worktrees/<name>`). A commit inside a linked
    /// worktree writes its index and refs THERE, not under the worktree root, so
    /// without this the at-risk flag would never clear on commit — only on the next
    /// unrelated file edit (juancode-gep).
    @ObservationIgnored private var workAtRiskGitDirTokens: [String: WorktreeWatchToken] = [:]
    /// Roots probed at least once, so a newly watched folder gets its cold read and
    /// repeat reconciles don't re-probe an unchanged tree.
    @ObservationIgnored private var workAtRiskProbed: Set<String> = []
    /// cwd → repo main-worktree path, remembered across scans and shared by the
    /// worktree map, the worktree panel and the work-at-risk sweep. Paths don't move,
    /// so once a folder is placed a scan costs one `git worktree list` per repo
    /// instead of one per distinct session folder (116 of them, here).
    @ObservationIgnored private var worktreeRootByFolder: [String: String] = [:]
    /// Sessions already nudged for the current at-risk episode of their folder;
    /// cleared when the folder comes clean or the session goes busy again, so a
    /// new episode re-alerts (mirrors `dismissedHealth`'s recover-then-fail rule).
    @ObservationIgnored private var workAtRiskNudged: Set<String> = []
    /// normalized root → ids of the sessions living in it, rebuilt with `sessions`.
    /// A probe needs this to attribute the risk it finds, and deriving it per probe
    /// meant filtering every session on the main actor each time.
    @ObservationIgnored private var workAtRiskSessionIdsByRoot: [String: [String]] = [:]

    /// Roots that changed on disk and still owe a read, drained one at a time by
    /// `workAtRiskDrain`. Probes do NOT run straight off the FSEvents callback any
    /// more: one probe costs 4-6 git forks (`status`, then `branch --contains`,
    /// `rev-parse` and `rev-list` when the branch has no upstream — the normal case
    /// for agent worktrees), and ~30 agents writing into 31 watched roots shelled
    /// ~17 git processes/sec sustained even with the watcher's own 500ms debounce.
    @ObservationIgnored private var workAtRiskProbeQueue: [String] = []
    @ObservationIgnored private var workAtRiskQueued: Set<String> = []
    /// Roots inside their cooldown with a trailing read already scheduled, so the
    /// changes that keep arriving during the window collapse into that one read.
    @ObservationIgnored private var workAtRiskCooling: Set<String> = []
    @ObservationIgnored private var workAtRiskLastProbeMs: [String: Int] = [:]
    @ObservationIgnored private var workAtRiskDrain: Task<Void, Never>?
    /// Floor between two reads of the *same* root. The answer a probe produces
    /// ("3 dirty files, 1 unpushed commit") doesn't move on a sub-minute scale, so
    /// re-reading a folder an agent is actively writing costs forks and buys nothing.
    private let workAtRiskProbeCooldownMs = 15_000
    /// Floor between any two probes, whatever the root — bounds the burst when many
    /// roots come off cooldown together.
    private let workAtRiskProbeGapMs = 500
    /// Set while a coalesced nudge re-evaluation is already scheduled.
    @ObservationIgnored private var workAtRiskNudgeEvalPending = false

    private func startWorkAtRiskLoop() {
        guard workAtRiskLoop == nil else { return }
        workAtRiskLoop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.scanWorkAtRiskOnce()
                await Nap.duration(self?.workAtRiskSweepInterval ?? .seconds(600))
            }
        }
        guard workAtRiskNudgeLoop == nil else { return }
        workAtRiskNudgeLoop = Task { [weak self] in
            while !Task.isCancelled {
                await Nap.duration(self?.workAtRiskNudgeInterval ?? .seconds(60))
                self?.evaluateWorkAtRiskNudges()
            }
        }
    }

    // MARK: - event-driven at-risk tracking (juancode-78c4)

    /// Rebuild `workAtRiskSessionIdsByRoot` from the current session list. One O(n)
    /// pass when the list changes, in place of an O(n) filter inside every probe.
    private func rebuildWorkAtRiskSessionIndex() {
        var index: [String: [String]] = [:]
        for s in sessions { Self.indexWorkAtRisk(s, into: &index) }
        workAtRiskSessionIdsByRoot = index
    }

    private static func indexWorkAtRisk(_ s: SessionMeta, into index: inout [String: [String]]) {
        index[WorkAtRiskScan.normalize(s.cwd), default: []].append(s.id)
        if let wt = s.worktreePath {
            let root = WorkAtRiskScan.normalize(wt)
            // A session whose worktree IS its cwd must not be listed twice.
            if root != WorkAtRiskScan.normalize(s.cwd) {
                index[root, default: []].append(s.id)
            }
        }
    }

    /// Reconcile the watched-root set against the sessions we're actually driving:
    /// subscribe to folders that appeared, drop folders that went away, and cold-probe
    /// anything new. Called from `refresh()`, so it tracks every create/exit/adopt.
    ///
    /// Scoped to *live* sessions on purpose. History (539 exited sessions across 116
    /// folders here) is covered by the slow sweep instead — it doesn't change while
    /// nobody is working in it, so watching it earns nothing.
    private func reconcileWorkAtRiskWatches() {
        var wanted: Set<String> = []
        for s in core.liveSessions() {
            let meta = s.meta
            guard meta.cwd != OraclePaths.controlDir else { continue }
            wanted.insert(WorkAtRiskScan.normalize(meta.cwd))
            if let wt = meta.worktreePath { wanted.insert(WorkAtRiskScan.normalize(wt)) }
        }
        // Keep whatever the user has open in a pane, even after its pty exited — that's
        // the folder they're most likely about to commit in.
        for cwd in [selection, mapPanelSessionId].compactMap({ $0 }).compactMap(gitCwd(of:)) {
            wanted.insert(WorkAtRiskScan.normalize(cwd))
        }

        for gone in workAtRiskWatchTokens.keys where !wanted.contains(gone) {
            workAtRiskWatchTokens.removeValue(forKey: gone)?.cancel()
            workAtRiskGitDirTokens.removeValue(forKey: gone)?.cancel()
            workAtRiskProbed.remove(gone)
            // Drop any read still owed for a root we no longer watch, so a folder
            // that comes back later isn't stuck behind a stale cooldown entry.
            workAtRiskCooling.remove(gone)
            workAtRiskLastProbeMs.removeValue(forKey: gone)
            if workAtRiskQueued.remove(gone) != nil {
                workAtRiskProbeQueue.removeAll { $0 == gone }
            }
        }
        for root in wanted where workAtRiskWatchTokens[root] == nil {
            guard let token = worktreeWatchers.watch(path: root, onChange: { [weak self] in
                Task { @MainActor in self?.enqueueWorkAtRiskProbe(root) }
            }) else { continue }
            workAtRiskWatchTokens[root] = token
            watchLinkedWorktreeGitDir(root)
            enqueueWorkAtRiskProbe(root) // cold read: state before any event arrives
        }
    }

    /// For a linked worktree, also watch the git dir its `.git` file points at, so a
    /// commit there clears the flag (see `workAtRiskGitDirTokens`). No-op for a normal
    /// checkout, whose `.git` is a directory the root watch already covers.
    private func watchLinkedWorktreeGitDir(_ root: String) {
        guard workAtRiskGitDirTokens[root] == nil,
              let gitDir = linkedWorktreeGitDir(root) else { return }
        let token = worktreeWatchers.watch(path: gitDir, onChange: { [weak self] in
            Task { @MainActor in self?.enqueueWorkAtRiskProbe(root) }
        })
        if let token { workAtRiskGitDirTokens[root] = token }
    }

    /// The git dir a linked worktree's `.git` *file* points at, or nil when `.git` is a
    /// directory (a normal checkout) or unreadable. Parsed rather than shelled: the
    /// file is a one-line `gitdir: <path>` pointer.
    private func linkedWorktreeGitDir(_ root: String) -> String? {
        let dotGit = (root as NSString).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDir), !isDir.boolValue,
              let raw = try? String(contentsOfFile: dotGit, encoding: .utf8) else { return nil }
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("gitdir:") else { return nil }
        let path = String(line.dropFirst("gitdir:".count)).trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return nil }
        // A relative pointer resolves against the worktree root.
        let abs = path.hasPrefix("/") ? path : (root as NSString).appendingPathComponent(path)
        let normalized = WorkAtRiskScan.normalize(abs)
        return FileManager.default.fileExists(atPath: normalized) ? normalized : nil
    }

    /// Ask for a read of one root. This is the entry point every change event uses —
    /// it never probes inline. A root that was read within `workAtRiskProbeCooldownMs`
    /// gets one trailing read scheduled for when the window expires instead, and
    /// further changes inside the window fold into it; anything else joins the drain
    /// queue.
    private func enqueueWorkAtRiskProbe(_ root: String) {
        if let last = workAtRiskLastProbeMs[root], nowMs() - last < workAtRiskProbeCooldownMs {
            guard workAtRiskCooling.insert(root).inserted else { return }
            let wait = workAtRiskProbeCooldownMs - (nowMs() - last)
            Task { @MainActor [weak self] in
                await Nap.duration(.milliseconds(wait))
                guard let self else { return }
                self.workAtRiskCooling.remove(root)
                // The folder may have stopped being ours while we waited.
                guard self.workAtRiskWatchTokens[root] != nil else { return }
                self.enqueueWorkAtRiskProbe(root)
            }
            return
        }
        guard workAtRiskQueued.insert(root).inserted else { return }
        workAtRiskProbeQueue.append(root)
        startWorkAtRiskDrain()
    }

    /// Work the probe queue one root at a time, with a floor between reads. Serial on
    /// purpose: probes are pure I/O that nothing waits on, and letting 31 roots fork
    /// git at once is exactly the burst this replaces.
    private func startWorkAtRiskDrain() {
        guard workAtRiskDrain == nil else { return }
        let gap = workAtRiskProbeGapMs
        workAtRiskDrain = Task { @MainActor [weak self] in
            while true {
                guard let self, !self.workAtRiskProbeQueue.isEmpty else { break }
                let root = self.workAtRiskProbeQueue.removeFirst()
                self.workAtRiskQueued.remove(root)
                self.workAtRiskLastProbeMs[root] = nowMs()
                await self.runWorkAtRiskProbe(root)
                await Nap.duration(.milliseconds(gap))
            }
            self?.workAtRiskDrain = nil
        }
    }

    /// Ask the core about one folder and run the classifier over its answer.
    ///
    /// `nonisolated static` so the wide sweep can call it from inside its detached
    /// task without hopping back onto the main actor per folder — the probe itself is
    /// the core's work now, and the classification is pure.
    /// `git worktree list` for `folders`, at most four at once: one listing per repo
    /// `knownRoots` (folder → main worktree path) already places, one per folder it
    /// does not. `git worktree list` from any worktree returns the whole repo's set
    /// with the main one first, so the main path keys the result. `roots` maps every
    /// folder listed and every tree seen to its main path, for the caller to cache.
    /// Wall time is about the slowest repo, not the sum (juancode-zzwl.8).
    nonisolated static func listWorktrees(
        _ core: any CoreClient, folders: Set<String>, knownRoots: [String: String]
    ) async -> (byRepo: [String: [Worktree]], roots: [String: String]) {
        await listWorktrees(folders: folders, knownRoots: knownRoots) {
            (try? await core.worktrees(cwd: $0)) ?? []
        }
    }

    nonisolated static func listWorktrees(
        folders: Set<String>, knownRoots: [String: String],
        list: @escaping @Sendable (String) async -> [Worktree]
    ) async -> (byRepo: [String: [Worktree]], roots: [String: String]) {
        // A known folder is listed from its main worktree, which outlives the linked
        // worktrees old sessions still point at.
        let targets = Set(folders.map { knownRoots[$0] ?? $0 }).sorted()
        var byRepo: [String: [Worktree]] = [:]
        var roots: [String: String] = [:]
        await withTaskGroup(of: (String, [Worktree]).self) { group in
            var next = 0
            func enqueue() {
                guard next < targets.count else { return }
                let folder = targets[next]; next += 1
                group.addTask { (folder, await list(folder)) }
            }
            for _ in 0..<4 { enqueue() }
            while let (folder, trees) = await group.next() {
                enqueue()
                guard let main = trees.first(where: { $0.main }) else { continue }
                if byRepo[main.path] == nil { byRepo[main.path] = trees }
                roots[folder] = main.path
                for t in trees { roots[t.path] = main.path }
            }
        }
        return (byRepo, roots)
    }

    nonisolated static func classifyAtRisk(_ core: any CoreClient,
                                           _ root: WorkAtRiskScan.RootRef) async -> WorkAtRisk? {
        guard let probed = (try? await core.probeAtRisk(path: root.path)) ?? nil else {
            return nil
        }
        return WorkAtRiskScan.classify(root, state: probed.state,
                                       dirtyFiles: probed.dirtyFiles,
                                       aheadOfBase: probed.aheadOfBase,
                                       headOnRemote: probed.headOnRemote)
    }

    /// Probe one root and publish the delta.
    private func runWorkAtRiskProbe(_ root: String) async {
        workAtRiskProbed.insert(root)
        let sessionIds = workAtRiskSessionIdsByRoot[root] ?? []
        let repoRoot = worktreeRootByFolder[root] ?? worktreeRepoRoots[root] ?? ""
        let ref = WorkAtRiskScan.RootRef(path: root, repoRoot: repoRoot, sessionIds: sessionIds)
        let risk = await Self.classifyAtRisk(core, ref)
        // `publishWorkAtRisk` drops an unchanged result. A probe fires on every
        // settled write in the folder, and an agent mid-turn changes files
        // constantly — but the answer ("3 dirty files, 1 unpushed commit") usually
        // hasn't moved. `@Observable` notifies on any assignment, equal or not, and
        // every notification re-runs the sidebar.
        publishWorkAtRisk(risk, for: root)
        scheduleWorkAtRiskNudgeEval()
    }

    /// Coalesce nudge re-evaluation onto a one-second trailing edge. The pass walks
    /// every session, and running it inline on each probe put it at 57% of main-thread
    /// samples; the rule it feeds has a 15-minute threshold, so a second's lag is free.
    private func scheduleWorkAtRiskNudgeEval() {
        guard !workAtRiskNudgeEvalPending else { return }
        workAtRiskNudgeEvalPending = true
        Task { @MainActor [weak self] in
            await Nap.duration(.seconds(1))
            guard let self else { return }
            self.workAtRiskNudgeEvalPending = false
            self.evaluateWorkAtRiskNudges()
        }
    }

    /// The slow sweep: enumerate the worktrees of the repos in play and probe the roots
    /// that AREN'T event-watched, so orphaned trees (no session references them, so no
    /// watcher covers them) still surface. Watched roots are skipped — they were just
    /// probed on their own change, and re-probing here would both waste forks and let a
    /// slow sweep overwrite a fresher event-driven read.
    ///
    /// Enumeration is per *repo*, not per session folder: `worktreeRootByFolder`
    /// remembers cwd → main worktree across sweeps, so the second sweep onward costs
    /// one `git worktree list` per repo instead of 116 (juancode-78c4).
    func scanWorkAtRiskOnce() async {
        guard !workAtRiskScanInFlight else { return }
        workAtRiskScanInFlight = true
        defer { workAtRiskScanInFlight = false }

        let sessionRefs = sessions
            .filter { $0.cwd != OraclePaths.controlDir }
            .map { WorkAtRiskScan.SessionRef(id: $0.id, cwd: $0.cwd, worktreePath: $0.worktreePath) }
        let cachedRepoRoots = worktreeRootByFolder
        let watched = Set(workAtRiskWatchTokens.keys)

        let core = self.core
        let (results, discoveredRepoRoots) = await Task.detached(priority: .utility) {
            () -> ([String: WorkAtRisk], [String: String]) in
            // One worktree listing per repo: `git worktree list` from any worktree
            // returns the whole set with the main one first (stable per-repo key). Folders
            // whose repo we already resolved on an earlier sweep don't need the fork —
            // the listing for their repo covers them.
            let folders = Set(sessionRefs.map(\.cwd) + sessionRefs.compactMap(\.worktreePath))
            let (worktreesByRepo, learned) = await AppModel.listWorktrees(
                core, folders: folders, knownRoots: cachedRepoRoots)
            let roots = WorkAtRiskScan.collectRoots(sessions: sessionRefs,
                                                    worktreesByRepo: worktreesByRepo)
                .filter { !watched.contains($0.path) }
            // Probe with bounded concurrency — a wide scan shouldn't fork a git
            // process per folder all at once.
            var out: [String: WorkAtRisk] = [:]
            await withTaskGroup(of: WorkAtRisk?.self) { group in
                var next = 0
                func enqueue() {
                    guard next < roots.count else { return }
                    let root = roots[next]; next += 1
                    group.addTask { await AppModel.classifyAtRisk(core, root) }
                }
                for _ in 0..<4 { enqueue() }
                while let risk = await group.next() {
                    if let risk { out[risk.path] = risk }
                    enqueue()
                }
            }
            return (out, learned)
        }.value

        worktreeRootByFolder.merge(discoveredRepoRoots) { _, new in new }
        replaceUnwatchedWorkAtRisk(results, watched: watched)
        evaluateWorkAtRiskNudges()
    }

    /// Re-run the nudge rule against the current cached at-risk map. Forks nothing —
    /// safe to call on every probe and on the 60s timer.
    private func evaluateWorkAtRiskNudges() {
        // Only a session in an at-risk folder can nudge or stay nudged, so read those
        // through the root index instead of walking every session: ~2,950 rows took
        // ~27 ms of main thread per pass (juancode-kelq.2). The index holds only
        // current sessions, so a gone session drops out of `workAtRiskNudged` below.
        var metasById: [String: SessionMeta] = [:]
        for id in WorkAtRiskScan.nudgeCandidates(atRiskRoots: workAtRiskByPath.keys,
                                                 sessionIdsByRoot: workAtRiskSessionIdsByRoot) {
            guard let meta = metaCache[id], workAtRisk(forSession: meta) != nil else { continue }
            metasById[id] = meta
        }

        // Episode reset: forget a nudge once the session's folder is clean again,
        // the session went back to work, or the session is gone.
        workAtRiskNudged = workAtRiskNudged.filter { id in
            metasById[id] != nil && activity(id) != .busy
        }

        // Nudge pass. Read live last-output straight from the registry — the
        // published `sessions` snapshot's `updatedAt` can lag (see health loop).
        let liveMeta = Dictionary(core.liveSessions().map { ($0.id, $0.meta) },
                                  uniquingKeysWith: { a, _ in a })
        let inputs: [WorkAtRiskScan.NudgeInput] = metasById.values
            .filter { $0.cwd != OraclePaths.controlDir }
            .map { meta in
                WorkAtRiskScan.NudgeInput(
                    id: meta.id, atRisk: true,
                    status: meta.status, isLive: liveMeta[meta.id] != nil,
                    activity: activity(meta.id),
                    lastOutputMs: liveMeta[meta.id]?.updatedAt ?? meta.updatedAt)
            }
        let due = WorkAtRiskScan.nudges(inputs, nowMs: nowMs(),
                                        idleMs: workAtRiskIdleNudgeMs,
                                        alreadyNudged: workAtRiskNudged)
        guard !due.isEmpty else { return }
        // All due sessions are spent for this episode, but raise only one notice
        // per folder (several exited sessions often share a dirty cwd — one launch
        // shouldn't stack N identical alerts), fronted by the freshest session.
        workAtRiskNudged.formUnion(due)
        var noticedPaths = Set(workAtRiskNotices.map(\.path))
        let dueMetas = due.compactMap { metasById[$0] }.sorted { $0.updatedAt > $1.updatedAt }
        var raised = false
        for meta in dueMetas {
            guard let risk = workAtRisk(forSession: meta),
                  noticedPaths.insert(risk.path).inserted else { continue }
            workAtRiskNotices.removeAll { $0.sessionId == meta.id }
            workAtRiskNotices.append(WorkAtRiskNotice(
                sessionId: meta.id, title: meta.title, path: risk.path, createdAt: nowMs()))
            raised = true
            // In-app only for now. The webhook leg of this moved to the daemon with
            // the other two events, and the daemon cannot raise this one until the
            // detector behind it is ported (juancode-52e8.14.5 owns WorkAtRisk) — so
            // a `work_at_risk` POST is the one thing the move costs, and it is tracked
            // rather than forked back into this process.
        }
        if raised { NSApp.requestUserAttention(.informationalRequest) }
    }
}

/// Outcome of loading a diff for a ChangesPanel source — the files, the resolved
/// base ref (for `.base`), and a user-facing error if the fetch failed.
private struct LoadedDiff: Sendable {
    var diff: DiffResult?
    var base: String?
    var error: String?
}

/// Resolve a `ChangesSource` to its diff (juancode-49w). All four come from the core
/// that owns the session's tree — the PR one off the `github` capability, which is why
/// it is the one that can be refused by name.
///
/// The working-tree path keeps the old "swallow errors, keep the prior diff"
/// behaviour; the base/PR/commit paths surface a clean error string the panel shows.
private func loadDiffForSource(_ core: any CoreClient, _ cwd: String,
                               _ source: AppModel.ChangesSource) async -> LoadedDiff {
    switch source {
    case .workingTree:
        return LoadedDiff(diff: try? await core.diff(cwd: cwd), base: nil, error: nil)
    case .base:
        do {
            let bd = try await core.baseDiff(cwd: cwd, base: nil)
            return LoadedDiff(diff: bd.result, base: bd.base, error: nil)
        } catch {
            return LoadedDiff(diff: nil, base: nil, error: diffErrorMessage(error))
        }
    case .pr(let pr):
        guard let reads = core.github else {
            return LoadedDiff(diff: nil, base: nil,
                              error: core.unavailableReason(.github)
                                  ?? "This core cannot read a PR's diff.")
        }
        do {
            return LoadedDiff(diff: try await reads.prDiff(cwd: cwd, number: pr.number),
                              base: nil, error: nil)
        } catch {
            return LoadedDiff(diff: nil, base: nil, error: diffErrorMessage(error))
        }
    case .commit(let sha, _):
        do {
            return LoadedDiff(diff: try await core.commitDiff(cwd: cwd, sha: sha),
                              base: nil, error: nil)
        } catch {
            return LoadedDiff(diff: nil, base: nil, error: diffErrorMessage(error))
        }
    }
}

/// The clean message from a GitHubError, else a generic description.
private func diffErrorMessage(_ error: Error) -> String {
    if let e = error as? GitHubError { return e.message }
    return String(describing: error)
}

/// Fold a session, worktree or project path to its standardized main repo root when
/// known (`worktreeRepoRoots` first, then the `<repo>-worktrees/…` convention).
func canonicalRepoFolder(_ cwd: String, worktreeRepoRoots: [String: String]) -> String {
    let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let std = (trimmed as NSString).standardizingPath
    if let root = worktreeRepoRoots[std] ?? worktreeRepoRoots[trimmed] {
        return (root as NSString).standardizingPath
    }
    return (projectCwd(for: std) as NSString).standardizingPath
}

/// Deduplicated, sorted canonical repo folders from every known project/worktree source.
func collectKnownRepoFolders(
    rawFolders: [String],
    worktreeRepoRoots: [String: String],
    excluding: Set<String> = [OraclePaths.controlDir]
) -> [String] {
    let excluded = Set(excluding.map { ($0 as NSString).standardizingPath })
    var out: Set<String> = []
    out.reserveCapacity(rawFolders.count)
    for raw in rawFolders {
        let folder = canonicalRepoFolder(raw, worktreeRepoRoots: worktreeRepoRoots)
        if !folder.isEmpty, !excluded.contains(folder) { out.insert(folder) }
    }
    return out.sorted()
}

/// Map a GitHub `owner/name` repo slug onto a known local checkout folder.
/// Checks resolved repo identities (`repoNwoByCwd`) first, then tracked PRs, then
/// already-loaded PR lists.
func resolveRepoFolder(
    forRepo nwo: String,
    repoNwoByCwd: [String: String],
    tracked: [TrackedPr],
    prsByCwd: [String: PrListResult],
    worktreeRepoRoots: [String: String],
    hiddenProjects: Set<String>
) -> String? {
    let want = nwo.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !want.isEmpty else { return nil }

    func pickBest(_ candidates: [String]) -> String? {
        candidates
            .filter { !$0.isEmpty }
            .min { a, b in
                let aHidden = hiddenProjects.contains(a)
                let bHidden = hiddenProjects.contains(b)
                if aHidden != bHidden { return !aHidden }
                if a.count != b.count { return a.count < b.count }
                return a < b
            }
    }

    let resolvedHits = repoNwoByCwd.compactMap { cwd, slug -> String? in
        guard slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == want else { return nil }
        let std = (cwd.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).standardizingPath
        if let root = worktreeRepoRoots[std] ?? worktreeRepoRoots[cwd] {
            return (root as NSString).standardizingPath
        }
        return std
    }
    if let best = pickBest(resolvedHits) { return best }

    let trackedHits = tracked.compactMap { entry -> String? in
        let slug = entry.repoNwo ?? repoSlug(fromPrUrl: entry.url).map { "\($0.owner)/\($0.name)" }
        guard slug?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == want else { return nil }
        return canonicalRepoFolder(entry.cwd, worktreeRepoRoots: worktreeRepoRoots)
    }
    if let best = pickBest(trackedHits) { return best }

    let prHits = prsByCwd.compactMap { cwd, result -> String? in
        guard result.available else { return nil }
        let matched = result.prs.contains { pr in
            guard let slug = repoSlug(fromPrUrl: pr.url) else { return false }
            return "\(slug.owner)/\(slug.name)".lowercased() == want
        }
        return matched ? canonicalRepoFolder(cwd, worktreeRepoRoots: worktreeRepoRoots) : nil
    }
    return pickBest(prHits)
}
