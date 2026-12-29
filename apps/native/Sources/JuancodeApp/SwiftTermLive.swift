import SwiftUI
import AppKit
import SwiftTerm
import JuancodeClient
import JuancodeCore
import os

// TEMP resize-repaint diagnostics (juancode). Filter in Console.app / `log stream`
// with: subsystem == "dev.juancode.app" && category == "resize-debug"
private let resizeDebugLog = Logger(subsystem: "dev.juancode.app", category: "resize-debug")

/// Stop the caret blinking on a SwiftTerm surface.
///
/// SwiftTerm's default cursor style is `.blinkBlock`, which installs a permanent
/// autoreversing opacity animation on the caret layer — 0.7s, repeating forever, for
/// as long as the pane is mounted. A steady block reads calmer beside an agent that is
/// already animating its own spinner, and drops an endless CoreAnimation from every
/// mounted pane. A program that explicitly asks for a blinking cursor (DECSCUSR
/// `CSI Ps SP q`) still wins; the CLIs we host don't.
@MainActor
func applySteadyCursor(to tv: TerminalView) {
    tv.setCursorStyle(.steadyBlock)
}

/// A `TerminalView` that remembers whether the alternate screen is active.
///
/// SwiftTerm v2 made the view's `Terminal` internal and exposes no alternate-screen
/// query on the view, but it still reports every buffer switch through the overridable
/// `bufferActivated(source:)`. That fires on the parse thread, so the flag sits behind a
/// lock. Every SwiftTerm surface we wheel-forward or resize-nudge is one of these;
/// read it through `TerminalView.isAlternateScreen`.
class AltScreenTrackingTerminalView: TerminalView {
    private let alternate = OSAllocatedUnfairLock(initialState: false)

    nonisolated var isOnAlternateScreen: Bool { alternate.withLock { $0 } }

    nonisolated override func bufferActivated(source: Terminal) {
        let isAlternate = source.isCurrentBufferAlternate
        alternate.withLock { $0 = isAlternate }
        super.bufferActivated(source: source)
    }
}

/// Lets a `@Sendable` callback (notification observer, heal timer) hold a view weakly.
/// SwiftTerm v2's `TerminalView` is not `Sendable`, so a bare `[weak tv]` capture can't
/// cross into those closures. Read `view` only on the main actor.
final class WeakTerminalViewRef: @unchecked Sendable {
    weak var view: TerminalView?
    init(_ view: TerminalView?) { self.view = view }
}

extension TerminalView {
    /// Whether the program has the alternate screen up. Always false for a plain
    /// `TerminalView`, which does not track it.
    nonisolated var isAlternateScreen: Bool {
        (self as? AltScreenTrackingTerminalView)?.isOnAlternateScreen ?? false
    }
}

