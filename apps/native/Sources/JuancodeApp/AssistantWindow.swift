import AppKit
import SwiftUI

extension EnvironmentValues {
    /// Only explicit navigation out of the floating conversation should activate the app.
    @Entry var showJuancode: ShowJuancode?
}

struct ShowJuancode {
    weak var panel: AssistantWindow?
    let model: AppModel

    @MainActor func callAsFunction() {
        panel?.orderOut(nil)
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let window = model.hostWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
        }
    }
}

@MainActor
private func floatingAssistant(model: AppModel, oracle: OracleModel) -> AssistantWindow {
    struct Holder { @MainActor static var panel: AssistantWindow? }
    if let panel = Holder.panel { return panel }
    let panel = AssistantWindow(model: model, oracle: oracle)
    Holder.panel = panel
    return panel
}

@MainActor
func openFromGlobalShortcut(model: AppModel, oracle: OracleModel) {
    floatingAssistant(model: model, oracle: oracle).toggle()
}

@MainActor
func popOutAssistant(model: AppModel, oracle: OracleModel) {
    floatingAssistant(model: model, oracle: oracle).open()
}

final class AssistantWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    static let newChat = Notification.Name("juancode.assistantWindow.newChat")
    static let frameKey = "juancode.assistantWindowFrame"
    static let keepOnTopKey = "juancode.assistantWindowKeepOnTop"
    static let defaultSize = NSSize(width: 521, height: 620)
    static let minimumSize = NSSize(width: 440, height: 400)

    private let defaults: UserDefaults
    /// The size the owner chose; the compact state shows less of its height.
    private var chosen = AssistantWindow.defaultSize
    private var compactHeight: CGFloat?

    init(model: AppModel, oracle: OracleModel, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init(contentRect: CGRect(origin: .zero, size: Self.defaultSize),
                   styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        contentMinSize = Self.minimumSize
        title = "Assistant"
        applyKeepOnTop()
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        let host = NSHostingView(rootView: FloatingAssistant(panel: self)
            .environment(model).environment(oracle)
            .environment(\.showJuancode, ShowJuancode(panel: self, model: model)))
        host.sizingOptions = []
        contentView = host
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(remember), name: name, object: self)
        }
    }

    /// Floats above every other window, or orders like a normal one. On until the owner unpins it.
    var keepOnTop: Bool {
        get { defaults.object(forKey: Self.keepOnTopKey) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Self.keepOnTopKey)
            applyKeepOnTop()
        }
    }

    private func applyKeepOnTop() {
        isFloatingPanel = keepOnTop
        level = keepOnTop ? .floating : .normal
    }

    /// Persists the full-size frame, keeping the chosen height while compact.
    @objc private func remember() {
        guard isVisible else { return }
        if compactHeight == nil { chosen = frame.size } else { chosen.width = frame.width }
        defaults.set(NSStringFromRect(CGRect(x: frame.minX, y: frame.maxY - chosen.height,
                                             width: chosen.width, height: chosen.height)), forKey: Self.frameKey)
    }

    /// The saved frame while its header can still be reached on some screen, else the same size
    /// centred on `fallback`.
    static func placement(saved: CGRect?, screens: [CGRect], fallback: CGRect) -> CGRect {
        var size = saved?.size ?? defaultSize
        size = NSSize(width: max(size.width, minimumSize.width), height: max(size.height, minimumSize.height))
        if let saved {
            let kept = CGRect(x: saved.minX, y: saved.maxY - size.height, width: size.width, height: size.height)
            let header = CGRect(x: kept.minX, y: kept.maxY - 55, width: kept.width, height: 55)
            if screens.contains(where: { let seen = $0.intersection(header); return seen.width >= 100 && seen.height >= 20 }) {
                return kept
            }
        }
        size = NSSize(width: min(size.width, fallback.width), height: min(size.height, fallback.height))
        return CGRect(x: fallback.midX - size.width / 2, y: fallback.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    /// The compact state takes its content's height, any other the chosen one; the top edge stays.
    func fit(compactHeight height: CGFloat?) {
        let expanding = compactHeight != nil && height == nil
        compactHeight = height
        contentMinSize = NSSize(width: Self.minimumSize.width, height: height ?? Self.minimumSize.height)
        contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: height ?? .greatestFiniteMagnitude)
        let target = height ?? chosen.height
        guard target != frame.height else { return }
        var y = frame.maxY - target
        if expanding, let area = screen?.visibleFrame { y = max(y, area.minY) }
        setFrame(CGRect(x: frame.minX, y: y, width: frame.width, height: target), display: true)
    }

    func toggle() {
        // Unpinned, a showing window can be buried: the shortcut raises it unless it has the keyboard.
        if isVisible && (keepOnTop || isKeyWindow) { cancelOperation(nil) } else { open() }
    }

    /// Opens where it was left; a window already showing stays where it is.
    func open() {
        if !isVisible, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            var target = Self.placement(saved: defaults.string(forKey: Self.frameKey).map(NSRectFromString),
                                        screens: NSScreen.screens.map(\.visibleFrame), fallback: screen.visibleFrame)
            chosen = target.size
            if let compactHeight {
                target = CGRect(x: target.minX, y: target.maxY - compactHeight, width: target.width, height: compactHeight)
            }
            setFrame(target, display: false)
        }
        makeKeyAndOrderFront(nil)
        // At normal level, ordering front alone stays behind the active app when juancode is not it.
        orderFrontRegardless()
    }

    override func cancelOperation(_ sender: Any?) { orderOut(nil) }

    override func sendEvent(_ event: NSEvent) {
        // Escape in the field editor normally cancels editing and can revert the draft.
        if event.type == .keyDown, event.keyCode == 53, attachedSheet == nil,
           (firstResponder as? NSTextView)?.hasMarkedText() != true {
            cancelOperation(nil)
            return
        }
        // The menu only sees Ctrl-Space while juancode is active; this panel can be key without that.
        // Read fresh so a rebinding applies.
        if event.type == .keyDown, !event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
           Shortcuts().action(matching: event) == .oracle {
            cancelOperation(nil)
            return
        }
        if startsNewChat(event) { return }
        super.sendEvent(event)
    }

    /// Command chords arrive here first, ahead of the main menu's New Session item.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        startsNewChat(event) || super.performKeyEquivalent(with: event)
    }

    private func startsNewChat(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, attachedSheet == nil,
              !event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              Shortcuts().action(matching: event) == .newSessionSameProject else { return false }
        if !event.isARepeat { NotificationCenter.default.post(name: Self.newChat, object: self) }
        return true
    }
}

