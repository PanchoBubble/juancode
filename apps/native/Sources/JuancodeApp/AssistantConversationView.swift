import AppKit
import SwiftUI
import MarkdownUI
import JuancodeCore
import JuancodeWire

// The Assistant conversation (designs/assistant-window.fig): `AssistantMessages` above
// `AssistantFooter`. Both read only the environment, so any window can host them.
// Each part observes its own slice: typing redraws the composer, a tool change the status line.

/// The messages, what the conversation is waiting for, and the agents it started.
struct AssistantMessages: View {
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        let chat = oracle.conversation
        let rows = chat.rows
        // A message waiting for the current turn sits above the composer instead.
        let live = switch chat.state { case .working, .needsApproval, .idle: true; default: false }
        let pending = chat.pending.filter { !(live && $0.isQueued) }
        if rows.isEmpty, pending.isEmpty, chat.state != .waking {
            AssistantEmptyState()
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(rows) { AssistantRowView(row: $0).equatable() }
                    ForEach(pending) { AssistantOutgoingView(item: $0) }
                    AssistantStateNotice()
                    AssistantAgents()
                }
                .frame(maxWidth: AssistantChatView.columnWidth, alignment: .leading)
                .padding(.horizontal, 20).padding(.vertical, 18)
                .frame(maxWidth: .infinity)
                .background(FollowEnd(sent: chat.pending.last?.id))
            }
            // Another conversation starts at its own end, not at this one's offset.
            .id(chat.sessionId)
        }
    }
}

/// Behind the messages: opens at the end and follows new text only while the reader is there.
/// It works on the scroll view because SwiftUI's `defaultScrollAnchor` (any role) and
/// `scrollTo` can pull back a reader who has scrolled up.
private struct FollowEnd: NSViewRepresentable {
    /// The newest message you sent: a change goes back to the end.
    let sent: UUID?
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        if let sent, sent != view.sent { view.atEnd = true; view.follow() }
        view.sent = sent
    }

    @MainActor final class Probe: NSView {
        var sent: UUID?
        var atEnd = true

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil, let scroll = enclosingScrollView, let document = scroll.documentView else { return }
            document.postsFrameChangedNotifications = true
            scroll.contentView.postsFrameChangedNotifications = true
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(readerScrolled), name: NSScrollView.didLiveScrollNotification, object: scroll)
            center.addObserver(self, selector: #selector(follow), name: NSView.frameDidChangeNotification, object: document)
            center.addObserver(self, selector: #selector(follow), name: NSView.frameDidChangeNotification, object: scroll.contentView)
            follow()
        }

        /// Posted only for the reader's own scrolling, never for ours.
        @objc private func readerScrolled() { atEnd = fromEnd < 40 }

        private var fromEnd: CGFloat {
            guard let scroll = enclosingScrollView, let document = scroll.documentView else { return 0 }
            return document.frame.height - scroll.contentView.bounds.maxY
        }

        @objc func follow() {
            guard atEnd else { return }
            // After the layout pass that changed the size: SwiftUI undoes a scroll made inside it.
            DispatchQueue.main.async { [weak self] in
                guard let self, atEnd, abs(fromEnd) > 0.5, let scroll = enclosingScrollView else { return }
                let clip = scroll.contentView
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: max(0, clip.bounds.minY + fromEnd)))
                scroll.reflectScrolledClipView(clip)
            }
        }
    }
}

private struct AssistantEmptyState: View {
    @Environment(\.showJuancode) private var showJuancode
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        let chat = oracle.conversation
        VStack(alignment: .leading, spacing: 12) {
            if chat.sessionId != nil, !chat.loaded {
                if let error = chat.readError {
                    Text("Couldn't read this conversation: \(error)").font(.system(size: 13)).foregroundStyle(WorkspaceTheme.error)
                } else {
                    ProgressView().controlSize(.small)
                }
            } else {
                Text("What can I help with?").font(.system(size: 20, weight: .semibold))
                Button { showJuancode?(); oracle.showAssistant(.brief) } label: {
                    Text("Daily brief  ›").font(.system(size: 13, weight: .semibold)).foregroundStyle(WorkspaceTheme.focus)
                }.buttonStyle(.plain).clickCursor()
            }
        }
        .frame(maxWidth: AssistantChatView.columnWidth, alignment: .leading)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - Rows

/// Equatable, so an unchanged message is never laid out or parsed again.
private struct AssistantRowView: View, Equatable {
    let row: AssistantRow
    nonisolated static func == (a: Self, b: Self) -> Bool { a.row == b.row }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if row.speaks { AssistantByline(atMs: row.atMs) }
            switch row.content {
            case let .transcript(row): AssistantTranscriptRow(row: row)
            case let .worked(steps): AssistantWorkedRow(steps: steps)
            }
        }
        .padding(.top, row.speaks ? 8 : 0)
    }
}

