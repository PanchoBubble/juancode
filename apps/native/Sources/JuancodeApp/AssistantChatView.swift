import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MarkdownUI
import JuancodeCore
import JuancodeClient

/// An assistant chat in the main pane: the Oracle session's conversation as messages,
/// not a terminal. Opened with `OracleModel.openAssistantChat(id)`.
/// Reads the daemon's chat projection of the session transcript
/// (`GET /api/sessions/{id}/messages`) and sends through the session's own input path,
/// so it is the same real CLI session the terminal shows.
struct AssistantChatView: View {
    let sessionId: String
    @Environment(OracleModel.self) private var oracle
    @Environment(AppModel.self) private var model
    @State private var messages: [ChatMessage] = []
    @State private var loaded = false
    @State private var draft = ""
    /// What was just sent, shown until the transcript catches up with it.
    @State private var pending: String?
    /// Files to hand the agent with the next message: dropped, picked or pasted.
    @State private var attachments: [URL] = []
    @State private var pickingFiles = false
    /// A file drag is over the pane: shows the drop overlay.
    @State private var dropTargeted = false
    @State private var pasteMonitor: Any?
    /// When the running turn began, for the working line's elapsed time.
    @State private var turnStart: Date?
    /// Esc went to the pty; waiting for the turn to go idle.
    @State private var stopping = false
    /// "Stopped after Ns", until the next message.
    @State private var stoppedAfter: Int?
    /// The running tool's input, unfolded under the working line.
    @State private var showToolInput = false
    /// The "Waiting on N sessions" list folded into the composer's chip, and unfolded from it.
    @State private var kidsFolded = false
    @State private var kidsUnfolded = false
    @State private var showContext = false
    @FocusState private var composerFocused: Bool

    struct ChatMessage: Decodable, Identifiable, Equatable {
        let seq: UInt64
        let role: String
        let tool: String?
        let text: String
        var id: UInt64 { seq }
    }

    enum Row: Identifiable {
        /// `final`: the turn's last reply; the narration before it is dimmed.
        case user(ChatMessage), assistant(ChatMessage, final: Bool), tools([ChatMessage])
        /// Text the sidecar typed into the session (a finished-session update, a carried-over
        /// conversation), not something you wrote.
        case note(ChatMessage, Note)
        /// A run of session notifications and the Assistant's reactions to them, folded.
        case background([Row])
        /// The CLI's compact summary: a divider, never a bubble (juancode-ioxf).
        case compacted(ChatMessage)
        var id: UInt64 {
            switch self {
            case let .user(m), let .assistant(m, _), let .note(m, _), let .compacted(m): m.seq
            case let .tools(ms): ms[0].seq
            case let .background(rows): rows[0].id
            }
        }
    }

    /// Starts an Assistant reply meant for the owner while it handles session notifications
    /// (a result, a blocker, a question). The oracle AGENTS.md template teaches it.
    static let ownerMarker = "[owner]"

    struct Note: Equatable {
        var sessionId: String?
        var title: String
        var detail: String
        /// One or two lines under the title: the RESULT status, else the output's first line.
        var summary: String? = nil
    }

    private var activity: SessionActivity? { model.activity(sessionId) }
    private var session: (any LiveSession)? { model.liveSession(sessionId) }
    /// Paused (true) or never started (false) when nothing runs this chat. The Oracle
    /// state machine only speaks for the active chat; any other one is paused if not live.
    private var startState: Bool? {
        if oracle.oracleSessionId == sessionId {
            if case let .start(resume) = oracle.chatState { return resume }
            return nil
        }
        return session == nil ? true : nil
    }

    private var meta: SessionMeta? { model.sessions.first { $0.id == sessionId } }
    /// The sidecar's compaction of this chat, while the chat runs.
    private var compaction: ChatCompaction? { session == nil ? nil : oracle.compaction[sessionId] }
    private var compacting: Bool { compaction?.state == .running }
    private var turnRunning: Bool { activity == .busy || pending != nil }
    /// Work this chat dispatched that is still going: the "Waiting on N sessions" list.
    private var runningKids: [SessionMeta] {
        let ids = AssistantLineage(sessions: model.sessions, chats: Set(oracle.oracleSessions.map(\.id)))
            .descendants(of: sessionId)
        return model.sessions.filter { ids.contains($0.id) && [.busy, .waitingInput].contains(model.activity($0.id)) }
    }

