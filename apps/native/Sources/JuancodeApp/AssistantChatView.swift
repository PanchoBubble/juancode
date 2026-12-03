import SwiftUI
import JuancodeCore

/// The dock's chat: the assistant agent's conversation as messages, not a terminal.
/// Reads the daemon's chat projection of the session transcript
/// (`GET /api/sessions/{id}/messages`) and sends through the session's own input path,
/// so it is the same real CLI session the terminal shows.
struct AssistantChatView: View {
    @Environment(OracleModel.self) private var oracle
    @Environment(AppModel.self) private var model
    @State private var messages: [ChatMessage] = []
    @State private var loaded = false
    @State private var draft = ""
    /// What was just sent, shown until the transcript catches up with it.
    @State private var pending: String?
    @FocusState private var composerFocused: Bool

    struct ChatMessage: Decodable, Identifiable, Equatable {
        let seq: UInt64
        let role: String
        let tool: String?
        let text: String
        var id: UInt64 { seq }
    }

    private enum Row: Identifiable {
        case user(ChatMessage), assistant(ChatMessage), tools([ChatMessage])
        var id: UInt64 {
            switch self {
            case let .user(m), let .assistant(m): m.seq
            case let .tools(ms): ms[0].seq
            }
        }
    }

    private var sessionId: String? { oracle.oracleSessionId }
    private var activity: SessionActivity? { sessionId.flatMap { model.activity($0) } }

    var body: some View {
        VStack(spacing: 0) {
            if oracle.showTerminal {
                OracleTerminalView()
            } else {
                conversation
            }
            Divider()
            composer.padding(12)
        }
        .task(id: sessionId) { await follow(sessionId) }
        .onChange(of: oracle.chatFocusToken) { _, _ in if !oracle.showTerminal { composerFocused = true } }
        .onAppear { if !oracle.showTerminal { composerFocused = true } }
    }

    // MARK: Conversation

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
                    .frame(maxWidth: 680)
                    .padding(16)
                    .frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: messages.last?.seq) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: pending) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            if !loaded && sessionId != nil {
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
        if case let .start(resume) = oracle.chatState {
            HStack(spacing: 8) {
                Text(resume ? "This chat is paused." : "The assistant isn't running.").foregroundStyle(.secondary)
                Button(resume ? "Resume" : "Start") { oracle.startAgent() }.controlSize(.small).clickCursor()
            }.font(.system(size: 13))
        } else if oracle.chatState == .starting || sessionId == nil {
            working("Starting…")
        } else if activity == .waitingInput {
            HStack(spacing: 10) {
                Image(systemName: "questionmark.bubble").foregroundStyle(.orange)
                Text("The assistant is asking you something in the terminal.").font(.system(size: 13))
                Spacer(minLength: 8)
                Button("Answer") { oracle.showTerminal = true; oracle.focusChat() }.controlSize(.small).clickCursor()
            }
            .padding(12)
            .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 10))
        } else if activity == .busy || pending != nil {
            working("Working…")
        }
    }

    private func working(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).font(.system(size: 13)).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func rowView(_ row: Row) -> some View {
        switch row {
        case let .user(m): userBubble(m.text)
        case let .assistant(m): assistantText(m.text)
        case let .tools(ms): toolsRow(ms)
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
        }
    }

    private func assistantText(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(Self.blocks(text).enumerated()), id: \.offset) { _, block in
                if block.code {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(block.text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                            .padding(10)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 8))
                } else {
                    Text(Self.markdown(block.text)).font(.system(size: 13)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
            Text("Used \(calls.count == 1 ? "1 tool" : "\(calls.count) tools") · \(names.joined(separator: ", "))")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    // MARK: Composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Message the assistant", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(1...8)
                .focused($composerFocused)
                .onSubmit(send)
            HStack(spacing: 10) {
                Menu {
                    ForEach([ProviderId.claude, .codex], id: \.self) { provider in
                        Button {
                            if provider != oracle.oracleProvider { oracle.newOracle(provider: provider) }
                        } label: {
                            if provider == oracle.oracleProvider { Label(provider.rawValue.capitalized, systemImage: "checkmark") }
                            else { Text(provider.rawValue.capitalized) }
                        }
                    }
                } label: {
                    Text(oracle.oracleProvider.rawValue.capitalized).font(.caption)
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Which CLI this chat runs on. The sessions it starts use the same one, with its default model. Switching starts a new chat.")
                Button {
                    oracle.showTerminal.toggle()
                    oracle.focusChat()
                } label: {
                    Image(systemName: oracle.showTerminal ? "bubble.left.and.text.bubble.right" : "apple.terminal")
                }
                .buttonStyle(.borderless)
                .help(oracle.showTerminal ? "Show the chat" : "Show the terminal")
                .accessibilityLabel(oracle.showTerminal ? "Show the chat" : "Show the terminal")
                .clickCursor()
                Spacer()
                Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.system(size: 20)) }
                    .buttonStyle(.borderless)
                    .disabled(trimmed.isEmpty)
                    .help("Send (Return). Option-Return adds a line.")
                    .accessibilityLabel("Send")
                    .clickCursor()
            }
        }
        .padding(10)
        .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.appDivider))
    }

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func send() {
        let text = trimmed
        guard !text.isEmpty else { return }
        if let session = oracle.session { session.submit(text) } else { oracle.receiveAsk(text) }
        pending = text
        draft = ""
    }

    // MARK: Feed

    /// Re-read the conversation while the view is up. Local and cheap; the daemon keeps
    /// the records, so a missed tick is caught by the next one.
    private func follow(_ id: String?) async {
        messages = []; loaded = false
        guard let id else { return }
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
            try? await Task.sleep(for: .seconds(activity == .busy || pending != nil ? 1 : 3))
        }
    }

    // MARK: Shaping

    /// Consecutive tool calls fold into one row; thinking and tool output stay out of the chat.
    private static func rows(_ messages: [ChatMessage]) -> [Row] {
        var rows: [Row] = []
        for m in messages {
            switch m.role {
            case "user": rows.append(.user(m))
            case "assistant": rows.append(.assistant(m))
            case "toolCall":
                if case let .tools(calls)? = rows.last { rows[rows.count - 1] = .tools(calls + [m]) }
                else { rows.append(.tools([m])) }
            default: break
            }
        }
        return rows
    }

    /// Splits a reply on ``` fences into prose and code blocks. An unclosed fence runs to the end.
    static func blocks(_ text: String) -> [(code: Bool, text: String)] {
        var out: [(code: Bool, text: String)] = []
        var lines: [Substring] = []
        var code = false
        func flush() {
            let joined = lines.joined(separator: "\n")
            if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.append((code, joined)) }
            lines = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { flush(); code.toggle() } else { lines.append(line) }
        }
        flush()
        return out
    }

    private static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}
