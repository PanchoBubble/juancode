import SwiftUI
import AppKit
import SwiftTerm
import JuancodeClient
import JuancodeCore
import os

// TEMP resize-repaint diagnostics (juancode). Filter in Console.app / `log stream`
// with: subsystem == "dev.juancode.app" && category == "resize-debug"
private let resizeDebugLog = Logger(subsystem: "dev.juancode.app", category: "resize-debug")

/// SwiftUI identity for a live terminal view: its `Session` object plus a manual
/// `refresh` counter. A change to *either* recreates the view — the session swap
/// (a permissions flip mints a new `Session` behind the same pty) and the Refresh
/// button (bumps the counter) both force a fresh subscribe-with-replay repaint.
struct TerminalIdentity: Hashable {
    let session: ObjectIdentifier
    let refresh: Int
    init(session: any LiveSession, refresh: Int) {
        self.session = ObjectIdentifier(session)
        self.refresh = refresh
    }
}

/// The palette SwiftTerm renders live panes with. Mirrors the `afterglow`-on-black
/// theme the Ghostty backend ships (`juancodeGhosttyTheme`) so both terminal
/// backends look identical. Left bare, SwiftTerm falls back to its stock
/// `terminalAppColors`, which reads muted/washed on the app's pure-black surface.
/// The app runs forced-dark, so only a dark variant is needed.
private enum SwiftTermTheme {
    static let background = "000000"
    static let foreground = "e0e0e0"
    /// 16 ANSI colors, indices 0-15. Same afterglow hue family as before but
    /// saturated up so they don't read washed-out on pure black, and — critically —
    /// the bright half (8-15) is now genuinely brighter than the normal half instead
    /// of a near-duplicate, so bold/bright output actually pops.
    static let palette = [
        "1c1c1c", "e0524f", "8fce4b", "e8c14a", "5ca8f0", "c678dd", "56c8d8", "d0d0d0",
        "6a6a6a", "ff6b68", "a6e35c", "ffd866", "82c0ff", "e29aff", "7ee0ee", "ffffff",
    ]

    /// Parse a 6-digit "rrggbb" hex into a SwiftTerm `Color` (16-bit channels).
    private static func color(_ hex: String) -> SwiftTerm.Color {
        let v = UInt32(hex, radix: 16) ?? 0
        let r = UInt16((v >> 16) & 0xff), g = UInt16((v >> 8) & 0xff), b = UInt16(v & 0xff)
        return SwiftTerm.Color(red: r * 257, green: g * 257, blue: b * 257)
    }

    @MainActor static func apply(to tv: TerminalView) {
        tv.installColors(palette.map(color))
        tv.nativeForegroundColor = NSColor(color(foreground))
        tv.nativeBackgroundColor = NSColor(color(background))
        applySteadyCursor(to: tv)
    }
}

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

private extension NSColor {
    convenience init(_ c: SwiftTerm.Color) {
        self.init(srgbRed: CGFloat(c.red) / 65535, green: CGFloat(c.green) / 65535,
                  blue: CGFloat(c.blue) / 65535, alpha: 1)
    }
}

/// A `TerminalView` that copies the highlighted text to the pasteboard as soon as
/// a selection is made (copy-on-select), matching iTerm/Terminal.app muscle memory.
///
/// `selectionChanged` fires on every mutation while dragging, so we debounce: the
/// copy lands ~120ms after the selection stops changing — one write per highlight,
/// not dozens of partial ones (which would spam clipboard-history tools). Opt out
/// with `defaults write dev.juancode.app terminal.copyOnSelect -bool false`.
final class CopyOnSelectTerminalView: AltScreenTrackingTerminalView {
    private var copyWork: DispatchWorkItem?
    /// Called with a `path` (and optional 1-based `line`) when a ⌘-click / ⌘⇧-click
    /// lands on a `path:line` token — routed to the in-app editor pane. Set by the
    /// representable; the path is resolved against the session cwd downstream.
    var onOpenPath: ((String, Int?) -> Void)?
    /// Called with the ⌘-clicked word (a session id, chain slug or ticket id?); true
    /// when the host opened something for it. See `AppModel.openTerminalRef`.
    var onOpenRef: ((String) -> Bool)?

    /// A ⌘-click / ⌘⇧-click at a window-space point: if a `path:line` sits under it,
    /// fire `onOpenPath` and report handled (the caller then swallows the event). We
    /// can't override `mouseDown` (SwiftTerm marks it `public`, not `open`), so this is
    /// driven by a local event monitor — matching the wheel / shift-enter pattern.
    func handleModifiedClick(at windowPoint: NSPoint) -> Bool {
        guard let cell = screenCell(at: windowPoint), let line = lineText(at: cell) else { return false }
        // A web/mail URL always opens in the browser — check it before the path parser,
        // which would otherwise match a URL's `host/path` tail as a file path.
        if let link = TerminalPathLink.url(in: line, preferColumn: cell.col),
           let url = URL(string: link) {
            NSWorkspace.shared.open(url)
            return true
        }
        if let onOpenRef, let word = TerminalRefLink.word(in: line, column: cell.col), onOpenRef(word) {
            return true
        }
        guard let onOpenPath else { return false } // no handler (e.g. Oracle dock): don't swallow
        guard let hit = TerminalPathLink.parse(in: line, preferColumn: cell.col) else { return false }
        onOpenPath(hit.path, hit.line)
        return true
    }

