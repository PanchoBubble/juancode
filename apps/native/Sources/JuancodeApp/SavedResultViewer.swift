import MarkdownUI
import SwiftUI
import JuancodeCore

struct UnreadResultDot: View {
    static let color = Color(red: 1, green: 69.0 / 255, blue: 58.0 / 255)
    var body: some View {
        Circle().fill(Self.color).frame(width: 6, height: 6)
            .accessibilityLabel("Unread result")
    }
}

/// A snapshot over the mounted terminal: opening and closing never changes its selection or PTY.
struct SavedResultViewer: View {
    @Environment(AppModel.self) private var model
    let item: AttentionItem
    @State private var transcript = false
    @State private var pending = false
    @State private var error: String?

    private func subtitle(_ result: SavedSessionResult) -> String {
        let project = (result.session.cwd as NSString).lastPathComponent
        return "\(result.role?.capitalized ?? (result.chainId == nil ? "Solo" : "Orchestrator")) · \(project)"
    }

    var body: some View {
        if let result = item.result {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(result.session.title).font(.system(size: 14, weight: .semibold))
                        Text(subtitle(result)).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Label("Finished", systemImage: "checkmark").font(.system(size: 11)).foregroundStyle(.green)
                    Button { model.closeSavedOutput() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).help("Close")
                }.padding(16)
                HStack {
                    Picker("Saved output", selection: $transcript) {
                        Text("Result").tag(false)
                        Text("Transcript").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                        .disabled(result.messages.isEmpty)
                    Spacer()
                    Text("Saved output").foregroundStyle(.secondary)
                }.font(.system(size: 11)).padding(.horizontal, 16).padding(.bottom, 12)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if !transcript && !result.messages.isEmpty {
                            Markdown(result.output.isEmpty ? "No output saved." : result.output).markdownTheme(.assistantChat)
                        } else if result.messages.isEmpty {
                            Text(OutputInbox.orPlaceholder(OutputInbox.stripANSI(result.output)))
                                .font(.system(size: 12, design: .monospaced))
                        } else {
                            ForEach(result.messages) { message in
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(message.role == "user" ? "You" : message.role.capitalized)
                                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                                    Text(message.text).font(.system(size: 12))
                                }
                            }
                        }
                    }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(18)
                }.id(transcript)
                Text(result.closedAt == nil ? "Output saved to History" : "Session closed · Output saved to History")
                    .font(.system(size: 10)).foregroundStyle(.secondary).padding(16)
                if let error { Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal, 16) }
                Divider()
                HStack(spacing: 12) {
                    if item.isUnreadResult {
                        Button("Mark read", systemImage: "checkmark") {
                            pending = true
                            Task {
                                defer { pending = false }
                                do {
                                    try await model.markResultRead(id: item.id)
                                    if model.savedOutputId == item.id { model.closeSavedOutput() }
                                } catch { self.error = error.localizedDescription }
                            }
                        }.disabled(pending)
                    }
                    if model.showingAgentMap, model.canOpenMapTerminal(item.sessionId) {
                        Button("Open terminal", systemImage: "terminal") { model.agentMap(.terminal(item.sessionId)) }
                    }
                    Button("Close") { model.closeSavedOutput() }
                    Spacer(minLength: 0)
                    Text(item.isUnreadResult ? "Unread until marked read" : "Read")
                        .font(.system(size: 10)).foregroundStyle(item.isUnreadResult ? UnreadResultDot.color : .secondary)
                }.font(.system(size: 11)).padding(16)
            }
            .foregroundStyle(AgentMapStyle.label)
            .background(AgentMapStyle.canvas)
            .overlay(alignment: .leading) { Divider() }
            .accessibilityIdentifier("saved-result-\(item.id)")
        }
    }
}
