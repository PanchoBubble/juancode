import JuancodeWire
import SwiftUI

/// A session as a chat, like the Mac's Assistant chat: the daemon's chat projection of the
/// transcript (`GET /api/sessions/{id}/messages`, relayed), folded by the same
/// `ChatTranscript.rows` the desktop uses, drawn with stock SwiftUI. The terminal stays
/// attached underneath; prompts and approvals are answered there.
struct SessionChatView: View {
    let core: RemoteCore
    let sessionId: String
    /// What was just sent, shown until the transcript catches up with it.
    @Binding var pending: String?
    var showTerminal: () -> Void
    @State private var messages: [ChatTranscript.Message] = []
    @State private var loaded = false
    /// While a keyboard is up, a tap on the chat only closes it (rows do not take it).
    @State private var keyboardUp = false

    private var activity: SessionActivity? { core.activity[sessionId] }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if loaded, messages.isEmpty, pending == nil {
                        Text("No messages yet.").foregroundStyle(Tok.secondary).frame(maxWidth: .infinity)
                    }
                    ForEach(ChatTranscript.rows(messages, openTurn: activity == .busy)) { row($0) }
                    if let pending { userBubble(pending).opacity(0.6) }
                    status
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(12)
                .allowsHitTesting(!keyboardUp)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .contentShape(Rectangle())
            .onTapGesture {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
            .onChange(of: messages.count) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: pending) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
        }
        .background(Tok.bg)
        .overlay { if !loaded { ProgressView() } }
        .task(id: sessionId) { await follow() }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardUp = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
    }

    @ViewBuilder private var status: some View {
        if activity == .waitingInput {
            Button(action: showTerminal) {
                Label("Asking you something in the terminal. Answer", systemImage: "questionmark.bubble")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered).tint(Tok.waiting)
        } else if activity == .busy || pending != nil {
            HStack(spacing: 8) { ProgressView(); Text("Working").font(.caption).foregroundStyle(Tok.secondary) }
        }
    }

    private func row(_ row: ChatTranscript.Row) -> AnyView {
        switch row {
        case let .user(m): AnyView(userBubble(ChatTranscript.images(m.text).text))
        case let .assistant(m, final):
            AnyView(Label { markdown(m.text).foregroundStyle(final ? Tok.text : Tok.secondary) } icon: {
                Image(systemName: "sparkles").foregroundStyle(final ? Tok.claude : Tok.secondary)
            })
        case let .tools(calls):
            AnyView(DisclosureGroup {
                ForEach(calls) { call in
                    Text("\(call.tool ?? "Tool")  \(call.text.split(separator: "\n").first.map(String.init) ?? "")")
                        .font(.caption.monospaced()).foregroundStyle(Tok.secondary).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } label: {
                let names = calls.compactMap(\.tool).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                Label("Used \(calls.count == 1 ? "1 tool" : "\(calls.count) tools") · \(names.joined(separator: ", "))",
                      systemImage: "wrench.and.screwdriver")
                    .font(.caption).foregroundStyle(Tok.secondary).lineLimit(2)
            })
        case let .note(_, note):
            AnyView(DisclosureGroup {
                Text(note.detail).font(.caption).foregroundStyle(Tok.secondary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(note.title).font(.caption.weight(.medium))
                        if let summary = note.summary { Text(summary).font(.caption).foregroundStyle(Tok.secondary).lineLimit(2) }
                    }
                } icon: { Image(systemName: "bell") }
            })
        case let .background(rows):
            AnyView(DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) { ForEach(rows) { self.row($0) } }.opacity(0.8)
            } label: {
                let updates = rows.filter { if case .note = $0 { true } else { false } }.count
                Label("Background · \(updates == 1 ? "1 session update" : "\(updates) session updates")", systemImage: "tray.full")
                    .font(.caption).foregroundStyle(Tok.secondary)
            })
        case .compacted:
            AnyView(HStack {
                VStack { Divider() }
                Text("Context compacted").font(.caption).foregroundStyle(Tok.secondary).fixedSize()
                VStack { Divider() }
            })
        }
    }

    private func userBubble(_ text: String) -> some View {
        HStack {
            Spacer(minLength: 40)
            Text(text).textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Tok.blue.opacity(0.25), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    /// Stock markdown: inline styles and links, the text's own line breaks kept.
    private func markdown(_ text: String) -> some View {
        let attributed = (try? AttributedString(
            markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
        return Text(attributed).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Re-read the conversation while the view is up, as the desktop chat does.
    private func follow() async {
        var comps = URLComponents(url: core.pairing.server.appending(path: "api/sessions/\(sessionId)/messages"),
                                  resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "limit", value: "400")]
        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(core.pairing.token)", forHTTPHeaderField: "Authorization")
        while !Task.isCancelled {
            if let (data, response) = try? await URLSession.shared.data(for: req),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let page = try? JSONDecoder().decode(ChatTranscript.Page.self, from: data) {
                if page.messages != messages { messages = page.messages }
                if let p = pending, page.messages.contains(where: { $0.role == "user" && $0.text.contains(p) }) { pending = nil }
            }
            loaded = true
            try? await Task.sleep(for: .seconds(activity == .busy || pending != nil ? 1 : 3))
        }
    }
}