    /// Screen cell (col/row relative to the visible viewport) under a window-space
    /// point. Replicates SwiftTerm's own (internal) cell math from the public font.
    private func screenCell(at windowPoint: NSPoint) -> (col: Int, row: Int)? {
        let grid = terminalDimensions
        let p = convert(windowPoint, from: nil)
        let (w, h) = cellSize()
        guard w > 0, h > 0 else { return nil }
        let row = Int((bounds.height - p.y) / h)
        guard row >= 0, row < grid.rows else { return nil }
        let col = min(max(0, Int(p.x / w)), max(0, grid.cols - 1))
        return (col, row)
    }

    /// Cell pixel size, mirroring SwiftTerm's `computeFontDimensions` (font ascent +
    /// descent + leading for height, the "W" advance for width, both snapped to the
    /// backing grid) so the mapping matches what the view actually rendered.
    private func cellSize() -> (CGFloat, CGFloat) {
        let ct = font as CTFont
        let height = ceil(CTFontGetAscent(ct) + CTFontGetDescent(ct) + CTFontGetLeading(ct))
        let width = font.advancement(forGlyph: font.glyph(withName: "W")).width
        let scale = window?.backingScaleFactor ?? 2
        return (ceil(width * scale) / scale, ceil(height * scale) / scale)
    }

    /// The full rendered text of the viewport row under `cell`, read via public API.
    /// Callers scan it for a URL or a `path:line` token spanning the clicked column;
    /// unwritten cells before text read as spaces, so columns line up with `cell.col`.
    private func lineText(at cell: (col: Int, row: Int)) -> String? {
        guard cell.row >= 0 else { return nil }
        return visibleRowsText(cell.row..<(cell.row + 1)).first
    }

