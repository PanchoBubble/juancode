import JuancodeCore
import SwiftUI

/// Uses the same stored threads as canvas pins, including threads created outside chat.
struct DesignCommentsPanel: View {
    let shown: ShownDesignFrame
    @Binding var selected: String?
    @Environment(AppModel.self) private var model
    @State private var threads: [DesignFrameThread] = []
    private var replies: [String: String] { store.commentReplies[shown.path] ?? [:] }
    @State private var includeResolved = false
    @State private var busy: Set<String> = []
    @State private var error: String?
    @State private var loaded = false
    @FocusState private var replying: String?

    private var store: DesignsStore { model.designs }
    private var frames: [DesignFrame] { (store.pages[shown.path] ?? []).flatMap(\.frames) }
    private var version: Double {
        max(store.version(shown.path) ?? 0, frames.map { store.frameVersion(shown.path, $0.id) }.max() ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(shown.docName).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer()
                Toggle("Resolved", isOn: $includeResolved).toggleStyle(.checkbox).font(.system(size: 11))
            }
            .padding(.horizontal, 12).padding(.top, 8)
            if let error {
                VStack(alignment: .leading, spacing: 6) {
                    Text(error).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.error)
                    WorkspaceButton(action: { Task { await reload() } }) { Text("Refresh comments") }
                }.padding(.horizontal, 12)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if !loaded { WorkspaceProgress(value: nil, label: "Loading comments") }
                    if loaded && error == nil && threads.filter({ includeResolved || !$0.comment.resolved }).isEmpty {
                        Text("No open comments").font(.system(size: 12)).foregroundStyle(WorkspaceTheme.secondary)
                    }
                    ForEach(threads.filter { includeResolved || !$0.comment.resolved }) { thread in
                        threadView(thread)
                    }
                }.padding(12)
            }
        }
        .task(id: "\(shown.path)|\(version)|\(frames.map(\.id).joined(separator: ","))") {
            await reload()
        }
    }

    private func threadView(_ thread: DesignFrameThread) -> some View {
        let c = thread.comment
        let sendReply = {
            guard let reply = replies[c.id], !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            update(thread, reply: reply)
        }
        return VStack(alignment: .leading, spacing: 8) {
            WorkspaceButton(role: .selected, action: { select(thread) }) {
                Label(thread.frame.name, systemImage: "bubble.left").lineLimit(1)
            }
            Text(c.text).font(.system(size: 12)).textSelection(.enabled)
            Text(c.author).font(.system(size: 10)).foregroundStyle(WorkspaceTheme.secondary)
            ForEach(c.replies) { reply in
                VStack(alignment: .leading, spacing: 4) {
                    Text(reply.author).font(.system(size: 11, weight: .semibold))
                    Text(reply.text).font(.system(size: 12)).textSelection(.enabled)
                }.padding(.top, 6)
            }
            TextField("Write a reply…", text: Binding(get: { replies[c.id] ?? "" }, set: { store.commentReplies[shown.path, default: [:]][c.id] = $0 }), axis: .vertical)
                .textFieldStyle(.plain).lineLimit(2...5).padding(8)
                .focused($replying, equals: c.id).workspaceField(isFocused: replying == c.id)
                .multilineSubmit(sendReply)
            HStack {
                WorkspaceButton(role: .primary, action: sendReply) { Text("Reply") }
                    .disabled((replies[c.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy.contains(c.id))
                WorkspaceButton(action: { update(thread, resolved: !c.resolved) }) { Text(c.resolved ? "Reopen" : "Resolve") }
                    .disabled(busy.contains(c.id))
                if busy.contains(c.id) { WorkspaceProgress(value: nil, label: "Saving comment") }
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkspaceTheme.field, in: RoundedRectangle(cornerRadius: 8))
    }

    private func select(_ thread: DesignFrameThread) {
        store.show(path: shown.path, frameId: thread.frame.id)
        selected = DesignChatPins.sent(store.chats[shown.path] ?? [])[thread.comment.id]?.id
        store.selectedComment = selected == nil ? thread.comment.id : nil
    }

    private func reload() async {
        let path = shown.path
        do {
            var result: [DesignFrameThread] = []
            for frame in frames {
                let comments = try await store.comments(path: path, frame: frame.id)
                result += comments.map { DesignFrameThread(frame: frame, comment: $0) }
            }
            guard !Task.isCancelled else { return }
            threads = result
            loaded = true
            if error?.hasPrefix("Comments unavailable") == true { error = nil }
        } catch {
            if !Task.isCancelled { self.error = "Comments unavailable: \(error.localizedDescription)"; loaded = true }
        }
    }

    private func update(_ thread: DesignFrameThread, reply: String? = nil, resolved: Bool? = nil) {
        let id = thread.comment.id, path = shown.path
        guard busy.insert(id).inserted else { return }
        error = nil
        Task {
            defer { busy.remove(id) }
            do {
                try await store.updateComment(path: path, id: id, reply: reply, resolved: resolved)
                if let reply, store.commentReplies[path]?[id] == reply { store.commentReplies[path]?[id] = nil }
                await reload()
                await store.loadChat(path)
            } catch { self.error = "Comment not saved: \(error.localizedDescription)" }
        }
    }
}

struct DesignFrameThread: Identifiable {
    let frame: DesignFrame
    let comment: DesignComment
    var id: String { comment.id }
}