/// Makes the mouse wheel work inside full-screen TUIs.
///
/// SwiftTerm's stock `scrollWheel` only ever scrolls the *local* scrollback
/// buffer and ignores mouse reporting — and it's not `open`, so we can't override
/// it. The claude/codex agents run their UI on the alternate screen with mouse
/// tracking enabled, where there is no local scrollback, so the wheel looks dead.
/// We intercept scroll events with a local monitor: when the program under the
/// pointer has mouse reporting on, forward the wheel as xterm wheel-button events
/// so the app scrolls its own transcript and swallow the event; otherwise let it
/// through to SwiftTerm's native scrollback behaviour.
@MainActor
func installWheelForwarding(on tv: TerminalView) -> Any? {
    // All view access lives in this main-actor-isolated handler (so it's implicitly
    // Sendable). Returns true when it consumed the wheel. Args are plain scalars so
    // nothing non-Sendable crosses into the nonisolated monitor closure below.
    let handle: @MainActor (Double, CGPoint, Int) -> Bool = { [weak tv] deltaY, location, windowNumber in
        guard let tv,
              // Only consume for the terminal that is genuinely under the pointer.
              // A plain `tv.bounds.contains(...)` is wrong: overlays like the Oracle
              // dock and Changes panel sit *on top of* the terminal's rectangle (and a
              // backgrounded pane's detached view reports raw window coords), so bounds
              // alone would swallow scrolls meant for whatever is actually on top and
              // break scrolling over those panels. Hit-test the real view instead, and
              // only in this terminal's key window.
              let window = tv.window, window.isKeyWindow, window.windowNumber == windowNumber,
              let hit = window.contentView?.hitTest(location),
              hit === tv || hit.isDescendant(of: tv) else { return false }
        // Forward the wheel to the program when it either asked for mouse reporting OR is
        // on the alternate screen. Gate on the program's requested mouseMode — NOT on the
        // view's `allowMouseReporting`, which we deliberately disable (see `attach`) to stop
        // hover/motion from being typed into the pty; our events go through `sendMouseEvent`
        // directly, which is independent of that flag. The alt-screen clause matters because an
        // idle claude/codex turn drops mouse reporting while staying on the alternate screen,
        // which has no local scrollback — without it the wheel falls through to SwiftTerm's
        // native scrollback (empty on the alt screen) and does nothing. These panes run the
        // agent CLI directly on the pty, so forwarding to the alt-screen program is safe.
        guard tv.currentMouseMode != .off || tv.isAlternateScreen else { return false }
        let ticks = max(1, min(6, Int(abs(deltaY))))
        // Wheel-up is X11 button 4 and wheel-down 5 (xterm encodes them as 64/65).
        // Position is irrelevant for these apps' full-screen scroll regions, so report (0,0).
        let button = deltaY > 0 ? 4 : 5
        for _ in 0..<ticks { tv.sendMouseEvent(button: button, release: false, col: 0, row: 0) }
        return true
    }
    // The monitor always fires on the main thread, so assuming isolation is safe.
    return NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
        // Read the Sendable scalars out here so the non-Sendable event doesn't
        // cross into the main-actor handler.
        let deltaY = event.deltaY
        let location = event.locationInWindow
        let windowNumber = event.windowNumber
        guard deltaY != 0 else { return event }
        let consumed = MainActor.assumeIsolated { handle(deltaY, location, windowNumber) }
        return consumed ? nil : event
    }
}

/// Shift+Enter → drop a newline into the agent's prompt instead of submitting.
///
/// The claude/codex CLIs treat a backslash immediately followed by Enter as a soft
/// newline (line continuation) rather than a submit, so we map Shift+Enter to exactly
/// those bytes — `\` then CR — giving the familiar chat gesture. A window-level keyDown
/// monitor sits ahead of the terminal surface (which would otherwise swallow the key);
/// it only fires for the pane that is actually first responder, so each terminal routes
/// to its own session and typing elsewhere is untouched.
func installShiftEnterNewline(view: NSView, session: any LiveSession) -> Any? {
    let handle: @MainActor (UInt16, NSEvent.ModifierFlags) -> Bool = { [weak view] keyCode, mods in
        // Return (36) or keypad Enter (76), with Shift the only modifier held.
        // Hint mode owns the keyboard while it is up, Shift+Enter included.
        guard !HintController.shared.isActive,
              keyCode == 36 || keyCode == 76,
              mods.intersection([.command, .control, .option, .shift]) == .shift,
              let view, let window = view.window, window.isKeyWindow,
              window.attachedSheet == nil, window.firstResponder === view
        else { return false }
        session.write("\\\r")
        return true
    }
    return NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        let keyCode = event.keyCode
        let mods = event.modifierFlags
        let consumed = MainActor.assumeIsolated { handle(keyCode, mods) }
        return consumed ? nil : event
    }
}

/// ⌘-click over `view` in the key window: `handle` gets the window point and reports
/// whether it opened something (then the click is swallowed). Plain clicks, drags and
/// misses pass through untouched. Used by the Ghostty panes for session/chain/ticket ids.
func installRefClickOpen(on view: NSView, handle: @escaping @MainActor (NSPoint) -> Bool) -> Any? {
    let check: @MainActor (CGPoint, Int, NSEvent.ModifierFlags) -> Bool = { [weak view] location, windowNumber, mods in
        guard let view, let window = view.window, window.isKeyWindow, window.windowNumber == windowNumber,
              mods.intersection([.command, .shift, .control, .option]) == .command,
              let hit = window.contentView?.hitTest(location), hit === view || hit.isDescendant(of: view)
        else { return false }
        return handle(location)
    }
    return NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
        let location = event.locationInWindow
        let windowNumber = event.windowNumber
        let mods = event.modifierFlags
        let consumed = MainActor.assumeIsolated { check(location, windowNumber, mods) }
        return consumed ? nil : event
    }
}