private struct AssistantByline: View {
    let atMs: Int?
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform").font(.system(size: 15, weight: .semibold)).foregroundStyle(WorkspaceTheme.accent)
            Text("Assistant").font(.system(size: 13, weight: .semibold)).foregroundStyle(WorkspaceTheme.focus)
            if let atMs {
                let at = Date(timeIntervalSince1970: Double(atMs) / 1000)
                Text(Calendar.current.isDateInToday(at) ? at.formatted(date: .omitted, time: .shortened)
                    : at.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
                    .font(.system(size: 13)).foregroundStyle(WorkspaceTheme.secondary)
            }
        }
    }
}

private struct AssistantTranscriptRow: View {
    let row: ChatTranscript.Row

    var body: some View {
        switch row {
        case let .user(m): AssistantBubble(message: m.text)
        case let .assistant(m, _): AssistantMarkdown(text: m.text)
        case let .tools(calls): AssistantToolLines(calls: calls)
        case let .note(_, note): AssistantNoteRow(note: note)
        case let .background(rows):
            let updates = rows.count { if case .note = $0 { true } else { false } }
            AssistantFold(label: "Background · \(updates == 1 ? "1 update" : "\(updates) updates")") {
                ForEach(rows) { AnyView(AssistantTranscriptRow(row: $0)) }
            }
        case let .compacted(m):
            HStack(spacing: 8) {
                Rectangle().fill(WorkspaceTheme.border).frame(height: 1)
                Text("Earlier messages summarized").font(.system(size: 12)).foregroundStyle(WorkspaceTheme.secondary).fixedSize()
                Rectangle().fill(WorkspaceTheme.border).frame(height: 1)
            }.help(String(m.text.prefix(2000)))
        }
    }
}

struct AssistantMarkdown: View {
    let text: String
    var theme = Theme.assistantPanel
    var body: some View {
        Markdown(text).markdownTheme(theme).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AssistantBubble: View {
    let message: String

    var body: some View {
        let (typed, images) = ChatTranscript.images(message)
        let (text, about) = AssistantDraft.shown(typed)
        VStack(alignment: .trailing, spacing: 6) {
            ForEach(images, id: \.self) { path in
                Button { NSWorkspace.shared.open(URL(fileURLWithPath: path)) } label: {
                    if let image = AttachmentChips.thumbnail(URL(fileURLWithPath: path)) {
                        Image(nsImage: image).resizable().scaledToFill()
                            .frame(width: 96, height: 72).clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        Label("Image no longer on disk", systemImage: "photo").font(.system(size: 12)).foregroundStyle(WorkspaceTheme.secondary)
                    }
                }
                .buttonStyle(.plain).help(path)
                .accessibilityLabel("Open image \((path as NSString).lastPathComponent)")
            }
            if !text.isEmpty || about != nil {
                VStack(alignment: .leading, spacing: 6) {
                    if let about { Text("About: \(about)").font(.system(size: 12)).foregroundStyle(WorkspaceTheme.focus) }
                    if !text.isEmpty { Text(text).font(.system(size: 14)).lineSpacing(4).textSelection(.enabled) }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 32)
    }
}

/// A quiet one-line row that opens to its details.
private struct AssistantFold<Content: View>: View {
    let label: String
    var summary: String?
    @ViewBuilder let content: () -> Content
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { open.toggle() } label: {
                HStack(spacing: 6) {
                    Text(label).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                }.foregroundStyle(WorkspaceTheme.secondary).contentShape(Rectangle())
            }
            .buttonStyle(.plain).clickCursor()
            .accessibilityLabel("\(label), \(open ? "expanded" : "collapsed")")
            if let summary, !open {
                Text(summary).font(.system(size: 12)).foregroundStyle(WorkspaceTheme.secondary).lineLimit(2)
            }
            if open { VStack(alignment: .leading, spacing: 8, content: content).padding(.leading, 12) }
        }
    }
}

private struct AssistantWorkedRow: View {
    let steps: [ChatTranscript.Row]
    var body: some View {
        let n = AssistantRow.steps(steps)
        AssistantFold(label: "Worked · \(n) \(n == 1 ? "step" : "steps")") {
            ForEach(steps) { AssistantTranscriptRow(row: $0) }
        }
    }
}

private struct AssistantToolLines: View {
    let calls: [ChatTranscript.Message]
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(calls) { call in
                Text([assistantToolName(call.tool), MapCurrentAction.target(input: call.text)].compactMap { $0 }.joined(separator: "  ·  "))
                    .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
                    .help(String(call.text.prefix(2000)))
            }
        }
    }
}

