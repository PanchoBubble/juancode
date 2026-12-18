import SwiftUI
import AppKit
import JuancodeCore

extension View {
    /// Rendered links (Markdown, `Text` with `.link`) open in the default app. SwiftUI's own
    /// `.systemAction` opens nothing from this process (juancode-n0k0), so each window root sets this.
    func opensLinksExternally() -> some View {
        environment(\.openURL, OpenURLAction { NSWorkspace.shared.open($0) ? .handled : .discarded })
    }

    /// Return sends from a multiline composer. Shift-Return edits the draft in place.
    /// Launch forms can require Command-Return by passing `onReturn: false`.
    func multilineSubmit(onReturn: Bool = true, _ submit: @escaping () -> Void) -> some View {
        // "\u{3}" is the keypad Enter key's character.
        onKeyPress(keys: [.return, KeyEquivalent("\u{3}")], phases: .down) { press in
            handleMultilineReturn(press.modifiers, editor: NSApp.keyWindow?.firstResponder as? NSTextView,
                                  onReturn: onReturn, submit: submit)
        }
    }

    /// Web-like affordance for a clickable control: the pointing-hand cursor on
    /// hover **and** a subtle background highlight so the control visibly reacts
    /// (macOS gives plain buttons neither by default). The highlight is drawn as a
    /// negative-inset background, so it extends slightly beyond the label without
    /// changing the control's layout footprint — safe to drop onto any existing
    /// button. Applied app-wide via the many `.clickCursor()` call sites.
    func clickCursor() -> some View {
        modifier(ClickCursorModifier())
    }

    /// Apply to a `.popover`'s root content so its first click isn't swallowed by
    /// window activation (juancode-7kc). See `PopoverFirstClickFix`.
    /// `survivesAppSwitch`: keep the popover open (and key again) across switching to
    /// another app and back; a transient popover closes on deactivation (juancode-60om).
    /// Composition popovers can require explicit dismissal to survive modal interruptions.
    func fixesPopoverFirstClick(survivesAppSwitch: Bool = false, requiresExplicitDismissal: Bool = false) -> some View {
        background(PopoverFirstClickFix(survivesAppSwitch: survivesAppSwitch,
                                        requiresExplicitDismissal: requiresExplicitDismissal))
    }

    /// Browser-tab-style middle click (the wheel button) on a row or tab chip. See
    /// `MiddleClickCatcher` for why this needs AppKit. `enabled: false` leaves the
    /// wheel button inert without changing the view's type.
    func onMiddleClick(enabled: Bool = true, perform action: @escaping () -> Void) -> some View {
        overlay(MiddleClickCatcher(action: enabled ? action : nil))
    }

    /// Pointing-hand cursor only (no highlight) — for larger custom hit areas where
    /// a background chip would look wrong (e.g. the terminal-drop zone).
    ///
    /// Uses the `onHover` + `NSCursor` push/pop method rather than `pointerStyle(.link)`:
    /// `pointerStyle` does not reliably propagate to buttons hosted inside a
    /// `NavigationSplitView` toolbar (AppKit `NSToolbar`), so the pointer went missing on
    /// the sidebar toolbar icons even though their hover highlight (also `onHover`-driven)
    /// showed. The push/pop approach works in every context, toolbar included.
    ///
    /// Set on every move, not pushed once on enter: inside a scroll view AppKit resets
    /// the cursor to the arrow on the next mouse move, so a one-shot push only lasted
    /// until the pointer moved again.
    func pointerCursor() -> some View {
        pointerCursor(enabled: true)
    }

    /// `pointerCursor()` when `enabled`, without changing the view's type.
    func pointerCursor(enabled: Bool) -> some View {
        onContinuousHover { phase in
            guard enabled else { return }
            switch phase {
            case .active: NSCursor.pointingHand.set()
            case .ended: NSCursor.arrow.set()
            }
        }
    }
}