/// Mouse side buttons (back/forward) step through the sessions you've viewed.
///
/// AppKit delivers them as `.otherMouseDown` with `buttonNumber` 3 (back) and 4
/// (forward). A window-scoped monitor is the only place to catch them: a focused
/// terminal is first responder, and with mouse reporting on SwiftTerm would encode
/// the press for the pty instead. We consume both buttons unconditionally while our
/// key window is up (no sheet attached) — nothing in the app wants a raw button 3/4
/// — so the agent CLI never sees a stray SGR mouse report.
@MainActor
func installBackForwardMouse(model: AppModel, oracle: OracleModel, host: NSView) -> Any? {
    let inOurWindow: @MainActor (Int) -> Bool = { [weak host] windowNumber in
        guard let window = host?.window else { return false }
        return window.isKeyWindow && window.attachedSheet == nil
            && window.windowNumber == windowNumber
    }
    let handle: @MainActor (Int, Int) -> Bool = { buttonNumber, windowNumber in
        guard inOurWindow(windowNumber) else { return false }
        switch buttonNumber {
        case 3: performShortcut(.navigateBack, model: model, oracle: oracle); return true
        case 4: performShortcut(.navigateForward, model: model, oracle: oracle); return true
        default: return false
        }
    }
    return NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .otherMouseUp]) { event in
        let buttonNumber = event.buttonNumber
        let windowNumber = event.windowNumber
        // Act on the down edge only, but swallow the matching up as well so the
        // terminal doesn't report half a click.
        guard buttonNumber == 3 || buttonNumber == 4 else { return event }
        if event.type == .otherMouseUp {
            return MainActor.assumeIsolated { inOurWindow(windowNumber) } ? nil : event
        }
        let consumed = MainActor.assumeIsolated { handle(buttonNumber, windowNumber) }
        return consumed ? nil : event
    }
}

/// Vim-style sidebar navigation + ⌃H/⌃L pane focus (juancode-vgm).
///
/// The live terminal makes itself first responder and SwiftTerm swallows every
/// keystroke, so a SwiftUI `.onKeyPress`/`.keyboardShortcut` can't see these keys
/// while a session is focused. A window-scoped local `keyDown` monitor sits *ahead*
/// of the responder chain — returning `nil` cancels dispatch, so we can act on a key
/// before the terminal ever sees it. We derive the active pane from the live first
/// responder (robust to mouse clicks) rather than tracking it ourselves:
///
/// Ctrl-H/J/K/L and Alt-arrows move focus between visible terminal panes and
/// navigation panels. Panel-local key hosts own plain browsing keys. Reviews,
/// text fields and editor Ctrl motions keep their own input. Sheets disable the
/// window shortcuts entirely.
/// Whether the keyboard is in an editor: the floating editor, or a
/// terminal while an editor session (kind `.editor`) is the current one.
@MainActor
private func editorHasFocus(_ responder: NSResponder?, model: AppModel) -> Bool {
    if EditorKeyRouting.isEditor(responder) { return true }
    guard responder is JuancodeTerminalResponder, let sel = model.currentSessionId else { return false }
    return model.isEditorSession(sel)
}

