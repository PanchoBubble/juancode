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

    init(model: AppModel, oracle: OracleModel) {
        super.init(contentRect: CGRect(x: 0, y: 0, width: 521, height: 620),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Assistant"
        level = .floating
        isFloatingPanel = true
        isMovableByWindowBackground = true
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
    }

    func toggle() {
        if isVisible { cancelOperation(nil) } else { open() }
    }

    /// Centres on the pointer's screen; a window already showing stays where it is.
    func open() {
        if !isVisible, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let area = screen.visibleFrame
            setFrameOrigin(NSPoint(x: area.midX - frame.width / 2, y: area.midY - frame.height / 2))
        }
        makeKeyAndOrderFront(nil)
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
        super.sendEvent(event)
    }
}

private struct FloatingAssistant: View {
    weak var panel: AssistantWindow?
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @Environment(\.showJuancode) private var showJuancode
    @State private var listing = false

    var body: some View {
        let chat = oracle.conversation
        let compact = !listing && chat.sessionId == nil && chat.pending.isEmpty && chat.state != .waking
        VStack(spacing: 0) {
            AssistantPanelHeader(listing: $listing) { panel?.cancelOperation(nil) }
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
        .frame(width: 521, height: compact ? nil : 620)
        .fixedSize(horizontal: false, vertical: compact)
        .background(WorkspaceTheme.panel)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(WorkspaceTheme.border))
        .preferredColorScheme(model.themePreference.colorScheme)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            guard let panel, height != panel.frame.height else { return }
            panel.setFrame(panel.frame.insetBy(dx: 0, dy: (panel.frame.height - height) / 2), display: true)
        }
    }
}