@MainActor
func handleMultilineReturn(_ modifiers: EventModifiers, editor: NSTextView?, onReturn: Bool,
                           submit: () -> Void) -> KeyPress.Result {
    guard let editor, !editor.hasMarkedText() else { return .ignored }
    switch modifiers.intersection([.shift, .command, .option, .control]) {
    case .command: submit()
    case [] where onReturn: submit()
    case [], .shift, .option: editor.insertNewlineIgnoringFieldEditor(nil)
    default: return .ignored
    }
    return .handled
}

/// Selection + hover background for a row: a full-width, square fill when selected,
/// a faint fill on hover otherwise.
struct SelectableRowBackground: ViewModifier {
    let selected: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(
                Rectangle()
                    .fill(selected ? Color.appSelection : Color.primary.opacity(hovering ? 0.06 : 0))
                    .allowsHitTesting(false)
            )
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.10), value: hovering)
    }
}

/// Turns off the native selection drawing of the `NSTableView` behind a SwiftUI
/// `List`, so rows can paint their own (full-width) selection. Place it in any
/// row's background; it finds the table by walking up from there.
struct NativeListSelectionSuppressor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Finder() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Finder: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // Deferred: this can run while the table is mid-update.
            DispatchQueue.main.async { [weak self] in
                var v = self?.superview
                while let cur = v, !(cur is NSTableView) { v = cur.superview }
                if let table = v as? NSTableView, table.selectionHighlightStyle != .none {
                    table.selectionHighlightStyle = .none
                }
            }
        }
    }
}

private struct ClickCursorModifier: ViewModifier {
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.10 : 0))
                    .padding(-3) // extend the chip beyond the label; no layout shift
                    .allowsHitTesting(false)
            )
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .pointerCursor()
            .animation(.easeOut(duration: 0.10), value: hovering)
    }
}

// MARK: - Middle click (wheel button)

/// Transparent AppKit overlay that turns a middle click into a closure call.
///
/// SwiftUI has no gesture for the wheel button — `onTapGesture` and friends only ever
/// see the primary button — so the event has to be caught in AppKit. The catcher takes
/// part in hit-testing **only** while the event being routed is an other-mouse one, so
/// left clicks, drags, hovers and the row's context menu all keep falling straight
/// through to the SwiftUI content underneath (an unconditional overlay would swallow
/// the row's own tap-to-select).
///
/// Fires on mouse *up* inside the view, the way a browser tab does: press the wheel
/// button, drag off the row, release, and nothing happens.
private struct MiddleClickCatcher: NSViewRepresentable {
    /// Nil disables the catcher entirely — it then never claims a hit test, so a row
    /// with nothing to close behaves exactly as it did before.
    let action: (() -> Void)?

    func makeNSView(context: Context) -> NSView { CatcherView(action: action) }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? CatcherView)?.action = action
    }

    private final class CatcherView: NSView {
        var action: (() -> Void)?

        init(action: (() -> Void)?) {
            self.action = action
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used from a nib") }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard action != nil, NSApp.currentEvent?.type == .otherMouseDown else { return nil }
            return super.hitTest(point)
        }

        /// Claiming the down event (by not passing it up the responder chain) is what
        /// makes AppKit deliver the matching up event here — mouse-up isn't hit-tested,
        /// it goes to whichever view took the down.
        override func otherMouseDown(with event: NSEvent) {
            guard event.buttonNumber == 2 else { super.otherMouseDown(with: event); return }
        }

        override func otherMouseUp(with event: NSEvent) {
            guard event.buttonNumber == 2 else { super.otherMouseUp(with: event); return }
            guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            action?()
        }
    }
}

// MARK: - Popover first-click fix (juancode-7kc)

/// A SwiftUI `.popover` renders in its own child `NSWindow` that isn't key when it
/// first appears, so on macOS the first click inside it is swallowed to make that
/// window key — the button's action only fires on the *second* click, and until
/// then SwiftUI draws its controls in the inactive-window gray that reads as
/// disabled. Dropping this zero-size, invisible view into the popover content (via
/// `.fixesPopoverFirstClick()`) makes the popover window key, so the very first
/// click on a control registers and the controls paint active.
struct PopoverFirstClickFix: NSViewRepresentable {
    var survivesAppSwitch = false
    var requiresExplicitDismissal = false