@MainActor
func installPaneNavigation(model: AppModel, oracle: OracleModel, shortcuts: Shortcuts, host: NSView) -> Any? {
    // App-level shortcuts (⌘N, ⌃Space, …) while a terminal holds focus: the terminal
    // surface (Ghostty/SwiftTerm) consumes ⌘-key events for the pty before the main
    // menu's key equivalents ever fire, so the menu commands silently do nothing. We
    // sit ahead of the chain here — match the event against the live bindings and run
    // the action directly, consuming the event so it doesn't also leak into the pty.
    // Only when a terminal is first responder; elsewhere the menu key equivalents work.
    let routeAppShortcut: @MainActor (NSEvent) -> Bool = { [weak host] event in
        guard let window = host?.window, window.isKeyWindow, window.attachedSheet == nil
        else { return false }
        let mods = event.modifierFlags.intersection([.command, .shift, .control, .option])
        let entry = model.workspaceEntry
        if entry.surface != nil {
            if event.keyCode == 53, mods.isEmpty {
                if entry.searchingChains {
                    entry.searchChains(false)
                } else if !entry.creating {
                    entry.surface = nil
                    if let previous = entry.previousResponder { window.makeFirstResponder(previous) }
                    else { model.focusTerminal() }
                }
                return true
            }
            if entry.configuringProject || entry.surface == .quickOptions, !entry.creating,
               let key = event.charactersIgnoringModifiers?.lowercased() {
                if mods == .command, key == "f", entry.configuringProject, model.supportsChains {
                    entry.searchChains(true)
                    return true
                }
                if mods == .command || (mods.isEmpty && !(window.firstResponder is NSTextView)) {
                    if let number = Int(key), model.pickableProviders.indices.contains(number - 1) {
                        entry.selectProvider(model.pickableProviders[number - 1])
                        return true
                    }
                    if key == "w", let project = entry.project, model.folderGitState(project)?.git != false {
                        if !event.isARepeat {
                            let worktree = entry.checkoutMode != .new
                            entry.setWorktree(worktree)
                            model.setWorktreeDefault(worktree, forProject: project)
                        }
                        return true
                    }
                }
            }
            if shortcuts.action(matching: event) == .jumpPalette {
                model.showingJumpPalette = true
                return true
            }
            if shortcuts.action(matching: event) == .newSessionSheet, model.workspaceEntry.surface == .launcher {
                model.workspaceEntry.focusToken &+= 1
                return true
            }
            if window.firstResponder is JuancodeTerminalResponder {
                model.workspaceEntry.focusToken &+= 1
                return true
            }
            return false
        }
        let inEditor = editorHasFocus(window.firstResponder, model: model)
        // Hint mode (⌃F). While it is up it takes every key, so none reaches the
        // pty or a panel underneath; Esc and the shortcut itself leave it.
        let hintChord = shortcuts.action(matching: event) == .hintMode
        if HintController.shared.isActive {
            return HintController.shared.handleKeyDown(event, isToggleChord: hintChord)
        }
        if hintChord,
           HintActivation.allows(
               modifiers: mods, inEditor: inEditor,
               editingText: window.firstResponder is NSTextView,
               reviewActive: model.showingDiffReview || model.changesKeyboardActive
                   || window.firstResponder is ReviewKeyCatcherView) {
            performShortcut(.hintMode, model: model, oracle: oracle)
            return true
        }
        // ⌃E opens the editor from anywhere but the editor itself (where it scrolls)
        // and a text field (where it is end-of-line). It shadows readline's ⌃E in
        // the agent panes on purpose.
        if mods == .control, event.keyCode == 14, !inEditor,
           !(window.firstResponder is NSTextView) {
            performShortcut(.openEditor, model: model, oracle: oracle)
            return true
        }
        // ⌘T: a new shell tab on Agents at work.
        if model.showingAgentMap, mods == .command, event.charactersIgnoringModifiers == "t",
           shortcuts.action(matching: event) == nil {
            if !event.isARepeat { model.newMapShellTab() }
            return true
        }
        // The map's session panel keys, from its terminal or the map; a text field keeps them.
        if model.showingAgentMap, !model.chainCoversMap, !model.showingDiffReview, model.agentMapActivePanel != .assistant, let keys = model.agentMapPanelKeys, !(window.firstResponder is NSTextView),
           let key = AgentMapPanelKey(event) {
            keys.handle(key)
            return true
        }
        guard window.firstResponder is JuancodeTerminalResponder else { return false }
        // ⌘C copies a terminal selection; only without one is it the changes toggle.
        if mods == .command, event.charactersIgnoringModifiers == "c",
           copyTerminalSelection(window.firstResponder) {
            return true
        }
        // In the editor every ⌃-key is a vim motion. ⌘-shortcuts still work.
        if inEditor, mods.contains(.control), !mods.contains(.command) {
            return false
        }
        if let action = shortcuts.action(matching: event) {
            performShortcut(action, model: model, oracle: oracle)
            return true
        }
        if mods == .command, event.charactersIgnoringModifiers == "e", !inEditor {
            performShortcut(.openEditor, model: model, oracle: oracle)
            return true
        }
        // ⌘+ (physically ⌘⇧=) also zooms the terminal in — cmd-plus is the macOS
        // convention, while the rebindable primary is ⌘= (juancode-fry). Handled
        // as a fixed alias here because a shifted "=" can't match a shift-less
        // binding through the generic matcher above.
        if event.modifierFlags.intersection([.command, .shift, .control, .option]) == [.command, .shift],
           ["+", "="].contains(event.charactersIgnoringModifiers ?? "") {
            TerminalZoom.shared.zoomIn()
            return true
        }
        return false
    }
    let handle: @MainActor (UInt16, NSEvent.ModifierFlags) -> Bool = { [weak host] keyCode, mods in
        guard let window = host?.window, window.isKeyWindow, window.attachedSheet == nil
        else { return false }
        // Entry fields own plain keys, including Escape before an underlying overlay.
        if model.workspaceEntry.surface != nil { return false }
        // Review mode owns its Ctrl motions. Text fields retain editing bindings;
        // nvim retains Ctrl motions, as with the existing editor shortcut routing.
        if let direction = PaneFocusDirection.matching(
            keyCode: keyCode, modifiers: mods,
            reviewActive: model.showingDiffReview || model.changesKeyboardActive
                || window.firstResponder is ReviewKeyCatcherView,
            editingText: window.firstResponder is NSTextView,
            editorFocused: editorHasFocus(window.firstResponder, model: model)),
           focusAdjacentPane(direction, window: window, model: model) { return true }
        // While the Changes panel holds the keyboard, let its own `.onKeyPress` see
        // every plain key — don't pre-empt j/k/n/p as sidebar nav.
        if model.changesKeyboardActive { return false }
        // The diff-review panel reads its own keys (vim motions, ⌃D/⌃U, ⌃H/⌃L) —
        // stand aside entirely while it has the keyboard.
        if window.firstResponder is ReviewKeyCatcherView { return false }
        // It also covers the session's terminal, which can still take first responder
        // (a pane appearing under it focuses itself). A key typed at the review must
        // not land in the pty underneath: give the panel the keyboard back and let
        // this same key through to it — dispatch reads the first responder after us.
        if model.showingDiffReview, window.firstResponder is JuancodeTerminalResponder,
           !mods.contains(.command) {
            if let catcher = ReviewKeyCatcherView.mounted(in: window),
               window.makeFirstResponder(catcher) {
                return false
            }
            model.diffReviewFocusToken &+= 1
            return true
        }
        // Esc backs out of the GitHub overlay from anywhere in the window — including
        // while a terminal holds first responder, where `.onExitCommand` on the
        // overlay never fires (juancode-2t6). One level at a time: the PR detail
        // returns to the list, and the list closes the overlay.
        if model.showingBeads, keyCode == 53,
           mods.intersection([.command, .shift, .control, .option]).isEmpty {
            model.beadsBack()
            return true
        }
        // Not from a comment field: Esc there would drop the draft with the viewer.
        if model.designs.shown != nil, keyCode == 53, !(window.firstResponder is NSTextView),
           mods.intersection([.command, .shift, .control, .option]).isEmpty {
            model.designs.shown = nil
            return true
        }
        // ← / → step a grouped design's states, from anywhere but a text field.
        if model.designs.shown != nil, keyCode == 123 || keyCode == 124, !(window.firstResponder is NSTextView),
           mods.intersection([.command, .shift, .control, .option]).isEmpty,
           (model.designs.shown?.screen.states.count ?? 0) > 1 {
            model.designs.stepState(keyCode == 124 ? 1 : -1)
            return true
        }
        if model.showingBrief, keyCode == 53,
           mods.intersection([.command, .shift, .control, .option]).isEmpty {
            model.openAgentMap()
            return true
        }
        if model.showingGitHub, keyCode == 53,
           mods.intersection([.command, .shift, .control, .option]).isEmpty {
            model.openAgentMap()
            return true
        }
        // The GitHub overlay covers the window, so it owns plain-key nav while it's up
        // — including when a terminal underneath still holds first responder, where a
        // view-local `.onKeyPress` would never fire (same reason as the Esc case).
        // Skipped while a text field has focus so the PR filter can be typed into.
        if model.showingGitHub, !(window.firstResponder is NSTextView),
           mods.intersection([.command, .control, .option]).isEmpty {
            switch keyCode {
            case 38, 125: model.github.moveSelection(by: 1); return true   // j / ↓
            case 40, 126: model.github.moveSelection(by: -1); return true  // k / ↑
            case 5: // g / G
                mods.contains(.shift) ? model.github.selectLastRow() : model.github.selectFirstRow()
                return true
            case 36, 76: // ⏎ — act on the selected PR: land on its diff
                if let row = model.github.selectedNavRow {
                    model.openPrDiff(row.pr, cwd: row.cwd)
                }
                return true
            default: break // every other key stays the responder chain's
            }
        }
        return false
    }
    return NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        if let taken = MainActor.assumeIsolated({
            DesignCanvasKeys.handle(event) { model.designs.shown = nil }
        }) { return taken ? nil : event }
        if MainActor.assumeIsolated({ routeAppShortcut(event) }) { return nil }
        let keyCode = event.keyCode
        let mods = event.modifierFlags
        let consumed = MainActor.assumeIsolated { handle(keyCode, mods) }
        return consumed ? nil : event
    }
}