private struct AssistantNoteRow: View {
    let note: ChatTranscript.Note
    @Environment(AppModel.self) private var model

    var body: some View {
        let session = note.sessionId.map { id in model.sessions.first { $0.id == id }?.title ?? String(id.prefix(8)) }
        let label = [note.title, session].compactMap { $0 }.joined(separator: ": ")
        if note.detail.isEmpty {
            Text(label).font(.system(size: 13)).foregroundStyle(WorkspaceTheme.secondary)
        } else {
            AssistantFold(label: label, summary: note.summary) {
                Text(note.detail).font(.system(size: 12, design: note.title.hasPrefix("$ ") ? .monospaced : .default))
                    .foregroundStyle(WorkspaceTheme.secondary).textSelection(.enabled)
            }
        }
    }
}

/// "mcp__oracle__oracle_dispatch" as "Oracle dispatch".
func assistantToolName(_ tool: String?) -> String {
    let last = (tool ?? "Tool").components(separatedBy: "__").last ?? "Tool"
    let words = last.replacingOccurrences(of: "_", with: " ")
    return words.prefix(1).uppercased() + words.dropFirst()
}

// MARK: - What it waits for

/// A dot, a line saying what happened, why, and what to do about it.
private struct AssistantNotice<Actions: View>: View {
    let color: Color
    let title: String
    var detail: String?
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(title).font(.system(size: 14, weight: .semibold))
            }
            if let detail {
                Text(detail).font(.system(size: 14)).foregroundStyle(WorkspaceTheme.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12, content: actions)
        }
        .padding(.top, 6)
        .accessibilityElement(children: .contain)
    }
}

/// The design's orange action.
struct AssistantPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold)).foregroundStyle(WorkspaceTheme.canvas)
            .padding(.horizontal, 12).frame(minHeight: 28)
            .background(WorkspaceTheme.accent.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.45)
    }
}

/// A message of yours the conversation does not show yet; a failed one keeps its text, reason and Retry here only.
private struct AssistantOutgoingView: View {
    let item: AssistantConversation.Outgoing
    @Environment(OracleModel.self) private var oracle
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            AssistantBubble(message: item.text)
            if !item.files.isEmpty {
                Text(item.files.map(\.lastPathComponent).joined(separator: ", "))
                    .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if case let .failed(reason) = item.delivery {
                AssistantNotice(color: WorkspaceTheme.error, title: "Message not sent", detail: reason) {
                    Button { Task { await oracle.conversation.retry(item.id) } } label: { Label("Retry", systemImage: "arrow.clockwise") }
                        .buttonStyle(AssistantPrimaryButtonStyle())
                        .disabled(model.coreConnectionDown != nil)
                    Button("Remove") { oracle.conversation.remove(item.id) }.buttonStyle(WorkspaceButtonStyle(role: .quiet))
                }
            }
        }
    }
}

/// Waking, asking, failed or cut off: what the conversation needs before it goes on.
private struct AssistantStateNotice: View {
    @Environment(\.showJuancode) private var showJuancode
    @Environment(OracleModel.self) private var oracle
    @Environment(AppModel.self) private var model

