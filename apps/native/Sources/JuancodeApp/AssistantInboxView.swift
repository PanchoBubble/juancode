import SwiftUI

struct AssistantInboxView: View {
    @Bindable var assistant: AssistantModel
    let showBrief: () -> Void
    @State private var expanded: String?
    @State private var unreadOnly = false

    var body: some View {
        let receipts = assistant.snapshot?.notifications ?? []
        let shown = receipts.reversed().filter { !unreadOnly || $0.read != true || expanded == $0.id }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("Filter notifications", selection: $unreadOnly) {
                    Text("All").tag(false)
                    Text("Unread (\(assistant.unreadNotificationCount))").tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    .onChange(of: unreadOnly) { expanded = nil }
                Spacer()
                if assistant.unreadNotificationCount > 0 {
                    Button("Mark all as read") { Task { await assistant.markAllNotificationsRead() } }
                        .buttonStyle(.link).disabled(assistant.inboxUpdating)
                }
            }
            if shown.isEmpty {
                ContentUnavailableView(unreadOnly ? "You're caught up" : "No notifications yet", systemImage: "tray")
            }
            LazyVStack(spacing: 0) {
                ForEach(shown) { receipt in
                    row(receipt)
                    Divider()
                }
            }
            .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func row(_ receipt: AssistantNotificationReceipt) -> some View {
        let item = assistant.snapshot?.items.first { $0.id == receipt.itemId }
        let unread = receipt.read != true
        let open = expanded == receipt.id
        let title = receipt.title ?? item?.title ?? (receipt.itemId == nil ? "Your morning brief is ready" : "Reminder")
        let detail = receipt.body ?? item?.body ?? item?.whyNow
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Button {
                    Task { await assistant.markNotification(receipt.id, read: !unread) }
                } label: {
                    Image(systemName: unread ? "circle.fill" : "circle")
                        .font(.system(size: 9)).foregroundStyle(unread ? WorkspaceTheme.accent : WorkspaceTheme.secondary)
                        .frame(width: 22, height: 20).contentShape(Rectangle())
                }
                .help(unread ? "Mark as read" : "Mark as unread")
                .accessibilityLabel(unread ? "Mark \(title) as read" : "Mark \(title) as unread")
                Button {
                    expanded = open ? nil : receipt.id
                    if unread && !open { Task { await assistant.markNotification(receipt.id, read: true) } }
                } label: {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(title).font(.system(size: 13, weight: unread ? .semibold : .regular)).lineLimit(open ? nil : 2)
                            if let detail, !detail.isEmpty, detail != title {
                                Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(open ? nil : 1)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption).foregroundStyle(.secondary)
                    }.multilineTextAlignment(.leading).contentShape(Rectangle())
                }
            }.buttonStyle(.plain).disabled(assistant.inboxUpdating)
            if open {
                if receipt.itemId == nil {
                    Button("View daily brief", action: showBrief).buttonStyle(.link).padding(.leading, 30)
                } else if let link = item?.link, let url = URL(string: link), ["https", "http"].contains(url.scheme) {
                    Link("Open source ↗", destination: url).padding(.leading, 30)
                }
            }
        }.padding(12)
    }
}