/// Hosts a SwiftTerm `TerminalView`, owning the two things our thin SwiftUI
/// wrappers otherwise leave to chance:
///
/// 1. **Resize.** SwiftUI sizes the view it gets from `makeNSView`, but a bare
///    `TerminalView` doesn't reliably pick that up. Size changes are throttled and
///    settled here, then applied ATOMICALLY: SwiftTerm's grid reflow and the pty's
///    winsize (SIGWINCH) move in one step, so the view never renders at a grid the
///    CLI doesn't have yet (juancode-msnf).
/// 2. **Drag-and-drop.** SwiftTerm registers no dragged types, so dropping a file
///    did nothing. We accept file URLs and hand their (shell-quoted) paths to
///    `onDrop`, which writes them into the session/pty as if typed.
final class TerminalHostView: NSView {
    let terminal: TerminalView
    /// Called with shell-quoted, space-joined dropped file paths. Nil ⇒ no drops.
    var onDrop: ((String) -> Void)?
    /// False while another view covers this terminal (`terminalDropsAllowed`).
    var dropsAllowed = true
    /// Called with the grid SwiftTerm computed for our real bounds (cols, rows),
    /// every time we re-pin. Drives the pty SIGWINCH from the *actual* laid-out size
    /// rather than relying on SwiftTerm's change-only delegate — see `pinTerminal`.
    var onGrid: ((Int, Int) -> Void)?
    /// When true, grab keyboard focus the first time we land in a window, so opening
    /// a session puts the cursor in the terminal without a manual click. Set only for
    /// the live terminal (the read-only replay view leaves it off).
    var focusOnAppear = false
    /// Height of our own bounds that SwiftUI has translated above the visible area
    /// (the bottom shell panel's height). Clicks that land there belong to whatever
    /// is drawn under the pane — see `TerminalHitClip`.
    var topHitInset: CGFloat = 0
    var onTerminalFocused: (() -> Void)?
    private var responderObservation: NSKeyValueObservation?
    private var didAutoFocus = false
    /// Re-applies the renderer choice (CG/Metal) when the Settings toggle flips.
    private var rendererObserver: Any?

