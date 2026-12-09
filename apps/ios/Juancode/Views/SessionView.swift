import JuancodeWire
import SwiftTerm
import AVFoundation
import SwiftUI

/// One session: the terminal and an input bar that sends a line plus Enter. Keys the soft
/// keyboard lacks live in the dock's Keys popover (`KeyPad`).
struct SessionView: View {
    let core: RemoteCore
    let sessionId: String
    var manageDevices: () -> Void = {}
    var openChains: () -> Void = {}
    var openAssistant: () -> Void = {}
    /// Keyboard up: the header drops to one line.
    var compact = false
    @State private var line = ""
    @State private var alerts: AlertsState?
    @State private var recorder = VoiceRecorder()
    @State private var transcribing = false
    @State private var voiceError: String?
    @State private var attachments = Attachments()
    @State private var confirmStop = false
    /// Chat (the transcript) or the raw terminal; the terminal stays attached under the chat.
    @State private var showChat = true
    @State private var pending: String?
    /// Any keyboard: the message field's or the terminal's own.
    @State private var keyboardUp = false

    var body: some View {
        VStack(spacing: 0) {
            header
            contextBar
            ZStack {
                TerminalPane(core: core, sessionId: sessionId)
                if showChat {
                    SessionChatView(core: core, sessionId: sessionId, pending: $pending) { showChat = false }
                }
            }
            if let voiceError { Text(voiceError).font(.caption).foregroundStyle(.red).padding(.horizontal, 8) }
            AttachmentChips(attachments: attachments)
            recoveryBar
            HStack(alignment: .bottom, spacing: 6) {
                if let oracle = core.pairing.oracle {
                    if recorder.isRecording || transcribing {
                        stopButton
                    } else {
                        AttachButton(attachments: attachments, client: SidecarClient(base: oracle, token: core.pairing.token),
                                     voice: startRecording)
                    }
                }
                TextField("Message", text: $line, axis: .vertical)
                    .lineLimit(1...4)
                    .composerField()
                if keyboardUp {
                    // One tap closes whichever keyboard is up, the terminal's included.
                    Button {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    } label: {
                        Image(systemName: "keyboard.chevron.compact.down").composerIcon()
                    }
                    .accessibilityLabel("Hide keyboard")
                }
                SendButton(disabled: attachments.busy || (line.isEmpty && attachments.paths.isEmpty)) {
                    let sent = line
                    core.submit(sessionId, attachments.take(into: sent))
                    if !sent.isEmpty { pending = sent }
                    line = ""
                    // The keyboard can commit pending autocorrect/dictation text after the clear and
                    // write the old text back; clear again once it has, unless the user typed since.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { if line == sent { line = "" } }
                }
            }
            .padding(8)
        }
        // Our own header: the system bar centres its title no matter what.
        .toolbar(.hidden, for: .navigationBar)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardUp = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
        .task { if core.pairing.oracle != nil { alerts = try? await AlertsClient.fetch(core.pairing) } }
        .confirmationDialog("Stop this session?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Stop session", role: .destructive) { core.kill(sessionId) }
        } message: { Text("Ends the CLI process on the Mac. The conversation stays resumable.") }
        // A dead (killed or vanished) session must not keep the keyboard up: the dock hides under it,
        // leaving no way to leave the session.
        .onChange(of: core.sessions.first { $0.id == sessionId }?.status != .running, initial: true) { _, dead in
            if dead { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
        }
    }

