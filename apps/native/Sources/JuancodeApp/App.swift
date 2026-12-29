import SwiftUI
import AppKit
import Darwin
import JuancodeClient
import JuancodeCore
import JuancodeServices

/// A bare SPM executable launches with background (accessory) activation, so its
/// window never appears and it isn't in the Dock. Promote it to a regular
/// foreground app on launch and bring it to front. (A signed `.app` bundle with
/// an Info.plist — juancode-u34.9 — does this declaratively; until then we do it
/// in code so `swift run juancode` shows a window.)
/// Process-wide handle so the delegate can tear down live ptys on quit. Written
/// in `JuancodeApp.init` and read in `applicationWillTerminate` — both run on the
/// main actor, so confine the static there rather than guard it.
@MainActor
enum AppEnv {
    static var core: (any CoreClient)?
    /// The app model, for delegate paths that need UI state — the quit-time
    /// work-at-risk summary reads its last scan (juancode-rxu).
    static var model: AppModel?
}

/// Cap this process's open-file-descriptor limit to a sane value at launch.
///
/// The app holds many fds at once — one pty master per live session, per-session
/// log/transcript handles, the embedded server's listen + client sockets, and the
/// DB — so a low inherited limit makes `forkpty` fail with EMFILE ("Too many open
/// files") and new sessions stop opening. A Finder/`open`/launchd launch inherits
/// the system soft limit of 256; lifting that is the primary fix.
///
/// We deliberately *cap* rather than only raise it. `PtyProcess`'s post-fork
/// close loop calls `close()` over every fd up to `getdtablesize()` (the soft
/// limit, itself clamped to `kern.maxfilesperproc`), so a huge inherited limit
/// (1048576 → effective 92160) turns every spawn into ~16-50ms of syscalls and
/// shows up as laggy session opening. A modest ceiling keeps ~100x headroom over
/// realistic usage while holding that loop near ~2ms, and the loop stays correct
/// because the kernel can't hand out an fd >= the soft limit. Override with
/// `JUANCODE_MAX_FDS`.
private func configureFileDescriptorLimit() {
    let target: rlim_t = {
        if let raw = ProcessInfo.processInfo.environment["JUANCODE_MAX_FDS"],
           let n = UInt64(raw.trimmingCharacters(in: .whitespaces)), n > 0 {
            return rlim_t(n)
        }
        return 16384
    }()
    // RLIM_INFINITY (the "no hard limit" sentinel) isn't imported as a Swift
    // symbol; reproduce its value: (1 << 63) - 1.
    let rlimInfinity: rlim_t = (rlim_t(1) << 63) - 1
    var lim = rlimit()
    guard getrlimit(RLIMIT_NOFILE, &lim) == 0 else { return }
    let want = lim.rlim_max == rlimInfinity ? target : min(target, lim.rlim_max)
    guard want != lim.rlim_cur else { return }
    lim.rlim_cur = want
    if setrlimit(RLIMIT_NOFILE, &lim) != 0 {
        NSLog("juancode: could not set RLIMIT_NOFILE to \(want): \(String(cString: strerror(errno)))")
    }
}