    init(terminal: TerminalView) {
        self.terminal = terminal
        super.init(frame: terminal.frame)
        // Single source of truth for the terminal's size: we pin its frame to our
        // bounds ourselves. The autoresizing mask is deliberately OFF — letting
        // AppKit auto-resize the subview *and* setting the frame manually means the
        // terminal can be sized twice with different values during one drag, which
        // recomputes the grid mid-stream and garbles the agent's TUI.
        terminal.autoresizingMask = []
        terminal.translatesAutoresizingMaskIntoConstraints = true
        terminal.frame = bounds
        addSubview(terminal)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // Focus the terminal the first time it joins a window so a freshly-opened session
    // is ready to type into. Deferred to the next run-loop tick: at `viewDidMoveToWindow`
    // time the window may not yet be key, so `makeFirstResponder` could be ignored.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        responderObservation = window?.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isHidden, let responder = self.window?.firstResponder as? NSView,
                      responder.isDescendant(of: self) else { return }
                self.onTerminalFocused?()
            }
        }
        // Renderer choice applies here — SwiftTerm's `setUseMetal` wants the view
        // in a window. The observer for later Settings flips lives only while
        // we're IN a window (registered on join, removed on leave) so a torn-down
        // pane can't leak observers — a `deinit` can't touch the non-Sendable token.
        if window != nil {
            applyRenderer()
            if rendererObserver == nil {
                rendererObserver = NotificationCenter.default.addObserver(
                    forName: TerminalRenderer.didChange, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.applyRenderer() }
                }
            }
        } else if let o = rendererObserver {
            NotificationCenter.default.removeObserver(o)
            rendererObserver = nil
        }
        guard focusOnAppear, !didAutoFocus, window != nil else { return }
        didAutoFocus = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self.terminal)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        if TerminalHitClip.rejects(point: local, bounds: bounds, flipped: isFlipped,
                                   topInset: topHitInset) { return nil }
        return super.hitTest(point)
    }

    /// Switch the terminal to the current renderer choice. Metal init can fail
    /// (no device / pipeline error) — fall back to CoreGraphics silently rather
    /// than surfacing an error for a purely cosmetic preference.
    private func applyRenderer() {
        guard window != nil else { return }
        do { try terminal.setUseMetal(TerminalRenderer.shared.metalEnabled) }
        catch { try? terminal.setUseMetal(false) }
    }

    /// Latest size requested while an apply is deferred (throttle window, live
    /// window drag, or a `LayoutTransitionGate` panel animation). Flushed by
    /// `flushPendingSize` — trailing timer, `viewDidEndLiveResize`, or gate end.
    private var pendingSize: NSSize?
    private var settleWork: DispatchWorkItem?
    private var lastApplyUptimeNs: UInt64 = 0
    /// Minimum spacing between grid applies. Reflow + repaint + SIGWINCH per apply
    /// is real work for both SwiftTerm and the CLI's TUI, so a drag is sampled
    /// rather than tracked per-frame (Ghostty coalesces resizes the same way, at
    /// 25ms on its IO thread). Window live-resize gets a wider interval: the CLI
    /// full-repaints per SIGWINCH and mid-drag frames are throwaway.
    private static let applyIntervalNs: UInt64 = 80_000_000
    private static let liveResizeIntervalNs: UInt64 = 150_000_000

    /// Route a size toward the terminal. The grid apply (SwiftTerm reflow) and the
    /// pty winsize (SIGWINCH) always happen TOGETHER in `flushPendingSize` — never
    /// let the view render at a grid the pty doesn't have yet: the old scheme
    /// (reflow now, debounced SIGWINCH 90-150ms later) left the CLI painting at the
    /// stale width into an already-reflowed grid, which is exactly what garbled
    /// characters on resize (juancode-msnf).
    ///
    /// When the size is unchanged there is nothing to apply, but `reportStale`
    /// callers (layout passes) still report the current grid so a stale pty gets
    /// re-synced even when SwiftTerm's own delegate stayed quiet; `sendResize`
    /// dedups it to nothing in steady state. No `needsDisplay` on that path: a
    /// full-view invalidation rebuilds every visible row's attributed string — a
    /// main-thread hog under agent streaming (juancode-idq).
    private func requestSize(_ size: NSSize, reportStale: Bool) {
        guard size.width > 1, size.height > 1 else { return }
        if terminal.frame.size == size {
            // Includes a burst that settled back where it started (net-zero panel
            // toggle): drop the pending intermediate, nothing ever reflowed.
            pendingSize = nil
            settleWork?.cancel(); settleWork = nil
            let t = terminal.terminalDimensions
            if reportStale, t.cols > 0, t.rows > 0 {
                onGrid?(t.cols, t.rows)
            }
            return
        }
        pendingSize = size
        if LayoutTransitionGate.shared.active {
            // Discrete panel/fullscreen animation: every intermediate geometry is
            // throwaway. Freeze the grid for the whole transition and apply the
            // settled size once — reflowing mid-animation is how a net-zero toggle
            // used to leave garbled frames behind (juancode-1th.2).
            armSettle(afterMs: 120)
        } else {
            let now = DispatchTime.now().uptimeNanoseconds
            let interval = inLiveResize ? Self.liveResizeIntervalNs : Self.applyIntervalNs
            if now &- lastApplyUptimeNs >= interval {
                flushPendingSize()
            } else {
                armSettle(afterMs: Int(interval / 1_000_000))
            }
        }
    }

    private func armSettle(afterMs: Int) {
        settleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Still mid-transition: keep holding. (Live drags don't need the
            // re-check — `viewDidEndLiveResize` flushes them eagerly.)
            if LayoutTransitionGate.shared.active {
                self.armSettle(afterMs: 120)
            } else {
                self.flushPendingSize()
            }
        }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(afterMs), execute: work)
    }

    /// Apply the latest pending size atomically: reflow SwiftTerm's grid (setting
    /// the frame runs `processSizeChange` synchronously) and push the resulting
    /// grid to the pty in the same step via `onGrid` → `sendResize` → ioctl. The
    /// view and the CLI never disagree about the grid for more than the ioctl call.
    private func flushPendingSize() {
        settleWork?.cancel(); settleWork = nil
        guard let size = pendingSize else { return }
        pendingSize = nil
        lastApplyUptimeNs = DispatchTime.now().uptimeNanoseconds
        let f = NSRect(origin: .zero, size: size)
        guard terminal.frame != f else { return }
        resizeDebugLog.log("applyGrid size=\(Int(size.width))x\(Int(size.height))")
        terminal.frame = f
        terminal.needsDisplay = true
        let t = terminal.terminalDimensions
        if t.cols > 0, t.rows > 0 {
            onGrid?(t.cols, t.rows)
        }
    }

    // `setFrameSize` is the reliable hook — SwiftUI resizing the host (window split,
    // panel drag, or the Oracle dock grip) always routes through it; `layout()`
    // isn't guaranteed to fire for a frame-based NSView, so we cover both. The
    // terminal's origin stays at zero while an apply is deferred, so mid-drag the
    // frozen content stays bottom-anchored — where the CLI's input line lives.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        requestSize(bounds.size, reportStale: true)
    }

    override func layout() {
        super.layout()
        requestSize(bounds.size, reportStale: true)
    }

    // A live drag (window edge) settled: land the final size immediately —
    // intermediate frames were sampled, so the last one could otherwise wait out
    // a trailing timer while the CLI renders at a stale width.
    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        requestSize(bounds.size, reportStale: true)
        flushPendingSize()
    }

    /// Make the terminal first responder on demand (⌃Space focus request). Deferred
    /// a tick so it works even if the window isn't key yet at call time.
    func focusTerminal() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self.terminal)
        }
    }

    /// Apply the authoritative SwiftUI size (from the wrapping GeometryReader, via
    /// `updateNSView`). Routed through the same throttled `requestSize` path as the
    /// AppKit layout hooks — grid and pty move together. This is what makes a
    /// freshly-opened session size correctly instead of staying at 80x24.
    ///
    /// `reportStale` is false: `updateNSView` fires on every SwiftUI update that
    /// touches the representable (activity flips, sidebar churn, …), so a same-size
    /// call must stay a strict no-op (juancode-idq); stale-pty resync is owned by
    /// the real layout passes, `Session.reapplyGridWhenReady`, and the reactivation
    /// drift check.
    func applySize(_ size: CGSize) {
        requestSize(size, reportStale: false)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        onDrop != nil && dropsAllowed && !droppedPaths(sender).isEmpty ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let paths = droppedPaths(sender)
        guard let onDrop, dropsAllowed, !paths.isEmpty else { return false }
        onDrop(terminalDropText(paths))
        return true
    }

    private func droppedPaths(_ sender: NSDraggingInfo) -> [String] {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        return urls.map(\.path)
    }
}

