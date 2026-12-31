import AppKit
import SwiftUI
import JuancodeClient

// Pop out (juancode-l4im.25): the map session panel moves a session's live terminal into
// its own window. A session grid has exactly one visible surface at a time: the popped-out
// window, Answer all sheet, or the map panel. Popping out never spawns or reattaches a pty; it only moves which `GhosttyLive` is mounted and visible.

/// The sessions popped out into their own windows, one window each.
@MainActor @Observable
final class SessionPopOuts: NSObject, NSWindowDelegate {
    private(set) var poppedOut: Set<String> = []
    enum Owner { case map, answerAll, popOut }
    var answerAllSession: String?

    func owner(of id: String) -> Owner {
        if poppedOut.contains(id) { return .popOut }
        return answerAllSession == id ? .answerAll : .map
    }

    @ObservationIgnored private var windows: [String: NSWindow] = [:]

    /// Moves the session into its window, made by `make` the first time; a second call
    /// only brings that window forward.
    func popOut(_ sessionId: String, make: () -> NSWindow) {
        guard owner(of: sessionId) != .answerAll else { return }
        let window = windows[sessionId] ?? make()
        if windows[sessionId] == nil {
            LocalAnalytics.track("sessionAction.popOut", sessionId: sessionId)
            window.isReleasedWhenClosed = false
            window.delegate = self
            windows[sessionId] = window
            poppedOut.insert(sessionId)
        }
        window.makeKeyAndOrderFront(nil)
    }

    func show(_ sessionId: String) { windows[sessionId]?.makeKeyAndOrderFront(nil) }

    /// Closes the window, which hands the terminal back (`windowWillClose`).
    func bringBack(_ sessionId: String) {
        if let window = windows[sessionId] { window.close() } else { poppedOut.remove(sessionId) }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = windows.first(where: { $0.value === window })?.key else { return }
        windows[id] = nil
        window.delegate = nil
        poppedOut.remove(id)
    }

    /// The real window: the session's live terminal and nothing else.
    static func window(for sessionId: String, title: String, model: AppModel) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 620),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = title
        window.contentView = NSHostingView(rootView: SessionPopOutView(sessionId: sessionId).environment(model).opensLinksExternally())
        window.contentMinSize = NSSize(width: 420, height: 260)
        window.center()
        return window
    }
}

/// The popped-out window's content.
private struct SessionPopOutView: View {
    @Environment(AppModel.self) private var model
    let sessionId: String

    var body: some View {
        Group {
            if let session = model.liveSession(sessionId) {
                // remembersSize false: the window's grid is not the main panes' spawn size.
                MapLiveTerminal(session: session, sessionId: sessionId, focusToken: 0)
                    // A reactivation mints a new live session behind the same id: a new surface.
                    .id(ObjectIdentifier(session))
            } else {
                VStack(spacing: 10) {
                    Text("This session is not running.").font(.system(size: 12)).foregroundStyle(.secondary)
                    Button("Bring back") { model.sessionPopOuts.bringBack(sessionId) }.controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 420, minHeight: 260)
        .preferredColorScheme(model.themePreference.colorScheme)
    }
}

/// Where a popped-out session's terminal was: says so, and brings it back.
struct PoppedOutPlaceholder: View {
    @Environment(AppModel.self) private var model
    let sessionId: String

    var body: some View {
        VStack(spacing: 10) {
            if model.sessionPopOuts.owner(of: sessionId) == .answerAll {
                Text("This terminal is in Answer all.").font(.system(size: 12)).foregroundStyle(.secondary)
            } else {
                Text("This terminal is in its own window.").font(.system(size: 12)).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button("Show window") { model.sessionPopOuts.show(sessionId) }
                    Button("Bring back") { model.sessionPopOuts.bringBack(sessionId) }
                }
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.25))
    }
}
