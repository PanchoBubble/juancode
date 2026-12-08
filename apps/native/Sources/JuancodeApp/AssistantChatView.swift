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
        var id: UInt64 {
            switch self {
            case let .user(m), let .assistant(m, _), let .note(m, _): m.seq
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
        .overlay { if dropTargeted { dropOverlay } }
        .task(id: sessionId) { await follow(sessionId) }
        .onChange(of: sessionId) { _, _ in composerFocused = true; pending = nil; draft = ""; attachments = [] }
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
        let rows = Self.rows(messages)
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
        if let resume = startState {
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
        } else if activity == .busy || pending != nil {
            working("Working…")
        }
    }

    private func working(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).tint(.accentColor)
            Text(text).font(.system(size: 13)).foregroundStyle(.tint)
        }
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
        }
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
            HStack(spacing: 10) {
                Menu {
                    Section("This chat runs on \(oracle.oracleProvider.rawValue.capitalized)") {
                        ForEach([ProviderId.claude, .codex], id: \.self) { provider in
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
                Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.system(size: 20)) }
                    .buttonStyle(.borderless)
                    .disabled((trimmed.isEmpty && attachments.isEmpty) || session == nil)
                    .help("Send (Return). Option-Return adds a line.")
                    .accessibilityLabel("Send")
                    .clickCursor()
            }
        }
        .padding(10)
        .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .strokeBorder(composerFocused ? Color.accentColor.opacity(0.6) : Color.appDivider))
    }

    private var dropOverlay: some View {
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
        pending = text.isEmpty ? nil : text
        draft = ""
        attachments = []
    }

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
    static func rows(_ messages: [ChatMessage]) -> [Row] {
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
        return closeTurns(rows)
    }

    private static func append(_ row: Row, to rows: inout [Row], _ inner: inout [Row]?) {
        func add(_ list: inout [Row]) {
            if case let .tools(new) = row, case let .tools(calls)? = list.last { list[list.count - 1] = .tools(calls + new) }
            else { list.append(row) }
        }
        if inner != nil { add(&inner!) } else { add(&rows) }
    }

    /// Each turn's last reply is final, so the narration before it can be dimmed.
    private static func closeTurns(_ rows: [Row]) -> [Row] {
        var rows = rows
        var last: Int?
        func close() {
            if let j = last, case let .assistant(m, _) = rows[j] { rows[j] = .assistant(m, final: true) }
            last = nil
        }
        for i in rows.indices {
            switch rows[i] {
            case .assistant: last = i
            case .user, .note, .background: close()
            case .tools: break
            }
        }
        close()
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