    override func selectionChanged(source: Terminal) {
        super.selectionChanged(source: source)
        // SwiftTerm calls this nonisolated, possibly off the main thread (its own
        // implementation hops via `onMain`), so do the same before touching state.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.scheduleCopyOnSelect() }
        }
    }

    @MainActor private func scheduleCopyOnSelect() {
        copyWork?.cancel()
        let enabled = UserDefaults.standard.object(forKey: "terminal.copyOnSelect") as? Bool ?? true
        guard enabled, selectionActive else { return }
        let work = DispatchWorkItem { [weak self] in
            // Scheduled on the main queue below, so this runs on the main actor.
            MainActor.assumeIsolated {
                guard let self, self.selectionActive,
                      let text = self.getSelection(), !text.isEmpty else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
        copyWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120), execute: work)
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

/// ⌘-click / ⌘⇧-click a `path:line` in the terminal to open it in the editor pane.
///
/// SwiftTerm marks `mouseDown` `public` (not `open`), so we can't override it; instead a
/// window-level `.leftMouseDown` monitor sits ahead of the surface. It only acts when the
/// click is over *this* terminal in the key window, ⌘ (optionally +⇧) is the only
/// modifier, and a path token sits under the pointer — then it opens and swallows the
/// event. Everything else (plain clicks, drag-select, ⌘-click on a URL) passes straight
/// through to SwiftTerm's own handling untouched.
func installPathClickOpen(on tv: CopyOnSelectTerminalView) -> Any? {
    let handle: @MainActor (CGPoint, Int, NSEvent.ModifierFlags) -> Bool = { [weak tv] location, windowNumber, mods in
        guard let tv, let window = tv.window, window.isKeyWindow, window.windowNumber == windowNumber else { return false }
        let m = mods.intersection([.command, .shift, .control, .option])
        guard m == .command || m == [.command, .shift] else { return false }
        guard let hit = window.contentView?.hitTest(location), hit === tv || hit.isDescendant(of: tv)
        else { return false }
        return tv.handleModifiedClick(at: location)
    }
    return NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
        let location = event.locationInWindow
        let windowNumber = event.windowNumber
        let mods = event.modifierFlags
        let consumed = MainActor.assumeIsolated { handle(location, windowNumber, mods) }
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
/// Whether the keyboard is in an editor: an in-place editor tab or overlay, or a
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
        // ⌘T: a new shell tab on Agents at work (the terminal view's toolbar has its own).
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
        // In the editor every ⌃-key is a vim motion; only ⌃Tab (back to the agent)
        // stays the app's. ⌘-shortcuts still work.
        if inEditor, mods.contains(.control), !mods.contains(.command), event.keyCode != 48 {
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
        // The selected session's in-place tabs: ⌘1 agent, ⌘2 editor, ⌃Tab flips.
        // Only once it has an editor, so without one the keys stay the pty's, and
        // never under the GitHub overlay, which owns ⌘1-3 for its own tabs.
        if !model.showingGitHub, !model.showingAgentMap, let sel = model.selection, model.editorTabs.hasEditor(sel) {
            if mods == .command, let tab = ["1": SessionPaneTab.agent, "2": .editor][event.charactersIgnoringModifiers ?? ""] {
                model.showSessionTab(tab, for: sel)
                return true
            }
            if mods == .control, event.keyCode == 48 { // ⌃Tab
                return model.toggleSessionTabForSelection()
            }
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
            model.showingBrief = false
            return true
        }
        if model.showingGitHub, keyCode == 53,
           mods.intersection([.command, .shift, .control, .option]).isEmpty {
            model.showingGitHub = false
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
    var agentSessionID: String?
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
    /// False inside a view another one covers (the Sessions view under the map): its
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

/// SwiftUI wrapper around SwiftTerm's `TerminalView`, driven by a live `Session`.
///
/// The size is driven from SwiftUI's authoritative geometry (a `GeometryReader`)
/// rather than from NSView layout callbacks: relying on `setFrameSize`/`layout`
/// timing left freshly-opened sessions stuck at the spawn-time 80x24 (the pty was
/// never resized) while the grid raced the new-session sheet dismiss. Feeding the
/// exact laid-out size in as a value makes `updateNSView` fire with it deterministically.
struct SwiftTermLive: View {
    let session: any LiveSession
    /// Whether this terminal's size should be remembered as the spawn size for the
    /// next session. True for the main session view; false for the Oracle dock (its
    /// narrower grid must not shrink the size new main-window sessions boot at).
    var remembersSize: Bool = true
    /// Bump to request keyboard focus (⌃Space). Each change makes the terminal first
    /// responder; the initial value is ignored (the view auto-focuses on appear).
    var focusToken: Int = 0
    /// Bump to manually re-measure + force a SIGWINCH (see `AppModel.terminalResyncToken`).
    var resyncToken: Int = 0
    /// Whether the terminal grabs keyboard focus the first time it appears. False
    /// while the sidebar is being keyboard-navigated, so opening rows with j/k doesn't
    /// yank focus into the pty on every move (juancode-vgm).
    var autoFocusOnAppear: Bool = true
    /// How much of the pane is translated above the visible area by the caller's
    /// `.offset` (the bottom shell panel's height). Clicks in that band fall through
    /// to the views drawn under the pane — see `TerminalHitClip`.
    var topHitInset: CGFloat = 0
    /// ⌘-click / ⌘⇧-click on a `path:line` in the terminal calls this with the path
    /// and optional line, so the host can open it (see `AppModel.openEditorOverlay`).
    var onOpenPath: ((String, Int?) -> Void)? = nil
    /// ⌘-click on a session id / chain slug / ticket id (see `AppModel.openTerminalRef`).
    var onOpenRef: ((String) -> Bool)? = nil
    /// Reports every grid the view applies to the pty. The Oracle dock persists the
    /// last one (`rememberDockGrid`) so the next agent spawn boots at the drawer's
    /// real size — mirrors GhosttyLive's `onGrid`, which this backend lacked, leaving
    /// the remembered dock grid permanently stale on SwiftTerm.
    var onGrid: ((Int, Int) -> Void)? = nil
    var onFocused: (() -> Void)? = nil

    var body: some View {
        GeometryReader { proxy in
            SwiftTermRepresentable(session: session, targetSize: proxy.size,
                                   remembersSize: remembersSize, focusToken: focusToken,
                                   resyncToken: resyncToken,
                                   autoFocusOnAppear: autoFocusOnAppear,
                                   topHitInset: topHitInset,
                                   onOpenPath: onOpenPath, onOpenRef: onOpenRef,
                                   onGrid: onGrid, onFocused: onFocused)
        }
    }
}

/// The in-process subscriber to the session's pty fan-out (replaying scrollback on
/// attach), routing keystrokes/resize straight back to the pty — no WebSocket hop.
/// Mirrors what the React `Terminal` component does over WS.
private struct SwiftTermRepresentable: NSViewRepresentable {
    let session: any LiveSession
    /// The exact size SwiftUI laid this view out at (from the wrapping GeometryReader).
    var targetSize: CGSize
    var remembersSize: Bool
    /// Latest focus-request token; a change vs. the coordinator's last makes the
    /// terminal grab focus (⌃Space). See `SwiftTermLive.focusToken`.
    var focusToken: Int = 0
    /// Latest resync-request token; a change vs. the coordinator's last re-measures
    /// the grid and forces a SIGWINCH. See `SwiftTermLive.resyncToken`.
    var resyncToken: Int = 0
    var autoFocusOnAppear: Bool = true
    var topHitInset: CGFloat = 0
    var onOpenPath: ((String, Int?) -> Void)? = nil
    var onOpenRef: ((String) -> Bool)? = nil
    var onGrid: ((Int, Int) -> Void)? = nil
    var onFocused: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(session: session, remembersSize: remembersSize) }

    func makeNSView(context: Context) -> TerminalHostView {
        // Seed the token caches with the current values — a fresh coordinator at 0
        // would replay a past ⌃L / ⌃⇧R on first update (focus steal + spurious
        // resync nudge on every newly-opened terminal). See GhosttyRepresentable.
        context.coordinator.lastFocusToken = focusToken
        context.coordinator.lastResyncToken = resyncToken
        // Create the view at the real laid-out size when SwiftUI already knows it,
        // so the attach-time model seed renders at the true grid instead of a
        // placeholder one (which then needed a forced re-layout to fix).
        let initialSize = targetSize.width > 1 && targetSize.height > 1
            ? targetSize : CGSize(width: 800, height: 600)
        let tv = CopyOnSelectTerminalView(frame: CGRect(origin: .zero, size: initialSize))
        tv.terminalDelegate = context.coordinator
        // Stop SwiftTerm from auto-forwarding mouse motion/clicks to the pty. When a
        // TUI enables motion tracking (DECSET 1002/1003) the view encodes every
        // mouse-move over the terminal as an escape sequence; if the program doesn't
        // consume them cleanly they land as junk in the input line. Wheel scrolling
        // stays alive via `installWheelForwarding`, which sends button events directly.
        tv.allowMouseReporting = false
        tv.onOpenPath = onOpenPath
        tv.onOpenRef = onOpenRef
        context.coordinator.onOpenPath = onOpenPath
        SwiftTermTheme.apply(to: tv)
        context.coordinator.attach(to: tv)
        let host = TerminalHostView(terminal: tv)
        host.agentSessionID = session.id
        host.focusOnAppear = autoFocusOnAppear
        host.onTerminalFocused = onFocused
        host.onDrop = { [session] text in session.write(text) }
        host.onGrid = { [onGrid] cols, rows in
            context.coordinator.gridChanged(cols: cols, rows: rows)
            onGrid?(cols, rows)
        }
        return host
    }

    func updateNSView(_ nsView: TerminalHostView, context: Context) {
        nsView.dropsAllowed = context.environment.terminalDropsAllowed
        nsView.onTerminalFocused = onFocused
        nsView.topHitInset = topHitInset
        // Apply the authoritative SwiftUI size to the terminal. This fires whenever
        // the laid-out size changes (open, panel toggle, window/divider drag), so the
        // grid + pty always track the real on-screen size.
        nsView.applySize(targetSize)
        // Honor a focus request (⌃Space): only when the token actually changed, so
        // routine size-driven updates don't keep stealing focus.
        if focusToken != context.coordinator.lastFocusToken {
            context.coordinator.lastFocusToken = focusToken
            session.reclaimGrid()
            nsView.focusTerminal()
        }
        if resyncToken != context.coordinator.lastResyncToken {
            context.coordinator.lastResyncToken = resyncToken
            context.coordinator.forceResync()
        }
    }

    // Without this, SwiftUI sizes the bridged view to its intrinsic size and it
    // never grows. Returning the proposed size makes it fill the space it's given.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TerminalHostView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.frame.width,
               height: proposal.height ?? nsView.frame.height)
    }

    static func dismantleNSView(_ nsView: TerminalHostView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        private let session: any LiveSession
        /// Routes a file-path link (OSC-8 / detected) to the in-app editor. Web URLs
        /// still open in the browser (see `requestOpenLink`).
        var onOpenPath: ((String, Int?) -> Void)?
        private weak var view: TerminalView?
        private var cancel: (() -> Void)?
        /// Device-query duty, held for as long as this view is fed (juancode-roi0).
        /// While we hold it the core's headless model answers nothing: this view's
        /// own `send` answers the child, and two replies would land as keystrokes.
        private var deviceQueries: (() -> Void)?
        /// Batches pty output into one `feed()` per runloop turn (juancode-kdn).
        private var feedCoalescer: TerminalFeedCoalescer?
        private var wheelMonitor: Any?
        /// Window-level keyDown monitor mapping Shift+Enter → `\`+CR (soft newline).
        private var shiftEnterMonitor: Any?
        /// Window-level leftMouseDown monitor for ⌘-click-to-open a `path:line`.
        private var pathClickMonitor: Any?
        /// One-shot repaint fired after the attach-time scrollback replay lands
        /// (see `attach`). Held so `detach` can cancel it before the pane tears down.
        private var replayRepaintWork: DispatchWorkItem?
        /// Last (cols,rows) we pushed to the pty, so we never send a redundant
        /// SIGWINCH (which makes the agent's TUI repaint for no reason).
        private var lastSent: (cols: Int, rows: Int)?
        /// The grid the attach-time model seed was rendered at, so the post-settle
        /// check can tell whether the seed is still exact (see `attach`).
        private var seedGrid: (cols: Int, rows: Int)?
        /// Post-resize heal (juancode-8llo), shared with the Ghostty backend: once the
        /// CLI's output goes quiet after a grid apply, repaint the view from the
        /// headless model. SwiftTerm reflows and SIGWINCHes in the same step
        /// (`flushPendingSize`), so the mis-wrap window is narrower here than on
        /// Ghostty — but a burst that straddles the apply still lands laid out for the
        /// old width, and the CLI won't redraw rows it believes are already right.
        /// Built in `attach` once the view and its coalescer exist; its callback holds
        /// only Sendable values, never `self` (this coordinator can't be `@MainActor` —
        /// `TerminalViewDelegate` is a nonisolated protocol).
        private var heal: TerminalResizeHeal?
        /// Observers that re-assert the grid when the app/window comes back to the front
        /// (activation / de-miniaturize) — a fullscreen / display / Space change can
        /// re-lay-out the window without routing a frame change through `sizeChanged`.
        private var activeObservers: [Any] = []
        /// Whether to record this terminal's size as the next spawn size (see SwiftTermLive).
        private let remembersSize: Bool
        /// Last focus-request token honored, so a focus only fires when it changes.
        var lastFocusToken = 0
        /// Last resync-request token honored, so a recalc only fires when it changes.
        var lastResyncToken = 0
        /// The view's default font size, captured on attach — anchors zoom level 0 so
        /// the unzoomed look is unchanged (juancode-fry).
        private var baseFontPoints: Double = 0
        private var zoomObserver: Any?

        init(session: any LiveSession, remembersSize: Bool) {
            self.session = session
            self.remembersSize = remembersSize
        }

        @MainActor func attach(to tv: TerminalView) {
            view = tv
            wheelMonitor = installWheelForwarding(on: tv)
            shiftEnterMonitor = installShiftEnterNewline(view: tv, session: session)
            if let cv = tv as? CopyOnSelectTerminalView { pathClickMonitor = installPathClickOpen(on: cv) }
            // Follow the global terminal font-zoom level (juancode-fry). SwiftTerm's
            // surface is live immediately (no lazy attach), so apply the current level now.
            baseFontPoints = Double(tv.font.pointSize)
            applySwiftTermZoom(view: tv, basePoints: baseFontPoints)
            let tvRef = WeakTerminalViewRef(tv)
            zoomObserver = NotificationCenter.default.addObserver(
                forName: TerminalZoom.didChange, object: nil, queue: .main) { [tvRef, base = baseFontPoints] _ in
                MainActor.assumeIsolated { applySwiftTermZoom(view: tvRef.view, basePoints: base) }
            }
            // Seed the fresh view from the shared headless model (juancode-a2h.2),
            // then stream live output. The seed is a clean VT repaint synthesized
            // from PARSED state (`SessionTerminalModel.seedBytes()`) — no raw byte
            // replay, so no partial-escape / stale-alt-frame garble and no synthetic
            // alt-screen resync prefix. Feed must happen on the main thread (AppKit);
            // the pty callback arrives on a background queue. Coalesce live bursts
            // into one feed per runloop turn (juancode-kdn).
            let coalescer = TerminalFeedCoalescer { [weak tv] bytes in
                // Serialize with the headless model's parse (session workQueue): both
                // share SwiftTerm's global OSC 8 atom table (juancode-9goj).
                SwiftTermParse.locked { tv?.feed(byteArray: bytes[...]) }
            }
            feedCoalescer = coalescer
            // Post-resize heal (juancode-8llo). Fires on the main queue once the CLI
            // has been quiet for the delay; `noteOutput` below feeds it from the pty
            // side (the heal is thread-safe for exactly that).
            let heal = TerminalResizeHeal(quietMs: 250) { [tvRef, weak coalescer, session] action in
                MainActor.assumeIsolated {
                    Self.fireHeal(action, tv: tvRef.view, session: session, coalescer: coalescer)
                }
            }
            self.heal = heal
            // Claim before subscribing, so no chunk is ever answered by both this
            // view and the headless model (`Session.attachLiveView`).
            deviceQueries = session.attachLiveView()
            if Config.useModelSeed {
                // The seed is synthesized at the MODEL's grid (== the pty's). Record
                // it so the settle check below can tell whether the seed is still
                // exact once the pane's real bounds land. The pty's actual grid is
                // the ground truth; the view's grid is a fallback approximation.
                seedGrid = session.appliedGrid()
                    ?? { let d = tv.terminalDimensions; return (d.cols, d.rows) }()
                // Atomically seed from the model and subscribe (juancode-a2h.2): the
                // clean seed and the live stream partition with no gap, so a brand-new
                // session's boot burst can't be dropped between seed and subscribe.
                // `onBytes` fires on the session workQueue; the coalescer hops feeds
                // to the main thread in order (seed first, then live chunks).
                cancel = session.subscribeFromModelSeed { bytes in
                    coalescer.append(bytes)
                    heal.noteOutput()
                }
            } else {
                cancel = session.subscribeOutput(replay: true) { bytes in
                    coalescer.append(bytes)
                    heal.noteOutput()
                }
            }
            let session = self.session
            // A fullscreen / display / Space change, or coming back from a minimize or
            // app-switch, can re-lay-out the window without routing a frame change
            // through `sizeChanged` — leaving the pty at a stale (smaller) grid, so the
            // agent paints into a sub-rectangle with black margins until you reactivate.
            // Verify-then-repair on each such event: compare the pty's actual grid
            // (`TIOCGWINSZ` readback) to the view's and resize only on true drift — the
            // old unconditional rows-1/rows flap made every visible agent full-repaint
            // twice on every app activation, and a flap landing mid-stream is itself a
            // garble source (juancode-msnf). `didChangeScreen` covers dragging the
            // window to another monitor; `didChangeScreenParameters` covers resolution
            // changes and displays being (un)plugged. Capture only the weak view ref +
            // Sendable session — never `self` — so these `@Sendable` notification
            // closures stay race-free.
            for name in [NSApplication.didBecomeActiveNotification,
                         NSWindow.didDeminiaturizeNotification,
                         NSWindow.didChangeScreenNotification,
                         NSApplication.didChangeScreenParametersNotification] {
                activeObservers.append(NotificationCenter.default.addObserver(
                    forName: name, object: nil, queue: .main) { [tvRef] _ in
                    MainActor.assumeIsolated {
                        if name == NSApplication.didBecomeActiveNotification, let view = tvRef.view,
                           view.window?.isKeyWindow == true, !view.isHiddenOrHasHiddenAncestor {
                            session.reclaimGrid()
                        }
                        Self.resyncIfDrifted(tvRef.view, session)
                    }
                })
            }
            // The boot-time resync (slow CLI missing early SIGWINCHs) is now owned by
            // the server: `Session.reapplyGridWhenReady` re-asserts the desired grid
            // once the TUI settles (juancode-1th.3). This view only handles later
            // window relayouts (the reactivation nudge above) and manual `forceResync`.

            // The model seed above paints the correct current screen at the MODEL's
            // grid; the pane's real bounds may settle a beat later at a different one.
            // Once settled, decide whether the seed is still exact:
            //   - settled grid == seed grid: the seed already matches, do nothing
            //     (the common case now that `makeNSView` sizes the view for real
            //     bounds before seeding — the old unconditional nudge here forced a
            //     wasteful double repaint on every attach).
            //   - grids differ and the pty moved with the view: the resize that moved
            //     it was a genuine SIGWINCH — the CLI's full repaint replaces the seed.
            //   - grids differ but the pty already had the settled grid (resize
            //     deduped, no SIGWINCH): the mis-sized seed would stay on screen —
            //     the one case that still needs a forced re-layout.
            // Gated on alt-buffer so a plain shell (line-based, reflows correctly)
            // isn't nudged for nothing.
            let repaint = DispatchWorkItem { [weak self] in
                guard let self, let tv = self.view,
                      self.session.isRunning, tv.isAlternateScreen else { return }
                let t = tv.terminalDimensions
                guard let seed = self.seedGrid, seed != (t.cols, t.rows) else { return }
                if let applied = self.session.appliedGrid(),
                   applied.cols == t.cols, applied.rows == t.rows {
                    self.forceResync()
                }
            }
            replayRepaintWork = repaint
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120), execute: repaint)
        }

        /// The CLI's output settled after a grid apply. Repaint the view from the
        /// headless model — the model's grid only ever moves inside `Session.resize`, so
        /// it parsed every byte at the width the CLI emitted it for and its rows are the
        /// frame the CLI actually drew (juancode-8llo). If the CLI was streaming through
        /// the resize, first force one genuine SIGWINCH so it re-lays-out too, and delay
        /// the repaint past `nudgeResize`'s flap so the model is back at the real grid
        /// when the repaint is encoded. Static with Sendable-only captures so the heal's
        /// callback never has to hold this coordinator.
        @MainActor private static func fireHeal(_ action: ResizeHealAction,
                                                tv: TerminalView?,
                                                session: any LiveSession,
                                                coalescer: TerminalFeedCoalescer?) {
            guard let t = tv?.terminalDimensions, t.cols > 0, t.rows > 0 else { return }
            let g = (cols: t.cols, rows: t.rows)
            if action.sigwinch {
                nudgeResize(tv, session)
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(140)) {
                    MainActor.assumeIsolated {
                        repaintFromModel(session: session, matching: g, coalescer: coalescer)
                    }
                }
            } else if action.repaint {
                repaintFromModel(session: session, matching: g, coalescer: coalescer)
            }
        }

        /// Feed a clean repaint of the model's current screen into the view, in stream
        /// order — routed through the same coalescer as live output, and skipped when
        /// the model isn't at the view's grid (checked next to the encode, on the
        /// session workQueue). Carries no scrollback history, so it can't duplicate
        /// what the view already holds.
        @MainActor private static func repaintFromModel(session: any LiveSession,
                                                        matching grid: (cols: Int, rows: Int),
                                                        coalescer: TerminalFeedCoalescer?) {
            guard Config.useModelSeed, let coalescer else { return }
            session.repaintFromModel(matching: grid) { bytes in coalescer.append(bytes) }
        }

        /// Verify-then-repair: resize the pty to the view's grid only when the pty's
        /// actual grid (`TIOCGWINSZ` readback) genuinely drifted from it. The repair
        /// is a plain resize — a real size change from the CLI's point of view, so it
        /// re-lays-out — never a flap. Static with Sendable-only captures so it's
        /// safe to call from `@Sendable` notification closures.
        @MainActor private static func resyncIfDrifted(_ tv: TerminalView?, _ session: any LiveSession) {
            guard let t = tv?.terminalDimensions, t.cols > 0, t.rows > 0 else { return }
            guard let applied = session.appliedGrid(),
                  applied.cols != t.cols || applied.rows != t.rows else { return }
            resizeDebugLog.log("resyncIfDrifted pty=\(applied.cols)x\(applied.rows) view=\(t.cols)x\(t.rows)")
            session.resizeLocal(cols: t.cols, rows: t.rows)
        }

        /// Nudge the pty to the view's live grid: send `rows-1` then the real `rows` a
        /// beat later, so the agent observes a genuine size change and fully re-lays-out.
        /// A plain same-size SIGWINCH can be a no-op (Node CLIs only emit `resize` when
        /// the dimensions actually changed) — this is the escape hatch for "pty size is
        /// right but the rendered screen is stale", used by the manual resync (⌃⇧R) and
        /// the attach settle. Static with Sendable-only captures so it's safe to call
        /// from `@Sendable` closures.
        @MainActor private static func nudgeResize(_ tv: TerminalView?, _ session: any LiveSession) {
            guard let tv, case let t = tv.terminalDimensions, t.cols > 0, t.rows > 0 else { return }
            let cols = t.cols, rows = t.rows
            resizeDebugLog.log("nudgeResize FLAP cols=\(cols) rows=\(rows) alt=\(tv.isAlternateScreen)")
            session.resizeLocal(cols: cols, rows: rows > 2 ? rows - 1 : rows + 1)
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60)) {
                session.resizeLocal(cols: cols, rows: rows)
            }
        }

        /// Manual "recalculate geometry": re-measure the view's grid and force a genuine
        /// SIGWINCH so the agent's TUI fully re-lays-out. The escape hatch for a pane
        /// left mis-sized by a resize the automatic resync missed. `updateNSView` has
        /// already applied the current bounds by the time this runs.
        @MainActor func forceResync() {
            session.reclaimGrid()
            lastSent = nil
            Self.nudgeResize(view, session)
        }

        /// The host applied a grid for its real bounds (or a layout pass re-reported
        /// the current one). Push it to the pty NOW: the host already throttles and
        /// settles size changes (`TerminalHostView.requestSize`), so by the time a
        /// grid lands here the view has just reflowed to it — any delay before the
        /// ioctl is a window where the CLI paints at a stale width into the new grid
        /// (the resize-garbling bug, juancode-msnf). `sendResize` dedups repeats.
        func gridChanged(cols: Int, rows: Int) {
            guard cols > 0, rows > 0 else { return }
            sendResize(cols: cols, rows: rows)
        }

        /// Push a size to the pty, skipping no-op repeats. Also remember it as the
        /// size to spawn the *next* CLI at, so a freshly-opened session boots already
        /// matching the on-screen terminal instead of the tiny 80x24 default (which a
        /// fresh session would otherwise render its alt-screen at before any resize
        /// lands — the "opens short" bug).
        private func sendResize(cols: Int, rows: Int) {
            guard cols > 0, rows > 0 else { return }
            if remembersSize { TerminalGrid.remember(cols: cols, rows: rows) }
            if let last = lastSent, last.cols == cols, last.rows == rows {
                resizeDebugLog.log("sendResize DEDUP (no SIGWINCH) cols=\(cols) rows=\(rows)")
                return
            }
            resizeDebugLog.log("sendResize SEND SIGWINCH cols=\(cols) rows=\(rows)")
            // Only record the grid as sent when it actually reached the pty —
            // recording a failed resize (pty not up yet / ioctl refused) makes the
            // dedup swallow every retry at the same grid, leaving the CLI stuck at
            // its stale size until something else jiggles the layout.
            lastSent = session.resizeLocal(cols: cols, rows: rows) ? (cols, rows) : nil
            // A genuine SIGWINCH went out: arm the heal (juancode-8llo). A burst that
            // straddled this apply is now laid out for the old width, and the CLI won't
            // redraw rows it believes are already right — `fireHeal` repaints from the
            // model once the output quiets. Armed here rather than in `gridChanged` so a
            // layout pass that only re-reports the current grid (`reportStale`, deduped
            // above) doesn't schedule a repaint for nothing.
            heal?.arm()
        }

        func detach() {
            // This local view is going away — release the shared grid so a remote
            // viewer (web / phone) can take control of the pty size (juancode-1th.1).
            session.releaseGrid(owner: GridArbiter.localOwner)
            if let m = wheelMonitor { NSEvent.removeMonitor(m); wheelMonitor = nil }
            if let m = shiftEnterMonitor { NSEvent.removeMonitor(m); shiftEnterMonitor = nil }
            if let m = pathClickMonitor { NSEvent.removeMonitor(m); pathClickMonitor = nil }
            if let z = zoomObserver { NotificationCenter.default.removeObserver(z); zoomObserver = nil }
            activeObservers.forEach { NotificationCenter.default.removeObserver($0) }; activeObservers.removeAll()
            replayRepaintWork?.cancel(); replayRepaintWork = nil
            heal?.disarm(); heal = nil
            cancel?()
            cancel = nil
            // After the cancel: the model takes device-query duty back only once no
            // further chunk can reach this view.
            deviceQueries?()
            deviceQueries = nil
        }

        // MARK: TerminalViewDelegate

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            session.write(Array(data))
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            // SwiftTerm reflowed its grid (fired from the host's throttled frame
            // apply, or a font-zoom re-layout). Push the pty in lockstep; burst
            // suppression lives in `TerminalHostView.requestSize`, dedup in
            // `sendResize`.
            guard newCols > 0, newRows > 0 else { return }
            sendResize(cols: newCols, rows: newRows)
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            // SwiftTerm hands us OSC-8 / detected links on ⌘-click. Only real web/mail
            // URLs go to NSWorkspace — a bare `foo.ts:256` isn't openable and macOS
            // throws "The application can't be opened", so route path-like links to the
            // in-app editor instead.
            if let url = URL(string: link), let scheme = url.scheme?.lowercased(),
               ["http", "https", "mailto"].contains(scheme) {
                NSWorkspace.shared.open(url)
                return
            }
            var path = link
            if path.hasPrefix("file://"), let u = URL(string: link) { path = u.path }
            let parsed = TerminalPathLink.parse(in: path, preferColumn: 0)
            onOpenPath?(parsed?.path ?? path, parsed?.line)
        }
        func bell(source: TerminalView) { NSSound.beep() }
        func clipboardCopy(source: TerminalView, content: Data) {
            if let s = String(data: content, encoding: .utf8) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(s, forType: .string)
            }
        }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