    /// One tap back in: reconnect when the link to the Mac is down (skips the wire's backoff wait),
    /// resume when the session's CLI has exited. Same actions as the "…" menu, kept at hand.
    @ViewBuilder private var recoveryBar: some View {
        let exited = core.sessions.first { $0.id == sessionId }.map { $0.status != .running } ?? false
        if !core.connected || exited {
            HStack(spacing: 8) {
                if !core.connected {
                    Button { core.stop(); core.start() } label: {
                        Label("Reconnect", systemImage: "arrow.triangle.2.circlepath").frame(maxWidth: .infinity)
                    }
                } else {
                    Button { core.respawn("reactivate", sessionId) } label: {
                        Label("Resume session", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.horizontal, 8)
            .padding(.top, 6)
        }
    }

    private func startRecording() {
        voiceError = nil
        Task { if !(await recorder.start()) { voiceError = "Microphone access is off for juancode." } }
    }

    /// Shown while recording (from + → Voice): tap to stop; the Mac's Whisper transcribes it into
    /// the field for editing.
    private var stopButton: some View {
        Button {
            guard let url = recorder.stop(), let oracle = core.pairing.oracle else { return }
            transcribing = true
            Task {
                defer { transcribing = false; try? FileManager.default.removeItem(at: url) }
                do {
                    let client = SidecarClient(base: oracle, token: core.pairing.token)
                    let text = try await client.transcribe(m4a: Data(contentsOf: url))
                    line += (line.isEmpty || text.isEmpty ? "" : " ") + text
                } catch { voiceError = error.localizedDescription }
            }
        } label: {
            Group {
                if transcribing { ProgressView() } else { Image(systemName: "stop.circle.fill").foregroundStyle(.red) }
            }
            .composerIcon()
            .symbolEffect(.pulse, isActive: recorder.isRecording)
        }
        .disabled(transcribing)
        .accessibilityLabel(transcribing ? "Transcribing" : "Stop recording")
    }

    /// Status line hugging the left edge, the title left-aligned over two lines, "…" on the right,
    /// the project · worktree above it, a details line (chain, model and context, PR, state). While typing it
    /// shrinks to a one-line title: the terminal needs those rows more.
    @ViewBuilder private var header: some View {
        let session = core.sessions.first { $0.id == sessionId }
        HStack(spacing: 6) {
            StatusLine(core: core, sessionId: sessionId, manageDevices: manageDevices)
            VStack(alignment: .leading, spacing: 3) {
                if !compact, let session {
                    Text(place(session)).font(.caption2.weight(.medium)).foregroundStyle(Tok.secondary).lineLimit(1)
                }
                Text(session?.displayTitle ?? "")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Tok.text)
                    .lineLimit(compact ? 1 : 2)
                if !compact, let session { details(session) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if session?.skipPermissions == true {
                Image(systemName: "bolt.shield").font(.caption).foregroundStyle(Tok.waiting)
                    .accessibilityLabel("Accepting all permissions")
            }
            Button { showChat.toggle() } label: {
                Image(systemName: showChat ? "apple.terminal" : "bubble.left.and.text.bubble.right")
                    .frame(width: 36, height: 44)
            }
            .accessibilityLabel(showChat ? "Show terminal" : "Show chat")
            AssistantHeaderButton(action: openAssistant)
            sessionMenu.font(.title3).frame(width: 44, height: 44)
        }
        .padding(.trailing, 6).padding(.vertical, compact ? 0 : 4)
        .frame(minHeight: 44)
        .background(session.map(core.isWaiting) == true ? Tok.waitingBg : .clear)
    }

    /// Project, plus the worktree slot when the session runs in one.
    private func place(_ s: SessionMeta) -> String {
        let slot = s.effectiveCwd == s.projectPath ? nil : (s.effectiveCwd as NSString).lastPathComponent
        return [s.projectName, slot].compactMap { $0 }.joined(separator: " · ")
    }

    private func details(_ s: SessionMeta) -> some View {
        let chain = core.chains.chain(forSession: s.id)
        let role = chain?.members.first { $0.kind == .session && $0.ref == s.id }?.role
        let pr = core.trackedPrs.first { $0.sessionId == s.id }
        let model = (s.usage?.model ?? s.pinnedModel).map { $0.replacingOccurrences(of: "claude-", with: "") }
        let state = s.status == .exited ? "Exited" : s.dormant ? "Sleeping" : nil
        return HStack(spacing: 6) {
            if let chain {
                Button(action: openChains) { ChainChip(name: chain.name, role: role) }.buttonStyle(.plain)
            }
            if let model { Text(model).lineLimit(1) }
            if let p = s.usage?.contextPercent {
                Text("\(p)%").monospacedDigit().foregroundStyle(p >= 60 ? Tok.context(p) : Tok.secondary)
            }
            if let pr, let url = URL(string: pr.url) {
                Link(destination: url) {
                    HStack(spacing: 3) {
                        Text("#\(pr.number)")
                        Circle().fill(prColor(pr)).frame(width: 6, height: 6)
                    }
                }
            }
            if let state { Text(state).foregroundStyle(Tok.text) }
        }
        .font(.caption).foregroundStyle(Tok.secondary)
    }

    private func prColor(_ pr: TrackedPrInfo) -> SwiftUI.Color {
        if pr.state == "needs_decision" { return Tok.waiting }
        switch pr.checks {
        case "passing": return .green
        case "failing": return .red
        case "pending": return Tok.blue
        default: return Tok.secondary
        }
    }

    /// The context meter as a hairline under the title: full width, so it costs no header room.
    @ViewBuilder private var contextBar: some View {
        if let session = core.sessions.first(where: { $0.id == sessionId }), session.kind == .agent {
            let percent = session.usage?.contextPercent
            GeometryReader { g in
                Rectangle().fill(Tok.context(percent ?? 0))
                    .frame(width: g.size.width * CGFloat(min(percent ?? 0, 100)) / 100)
            }
            .frame(height: 2)
            .background(Tok.surface2)
            .accessibilityLabel(percent.map { "Context \($0) percent" } ?? "Context unknown")
        }
    }

    /// "…": session actions, plus the per-session push toggle and its ntfy topic.
    private var sessionMenu: some View {
        let session = core.sessions.first { $0.id == sessionId }
        let running = session?.status == .running
        let on = !(alerts?.muted.contains(sessionId) ?? false)
        return Menu {
            if let session {
                if running {
                    Button { core.respawn("restartFresh", sessionId) } label: {
                        Label("Restart fresh", systemImage: "arrow.counterclockwise")
                    }
                } else {
                    Button { core.respawn("reactivate", sessionId) } label: { Label("Resume", systemImage: "play.fill") }
                }
                Button {
                    core.respawn("setSkipPermissions", sessionId, extra: ["skipPermissions": !session.skipPermissions])
                } label: {
                    Label(session.skipPermissions ? "Ask for permissions" : "Accept all",
                          systemImage: session.skipPermissions ? "lock" : "bolt.shield")
                }
            }
            if alerts != nil {
                Button {
                    Task {
                        if let next = try? await AlertsClient.setEnabled(core.pairing, sessionId: sessionId, enabled: !on) {
                            alerts = next
                        }
                    }
                } label: {
                    Label(on ? "Mute phone alerts" : "Unmute phone alerts", systemImage: on ? "bell.slash" : "bell")
                }
            }
            if running {
                Button(role: .destructive) { confirmStop = true } label: { Label("Stop session", systemImage: "stop.fill") }
            }
            Divider()
            Button { UIPasteboard.general.string = sessionId } label: { Label("Copy session id", systemImage: "doc.on.doc") }
            if let topic = alerts?.topic {
                Section("ntfy topic") {
                    Button(topic) { UIPasteboard.general.string = topic }
                    if let url = URL(string: "ntfy://ntfy.sh/\(topic)") { Link("Open in ntfy", destination: url) }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle").accessibilityLabel("Session actions")
        }
    }
}

/// SwiftTerm view fed by `attached` + `output`; what it types goes back as `input`.
///
/// The pty has one grid (juancoded `GridState`). The phone takes it while it is driving the session
/// (open, foreground, input) so the pty reflows to the phone, and releases it on leave/background
/// (`RemoteCore`). If the Mac holds it anyway (it took it back, or an old core), bytes drawn for
/// the Mac's width would garble here, so the phone then lays out at that grid and zooms to fit.
private struct TerminalPane: UIViewRepresentable {
    let core: RemoteCore
    let sessionId: String

    func makeCoordinator() -> Coordinator { Coordinator(core: core, sessionId: sessionId) }

    func makeUIView(context: Context) -> TerminalHost {
        let view = SessionTerminalView(frame: .zero)
        view.onReply = { [weak core, sessionId] data in core?.terminalReply(sessionId, data) }
        view.terminalDelegate = context.coordinator
        view.font = UIFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        view.keyboardDismissMode = .onDrag
        let host = TerminalHost(term: view)
        context.coordinator.host = host
        // With the keyboard up a tap closes it; SwiftTerm's own tap (focus, clicks) waits for this
        // one to fail, which it does at once while the keyboard is down.
        let dismiss = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.dismissKeyboard))
        dismiss.delegate = context.coordinator
        view.addGestureRecognizer(dismiss)
        for case let tap as UITapGestureRecognizer in view.gestureRecognizers ?? [] where tap !== dismiss {
            tap.require(toFail: dismiss)
        }
        // Triple tap puts the actions dock back in its bottom-right home.
        let resetDock = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.resetDock))
        resetDock.numberOfTapsRequired = 3
        resetDock.cancelsTouchesInView = false
        resetDock.delegate = context.coordinator
        context.coordinator.resetDockTap = resetDock
        view.addGestureRecognizer(resetDock)
        let id = sessionId
        core.onTerminalBytes = { [weak view] sid, bytes in
            guard sid == id else { return }
            view?.feedOutput(bytes)
        }
        core.onGrid = { [weak coordinator = context.coordinator] sid, grid in
            guard sid == id else { return }
            coordinator?.follow(grid)
        }
        return host
    }

    func updateUIView(_ view: TerminalHost, context: Context) {}

    static func dismantleUIView(_ view: TerminalHost, coordinator: Coordinator) {
        coordinator.core.leave(coordinator.sessionId)
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency TerminalViewDelegate, UIGestureRecognizerDelegate {
        let core: RemoteCore
        let sessionId: String
        weak var host: TerminalHost?
        weak var resetDockTap: UITapGestureRecognizer?
        private var attached = false
        private var keyboardUp = false

        init(core: RemoteCore, sessionId: String) {
            self.core = core
            self.sessionId = sessionId
            super.init()
            let nc = NotificationCenter.default
            nc.addObserver(self, selector: #selector(keyboardShown), name: UIResponder.keyboardWillShowNotification, object: nil)
            nc.addObserver(self, selector: #selector(keyboardHidden), name: UIResponder.keyboardWillHideNotification, object: nil)
        }

        @objc private func keyboardShown() { keyboardUp = true }
        @objc private func keyboardHidden() { keyboardUp = false }
        @objc func dismissKeyboard() { host?.window?.endEditing(true) }
        // RootView's @AppStorage("dockX"/"dockY") picks the change up.
        @objc func resetDock() {
            UserDefaults.standard.set(0.0, forKey: "dockX")
            UserDefaults.standard.set(0.0, forKey: "dockY")
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { g === resetDockTap || keyboardUp }
        // SwiftTerm's single tap would otherwise win on the first tap and fail the triple.
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            g === resetDockTap
        }

        /// Another client took the grid (lay out at it), or it is free or ours again (claim it at
        /// the phone's size; SwiftTerm only reports a size that changed, so send it explicitly).
        func follow(_ grid: (cols: Int, rows: Int)?) {
            guard let host else { return }
            guard host.follow?.cols != grid?.cols || host.follow?.rows != grid?.rows else { return }
            let wasFollowing = host.follow != nil
            host.follow = grid
            host.layoutIfNeeded()
            host.term.layoutIfNeeded()
            if grid == nil, wasFollowing, attached {
                let t = host.term.terminalDimensions
                core.resize(sessionId, cols: t.cols, rows: t.rows)
            }
        }

        /// The first real size attaches; later ones resize, unless they are the owner's grid we follow.
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            guard let host else { return }
            let current = source.terminalDimensions
            guard TerminalSizing.accepts(cols: newCols, rows: newRows,
                                         currentCols: current.cols, currentRows: current.rows,
                                         hasLayout: host.bounds.width > 0 && host.bounds.height > 0,
                                         following: host.follow != nil) else { return }
            if !attached {
                attached = true
                core.attach(sessionId, cols: newCols, rows: newRows)
                // Opening an exited session resumes it at the phone's grid, as the Assistant does.
                if core.sessions.first(where: { $0.id == sessionId })?.status == .exited {
                    core.respawn("reactivate", sessionId)
                }
            } else {
                core.resize(sessionId, cols: newCols, rows: newRows)
            }
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            core.input(sessionId, String(decoding: data, as: UTF8.self))
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = URL(string: link) { UIApplication.shared.open(url) }
        }
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {
            UIPasteboard.general.string = String(decoding: content, as: UTF8.self)
        }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

private final class SessionTerminalView: TerminalView {
    var onReply: ((String) -> Void)?
    private var feedingOutput = false

    func feedOutput(_ bytes: [UInt8]) {
        feedingOutput = true
        defer { feedingOutput = false }
        feed(byteArray: bytes[...])
    }

    nonisolated override func send(source: Terminal, data: ArraySlice<UInt8>) {
        // SwiftTerm parses feed calls synchronously and uses this callback for mouse events too.
        guard Thread.isMainThread, MainActor.assumeIsolated({ feedingOutput }) else {
            super.send(source: source, data: data)
            return
        }
        let reply = String(decoding: data, as: UTF8.self)
        DispatchQueue.main.async { [weak self] in self?.onReply?(reply) }
    }
}

/// Holds the terminal. Filling the view while the phone drives the grid; at a foreign grid it is
/// laid out at that size and zoomed out to fit the width, pinch-zoomable up to the native font.
final class TerminalHost: UIScrollView, UIScrollViewDelegate {
    let term: TerminalView
    var follow: (cols: Int, rows: Int)? { didSet { laidOut = nil; setNeedsLayout() } }
    /// What the last layout was for, so scroll and zoom passes do not reset the zoom.
    private var laidOut: (width: CGFloat, cols: Int, rows: Int)?

    init(term: TerminalView) {
        self.term = term
        super.init(frame: .zero)
        delegate = self
        bouncesZoom = false
        keyboardDismissMode = .onDrag
        showsHorizontalScrollIndicator = false
        backgroundColor = term.nativeBackgroundColor
        addSubview(term)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { term }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        guard let grid = follow else {
            zoomScale = 1
            minimumZoomScale = 1
            maximumZoomScale = 1
            term.frame = CGRect(origin: .zero, size: bounds.size)
            contentSize = bounds.size
            return
        }
        if let l = laidOut, l.width == bounds.width, l.cols == grid.cols, l.rows == grid.rows { return }
        laidOut = (bounds.width, grid.cols, grid.rows)
        zoomScale = 1
        let t = term.terminalDimensions
        if t.cols != grid.cols || t.rows != grid.rows { term.resize(cols: grid.cols, rows: grid.rows) }
        let exact = term.getOptimalFrameSize().size
        // Half a cell of slack, so SwiftTerm's own layout pass floors to this same grid.
        let size = CGSize(width: exact.width + exact.width / CGFloat(grid.cols) / 2,
                          height: exact.height + exact.height / CGFloat(grid.rows) / 2)
        term.frame = CGRect(origin: .zero, size: size)
        contentSize = size
        minimumZoomScale = min(1, bounds.width / size.width)
        maximumZoomScale = max(1.5, minimumZoomScale)
        zoomScale = minimumZoomScale
    }
}

/// Records AAC/m4a to a temp file while the mic button is held.
@MainActor @Observable
final class VoiceRecorder {
    private(set) var isRecording = false
    private var rec: AVAudioRecorder?
    private var releasedEarly = false

    /// false when the mic is denied (or the recorder would not start). A release that lands
    /// while the permission prompt is up cancels the start.
    func start() async -> Bool {
        releasedEarly = false
        guard await AVAudioApplication.requestRecordPermission(), !releasedEarly else { return !releasedEarly }
        let url = FileManager.default.temporaryDirectory.appending(path: "voice-\(UUID().uuidString).m4a")
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            let r = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            ])
            guard r.record() else { return false }
            rec = r
            isRecording = true
            return true
        } catch { return false }
    }

    /// The finished recording, or nil if nothing was recording or it was a sub-half-second tap.
    func stop() -> URL? {
        releasedEarly = true
        guard let r = rec else { return nil }
        let long = r.currentTime >= 0.5
        r.stop()
        rec = nil
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false)
        if !long { try? FileManager.default.removeItem(at: r.url) }
        return long ? r.url : nil
    }
}
