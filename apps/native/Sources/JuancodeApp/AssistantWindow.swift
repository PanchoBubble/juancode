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

/// In juancode the shortcuts toggle the docked panel. The floating window is for other apps,
/// and the shortcut still closes it when it has the keyboard (popped out).
@MainActor
func openFromGlobalShortcut(model: AppModel, oracle: OracleModel, appActive: Bool = NSApp.isActive) {
    guard appActive, !(NSApp.keyWindow is AssistantWindow) else {
        floatingAssistant(model: model, oracle: oracle).toggle()
        return
    }
    if model.showingAgentMap, !model.chainCoversMap, !model.showingDiffReview, model.agentMapActivePanel == .assistant {
        model.agentMap(.assistant) // already on screen: closes it
    } else {
        ShowJuancode(model: model)() // the main window may be closed or minimized
        oracle.showAssistant()
        oracle.conversation.draft.focus()
    }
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
    private static let frameShowChatsKey = "juancode.assistantWindowFrameShowChats"
    static let defaultSize = NSSize(width: AgentMapPanelWidth.peekWidth + AssistantLayout.sidebarWidth, height: 620)
    static let minimumSize = NSSize(width: AssistantLayout.minimumChatWidth, height: 400)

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
            .environment(model).environment(oracle).defaultAppStorage(defaults)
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

    private var showChats: Bool { defaults.object(forKey: AssistantLayout.showChatsKey) as? Bool ?? true }

    /// Persists the full-size frame, keeping the chosen height while compact.
    @objc private func remember() {
        guard isVisible else { return }
        if compactHeight == nil { chosen = frame.size } else { chosen.width = frame.width }
        // A deliberate narrow resize must survive reopening, unlike a pre-sidebar frame.
        defaults.set(showChats, forKey: Self.frameShowChatsKey)
        defaults.set(NSStringFromRect(CGRect(x: frame.minX, y: frame.maxY - chosen.height,
                                             width: chosen.width, height: chosen.height)), forKey: Self.frameKey)
    }

    /// Legacy frames below the threshold had no room for history. Grow those once.
    static func placement(saved: CGRect?, screens: [CGRect], fallback: CGRect,
                          showChats: Bool = true, savedShowChats: Bool? = nil) -> CGRect {
        var size = saved?.size ?? defaultSize
        size.width = max(size.width, minimumSize.width)
        size.height = max(size.height, minimumSize.height)
        let hadSidebar = savedShowChats ?? (saved == nil || size.width >= AssistantLayout.sidebarThreshold)
        if showChats != hadSidebar {
            size.width = AssistantLayout.changingSidebar(size.width, show: showChats)
        }
        if let saved {
            let header = CGRect(x: saved.minX, y: saved.maxY - 55, width: saved.width, height: 55)
            if let area = screens.first(where: {
                let seen = $0.intersection(header)
                return seen.width >= 100 && seen.height >= 20
            }) {
                size.width = min(size.width, area.width)
                size.height = min(size.height, area.height)
                return CGRect(x: min(max(saved.minX, area.minX), area.maxX - size.width),
                              y: min(max(saved.maxY - size.height, area.minY), area.maxY - size.height),
                              width: size.width, height: size.height)
            }
        }
        size = NSSize(width: min(size.width, fallback.width), height: min(size.height, fallback.height))
        return CGRect(x: fallback.midX - size.width / 2, y: fallback.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    func resizeSidebar(show: Bool) {
        guard isVisible, let area = screen?.visibleFrame else { return }
        let width = min(AssistantLayout.changingSidebar(frame.width, show: show), area.width)
        let x = min(max(frame.minX, area.minX), area.maxX - width)
        setFrame(CGRect(x: x, y: frame.minY, width: width, height: frame.height), display: true)
        remember()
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
                                        screens: NSScreen.screens.map(\.visibleFrame), fallback: screen.visibleFrame,
                                        showChats: showChats, savedShowChats: defaults.object(forKey: Self.frameShowChatsKey) as? Bool)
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
    @State private var keepOnTop: Bool
    @State private var visible = false

    init(panel: AssistantWindow) {
        self.panel = panel
        _keepOnTop = State(initialValue: panel.keepOnTop)
    }

    var body: some View {
        BriefChatView(assistant: oracle.assistant, visible: visible, keepOnTop: Binding(
            get: { keepOnTop }, set: { keepOnTop = $0; panel?.keepOnTop = $0 }),
            close: { panel?.cancelOperation(nil) })
            .onAppear { visible = panel?.occlusionState.contains(.visible) == true }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification, object: panel)) { _ in
                visible = panel?.occlusionState.contains(.visible) == true
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(WorkspaceTheme.border))
            .preferredColorScheme(model.themePreference.colorScheme)
    }
}