/// One-shot latch for the terminal-signal handler, which runs off the main actor.
///
/// It can't live as a property on `AppDelegate`: `NSApplicationDelegate` is
/// `@MainActor`, so reading it from the background signal queue trips Swift's
/// isolation precondition and traps the process (Trace/BPT) instead of quitting.
private final class QuitLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    /// Marks a quit as requested; returns true if one was already in flight.
    func requestQuit() -> Bool {
        lock.lock()
        defer { fired = true; lock.unlock() }
        return fired
    }

    /// Whether a terminal signal (Ctrl-C in the launching terminal, a SIGTERM from
    /// a rebuild script) is what started this quit. The confirm-on-quit gate reads
    /// it to stay out of the way: nobody is at a modal alert in that case, and
    /// blocking there would leave the process alive after the user pressed Ctrl-C.
    var wasSignalled: Bool {
        lock.lock(); defer { lock.unlock() }
        return fired
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var signalSources: [DispatchSourceSignal] = []
    /// Set once a terminal signal has kicked off termination, so a second
    /// Ctrl-C/SIGTERM hard-exits instead of waiting on a possibly-wedged drain.
    private let quitLatch = QuitLatch()
    /// Held for the app's lifetime to opt out of App Nap. Without it, minimizing
    /// the window lets macOS nap the process: the pty-read queue is throttled (so
    /// the agent blocks on a full pipe) and the on-demand Metal terminal view stops
    /// getting fresh draws — the agent looks frozen after restore. The
    /// `AllowingIdleSystemSleep` variant disables App Nap but still lets the Mac
    /// itself idle-sleep, so we're not pinning the whole machine awake.
    private var activityToken: NSObjectProtocol?
    private var restoreObservers: [NSObjectProtocol] = []
    @MainActor private let presence = PresenceReporter()

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { presence.start() }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        // Set the Dock/app-switcher icon in code: when the binary is exec'd
        // straight from the terminal (see scripts/dev-app.sh) LaunchServices never
        // registers the bundle's CFBundleIconFile, so the Info.plist icon alone
        // leaves a generic Dock tile. Load AppIcon.icns from the bundle Resources.
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = icon
        }

        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Streaming live terminal sessions")

        // On-demand Metal views can come back from a minimize showing a stale frame
        // (no new pty output ⇒ no `setNeedsDisplay`). Force a repaint of all window
        // content when the app reactivates, a window is de-miniaturized, or the
        // window lands on a different screen / the display configuration changes
        // (monitor swap, resolution change) — those re-layout without activation.
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification,
                     NSWindow.didDeminiaturizeNotification,
                     NSWindow.didChangeScreenNotification,
                     NSApplication.didChangeScreenParametersNotification] {
            restoreObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                // Delivered on the main queue, so assuming main-actor isolation is safe.
                MainActor.assumeIsolated { Self.refreshAllWindows() }
            })
        }

        // A fullscreen toggle animates the window through a burst of intermediate
        // geometries — the same "discrete layout transition" as a panel toggle, so
        // gate it too: the terminal coordinators hold every intermediate grid and
        // assert the settled one once, with a forced repaint (juancode-1th.2). The
        // will* window covers the animation; the did* re-arm covers any trailing
        // layout pass after it completes.
        for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification] {
            restoreObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                LayoutTransitionGate.shared.begin(for: .milliseconds(1000))
            })
        }
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            restoreObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                LayoutTransitionGate.shared.begin(for: .milliseconds(350))
            })
        }

        // Apply the user's saved appearance (juancode light/dark toggle) to the window
        // chrome at launch; defaults to dark to preserve the app's pure-black look that
        // blends into the SwiftTerm views. Runtime changes go through
        // `AppModel.applyAppearance`. The SwiftUI tree follows via RootView's
        // `preferredColorScheme`.
        NSApp.appearance = ThemePreference.persisted.nsAppearance

        // Make terminal Ctrl-C (SIGINT) and SIGTERM quit the app cleanly. The GUI
        // run loop doesn't honour the default SIGINT disposition, so we monitor
        // the signals via dispatch sources (which fire regardless of disposition)
        // and route them through the normal terminate path (→ applicationWillTerminate).
        //
        // The source fires on a BACKGROUND queue, not .main: SIG_IGN disables the
        // OS default (terminate), so this handler is the only exit path — if it were
        // pinned to .main a wedged main thread would make the process unkillable by
        // anything but SIGKILL. A second signal (or the graceful drain hanging) forces
        // a hard exit so Ctrl-C always wins.
        //
        // The handler must be explicitly `@Sendable` so it does NOT inherit this
        // method's main-actor isolation: an inheriting closure gets a runtime
        // isolation precondition that fails the moment the source fires off-main,
        // trapping the process instead of quitting it. Everything it touches is
        // therefore off-actor safe — the latch is lock-guarded, and main-actor work
        // hops to the main queue first.
        let latch = quitLatch
        let handler: @Sendable () -> Void = {
            if latch.requestQuit() { _exit(0) }
            DispatchQueue.main.async { MainActor.assumeIsolated { NSApp.terminate(nil) } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { _exit(0) }
        }
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            src.setEventHandler(handler: handler)
            src.resume()
            signalSources.append(src)
        }
    }

    /// Force every window's view tree to repaint — defeats the stale-frame an
    /// on-demand Metal view can show after a minimize/restore cycle.
    @MainActor private static func refreshAllWindows() {
        for window in NSApp.windows { markNeedsDisplay(window.contentView) }
    }

    @MainActor private static func markNeedsDisplay(_ view: NSView?) {
        guard let view else { return }
        view.setNeedsDisplay(view.bounds)
        for sub in view.subviews { markNeedsDisplay(sub) }
    }

    /// Closing the window must NOT quit. Quitting tears down every live pty (see
    /// `applicationShouldTerminate`), so returning `true` here made ⌘W a silent
    /// "interrupt every running agent" — and the app has no other way back to those
    /// ptys, since they are children of this process. The window reopens from the
    /// Dock; ⌘Q is the deliberate way out, and it now asks first (below).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// True once a graceful shutdown has been kicked off, so a second terminate
    /// (e.g. macOS re-asking, or a SIGTERM landing mid-drain) doesn't start another.
    private var terminating = false

    /// Drain live sessions before the process dies (juancode-6cqj). We must WAIT for
    /// each CLI to flush its transcript and for our own persist to run, but that wait
    /// can't run on the main thread (the session exit listeners hop through it). So
    /// return `.terminateLater`, drain on a background queue, and reply on the main
    /// actor when done or after a hard deadline. `applicationWillTerminate` still runs
    /// after we reply and force-kills any straggler, so a wedged CLI can't hang quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let core = AppEnv.core, !terminating else { return .terminateNow }
        // Quitting kills every live pty whatever the agent was doing, so when turns
        // are in flight make the user say so once. Only for an interactive quit: a
        // signal-driven one (Ctrl-C in the terminal that launched us, a SIGTERM from
        // a rebuild) must never block on an alert nobody is there to answer.
        if !quitLatch.wasSignalled {
            let inFlight = core.liveSessions()
                .filter(\.isRunning)
                .map(\.activity)
                .filter { SessionQuitSleep.reason(for: $0).workInFlight }
            if !inFlight.isEmpty, !confirmQuitInterruptingWork(count: inFlight.count) {
                return .terminateCancel
            }
        }
        terminating = true
        // Stop the launch sweep first: it spawns a `--resume` every few hundred ms, and
        // one that lands during the drain below is a pty nothing is left to reap.
        AppEnv.model?.cancelLaunchRevive()
        DispatchQueue.global(qos: .userInitiated).async {
            core.shutdownGracefully(timeout: 3.0)
            DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    /// Modal "N agents are still working" gate. Returns true to go ahead and quit.
    /// The conversations stay resumable either way, so this is a warning and not a
    /// block — the point is that losing a batch of in-flight turns should take one
    /// deliberate click rather than a reflex ⌘Q.
    @MainActor private func confirmQuitInterruptingWork(count: Int) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = count == 1
            ? "1 agent is still working"
            : "\(count) agents are still working"
        alert.informativeText = """
            Quitting kills their CLI processes mid-turn. The conversations stay \
            resumable and juancode will offer to continue them, but the work in \
            flight is lost and has to be picked back up.
            """
        alert.addButton(withTitle: "Quit Anyway")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func applicationWillTerminate(_ notification: Notification) {
        LocalAnalytics.current?.flushBlocking() // bounded; the buffered clicks go before we do
        AppEnv.core?.shutdown() // force-kill any straggler pty on quit
    }
}

