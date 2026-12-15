import SwiftUI
import JuancodeCore

struct UnreadResultDot: View {
    static let color = Color(red: 1, green: 69.0 / 255, blue: 58.0 / 255)
    var body: some View {
        Circle().fill(Self.color).frame(width: 6, height: 6)
            .accessibilityLabel("Unread result")
    }
}

struct UnreadResultsFooter: View {
    @Environment(AppModel.self) private var model
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            HStack(spacing: 7) {
                if model.unreadResultCount > 0 { UnreadResultDot() }
                Text("Unread results").font(.system(size: 11, weight: .semibold))
                Text("\(model.unreadResultCount)")
                    .font(.system(size: 10).monospacedDigit())
                    .padding(.horizontal, 5).background(Capsule().fill(UnreadResultDot.color.opacity(0.18)))
                Spacer(minLength: 0)
                Image(systemName: showing ? "chevron.down" : "chevron.up").font(.system(size: 9))
            }
            .padding(8).contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 5).fill(UnreadResultDot.color.opacity(model.unreadResultCount > 0 ? 0.09 : 0)))
        }
        .buttonStyle(.plain).clickCursor()
        .padding(.horizontal, SidebarStyle.margin).padding(.vertical, 6)
        .popover(isPresented: $showing, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Unread results").fontWeight(.semibold)
                    Spacer()
                    Text("\(model.unreadResultCount) new").foregroundStyle(UnreadResultDot.color)
                    if !model.unreadResults.isEmpty {
                        Button("Clear all") { model.clearAllUnreadResults() }
                            .buttonStyle(.link).clickCursor().help("Mark every result read")
                    }
                }.padding(12)
                if model.unreadResults.isEmpty {
                    Text("All results read").foregroundStyle(.secondary).padding(12)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(model.unreadResults) { item in
                                Button {
                                    showing = false
                                    model.openSavedOutput(id: item.id)
                                } label: {
                                    HStack(spacing: 6) {
                                        UnreadResultDot()
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack {
                                                Text(item.result?.session.title ?? item.sessionId).fontWeight(.semibold).lineLimit(1)
                                                Spacer(minLength: 4)
                                                Text(SessionDateFormat.age(msSinceEpoch: Int(item.createdAt)))
                                                    .font(.system(size: 10)).foregroundStyle(.secondary)
                                            }
                                            Text(Self.subtitle(item)).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }.padding(10).contentShape(Rectangle())
                                }.buttonStyle(.plain).clickCursor().help("Read output")
                            }
                        }
                    }.frame(maxHeight: 300)
                }
            }.font(.system(size: 11)).frame(width: 260)
        }
    }

    static func subtitle(_ item: AttentionItem) -> String {
        guard let result = item.result else { return "" }
        let project = (result.session.cwd as NSString).lastPathComponent
        return "\(result.role?.capitalized ?? (result.chainId == nil ? "Solo" : "Orchestrator")) · \(project)"
    }
}

/// A snapshot over the mounted terminal: opening and closing never changes its selection or PTY.
struct SavedResultViewer: View {
    @Environment(AppModel.self) private var model
    let item: AttentionItem
    @State private var pending = false
    @State private var error: String?

    var body: some View {
        if let result = item.result {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(result.session.title).font(.system(size: 14, weight: .semibold))
                        Text(UnreadResultsFooter.subtitle(item)).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Label("Finished", systemImage: "checkmark").font(.system(size: 11)).foregroundStyle(.green)
                    Button { model.closeSavedOutput() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).help("Back to terminal")
                }.padding(16)
                HStack {
                    Text("Transcript").fontWeight(.semibold)
                    Spacer()
                    Text("Saved output").foregroundStyle(.secondary)
                }.font(.system(size: 11)).padding(.horizontal, 16).padding(.bottom, 12)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if result.messages.isEmpty {
                            Text(result.output).font(.system(size: 12, design: .monospaced))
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
                }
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
                    Button("Back to terminal") { model.closeSavedOutput() }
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