/// Empty header space moves the window: the hosting view otherwise keeps the mouse-down.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {}

    final class Handle: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
}

private struct FloatingAssistant: View {
    weak var panel: AssistantWindow?
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @Environment(\.showJuancode) private var showJuancode
    @State private var listing = false
    @State private var keepOnTop: Bool

    init(panel: AssistantWindow) {
        self.panel = panel
        _keepOnTop = State(initialValue: panel.keepOnTop)
    }

    var body: some View {
        let chat = oracle.conversation
        let compact = !listing && chat.sessionId == nil && chat.pending.isEmpty && chat.state != .waking
        VStack(spacing: 0) {
            AssistantPanelHeader(listing: $listing, keepOnTop: Binding(
                get: { keepOnTop }, set: { keepOnTop = $0; panel?.keepOnTop = $0 })) { panel?.cancelOperation(nil) }
            Rectangle().fill(WorkspaceTheme.raised).frame(height: 1)
            if listing {
                AssistantConversationList(assistant: oracle.assistant) { listing = false } onBrief: {
                    listing = false
                    showJuancode?(); oracle.showAssistant(.brief)
                }
            } else if compact {
                Text("What can I help with?").font(.system(size: 20, weight: .semibold))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.top, 20)
            } else {
                AssistantMessages().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !listing { AssistantFooter() }
            if compact {
                HStack {
                    Button("Daily brief  ›") { showJuancode?(); oracle.showAssistant(.brief) }
                        .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.focus).clickCursor()
                    Spacer()
                    Text("Esc to hide").foregroundStyle(WorkspaceTheme.secondary)
                }.font(.system(size: 13)).padding(.horizontal, 22).padding(.bottom, 18)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: compact ? nil : .infinity)
        .fixedSize(horizontal: false, vertical: compact)
        .background(WorkspaceTheme.panel)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(WorkspaceTheme.border))
        .preferredColorScheme(model.themePreference.colorScheme)
        .onGeometryChange(for: CGFloat?.self) { compact ? $0.size.height : nil } action: { panel?.fit(compactHeight: $0) }
        .onReceive(NotificationCenter.default.publisher(for: AssistantWindow.newChat)) { note in
            guard let panel, note.object as? AssistantWindow === panel else { return }
            oracle.startNewConversation()
            listing = false
        }
    }
}