extension TerminalView: JuancodeTerminalResponder {}

/// Shell-quote a path so a dropped file with spaces/specials is inserted as one
/// argument. Bare paths (only safe chars) are left as-is. Shared by every surface
/// that hands a file to the agent CLI as a path (terminal drops, the assistant chat).
func shellQuote(_ path: String) -> String {
    if path.range(of: "[^A-Za-z0-9_./-]", options: .regularExpression) == nil { return path }
    return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

extension EnvironmentValues {
    /// False inside a view another one covers (Agents at work under a review): its
    /// terminals stay in AppKit's drag routing, so they must refuse drops themselves.
    @Entry var terminalDropsAllowed = true
}

/// What a file drop types into a terminal: the shell-quoted paths, then a space so the
/// user can keep typing. Every terminal drop target uses it, so they all insert the same.
func terminalDropText(_ paths: [String]) -> String {
    paths.map(shellQuote).joined(separator: " ") + " "
}

/// Apply the global terminal font-zoom level to a SwiftTerm surface (juancode-fry),
/// anchoring level 0 to `basePoints` (the view's default font size) so the unzoomed
/// look is unchanged. Setting `font` re-lays-out and fires `sizeChanged`, so the
/// coordinator's existing debounced resize path pushes the SIGWINCH — no extra
/// choreography needed. The family is kept by rebuilding from the live font's
/// descriptor (only the size changes with zoom); deduped on point size so a redundant
/// sync is a no-op. `basePoints` is a plain Double so it captures cleanly into the
/// `@Sendable` notification closure (NSFont isn't Sendable). Used by both the live
/// pane and the ephemeral shell coordinators.
@MainActor
func applySwiftTermZoom(view: TerminalView?, basePoints: Double) {
    guard let tv = view, basePoints > 0 else { return }
    let size = TerminalFontZoom.points(forLevel: TerminalZoom.shared.level, base: basePoints)
    guard let font = NSFont(descriptor: tv.font.fontDescriptor, size: CGFloat(size)) else { return }
    if abs(tv.font.pointSize - font.pointSize) > 0.01 { tv.font = font }
}