    func makeNSView(context: Context) -> NSView {
        let view = KeyOnAttachView()
        view.survivesAppSwitch = survivesAppSwitch
        view.requiresExplicitDismissal = requiresExplicitDismissal
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? KeyOnAttachView)?.claimKey()
    }

    final class KeyOnAttachView: NSView {
        var survivesAppSwitch = false
        var requiresExplicitDismissal = false
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            if survivesAppSwitch || requiresExplicitDismissal, window != nil { observeAppSwitch() }
            claimKey()
        }

        /// SwiftUI's `.popover` is a `.transient` NSPopover, which AppKit closes when the app
        /// deactivates; the main window then takes Return (map / sidebar open a session).
        /// `.semitransient` still closes on a click elsewhere in the app's window, not on
        /// an app switch. There is no public way from the content to its NSPopover, so
        /// catch it showing and match it by window.
        private func observeAppSwitch() {
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSPopover.didShowNotification, object: nil,
                                                queue: .main) { [weak self] note in
                guard let popover = note.object as? NSPopover, let window = self?.window,
                      popover.contentViewController?.view.window === window else { return }
                // Composition must survive clicks in other windows, including modal panels.
                popover.behavior = self?.requiresExplicitDismissal == true ? .applicationDefined : .semitransient
            })
            // Back in the app: the main window became key; hand keys back to the popover.
            observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                queue: .main) { [weak self] _ in self?.claimKey() })
        }

        /// `makeKey()` is a no-op on a window that isn't on screen yet, and the
        /// popover's panel is usually still being ordered in when its content is
        /// attached — so the single attach-time call was silently dropped and the
        /// two-click behaviour came back. Ask again on the next runloop turn (and
        /// on every SwiftUI update while the popover is open) until it sticks.
        func claimKey() {
            guard let window, !window.isKeyWindow else { return }
            window.makeKey()
            DispatchQueue.main.async { [weak self] in
                guard let window = self?.window, !window.isKeyWindow else { return }
                window.makeKey()
            }
        }
    }
}

// MARK: - Screen-size-proportional panel defaults

/// Screen-size-proportional default panel widths. Each panel's width is a
/// fraction of the window, clamped to a band — the band's `max` caps the *auto*
/// default only; the user can still drag past it (up to the panel's own drag
/// max). Used only while the panel's width key has never been written: the first
/// manual drag persists via @AppStorage and wins from then on ("manual wins").
enum PanelAutoSize {
    static func width(window: CGFloat, fraction: CGFloat,
                      min lo: CGFloat, max hi: CGFloat) -> CGFloat {
        guard window > 0 else { return lo }
        return Swift.min(hi, Swift.max(lo, window * fraction))
    }
}

// MARK: - Resize handle (juancode-n9y)