    var body: some View {
        VStack(spacing: 0) {
            conversation
            composer.frame(maxWidth: Self.columnWidth)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(maxWidth: .infinity)
        }
        .background(Color.appPanel)
        // The whole pane takes a file drop, not just the composer.
        .dropDestination(for: URL.self) { urls, _ in
            let before = attachments.count
            attachments = Self.adding(urls, to: attachments)
            return attachments.count > before
        } isTargeted: { dropTargeted = $0 }
        .overlay { if dropTargeted { Self.dropOverlay } }
        .task(id: sessionId) { await follow(sessionId) }
        .onChange(of: oracle.handedFiles, initial: true) { _, _ in takeHandedFiles() }
        .onChange(of: sessionId) { _, _ in
            composerFocused = true; pending = nil; draft = ""; attachments = []; takeHandedFiles()
            turnStart = nil; stopping = false; stoppedAfter = nil; kidsFolded = false; kidsUnfolded = false
        }
        .onChange(of: activity, initial: true) { _, now in
            if now == .busy {
                if turnStart == nil { turnStart = Date() }
            } else if now != nil {
                if stopping, let turnStart { stoppedAfter = Int(Date().timeIntervalSince(turnStart)) }
                stopping = false; showToolInput = false
                if pending == nil { turnStart = nil }
            }
        }
        .onChange(of: runningKids.isEmpty) { _, empty in if empty { kidsFolded = false; kidsUnfolded = false } }
        .onChange(of: oracle.chatFocusToken) { _, _ in composerFocused = true }
        .onAppear { composerFocused = true; installPasteMonitor() }
        .onChange(of: composerFocused) { _, focused in oracle.composerFocused = focused }
        .onDisappear {
            oracle.composerFocused = false
            if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
            pasteMonitor = nil
        }
    }

    // MARK: Conversation

    /// The reading column.
    static let columnWidth: CGFloat = 760