    var body: some View {
        let chat = oracle.conversation
        switch chat.state {
        case .waking:
            AssistantNotice(color: WorkspaceTheme.inProgress, title: "Waking this conversation…",
                            detail: chat.pending.isEmpty ? nil : "Your message will send when the session is ready.") {}
        case let .needsApproval(approval?):
            AssistantApprovalCard(approval: approval).id(approval.id)
        case .needsApproval(nil):
            AssistantNotice(color: WorkspaceTheme.attention, title: "The Assistant is asking you something in its terminal") {
                Button("Open terminal") { if let id = chat.sessionId { showJuancode?(); oracle.openAssistantChat(id) } }
                    .buttonStyle(AssistantPrimaryButtonStyle())
            }
        // Offline has its own banner; a failed message carries the reason and Retry itself.
        case let .failed(reason) where model.coreConnectionDown == nil && !chat.pending.contains(where: \.isFailed):
            AssistantNotice(color: WorkspaceTheme.error, title: "Couldn't wake this conversation", detail: reason) {
                Button { Task { await chat.wake() } } label: { Label("Retry", systemImage: "arrow.clockwise") }
                    .buttonStyle(AssistantPrimaryButtonStyle())
            }
        case .asleep where chat.interrupted:
            AssistantNotice(color: WorkspaceTheme.error, title: "Reply interrupted",
                            detail: "The session stopped before the reply finished.") {
                // Not the same words again: part of the work may be done already.
                Button { Task { await chat.send("Your last reply was cut off. Continue from where you stopped.") } } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                }.buttonStyle(AssistantPrimaryButtonStyle())
            }
        default: EmptyView()
        }
    }
}

/// A held call, answered in place. A send shows who gets it and what it says.
struct AssistantApprovalCard: View {
    @Environment(\.showJuancode) private var showJuancode
    @State private var showingCall = false
    let approval: AssistantApproval
    @Environment(OracleModel.self) private var oracle

    /// The sidecar's `summarizeSend`: "tool → who | what". Anything else is not a send.
    static func parts(_ approval: AssistantApproval) -> (title: String, detail: String, sends: Bool) {
        let halves = approval.summary.components(separatedBy: " → ")
        guard halves.count > 1 else { return ("Allow \(assistantToolName(approval.tool))?", approval.summary, false) }
        var fields = halves.dropFirst().joined(separator: " → ").components(separatedBy: " | ")
        let who = fields.removeFirst()
        // One short recipient fits the question; more, or a long one, stay spelled out in full.
        let name = who.components(separatedBy: " · ").count == 1 ? who.components(separatedBy: ": ").dropFirst().joined(separator: ": ") : ""
        let short = !name.isEmpty && name.count <= 60
        return (short ? "Send this to \(name)?" : "Send this?",
                ([assistantToolName(halves[0].components(separatedBy: " ").last)] + (short ? [] : [who]) + fields).joined(separator: "\n\n"), true)
    }

    var body: some View {
        let parts = Self.parts(approval)
        let answering = oracle.assistant.answering.contains(approval.id)
        VStack(alignment: .leading, spacing: 14) {
            Text(parts.title).font(.system(size: 17, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            Text(parts.detail).font(.system(size: 14)).lineSpacing(4).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkspaceTheme.field, in: RoundedRectangle(cornerRadius: 8))
            HStack(spacing: 12) {
                Button(parts.sends ? "Send once" : "Allow once") { answer("approve") }.buttonStyle(AssistantPrimaryButtonStyle())
                Button(parts.sends ? "Don’t send" : "Don’t allow") { answer("deny") }.buttonStyle(WorkspaceButtonStyle())
                Button("Exact call…") {
                    if showJuancode != nil { showingCall = true }
                    else { oracle.assistant.approvalSheet = approval }
                }
                .buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(WorkspaceTheme.secondary).clickCursor()
                .sheet(isPresented: $showingCall) { ApprovalSheet(approval: approval) }
            }.disabled(answering)
            if let error = oracle.assistant.error { Text(error).font(.system(size: 12)).foregroundStyle(WorkspaceTheme.error) }
        }
        .padding(.top, 6)
    }

    private func answer(_ decision: String) { Task { await oracle.assistant.answer(approval, decision: decision) } }
}

/// The agents this conversation started that still have a session.
private struct AssistantAgents: View {
    @Environment(\.showJuancode) private var showJuancode
    @Environment(OracleModel.self) private var oracle
    @Environment(AppModel.self) private var model
    @State private var open = false