/// A shared, wide grip for rail headers and their resize boundaries.
struct DragGripDots: View {
    var body: some View {
        HStack(spacing: 10) {
            ForEach(0..<3) { _ in
                Circle().frame(width: 3, height: 3)
            }
        }
        .foregroundStyle(.secondary)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A draggable splitter with a genuinely usable hit area and clear hover feedback —
/// the thin 1pt dividers were nearly impossible to grab. The visible line is thin
/// at rest and thickens + brightens to the accent colour while hovered or dragged,
/// but the actual draggable zone is `hit` points wide regardless.
///
/// `axis: .vertical` is a vertical bar resized horizontally; `.horizontal` is a
/// horizontal bar resized vertically. The clamped size is written through `value`.
/// `invert` (default true) flips the drag direction for a handle sitting on the
/// near edge of the pane it resizes (drag toward the pane shrinks it).
struct DragResizeHandle: View {
    enum Axis { case vertical, horizontal }
    let axis: Axis
    @Binding var value: Double
    let min: Double
    let max: Double
    var invert: Bool = true
    /// When true, the bound `value` is written only on drag *end* — during the drag a
    /// bright guide line previews where the edge will land, but nothing resizes yet.
    /// Use for panes hosting a live terminal: the CLI's full-screen TUI repaints on
    /// every intermediate width, so a live drag garbles it; committing once on release
    /// yields a single clean repaint instead.
    var previewOnly: Bool = false
    /// The rail places its grip just inside the following header. Draw it here
    /// too because this handle owns the pointer over that header's top edge.
    var showsRailGrip: Bool = false

    /// Width/height of the invisible grab zone.
    private let hit: CGFloat = 14
    @State private var hovering = false
    @State private var dragging = false
    /// `value` at the moment the drag began. `DragGesture.translation` is cumulative
    /// from the gesture start, so we apply it against this fixed anchor — adding it to
    /// the live (already-updated) `value` each frame compounds the translation and the
    /// size runs away to a clamp edge (the Oracle dock collapsing to its min width).
    @State private var dragStart: Double?
    /// In `previewOnly` mode, the live target while a drag is in flight; committed to
    /// `value` on release. Nil when not previewing.
    @State private var preview: Double?

    var body: some View {
        let active = hovering || dragging
        let lineColor = active ? Color.accentColor.opacity(0.9) : Color.secondary.opacity(0.22)
        let thickness: CGFloat = active ? 3 : 1
        ZStack {
            Color.clear
            line(color: lineColor, thickness: thickness)
            if let target = preview {
                // Bright guide at the release target — the only thing that moves while
                // a previewOnly drag is in flight (the pane itself stays put).
                line(color: .accentColor, thickness: 3)
                    .offset(x: axis == .vertical ? guideOffset(target) : 0,
                            y: axis == .horizontal ? guideOffset(target) : 0)
            }
        }
        .frame(width: axis == .vertical ? hit : nil,
               height: axis == .horizontal ? hit : nil)
        .overlay {
            if showsRailGrip && active {
                DragGripDots()
                    .offset(y: 4.5)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onHover { h in
            hovering = h
            if h {
                (axis == .vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
            } else if !dragging {
                NSCursor.pop()
            }
        }
        .gesture(
            // Measure in the global space: a live-resize handle (e.g. the project
            // sessions box) sits below the pane it grows, so relayout pushes the
            // handle itself under the cursor mid-drag. In `.local` space that view
            // movement feeds back into `translation` and the drag jitters; `.global`
            // is anchored to the screen and is unaffected. Identical to `.local` for
            // the preview handles, whose panes stay put during the drag.
            DragGesture(coordinateSpace: .global)
                .onChanged { v in
                    dragging = true
                    let start = dragStart ?? value
                    if dragStart == nil { dragStart = value }
                    let delta = axis == .vertical ? v.translation.width : v.translation.height
                    let signed = invert ? -delta : delta
                    let next = Swift.min(max, Swift.max(min, start + signed))
                    if previewOnly { preview = next } else { value = next }
                }
                .onEnded { _ in
                    if previewOnly, let target = preview {
                        // Committing the previewed size reflows any live terminal
                        // in one jump — mark it a layout transition so the pty gets
                        // one settled grid + a forced repaint instead of the raw
                        // relayout burst (juancode-1th.2).
                        LayoutTransitionGate.shared.begin()
                        value = target
                    }
                    preview = nil
                    dragging = false
                    dragStart = nil
                    if !hovering { NSCursor.pop() }
                }
        )
        .animation(.easeOut(duration: 0.10), value: active)
    }

    /// Point offset of the preview guide from the resting edge, given a target value.
    /// An `invert` handle (e.g. the Oracle's left edge) moves opposite to the value.
    private func guideOffset(_ target: Double) -> CGFloat {
        CGFloat((invert ? -1 : 1) * (target - value))
    }

    @ViewBuilder private func line(color: Color, thickness: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: thickness / 2)
            .fill(color)
            .frame(width: axis == .vertical ? thickness : nil,
                   height: axis == .horizontal ? thickness : nil)
    }
}