    @ViewBuilder private var conversation: some View {
        let rows = Self.rows(messages, openTurn: turnRunning)
        if rows.isEmpty && pending == nil {
            emptyState
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(rows) { row in rowView(row) }
                        if let pending { userBubble(pending).opacity(0.6) }
                        status
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .frame(maxWidth: Self.columnWidth)
                    .padding(16)
                    .frame(maxWidth: .infinity)
                }
                .modifier(TopAlignedChatScroll())
                .onChange(of: messages.last?.seq) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: pending) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            if !loaded {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "sparkles").font(.system(size: 28)).foregroundStyle(.tint)
                Text("What can I help with?").font(.title3.weight(.semibold))
                Text("I can start Claude or Codex sessions in your projects, check on the ones running, and file tickets.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 360)
                status
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The one line under the last message: what the agent is doing right now.
    @ViewBuilder private var status: some View {
        if let resume = startState, resume, let code = meta?.exitCode, code != 0 {
            HStack(spacing: 10) {
                Image(systemName: "xmark.circle").foregroundStyle(SidebarStyle.danger)
                Text("The assistant stopped unexpectedly (exit \(code)).").font(.system(size: 13))
                Spacer(minLength: 8)
                Button("Resume") {
                    if oracle.oracleSessionId == sessionId { oracle.startAgent() } else { oracle.openAssistantChat(sessionId) }
                }.controlSize(.small).clickCursor()
            }
            .padding(12)
            .background(SidebarStyle.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(SidebarStyle.danger.opacity(0.45)))
        } else if let resume = startState {
            HStack(spacing: 8) {
                Text(resume ? "This chat is paused." : "The assistant isn't running.").foregroundStyle(.secondary)
                Button(resume ? "Resume" : "Start") {
                    if oracle.oracleSessionId == sessionId { oracle.startAgent() } else { oracle.openAssistantChat(sessionId) }
                }.controlSize(.small).clickCursor()
            }.font(.system(size: 13))
        } else if oracle.oracleSessionId == sessionId && oracle.chatState == .starting {
            working("Starting…")
        } else if activity == .waitingInput {
            HStack(spacing: 10) {
                Image(systemName: "questionmark.bubble").foregroundStyle(.orange)
                Text("The assistant is asking you something in the terminal.").font(.system(size: 13))
                Spacer(minLength: 8)
                Button("Answer") { oracle.showTerminal = true }.controlSize(.small).clickCursor()
            }
            .padding(12)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.orange.opacity(0.45)))
        } else if turnRunning {
            workingLine
        } else {
            if compaction?.state == .failed { compactFailedNotice }
            if let stoppedAfter {
                Label("Stopped after \(stoppedAfter)s", systemImage: "stop.circle")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            }
            if !kidsFolded, !runningKids.isEmpty { kidsList }
        }
    }

    /// What the running turn is doing, from the newest feed entry since your message.
    enum Phase: Equatable {
        case waiting, thinking, writing
        case running(tool: String, input: String)
    }

    static func phase(_ messages: [ChatMessage]) -> Phase {
        guard let last = messages.last else { return .waiting }
        switch last.role {
        case "thinking", "toolResult": return .thinking
        case "toolCall": return .running(tool: last.tool ?? "tool", input: last.text)
        case "assistant": return .writing
        default: return .waiting
        }
    }

    private var workingLine: some View {
        let phase = pending != nil ? .waiting : Self.phase(messages)
        let label: String = if stopping { "Stopping…" } else if compacting { "Compacting context" } else {
            switch phase {
            case .waiting: "Waiting for reply"
            case .thinking: "Thinking"
            case .writing: "Writing"
            case let .running(tool, _): "Running \(tool)"
            }
        }
        let input: String? = if case let .running(_, input) = phase, !compacting, !stopping, !input.isEmpty { input } else { nil }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                WorkingSpinner(size: 10)
                Text(label).font(.system(size: 13, weight: .medium))
                if input != nil {
                    Button { showToolInput.toggle() } label: {
                        Image(systemName: showToolInput ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                    }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .accessibilityLabel(showToolInput ? "Hide the tool input" : "Show the tool input")
                    .clickCursor()
                }
                if let turnStart {
                    TimelineView(.periodic(from: turnStart, by: 1)) { context in
                        Text(Self.elapsed(context.date.timeIntervalSince(turnStart)))
                            .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: 8)
                // Interrupting a compact would leave the chat full.
                if !compacting && !stopping { Text("esc to stop").font(.caption).foregroundStyle(.tertiary) }
            }
            if showToolInput, let input {
                Text(input).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(3).textSelection(.enabled)
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    /// "12s", "4m 05s": the whole turn, so it never jumps back with the phase.
    static func elapsed(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return s < 60 ? "\(s)s" : String(format: "%dm %02ds", s / 60, s % 60)
    }

    private func working(_ text: String) -> some View {
        HStack(spacing: 8) {
            WorkingSpinner(size: 10)
            Text(text).font(.system(size: 13, weight: .medium))
        }
    }

    private var compactFailedNotice: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "gauge.with.dots.needle.100percent").foregroundStyle(SidebarStyle.danger)
            Text("Couldn't compact this chat. It tries again after the next turn; if that fails too, \(oracle.oracleProvider.rawValue.capitalized) compacts itself when it fills up.")
                .font(.system(size: 13))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SidebarStyle.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(SidebarStyle.danger.opacity(0.45)))
    }

    /// The sessions this chat dispatched that are still working. The turn is over; this is not busy.
    private var kidsList: some View {
        let kids = runningKids
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("Waiting on \(kids.count == 1 ? "1 session" : "\(kids.count) sessions")").font(.caption.weight(.medium))
                Text("· I'll report back when they finish").font(.caption).foregroundStyle(.tertiary)
            }.padding(.bottom, 2)
            ForEach(kids, id: \.id) { kid in
                Button { model.selection = kid.id } label: {
                    HStack(spacing: 8) {
                        ProviderIcon(provider: kid.provider, size: 11)
                        Text(kid.title).font(.system(size: 12)).lineLimit(1)
                        Spacer(minLength: 8)
                        if model.activity(kid.id) == .busy { WorkingSpinner(size: 10) }
                        else { Circle().fill(SidebarStyle.waiting).frame(width: 7, height: 7) }
                        if let pct = kid.usage?.contextPercent {
                            Text("\(pct)%").font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundStyle(SidebarStyle.contextColor(pct, live: true))
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).clickCursor()
                .help("Open \(kid.title)")
            }
        }
        .padding(10)
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.appDivider))
    }

    @ViewBuilder private func rowView(_ row: Row) -> some View {
        switch row {
        case let .user(m): userBubble(m.text)
        case let .assistant(m, final):
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "sparkles").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(final ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary)).frame(width: 16).padding(.top, 2)
                assistantText(m.text).foregroundStyle(final ? Color.primary : Color.secondary)
            }
        case let .tools(ms): toolsRow(ms)
        case let .note(_, note): noteRow(note)
        case let .background(rows): backgroundRow(rows)
        case let .compacted(m): compactedDivider(m)
        }
    }

    private func compactedDivider(_ m: ChatMessage) -> some View {
        // The sidecar remembers what % set off the latest compact; older dividers just say so.
        let latest = messages.last { Self.isCompactSummary($0) }?.seq == m.seq
        let was = latest ? compaction.flatMap { [.done, .failed].contains($0.state) ? $0.percent : nil } : nil
        return HStack(spacing: 8) {
            Rectangle().fill(Color.appDivider).frame(height: 1)
            Label("Context compacted" + (was.map { " · was \($0)%" } ?? ""), systemImage: "arrow.down.right.and.arrow.up.left")
                .font(.caption).foregroundStyle(.secondary).fixedSize()
            Rectangle().fill(Color.appDivider).frame(height: 1)
        }
        .padding(.vertical, 4)
        .help(m.text)
    }

    private func backgroundRow(_ rows: [Row]) -> some View {
        let updates = rows.filter { if case .note = $0 { true } else { false } }.count
        return DisclosureGroup {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(rows) { AnyView(rowView($0)) }
            }.padding(.top, 4).opacity(0.8)
        } label: {
            Label {
                Text("Background · \(updates == 1 ? "1 session update" : "\(updates) session updates")")
                    .font(.caption).foregroundStyle(.secondary)
            } icon: {
                Image(systemName: "tray.full").foregroundStyle(.secondary)
            }
        }
    }

    private func userBubble(_ text: String) -> some View {
        HStack {
            Spacer(minLength: 60)
            Text(text)
                .font(.system(size: 13))
                .textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.accentColor.opacity(0.35)))
        }
        .padding(.top, 10)
    }

    private func assistantText(_ text: String) -> some View {
        Markdown(text)
            .markdownTheme(.assistantChat)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func noteRow(_ note: Note) -> some View {
        let session = note.sessionId.flatMap { id in model.sessions.first { $0.id == id } }
        return DisclosureGroup {
            Text(note.detail).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
        } label: {
            let (icon, color) = Self.noteStyle(note.title)
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.map { "\(note.title): \($0.title)" }
                        ?? note.sessionId.map { "\(note.title): \($0.prefix(8))" } ?? note.title)
                        .font(.caption.weight(.medium)).foregroundStyle(color).lineLimit(1)
                    if let summary = note.summary {
                        Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            } icon: {
                Image(systemName: icon).foregroundStyle(color)
            }
        }
    }

    private func toolsRow(_ calls: [ChatMessage]) -> some View {
        let names = calls.compactMap(\.tool).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        return DisclosureGroup {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(calls) { call in
                    Text("\(call.tool ?? "Tool")  \(call.text.split(separator: "\n").first.map(String.init) ?? "")")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
            }.padding(.top, 4)
        } label: {
            Label {
                Text("Used \(calls.count == 1 ? "1 tool" : "\(calls.count) tools") · \(names.joined(separator: ", "))")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            } icon: {
                Image(systemName: "wrench.and.screwdriver").foregroundStyle(.purple)
            }
        }
    }

    // MARK: Composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if kidsFolded, kidsUnfolded, !runningKids.isEmpty { kidsList }
            if !attachments.isEmpty { attachmentChips }
            TextField("Message the assistant", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(1...8)
                .focused($composerFocused)
                // A vertical TextField submits on ⇧⏎ too; make it a newline like chat apps,
                // inserted at the caret by the focused field editor (not appended to the end).
                .onKeyPress(.return, phases: .down) { press in
                    guard press.modifiers.contains(.shift) else { return .ignored }
                    if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                        editor.insertNewlineIgnoringFieldEditor(nil)
                    } else {
                        draft += "\n"
                    }
                    return .handled
                }
                .onSubmit(send)
                // Esc stops the turn, with or without a draft; never a compact.
                .onKeyPress(.escape) {
                    guard turnRunning, !compacting, session != nil else { return .ignored }
                    stop()
                    return .handled
                }
            HStack(spacing: 10) {
                Menu {
                    Section("This chat runs on \(oracle.oracleProvider.rawValue.capitalized)") {
                        ForEach(OracleModel.chatProviders, id: \.self) { provider in
                            Button("New chat on \(provider.rawValue.capitalized)") { oracle.newAssistantChat(provider: provider) }
                        }
                    }
                } label: {
                    Text(oracle.oracleProvider.rawValue.capitalized).font(.caption)
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help("This chat and the sessions it starts run on \(oracle.oracleProvider.rawValue.capitalized), with its default model. A chat can't change CLI; pick one to start a new chat.")
                Button { pickingFiles = true } label: { Image(systemName: "paperclip") }
                .buttonStyle(.borderless)
                .help("Attach images or files")
                .accessibilityLabel("Attach files")
                .clickCursor()
                .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.image, .item],
                              allowsMultipleSelection: true) { result in
                    if case let .success(urls) = result { attachments = Self.adding(urls, to: attachments) }
                }
                Button { oracle.showTerminal = true } label: { Image(systemName: "apple.terminal") }
                .buttonStyle(.borderless)
                .help("Show the terminal")
                .accessibilityLabel("Show the terminal")
                .clickCursor()
                Spacer()
                if kidsFolded, !runningKids.isEmpty { kidsChip }
                contextGauge
                if turnRunning, !compacting, trimmed.isEmpty, attachments.isEmpty, session != nil {
                    Button(action: stop) { Image(systemName: "stop.circle.fill").font(.system(size: 20)) }
                        .buttonStyle(.borderless)
                        .disabled(stopping)
                        .help("Stop (Esc)")
                        .accessibilityLabel("Stop")
                        .clickCursor()
                } else {
                    Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.system(size: 20)) }
                        .buttonStyle(.borderless)
                        .disabled((trimmed.isEmpty && attachments.isEmpty) || session == nil)
                        .help("Send (Return). Option-Return adds a line.")
                        .accessibilityLabel("Send")
                        .clickCursor()
                }
            }
        }
        .padding(10)
        .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .strokeBorder(composerFocused ? Color.accentColor.opacity(0.6) : Color.appDivider))
    }

    private var kidsChip: some View {
        Button { kidsUnfolded.toggle() } label: {
            HStack(spacing: 4) {
                WorkingSpinner(size: 9)
                Text("\(runningKids.count) running").font(.caption)
                Image(systemName: kidsUnfolded ? "chevron.down" : "chevron.up").font(.system(size: 8, weight: .semibold))
            }
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Color.appDivider.opacity(0.5), in: Capsule())
        }
        .buttonStyle(.plain).foregroundStyle(.secondary).clickCursor()
        .help(kidsUnfolded ? "Hide the sessions this chat started" : "Show the sessions this chat started")
    }

    /// The chat's context in the composer bar: the % on a 12 pt gauge, or the compaction under way.
    @ViewBuilder private var contextGauge: some View {
        let usage = meta?.usage
        let pct = usage?.contextPercent
        let (text, fill, color): (String?, Double?, Color) = switch compaction?.state {
        case .queued: ("\(compaction!.percent)% · compacts after this turn", Double(compaction!.percent) / 100, SidebarStyle.warn)
        case .running: ("Compacting…", 0.3, SidebarStyle.warn)
        case .done: ("compacted", nil, .secondary)
        case .failed: (pct.map { "\($0)%" }, pct.map { Double($0) / 100 }, SidebarStyle.danger)
        case nil:
            if let pct { ("\(pct)%", Double(pct) / 100, pct < 60 ? .secondary : SidebarStyle.contextColor(pct, live: true)) }
            else { (usage?.contextTokens.map(SessionUsageFormat.tokens), nil, .secondary) }
        }
        if let text {
            Button { showContext.toggle() } label: {
                HStack(spacing: 5) {
                    if let fill {
                        ZStack {
                            Circle().stroke(color.opacity(0.25), lineWidth: 2)
                            Circle().trim(from: 0, to: min(1, fill)).stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }.frame(width: 12, height: 12)
                    }
                    Text(text).font(.caption.monospacedDigit()).foregroundStyle(color)
                }
            }
            .buttonStyle(.plain).clickCursor()
            .accessibilityLabel("Context: \(text)")
            .popover(isPresented: $showContext, arrowEdge: .top) { contextDetails(usage) }
        }
    }

    private func contextDetails(_ usage: SessionUsage?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let pct = usage?.contextPercent {
                Text("\(pct)% of context").font(.system(size: 13, weight: .semibold))
            }
            if let tokens = usage?.contextTokens {
                Text([SessionUsageFormat.tokens(tokens) + (usage?.contextWindow.map { " of \(SessionUsageFormat.tokens($0))" } ?? "") + " tokens",
                      usage?.model].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let cost = SessionUsageFormat.cost(usage?.costUsd) {
                Text("Est. \(cost) this chat").font(.caption).foregroundStyle(.secondary)
            }
            Text("Compacts itself at 80%, between turns. Same chat; the summary replaces the older turns for the assistant.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(width: 280, alignment: .leading)
    }

    private func takeHandedFiles() {
        guard !oracle.handedFiles.isEmpty else { return }
        attachments = Self.adding(oracle.handedFiles, to: attachments)
        oracle.handedFiles = []
    }

    static var dropOverlay: some View {
        RoundedRectangle(cornerRadius: 12)
            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.08)))
            .overlay {
                Label("Drop to attach", systemImage: "paperclip")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
            .padding(8)
            .allowsHitTesting(false)
    }

    /// `urls`' files appended to `existing`, each file once.
    static func adding(_ urls: [URL], to existing: [URL]) -> [URL] {
        var result = existing
        for url in urls where url.isFileURL && !result.contains(url) { result.append(url) }
        return result
    }

    private var attachmentChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(attachments, id: \.self) { url in
                    HStack(spacing: 4) {
                        if let thumb = Self.thumbnail(url) {
                            Image(nsImage: thumb).resizable().scaledToFill()
                                .frame(width: 28, height: 28)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        } else {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                                .resizable().frame(width: 16, height: 16)
                        }
                        Text(url.lastPathComponent).font(.caption).lineLimit(1)
                        Button { attachments.removeAll { $0 == url } } label: { Image(systemName: "xmark").font(.system(size: 9)) }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove \(url.lastPathComponent)")
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.appDivider.opacity(0.5), in: Capsule())
                }
            }
        }
    }

    /// The image itself for an image file, else nil (the chip shows the file's icon).
    private static func thumbnail(_ url: URL) -> NSImage? {
        guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else { return nil }
        // The composer re-renders per keystroke; don't reread the file each time.
        if let hit = thumbnails.object(forKey: url as NSURL) { return hit }
        guard let image = NSImage(contentsOf: url) else { return nil }
        thumbnails.setObject(image, forKey: url as NSURL)
        return image
    }
    private static let thumbnails = NSCache<NSURL, NSImage>()

    /// ⌘V while the composer has focus: an image or a copied file becomes an attachment;
    /// plain text falls through to the field. A SwiftUI TextField pastes text only.
    private func installPasteMonitor() {
        guard pasteMonitor == nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard composerFocused,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v" else { return event }
            let files = Self.pastedFiles(from: .general)
            guard !files.isEmpty else { return event }
            attachments = Self.adding(files, to: attachments)
            return nil
        }
    }

    /// File URLs on the pasteboard, else its image saved to a temporary PNG; empty for text.
    static func pastedFiles(from pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                          options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return urls }
        guard let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return [] }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("juancode-paste-\(UUID().uuidString.prefix(8)).png")
        do { try png.write(to: url) } catch { return [] }
        return [url]
    }

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func send() {
        let text = trimmed
        guard !text.isEmpty || !attachments.isEmpty else { return }
        // Not running: keep the draft; the status line offers Start/Resume.
        guard let session else { return }
        // Each file goes in as its own pasted path, exactly what a drop on the session
        // terminal types; the CLI turns an image path into an image. Then the message.
        let paths = attachments.map { shellQuote($0.path) + " " }
        func deliver(_ rest: ArraySlice<String>) {
            guard let next = rest.first else {
                if text.isEmpty { session.write("\r") } else { session.submit(text) }
                return
            }
            session.insert(next) { outcome in
                guard outcome == .delivered else { return }
                // A beat for the CLI to read the file and show it as attached before the Enter.
                Task { @MainActor in try? await Task.sleep(for: .milliseconds(300)); deliver(rest.dropFirst()) }
            }
        }
        deliver(paths[...])
        if turnStart == nil { turnStart = Date() }
        stoppedAfter = nil
        if !runningKids.isEmpty { kidsFolded = true }
        pending = text.isEmpty ? nil : text
        draft = ""
        attachments = []
    }

    /// Esc to the pty: the CLI's own interrupt, which keeps the conversation.
    private func stop() {
        guard let session, !stopping else { return }
        session.write(Self.stopKeystroke)
        stopping = true
    }
    static let stopKeystroke: [UInt8] = [0x1b]

    // MARK: Feed

    /// Re-read the conversation while the view is up. Local and cheap; the daemon keeps
    /// the records, so a missed tick is caught by the next one.
    private func follow(_ id: String) async {
        messages = []; loaded = false
        let url = URL(string: "\(Config.rustCoreBaseURL)/api/sessions/\(id)/messages?limit=400")!
        struct Body: Decodable { let messages: [ChatMessage] }
        while !Task.isCancelled {
            if let (data, response) = try? await URLSession.shared.data(from: url),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let body = try? JSONDecoder().decode(Body.self, from: data) {
                if body.messages != messages { messages = body.messages }
                if let p = pending, body.messages.contains(where: { $0.role == "user" && $0.text.contains(p) }) { pending = nil }
                loaded = true
            }
            await Nap.duration(.seconds(activity == .busy || pending != nil ? 1 : 3))
        }
    }

    // MARK: Shaping

    /// Consecutive tool calls fold into one row; thinking and tool output stay out of the chat.
    /// From a session notification until your next message, everything is background and
    /// folds into one row per run, except a reply that starts with `ownerMarker`.
    /// `openTurn`: the last turn is still running, so its latest reply stays dimmed narration.
    static func rows(_ messages: [ChatMessage], openTurn: Bool = false) -> [Row] {
        var rows: [Row] = []
        var inner: [Row]?  // non-nil while handling notifications
        func flush() {
            if let group = inner, !group.isEmpty { rows.append(.background(closeTurns(group))) }
            if inner != nil { inner = [] }
        }
        for var m in messages {
            if m.role == "user" {
                // Codex sends AGENTS.md and its environment as user turns; they are setup, not chat.
                if m.text.hasPrefix("# AGENTS.md instructions for") || m.text.hasPrefix("<environment_context>") { continue }
                // The sidecar's `/compact` and its output are plumbing; the summary becomes the divider.
                if m.text.hasPrefix("<command-name>/compact") || m.text.hasPrefix("<local-command-") { continue }
                if isCompactSummary(m) { flush(); inner = nil; rows.append(.compacted(m)); continue }
                let note = note(m.text)
                if note?.title.hasPrefix("Session") == true { if inner == nil { inner = [] } } else { flush(); inner = nil }
                append(note.map { .note(m, $0) } ?? .user(m), to: &rows, &inner)
            } else if m.role == "assistant" {
                let owner = m.text.hasPrefix(ownerMarker)
                if owner {
                    m = ChatMessage(seq: m.seq, role: m.role, tool: m.tool,
                                    text: m.text.dropFirst(ownerMarker.count).trimmingCharacters(in: .whitespacesAndNewlines))
                    flush()
                }
                if owner, inner != nil { rows.append(.assistant(m, final: false)) }
                else { append(.assistant(m, final: false), to: &rows, &inner) }
            } else if m.role == "toolCall" {
                append(.tools([m]), to: &rows, &inner)
            }
        }
        flush()
        return closeTurns(rows, open: openTurn)
    }

    /// Claude Code's compact summary, recorded as a user entry after its `compact_boundary`.
    static func isCompactSummary(_ m: ChatMessage) -> Bool {
        m.role == "user" && m.text.hasPrefix("This session is being continued from a previous conversation")
    }

    private static func append(_ row: Row, to rows: inout [Row], _ inner: inout [Row]?) {
        func add(_ list: inout [Row]) {
            if case let .tools(new) = row, case let .tools(calls)? = list.last { list[list.count - 1] = .tools(calls + new) }
            else { list.append(row) }
        }
        if inner != nil { add(&inner!) } else { add(&rows) }
    }

    /// Each turn's last reply is final, so the narration before it can be dimmed.
    private static func closeTurns(_ rows: [Row], open: Bool = false) -> [Row] {
        var rows = rows
        var last: Int?
        func close() {
            if let j = last, case let .assistant(m, _) = rows[j] { rows[j] = .assistant(m, final: true) }
            last = nil
        }
        for i in rows.indices {
            switch rows[i] {
            case .assistant: last = i
            case .user, .note, .background, .compacted: close()
            case .tools: break
            }
        }
        if !open { close() }
        return rows
    }

    /// Recognises what the sidecar types into the session, so it isn't drawn as your words.
    static func note(_ text: String) -> Note? {
        // Claude Code records a long typed notification wrapped as `<pasted_content …>`, after blank lines.
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var body = text
        if text.hasPrefix("<pasted_content") {
            var lines = text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst()
            if lines.last?.trimmingCharacters(in: .whitespaces).hasPrefix("</pasted_content") == true { lines = lines.dropLast() }
            body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if body.hasPrefix("[Session notification") {
            let lines = body.split(separator: "\n", maxSplits: 2)
            struct Payload: Decodable { let sessionId: String?; let state: String?; let output: String? }
            let payload = lines.count > 1 ? try? JSONDecoder().decode(Payload.self, from: Data(lines[1].utf8)) : nil
            let state = payload?.state.map { $0 == "idle" ? "finished" : $0 } ?? "update"
            let output = payload?.output?.isEmpty == false ? payload!.output! : nil
            let outLines = output?.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let summary = outLines?.first { $0.lowercased().hasPrefix("status:") } ?? outLines?.first { $0 != "RESULT" }
            return Note(sessionId: payload?.sessionId, title: "Session \(state)", detail: output ?? body,
                        summary: summary)
        }
        if text.hasPrefix("[The previous conversation was closed") {
            return Note(sessionId: nil, title: "Carried over from the previous conversation", detail: text)
        }
        return nil
    }

    /// Icon and colour for a sidecar note, from the session state in its title.
    private static func noteStyle(_ title: String) -> (String, Color) {
        let t = title.lowercased()
        if t.contains("finished") { return ("checkmark.circle.fill", .green) }
        if t.contains("waiting") { return ("exclamationmark.bubble.fill", .orange) }
        if t.contains("error") || t.contains("fail") || t.contains("exited") { return ("xmark.octagon.fill", .red) }
        if t.contains("carried over") { return ("arrow.uturn.backward.circle", .secondary) }
        return ("bell.fill", .blue)
    }
}

/// A short chat starts at the top, as other chat apps do; once it overflows it opens on,
/// and follows, the latest message.
private struct TopAlignedChatScroll: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content
                .defaultScrollAnchor(.top, for: .alignment)
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.bottom, for: .sizeChanges)
        } else {
            // shortcut: macOS 14 has no per-role anchor, so it opens at the top; new messages still scroll down.
            content.defaultScrollAnchor(.top)
        }
    }
}

extension Theme {
    /// GitHub markdown at the chat's size (headings, lists, tables, fenced code), keeping
    /// the chat's inline look: pink inline code, orange bold, accent links.
    @MainActor
    static let assistantChat: Theme = Theme.gitHub
        .text { FontSize(13) }
        .code {
            FontFamilyVariant(.monospaced)
            FontSize(.em(0.9))
            ForegroundColor(.pink)
            BackgroundColor(Color.pink.opacity(0.1))
        }
        .strong { FontWeight(.semibold); ForegroundColor(.orange) }
        .link { ForegroundColor(.accentColor) }
}
