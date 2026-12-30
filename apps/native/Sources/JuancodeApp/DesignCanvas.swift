import AppKit
import JuancodeCore
import SwiftUI

// The live design canvas in the Designs viewer (juancode-wq6i.12), behind a switch: OpenPencil's
// editor on the open doc, where agents' edits appear as they happen and the owner edits by hand.
// The picture view stays the default, and the fallback whenever the canvas page is not there.

/// "Pictures | Live canvas", remembered across launches, and why the canvas cannot be used.
struct DesignCanvasSwitch: View {
    static let key = "designs.liveCanvas"
    @AppStorage(DesignCanvasSwitch.key) private var live = false
    @Environment(AppModel.self) private var model

    var body: some View {
        let problem = model.designs.canvasProblem
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                option("Pictures", on: !live || problem != nil) { live = false }
                    .help("A picture of each frame; click it to pin a comment")
                option("Live canvas", on: live && problem == nil) { live = true }
                    .disabled(problem != nil)
                    .help(problem ?? "Edit the design by hand and watch agents' edits as they happen")
                if let problem {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(WorkspaceTheme.attention)
                        .help(problem).accessibilityLabel(problem)
                }
            }
        }
        .task(id: model.designs.streaming) { await model.designs.checkCanvas() }
    }

    private func option(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        WorkspaceButton(role: on ? .selected : .secondary, action: action) { Text(title).lineLimit(1) }
            .accessibilityAddTraits(on ? .isSelected : [])
    }
}

extension DesignCanvasMarks {
    /// The picture view's pins and threads, as the page draws them.
    static func of(frames: [String], pins: [DesignPinRef], threads: [(number: Int, thread: DesignFrameThread)],
                   selected: String) -> DesignCanvasMarks {
        func mark(_ id: String, _ frame: String, _ label: String, _ state: String, _ title: String,
                  _ r: DesignRegion) -> DesignCanvasMark {
            DesignCanvasMark(id: id, frame: frame, label: label, state: state, title: title,
                             x: r.x, y: r.y, width: r.width, height: r.height)
        }
        return DesignCanvasMarks(
            frames: frames,
            marks: pins.map { mark($0.id, $0.pin.frameId, "\($0.number)", $0.state, $0.pin.text, $0.pin.region) }
                + threads.map { number, t in
                    mark(t.comment.id, t.frame.id, "\(number)", "comment",
                         "\(t.comment.author): \(t.comment.text)", t.comment.region)
                },
            selected: selected)
    }
}

/// The canvas over the open doc. One web view per doc; it goes away with the view.
struct DesignCanvasPane: View {
    let base: URL
    let doc: String
    let frame: String
    let component: DesignComponentFocus?
    let touch: DesignCanvasTouch?
    /// Bumped to fit the design (⌘0).
    let fit: Int
    let marks: DesignCanvasMarks
    let onEvent: (DesignCanvasEvent) -> Void
    @State private var problem: String?

    var body: some View {
        DesignCanvasView(base: base, doc: doc, frame: frame, component: component, touch: touch, fit: fit,
                         marks: marks, onEvent: onEvent) { problem = $0 }
            .id(doc)
            .overlay {
                if let problem {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(WorkspaceTheme.attention)
                        Text(problem).multilineTextAlignment(.center)
                    }
                    .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.text)
                    .padding(20).frame(maxWidth: 420)
                    .background(RoundedRectangle(cornerRadius: 10).fill(WorkspaceTheme.raised))
                }
            }
    }
}

private struct DesignCanvasView: NSViewRepresentable {
    let base: URL
    let doc: String
    let frame: String
    let component: DesignComponentFocus?
    let touch: DesignCanvasTouch?
    let fit: Int
    let marks: DesignCanvasMarks
    let onEvent: (DesignCanvasEvent) -> Void
    let onProblem: (String?) -> Void

    @MainActor final class Coordinator {
        var host: DesignCanvasHost?
        var component: DesignComponentFocus?
        var frame = ""
        var touch: DesignCanvasTouch?
        var fit = 0
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> DesignCanvasWebView {
        let host = DesignCanvasHost(page: DesignCanvasPage(base: base), doc: doc, frame: frame)
        let c = context.coordinator
        (c.host, c.frame, c.touch, c.fit) = (host, frame, touch, fit)
        return host.web
    }

    func updateNSView(_ web: DesignCanvasWebView, context: Context) {
        let c = context.coordinator
        c.host?.onProblem = onProblem
        c.host?.onEvent = onEvent
        c.host?.marks = marks
        if frame != c.frame || component != c.component {
            c.frame = frame
            c.component = component
            c.host?.show(frame: frame, component: component?.frame == frame ? component?.id : nil)
        }
        if fit != c.fit { c.fit = fit; web.fit() }
        if touch != c.touch {
            c.touch = touch
            if let touch, !touch.ids.isEmpty { web.touch(touch) }
        }
    }

    static func dismantleNSView(_ web: DesignCanvasWebView, coordinator: Coordinator) {
        coordinator.host?.close()
        coordinator.host = nil
    }
}

/// Keys while the live canvas has the keyboard. The app's own shortcuts sit ahead of the web view
/// (Esc closes a design, ← → step its states, the Edit menu owns ⌘Z), so the canvas's are decided here.
enum DesignCanvasKeys {
    enum Route: Equatable {
        /// Not the canvas's: the app's shortcuts go first, as anywhere.
        case app
        /// Straight to the first responder, past the app's plain-key shortcuts.
        case canvas
        /// Handed to the page here, past the menu.
        case page
        case fit
        case close
    }

    static func route(keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags, busy: Bool) -> Route {
        let mods = modifiers.intersection([.command, .shift, .control, .option])
        if keyCode == 53, mods.isEmpty { return busy ? .page : .close }
        if mods.contains(.control) { return .app }
        guard mods.contains(.command) else { return .canvas }
        switch characters?.lowercased() {
        case "z" where !mods.contains(.option): return .page
        case "0" where mods == .command: return .fit
        default: return .app
        }
    }

    /// Whether the event is dealt with (nil: dispatch it as if no canvas were there).
    @MainActor static func handle(_ event: NSEvent, close: () -> Void) -> Bool? {
        guard !HintController.shared.isActive, event.window?.attachedSheet == nil,
              let web = DesignCanvasWebView.focused(in: event.window) else { return nil }
        switch route(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers,
                     modifiers: event.modifierFlags, busy: web.busy) {
        case .app: return nil
        case .canvas: return false
        case .page: web.keyDown(with: event)
        case .fit: web.fit()
        case .close: close()
        }
        return true
    }
}