/// Read-only terminal for an EXITED session: replays persisted scrollback so the
/// conversation history is visible, with no live pty behind it.
///
/// The scrollback MUST be parsed at the width it will be read at. It was recorded
/// by a TUI that positioned its own text, so feeding it at one width and then
/// resizing reflows lines that were never meant to reflow — the shredded,
/// overlapping paint you'd get after closing a session and landing on an exited
/// neighbor (the view used to be built at a hardcoded 800x600 and then stretched
/// to the pane). So: take the laid-out size from SwiftUI, build the terminal at
/// it, and on a width change rebuild from scratch rather than let SwiftTerm reflow
/// what's already on screen.
struct SwiftTermReplay: View {
    let scrollback: [UInt8]

    var body: some View {
        GeometryReader { proxy in
            SwiftTermReplayRepresentable(scrollback: scrollback, targetSize: proxy.size)
        }
    }
}

private struct SwiftTermReplayRepresentable: NSViewRepresentable {
    let scrollback: [UInt8]
    /// The exact size SwiftUI laid this view out at (from the wrapping GeometryReader).
    var targetSize: CGSize

    @MainActor final class Coordinator {
        var scrollback: [UInt8] = []
        /// The column count the current content was parsed at, so a resize only pays
        /// for a re-feed when the wrap width actually changed (a height change costs
        /// nothing — the same lines just scroll).
        var fedCols: Int?