/// The native juancode app (juancode-u34.4): the local SwiftUI shell AND the host
/// of the embedded WS+HTTP server. The local view and remote browser/phone
/// clients are both subscribers to the one core this launch chose (see
/// `CoreClient`), and the pty always runs here on the Mac (the u34 prime
/// directive). Run: `swift run juancode`.
@main
struct JuancodeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: AppModel
    @State private var oracle: OracleModel
    @State private var shortcuts = Shortcuts()
    @State private var hotkey = GlobalHotkey()
    @AppStorage("settings.tab") private var settingsTab = "shortcuts"

    init() {
        // FIRST line of the app: on a Dock/Finder/launchd launch, start importing the
        // user's login-shell environment on a background thread, so the agents we
        // spawn get their PATH, API keys and MCP credentials instead of launchd's
        // fourteen-variable stub (juancode-aw7r). Returns immediately; the probe costs
        // seconds and everything below is time it gets for free. A terminal launch
        // detects that and does nothing. See LoginEnvironment.
        LoginEnvironment.importAtLaunch()

        // Lift/cap the fd limit before anything opens a descriptor (DB, server,
        // ptys), so a low inherited limit can't make forkpty fail with EMFILE.
        configureFileDescriptorLimit()

        // Connect to the `juancoded` daemon, the one core there is since
        // juancode-nqpm. The only place that names a concrete implementation —
        // everything above the seam holds a `CoreClient`.
        //
        // There is no fallback left to take, so a daemon that does not answer stops
        // the launch here with the reason and a retry, rather than opening a window
        // with no ptys, no session rows and no history in it.
        let booted = LaunchClock.step("core connect") { Self.connectOrExplain() }
        let appModel = LaunchClock.step("AppModel init") {
            AppModel(core: booted.client, coreSelection: booted.selection,
                     runCommandsMirrorPath: RunCommand.mirrorPath)
        }
        _model = State(wrappedValue: appModel)
        _oracle = State(wrappedValue: OracleModel(app: appModel))
        AppEnv.core = booted.client
        AppEnv.model = appModel

        // Serve 4280 so remote clients can reach the same core. Best-effort: if the
        // port is taken (e.g. a headless `juancode-serve` is already up) the local
        // shell still works fully.
        //
        // It is a relay: the daemon owns the ptys so `/ws` goes straight through to
        // it, while the session REST reads, which it does not serve at all, are
        // answered from this process's mirror. 4280 is the one address the sidecar
        // and any remote client know.
        let host = ProcessInfo.processInfo.environment["JUANCODE_HOST"] ?? "127.0.0.1"
        if booted.selection.remoteHost == nil, let rustCore = booted.client as? RustCoreClient {
            rustCore.startProxyServer(host: host, port: Config.port)
        } else {
            // Driving a paired Mac (juancode-5gf0): this Mac's phone and sidecar still need
            // 4280 relayed to THIS Mac's daemon, so a second client fronts it, as
            // `juancode-serve` does. Off the main thread: it waits on a handshake.
            Task.detached {
                do { try RustCoreClient.connect().startProxyServer(host: host, port: Config.port) }
                catch { NSLog("juancode: no local daemon to relay on 4280 while on a remote host: \(error)") }
            }
        }
    }

    /// Connect, or put the reason on screen and let the user retry or quit.
    ///
    /// A modal alert rather than a sheet inside the window, because there is no
    /// usable window to put a sheet on: every pane, the sidebar and the session list
    /// read the core. This is the one place in the app allowed to refuse to start.
    @MainActor
    private static func connectOrExplain() -> BootedCore {
        while true {
            do {
                return try CoreBoot.connect(remote: RemoteHosts.load().selectedHost)
            } catch {
                let reason = (error as? LocalizedError)?.errorDescription
                    ?? String(describing: error)
                NSLog("juancode: the juancoded daemon is not usable: \(reason)")
                let alert = NSAlert()
                alert.alertStyle = .critical
                alert.messageText = "The juancoded core did not answer"
                alert.informativeText = [
                    reason,
                    "Looked for it at \(Config.rustCoreBaseURL). juancode has no in-process "
                        + "core any more, so there is nothing to run without one.",
                    "`apps/native/scripts/juancoded-agent.sh install` keeps a daemon running "
                        + "across app quits, logout and reboot. For one launch, "
                        + "`apps/native/scripts/juancoded.sh` starts one that lives as long as "
                        + "its terminal.",
                ].joined(separator: "\n\n")
                alert.addButton(withTitle: "Try again")
                alert.addButton(withTitle: "Quit")
                let hosts = RemoteHosts.load()
                if let remote = hosts.selectedHost {
                    // A paired Mac that is asleep or off the tailnet must not lock this one out.
                    alert.messageText = "\(remote.name) did not answer"
                    alert.informativeText = reason + "\n\nCheck that juancode runs there and "
                        + "`tailscale serve` publishes its relay, or go back to This Mac."
                    alert.addButton(withTitle: "Use This Mac")
                }
                switch alert.runModal() {
                case .alertFirstButtonReturn: continue
                case .alertThirdButtonReturn:
                    var local = hosts
                    local.selected = nil
                    try? local.save()
                default: exit(1)
                }
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(oracle)
                .environment(shortcuts)
                .onAppear {
                    hotkey.start(shortcuts) { performShortcut(.globalAssistant, model: model, oracle: oracle) }
                }
                .opensLinksExternally()
                .overlay(alignment: .topTrailing) { PerfOverlay().environment(model) }
                .overlay(alignment: .bottomTrailing) {
                    NeedsYouToastStack(
                        toasts: model.agentNotifier.toasts,
                        open: { model.agentNotifier.onSelect?($0) },
                        question: { id in model.assistantQuestions.first { $0.source.sessionId == id } },
                        answer: { try await model.answerQuestion($0, $1) })
                }
                // The 900x560 minimum is held by constraints in RootView's WindowBackground.
        }
        .commands {
            CommandMenu("Desktop Control") {
                Button("Local consent and revoke…") { DesktopConsentPanel.show(model: model) }
            }
            // `replacing` drops SwiftUI's default "New Window ⌘N", which otherwise
            // wins ⌘N whenever the terminal isn't focused (the app is single-window).
            CommandGroup(replacing: .newItem) {
                // ⌘N starts the selected session's agent in its project at once (sheet
                // when nothing is selected); ⌘⇧N opens the new-session picker. All
                // these key-equivalents are user-rebindable (juancode-oe4) — see
                // Shortcuts.swift and the Settings → Shortcuts pane.
                Button("New Session with This Agent") {
                    performShortcut(.newSessionSameProject, model: model, oracle: oracle)
                }
                .appShortcut(.newSessionSameProject, shortcuts)
                Button("New Session in Split") {
                    performShortcut(.newSessionSplit, model: model, oracle: oracle)
                }
                .appShortcut(.newSessionSplit, shortcuts)
                Button("New Session…") {
                    performShortcut(.newSessionSheet, model: model, oracle: oracle)
                }
                .appShortcut(.newSessionSheet, shortcuts)
                Button("Quick Request…") { performShortcut(.quickWorkspaceInput, model: model, oracle: oracle) }
                    .appShortcut(.quickWorkspaceInput, shortcuts)
                // ⌘K opens the session jump palette: fuzzy-find any session or
                // worktree and switch to it; needs-attention sessions sort first
                // (juancode-dr0).
                Button("Jump to Session…") {
                    performShortcut(.jumpPalette, model: model, oracle: oracle)
                }
                .appShortcut(.jumpPalette, shortcuts)
                // Session history — the same thing the mouse's side buttons do. Back
                // peels off an open overlay first, so it's enabled whenever either
                // has something to undo.
                Button("Back") {
                    performShortcut(.navigateBack, model: model, oracle: oracle)
                }
                .appShortcut(.navigateBack, shortcuts)
                .disabled(!model.canGoBack && !model.showingGitHub && !model.showingBeads && !model.showingBrief && !model.showingFindBar
                          && !model.showingDiffReview && model.chainView == nil
                          && model.editing == nil)
                Button("Forward") {
                    performShortcut(.navigateForward, model: model, oracle: oracle)
                }
                .appShortcut(.navigateForward, shortcuts)
                .disabled(!model.canGoForward)
                // ⌘⇧O Quick Open: fuzzy-find and open a file in the selected session's
                // worktree (open in the editor pane, reveal in Changes, or reference it
                // in the prompt).
                Button("Quick Open File…") {
                    performShortcut(.quickOpen, model: model, oracle: oracle)
                }
                .appShortcut(.quickOpen, shortcuts)
                // ⌘⇧K opens the prompt-template palette: pick a saved prompt and
                // insert (or insert+send) it into the active session (juancode-2vd).
                Button("Prompt Templates…") {
                    performShortcut(.promptTemplates, model: model, oracle: oracle)
                }
                .appShortcut(.promptTemplates, shortcuts)
                // ⌘L opens the session-template launcher: pick a saved launch preset
                // (agent + folder + knobs + prompt) and spawn one or N sessions from
                // it (juancode-a2r).
                Button("Session Templates…") {
                    performShortcut(.sessionTemplates, model: model, oracle: oracle)
                }
                .appShortcut(.sessionTemplates, shortcuts)
                Button("Start Chain…") { model.startLoop() }
            }
            CommandGroup(replacing: .saveItem) {
                Button("Close Session (keep history)") {
                    performShortcut(.closeSession, model: model, oracle: oracle)
                }
                .appShortcut(.closeSession, shortcuts)
            }
            CommandGroup(after: .toolbar) {
                // ⌘⇧ + a panel's letter reveals that panel and gives it the keyboard
                // (juancode-2wp): Sessions, PRs, Linear Tickets, Chains, Oracles.
                ForEach(ShortcutAction.panelFocusActions) { action in
                    Button(action.title) {
                        performShortcut(action, model: model, oracle: oracle)
                    }
                    .appShortcut(action, shortcuts)
                }
                // Agents at work's top bar (juancode-l4im.26): each opens the map first if needed.
                // Find is ⌘F on the map, routed through Find Sessions.
                Menu("Agents at Work") {
                    Button("Show Map") { performShortcut(.agentsAtWork, model: model, oracle: oracle) }
                        .appShortcut(.agentsAtWork, shortcuts)
                    Button("Find on Map") { model.agentMap(.find) }
                    Button("Next Request") { model.agentMap(.needsYou) }
                    Button("PRs") { performShortcut(.pullRequests, model: model, oracle: oracle) }
                        .appShortcut(.pullRequests, shortcuts)
                    Button("Designs") { model.agentMap(.designs) }.keyboardShortcut("d", modifiers: .command)
                    Button("Tickets") { model.agentMap(.tickets) }.keyboardShortcut("t", modifiers: [.command, .shift])
                    Button("Assistant") { model.agentMap(.assistant) }.keyboardShortcut("j", modifiers: .command)
                }
                Button("Attention Inbox…") { model.showingAttention = true }
                Divider()
                // ⌥⌘P shows the performance HUD.
                Button("Toggle Performance HUD") {
                    performShortcut(.togglePerfHud, model: model, oracle: oracle)
                }
                .appShortcut(.togglePerfHud, shortcuts)
                Toggle("Turn-End Notifications", isOn: Binding(
                    get: { model.notifyOnTurnEnd },
                    set: { model.notifyOnTurnEnd = $0 }))
                Button("Enable Native Notifications…") {
                    model.enableNativeNotifications()
                }
                // Block idle system sleep so a long prompt isn't cut off when you
                // step away. ⌃⇧A toggles it from anywhere.
                Toggle("Keep Awake", isOn: Binding(
                    get: { model.keepAwake },
                    set: { model.keepAwake = $0 }))
                    .appShortcut(.keepAwake, shortcuts)
                // Force the live terminal to re-measure + SIGWINCH when a resize left
                // the pane mis-sized and the auto-resync was missed. ⌃⇧R from anywhere.
                Button("Recalculate Terminal Geometry") {
                    performShortcut(.recalcGeometry, model: model, oracle: oracle)
                }
                .appShortcut(.recalcGeometry, shortcuts)
                // ⌃Z hard-refreshes the visible terminal (Oracle chat when the dock
                // is open, else the session pane) — rebuild + replay scrollback.
                Button("Refresh Terminal") {
                    performShortcut(.refreshTerminal, model: model, oracle: oracle)
                }
                .appShortcut(.refreshTerminal, shortcuts)
                .disabled(model.currentSessionId == nil)
                // ⌃S shows/hides the projects sidebar column.
                Button("Toggle Projects Panel") {
                    performShortcut(.toggleProjects, model: model, oracle: oracle)
                }
                .appShortcut(.toggleProjects, shortcuts)
                // ⌥⌘C jumps straight to the selected session's working-tree diff and
                // clears its review badge.
                Button("Open Changes for Current Session") {
                    performShortcut(.openChangesForCurrentSession, model: model, oracle: oracle)
                }
                .appShortcut(.openChangesForCurrentSession, shortcuts)
                .disabled(model.currentSessionId == nil)
                // ⌘⇧D: the full-width diff review — comment on lines, send them all to
                // the session as one review (juancode-a5j).
                Button(model.showingDiffReview ? "Close Diff Review" : "Review Diff") {
                    performShortcut(.diffReview, model: model, oracle: oracle)
                }
                .appShortcut(.diffReview, shortcuts)
                .disabled(model.currentSessionId == nil && !model.showingDiffReview
                          && !(model.showingGitHub))
                // ⌃⌘C: the selected session's chain, one tab per member across
                // projects; again to leave it.
                Button(model.chainView != nil ? "Leave Chain" : "Open Chain") {
                    performShortcut(.toggleChain, model: model, oracle: oracle)
                }
                .appShortcut(.toggleChain, shortcuts)
                .disabled(model.chainView == nil
                          && model.currentSessionId.flatMap { model.chain(forSession: $0) } == nil)
                Button("Next Chain Tab") {
                    performShortcut(.nextChainTab, model: model, oracle: oracle)
                }
                .appShortcut(.nextChainTab, shortcuts)
                .disabled(model.chainView == nil)
                Button("Previous Chain Tab") {
                    performShortcut(.previousChainTab, model: model, oracle: oracle)
                }
                .appShortcut(.previousChainTab, shortcuts)
                .disabled(model.chainView == nil)
                // ⌃T toggles the bottom shell-terminal panel from anywhere. A menu
                // key-equivalent fires even while the SwiftTerm view holds focus.
                Button("Toggle Terminal") {
                    performShortcut(.toggleTerminal, model: model, oracle: oracle)
                }
                .appShortcut(.toggleTerminal, shortcuts)
                // ⌘⇧E opens the selected session's worktree in $EDITOR (nvim) in a tab
                // beside its agent, so the editor lands in the agent's checkout.
                Button("Open Editor for Session") {
                    performShortcut(.openEditor, model: model, oracle: oracle)
                }
                .appShortcut(.openEditor, shortcuts)
                Button("Split Editor Beside Agent") {
                    performShortcut(.splitEditor, model: model, oracle: oracle)
                }
                .appShortcut(.splitEditor, shortcuts)
                // ⇧⌃P pins the row you're looking at to the top of its list — the
                // active Oracle when the dock is open, else the sidebar selection.
                Button(pinCommandTitle(model: model, oracle: oracle)) {
                    performShortcut(.togglePin, model: model, oracle: oracle)
                }
                .appShortcut(.togglePin, shortcuts)
                .disabled(pinShortcutTarget(model: model, oracle: oracle) == nil)
                // Global Oracle + issues access (juancode-6sw). ⌃Space toggles the
                // Oracle panel from anywhere; ⌘⇧I jumps straight to global issues.
                Button("Assistant") {
                    performShortcut(.oracle, model: model, oracle: oracle)
                }
                .appShortcut(.oracle, shortcuts)
                Button("Assistant Tickets") {
                    performShortcut(.globalIssues, model: model, oracle: oracle)
                }
                .appShortcut(.globalIssues, shortcuts)
                // ⌘⇧G reveals the PR queue in the right rail, with tracked-PR
                // loops (juancode-2t6).
                Button("GitHub") {
                    performShortcut(.githubView, model: model, oracle: oracle)
                }
                .appShortcut(.githubView, shortcuts)
                // ⌘F reveals and focuses the sidebar's "Filter sessions…" field from
                // anywhere so you can start a find without reaching for the mouse.
                Button("Find Sessions") {
                    performShortcut(.focusSessionSearch, model: model, oracle: oracle)
                }
                .appShortcut(.focusSessionSearch, shortcuts)
                // ⌥⌘F opens the in-pane find bar over the visible terminal — search
                // that session's scrollback (juancode-972).
                Button("Find in Terminal") {
                    performShortcut(.findInTerminal, model: model, oracle: oracle)
                }
                .appShortcut(.findInTerminal, shortcuts)
                // Terminal font zoom (juancode-fry): one global level across every
                // pane, the Oracle dock, and the bottom panel. ⌘= / ⌘− / ⌘0 (⌘+ also
                // zooms in via the key monitor). Applied live — no surface rebuild.
                Button("Increase Terminal Font") {
                    performShortcut(.terminalZoomIn, model: model, oracle: oracle)
                }
                .appShortcut(.terminalZoomIn, shortcuts)
                Button("Decrease Terminal Font") {
                    performShortcut(.terminalZoomOut, model: model, oracle: oracle)
                }
                .appShortcut(.terminalZoomOut, shortcuts)
                Button("Reset Terminal Font") {
                    performShortcut(.terminalZoomReset, model: model, oracle: oracle)
                }
                .appShortcut(.terminalZoomReset, shortcuts)
                // Vimium-style letter hints over every visible control. No key
                // equivalent on the item: the window key monitor owns the chord, and
                // a menu one would take ⌃F from nvim's page-down (see `HintActivation`).
                Button("Show Keyboard Hints (\(shortcuts.binding(for: .hintMode).display))") {
                    performShortcut(.hintMode, model: model, oracle: oracle)
                }
            }
        }

        // Standard ⌘, Settings window — editable shortcuts + session behaviour +
        // appearance (moved here off the top-bar toolbar, juancode-v4ep).
        Settings {
            TabView(selection: $settingsTab) {
                ShortcutSettingsView()
                    .environment(shortcuts)
                    .environment(hotkey)
                    .tabItem { Label("Shortcuts", systemImage: "keyboard") }
                    .tag("shortcuts")
                SessionSettingsView()
                    .environment(model)
                    .tabItem { Label("Sessions", systemImage: "rectangle.stack") }
                    .tag("sessions")
                TerminalSettingsView()
                    .tabItem { Label("Terminal", systemImage: "terminal") }
                    .tag("terminal")
                Group {
                    if settingsTab == "usage" {
                        UsageAnalyticsSettingsView().environment(model)
                    }
                }
                .tabItem { Label("Usage", systemImage: "chart.bar") }
                .tag("usage")
                CoreSettingsView()
                    .environment(model)
                    .tabItem { Label("Core", systemImage: "cpu") }
                    .tag("core")
                // Worktrees (juancode-ailq): read a dry run of the sweeper, then decide
                // whether its daily job may remove anything. Nothing is armed by default.
                WorktreeSweeperSettingsView()
                    .environment(model)
                    .tabItem { Label("Worktrees", systemImage: "externaldrive") }
                    .tag("worktrees")
                AppearanceSettingsView()
                    .environment(model)
                    .tabItem { Label("Appearance", systemImage: "circle.lefthalf.filled") }
                    .tag("appearance")
                AssistantConnectionSettings(assistant: oracle.assistant)
                    .environment(model)
                    .tabItem { Label("Assistant", systemImage: "sparkles") }
                    .tag("assistant")
                PairingSettingsView()
                    .tabItem { Label("Phone", systemImage: "iphone") }
                    .tag("phone")
                HostsSettingsView()
                    .environment(model)
                    .tabItem { Label("Hosts", systemImage: "desktopcomputer") }
                    .tag("hosts")
            }
        }
    }
}