    var body: some View {
        let agents = started
        if !agents.isEmpty {
            let running = agents.count { model.activity($0.id) == .busy }
            VStack(alignment: .leading, spacing: 0) {
                Button { open.toggle() } label: {
                    HStack(spacing: 8) {
                        Text(running > 0 ? "\(running) \(running == 1 ? "agent" : "agents") running"
                             : "\(agents.count) \(agents.count == 1 ? "agent" : "agents") open")
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                    }
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(WorkspaceTheme.focus).contentShape(Rectangle())
                }.buttonStyle(.plain).clickCursor().padding(.vertical, 6)
                if open { ForEach(agents, id: \.id, content: row) }
            }
        }
    }

    private var started: [SessionMeta] {
        guard let id = oracle.conversation.sessionId else { return [] }
        let kids = Set(AssistantLineage(sessions: model.sessions, chats: Set(oracle.workspaceChats.map(\.id))).descendants(of: id))
        return kids.isEmpty ? [] : model.sessions.filter { kids.contains($0.id) && model.isLive($0.id) }
    }

    private func row(_ agent: SessionMeta) -> some View {
        let (color, status): (Color, String) = switch model.activity(agent.id) {
        case .busy: (WorkspaceTheme.inProgress, "Working")
        case .waitingInput: (WorkspaceTheme.attention, "Needs you")
        default: (WorkspaceTheme.ready, "Done")
        }
        return VStack(spacing: 0) {
            Rectangle().fill(WorkspaceTheme.border.opacity(0.6)).frame(height: 1)
            HStack(spacing: 10) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(agent.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Text(status).font(.system(size: 13)).foregroundStyle(WorkspaceTheme.secondary)
                Button("Open agent ↗") { showJuancode?(); model.revealSession(agent.id) }
                    .buttonStyle(.plain).font(.system(size: 13, weight: .semibold)).foregroundStyle(WorkspaceTheme.focus)
                    .clickCursor().padding(.leading, 12)
            }.padding(.vertical, 14)
        }
    }
}

// MARK: - Footer

/// What is running, what is queued, what is unreachable, and the composer.
struct AssistantFooter: View {
    /// Runs after a message goes out from here.
    var onSend: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AssistantWorkingLine()
            AssistantOfflineNotice()
            AssistantQueuedRows()
            AssistantComposer(onSend: onSend)
        }
        .frame(maxWidth: AssistantChatView.columnWidth)
        .padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 18)
        .frame(maxWidth: .infinity)
    }
}

private struct AssistantWorkingLine: View {
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        let chat = oracle.conversation
        if case let .working(action) = chat.state {
            HStack(spacing: 10) {
                WorkingSpinner(size: 9, color: WorkspaceTheme.inProgress)
                Text(action.map { [assistantToolName($0.tool), $0.target].compactMap { $0 }.joined(separator: "   ·   ") } ?? "Working")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
                Spacer(minLength: 8)
                Button { chat.stop() } label: { Label("Stop", systemImage: "stop.fill").imageScale(.small) }
                    .buttonStyle(WorkspaceButtonStyle()).clickCursor()
                    .help("Interrupt this turn; the conversation stays")
            }.padding(.horizontal, 4)
        }
    }
}

private struct AssistantOfflineNotice: View {
    @Environment(OracleModel.self) private var oracle
    @Environment(AppModel.self) private var model

    var body: some View {
        let coreDown = model.coreConnectionDown
        let assistant = oracle.assistant
        if coreDown != nil || assistant.sidecarDown {
            VStack(alignment: .leading, spacing: 12) {
                Rectangle().fill(WorkspaceTheme.border.opacity(0.6)).frame(height: 1)
                HStack(spacing: 10) {
                    Circle().fill(WorkspaceTheme.error).frame(width: 8, height: 8)
                    Text(coreDown != nil ? (model.coreSelection.remoteHost == nil ? "juancode core offline" : "Mac offline")
                         : "Assistant sidecar unavailable").font(.system(size: 14, weight: .semibold))
                    Spacer(minLength: 8)
                    // The core's client reconnects by itself, so a button there would do nothing.
                    if coreDown != nil { ProgressView().controlSize(.small) }
                    else { Button("Reconnect") { Task { await assistant.load() } }.buttonStyle(WorkspaceButtonStyle()) }
                }
                Text(coreDown != nil ? "Draft saved. Reconnecting…" : "Draft saved. Reconnect before sending.")
                    .font(.system(size: 13)).foregroundStyle(WorkspaceTheme.secondary)
            }
            .help(coreDown ?? "")
            .task(id: assistant.sidecarDown) {
                while assistant.sidecarDown, !Task.isCancelled { await Nap.duration(.seconds(3)); await assistant.load() }
            }
        }
    }
}

