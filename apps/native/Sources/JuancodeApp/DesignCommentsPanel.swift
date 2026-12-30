import JuancodeCore
import SwiftUI

/// One live collection per viewer, including the popover hosted in a separate window.
@MainActor @Observable final class DesignThreads {
    var items: [DesignFrameThread] = []
    var loaded = false
    var error: String?
    var retry = 0
}

/// Uses the same stored threads as canvas pins, including threads created outside chat.
struct DesignCommentsPanel: View {
    let shown: ShownDesignFrame
    @Binding var selected: String?
    @Environment(AppModel.self) private var model
    let threads: DesignThreads
    private var replies: [String: String] { store.commentReplies[shown.path] ?? [:] }
    @State private var includeResolved = false
    private var busy: Set<String> { store.savingComments }
    @State private var error: String?
    @FocusState private var replying: String?

    private var store: DesignsStore { model.designs }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(shown.docName).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer()
                Toggle("Resolved", isOn: $includeResolved).toggleStyle(.checkbox).font(.system(size: 11))
            }
            .padding(.horizontal, 12).padding(.top, 8)
            if let error = error ?? threads.error {
                VStack(alignment: .leading, spacing: 6) {
                    Text(error).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.error)
                    WorkspaceButton(action: { self.error = nil; threads.retry += 1 }) { Text("Refresh comments") }
                }.padding(.horizontal, 12)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if !threads.loaded { WorkspaceProgress(value: nil, label: "Loading comments") }
                        if threads.loaded && error == nil && threads.error == nil && threads.items.filter({ includeResolved || !$0.comment.resolved }).isEmpty {
                            Text("No open comments").font(.system(size: 12)).foregroundStyle(WorkspaceTheme.secondary)
                        }
                        ForEach(threads.items.filter { includeResolved || !$0.comment.resolved }) { thread in
                            threadView(thread)
                        }
                    }.padding(12)
                }
                .onChange(of: store.selectedComment, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
                .onChange(of: threads.items.map(\.id)) { if let id = store.selectedComment { proxy.scrollTo(id, anchor: .center) } }
            }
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
        .background(store.selectedComment == c.id ? WorkspaceTheme.selection : WorkspaceTheme.field,
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(store.selectedComment == c.id ? WorkspaceTheme.accent : WorkspaceTheme.border))
    }

    private func select(_ thread: DesignFrameThread) {
        store.show(path: shown.path, frameId: thread.frame.id)
        selected = DesignChatPins.sent(store.chats[shown.path] ?? [])[thread.comment.id]?.id
        store.selectedComment = thread.comment.id
    }

    private func update(_ thread: DesignFrameThread, reply: String? = nil, resolved: Bool? = nil) {
        let id = thread.comment.id, path = shown.path
        error = nil
        Task {
            do {
                try await store.updateComment(path: path, id: id, reply: reply, resolved: resolved)
            } catch { self.error = "Comment not saved: \(error.localizedDescription)" }
        }
    }
}

struct DesignFrameThread: Identifiable {
    let frame: DesignFrame
    let comment: DesignComment
    var id: String { comment.id }
}