        /// Parse the scrollback into `tv` at its current width, from a clean state.
        func refeed(_ tv: TerminalView) {
            let cols = tv.terminalDimensions.cols
            guard cols > 0 else { return }
            SwiftTermParse.locked {
                // RIS through the feed path, so it lands ahead of the scrollback in order.
                tv.resetToInitialState()
                if !scrollback.isEmpty { tv.feed(byteArray: scrollback[...]) }
            }
            fedCols = cols
            tv.needsDisplay = true
        }

        /// The host applied a new grid. Only a width change invalidates the parse.
        func gridChanged(cols: Int, tv: TerminalView) {
            guard cols > 0, cols != fedCols else { return }
            refeed(tv)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> TerminalHostView {
        // Build at the real laid-out size when SwiftUI already knows it, so the
        // first parse is already at the width it'll be read at.
        let size = targetSize.width > 1 && targetSize.height > 1
            ? targetSize : CGSize(width: 800, height: 600)
        let tv = CopyOnSelectTerminalView(frame: CGRect(origin: .zero, size: size))
        SwiftTermTheme.apply(to: tv)
        context.coordinator.scrollback = scrollback
        context.coordinator.refeed(tv)
        // No `onDrop`: an exited session is read-only. The host still gives it
        // correct resize behaviour.
        let host = TerminalHostView(terminal: tv)
        // Fires after the host actually applies a frame (its size changes are
        // throttled, so this is the only honest signal that the grid moved).
        host.onGrid = { [weak tv] cols, _ in
            guard let tv else { return }
            context.coordinator.gridChanged(cols: cols, tv: tv)
        }
        return host
    }

    func updateNSView(_ nsView: TerminalHostView, context: Context) {
        // A different session's scrollback landed in the same view (pane reuse):
        // re-parse from scratch rather than append to someone else's history.
        if context.coordinator.scrollback != scrollback {
            context.coordinator.scrollback = scrollback
            context.coordinator.refeed(nsView.terminal)
        }
        // Any width change lands back here via `onGrid`.
        nsView.applySize(targetSize)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TerminalHostView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.frame.width,
               height: proposal.height ?? nsView.frame.height)
    }
}