private struct AssistantQueuedRows: View {
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        let chat = oracle.conversation
        let live = switch chat.state { case .working, .needsApproval, .idle: true; default: false }
        ForEach(live ? chat.pending.filter(\.isQueued) : []) { item in
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text("Queued").font(.system(size: 13, weight: .semibold)).foregroundStyle(WorkspaceTheme.focus)
                Text(AssistantDraft.shown(item.text).text).font(.system(size: 14)).lineLimit(2)
                Spacer(minLength: 4)
                Button { chat.remove(item.id) } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.secondary).clickCursor()
                    .help("Don't send this message").accessibilityLabel("Remove queued message")
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(WorkspaceTheme.field, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

private struct AssistantComposer: View {
    @Environment(\.showJuancode) private var showJuancode
    let onSend: () -> Void
    @Environment(OracleModel.self) private var oracle
    @Environment(AppModel.self) private var model
    @FocusState private var focused: Bool
    @State private var pickingFiles = false
    @State private var pasteMonitor: Any?
    @State private var choosing = false
    @State private var gateWarning: String?

    var body: some View {
        @Bindable var draft = oracle.conversation.draft
        let canSend = draft.canSend && reachable
        VStack(alignment: .leading, spacing: 8) {
            if let about = draft.about {
                HStack(spacing: 6) {
                    Text("About: \(about.title)").font(.system(size: 12)).foregroundStyle(WorkspaceTheme.focus).lineLimit(1)
                    Button { draft.about = nil } label: { Image(systemName: "xmark").font(.system(size: 9)) }
                        .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.secondary).clickCursor()
                        .accessibilityLabel("Don't ask about \(about.title)")
                }
            }
            if !draft.files.isEmpty { AttachmentChips(urls: $draft.files) }
            TextField("Message Assistant…", text: $draft.text, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 14)).lineLimit(1...8)
                .focused($focused)
                .multilineSubmit(send)
            HStack {
                Button { pickingFiles = true } label: {
                    Image(systemName: "plus").font(.system(size: 15)).frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.secondary).clickCursor()
                .help("Attach images or files").accessibilityLabel("Attach files")
                .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.image, .item], allowsMultipleSelection: true) {
                    if case let .success(urls) = $0 { draft.files = AssistantChatView.adding(urls, to: draft.files) }
                }
                AssistantSetupLine(choosing: $choosing)
                Spacer()
                Button(action: send) {
                    Image(systemName: "arrow.up").font(.system(size: 14, weight: .bold))
                        .foregroundStyle(canSend ? WorkspaceTheme.canvas : WorkspaceTheme.secondary)
                        .frame(width: 30, height: 30)
                        .background(canSend ? WorkspaceTheme.accent : WorkspaceTheme.raised, in: Circle())
                }
                .buttonStyle(.plain).disabled(!canSend)
                .keyboardShortcut(focused ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .help("Return sends · Shift-Return adds a line").accessibilityLabel("Send")
            }
        }
        .padding(.leading, 16).padding(.trailing, 11).padding(.top, 12).padding(.bottom, 10)
        .background(WorkspaceTheme.field, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(focused ? WorkspaceTheme.accent : WorkspaceTheme.border))
        .popover(isPresented: $choosing, arrowEdge: .bottom) { AssistantSetupPicker() }
        .safeAreaInset(edge: .bottom, spacing: 8) {
            if let gateWarning { AssistantGateWarning(reason: gateWarning) }
        }
        .task(id: gateKey) {
            gateWarning = nil
            let warning = await oracle.gateWarning(provider, chat)
            if !Task.isCancelled { gateWarning = warning }
        }
        .onChange(of: draft.focusRequests) { if showJuancode == nil || showJuancode?.panel?.isKeyWindow == true { focused = true } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if showJuancode != nil, note.object is AssistantWindow { focused = true }
        }
        .onAppear { focused = true; installPasteMonitor() }
        .onDisappear { if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }; pasteMonitor = nil }
    }

    private var reachable: Bool { model.coreConnectionDown == nil && !oracle.assistant.sidecarDown }

    private var chat: SessionMeta? {
        oracle.conversation.sessionId.flatMap { id in oracle.workspaceChats.first { $0.id == id } }
    }
    private var provider: ProviderId { chat?.provider ?? oracle.setup.provider }
    private var gateKey: String {
        "\(provider.rawValue) \(chat?.id ?? "") \(chat.map { model.isLive($0.id) } ?? false)"
    }

    private func send() {
        guard reachable, oracle.conversation.draft.canSend else { return }
        oracle.conversation.sendDraft()
        focused = true
        onSend()
    }

    /// ⌘V of an image or a copied file attaches it; a TextField pastes text only.
    private func installPasteMonitor() {
        guard pasteMonitor == nil else { return }
        let draft = oracle.conversation.draft
        let floating = showJuancode != nil
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard focused, (event.window is AssistantWindow) == floating,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v" else { return event }
            let files = AssistantChatView.pastedFiles(from: .general)
            guard !files.isEmpty else { return event }
            draft.files = AssistantChatView.adding(files, to: draft.files)
            return nil
        }
    }
}

extension AssistantConversation.Outgoing {
    var isQueued: Bool { if case .queued = delivery { true } else { false } }
    var isFailed: Bool { if case .failed = delivery { true } else { false } }
}

extension Theme {
    /// The conversation's text: 14 pt, white emphasis, and code with a Copy button.
    @MainActor static let assistantPanel: Theme = Theme.gitHub
        .text { ForegroundColor(WorkspaceTheme.text); FontSize(14) }
        .code { FontFamilyVariant(.monospaced); FontSize(.em(0.92)); BackgroundColor(WorkspaceTheme.raised) }
        .strong { FontWeight(.semibold) }
        .link { ForegroundColor(WorkspaceTheme.focus) }
        .heading1 { $0.label.markdownTextStyle { FontSize(17); FontWeight(.semibold) }.markdownMargin(top: 14, bottom: 6) }
        .heading2 { $0.label.markdownTextStyle { FontSize(15); FontWeight(.semibold) }.markdownMargin(top: 14, bottom: 6) }
        .heading3 { $0.label.markdownTextStyle { FontWeight(.semibold) }.markdownMargin(top: 12, bottom: 4) }
        .codeBlock { AssistantCodeBlock(configuration: $0) }
        .table {
            $0.label.fixedSize(horizontal: false, vertical: true)
                .markdownTableBorderStyle(.init(color: WorkspaceTheme.border))
                .markdownTableBackgroundStyle(.alternatingRows(WorkspaceTheme.field, WorkspaceTheme.field))
                .markdownMargin(top: 0, bottom: 14)
        }

    /// The same text with the brief's orange section titles.
    @MainActor static let assistantBrief: Theme = Theme.assistantPanel
        .heading1 { $0.label.markdownTextStyle { FontSize(15); FontWeight(.semibold); ForegroundColor(WorkspaceTheme.focus) }.markdownMargin(top: 14, bottom: 6) }
        .heading2 { $0.label.markdownTextStyle { FontSize(15); FontWeight(.semibold); ForegroundColor(WorkspaceTheme.focus) }.markdownMargin(top: 14, bottom: 6) }
}

private struct AssistantCodeBlock: View {
    let configuration: CodeBlockConfiguration
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                configuration.label.markdownTextStyle { FontFamilyVariant(.monospaced); FontSize(12) }
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(copied ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(configuration.content.trimmingCharacters(in: .newlines), forType: .string)
                copied = true
            }
            .buttonStyle(.plain).font(.system(size: 13, weight: .semibold)).foregroundStyle(WorkspaceTheme.focus).clickCursor()
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(WorkspaceTheme.field, in: RoundedRectangle(cornerRadius: 8))
        .markdownMargin(top: 8, bottom: 8)
    }
}
