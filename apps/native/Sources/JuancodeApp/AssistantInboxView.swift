import SwiftUI

/// Source nudges live here even when no morning brief has been generated or banners are off.
struct AssistantInboxView: View {
    @Bindable var assistant: AssistantModel

    var body: some View {
        if let receipts = assistant.snapshot?.notifications, !receipts.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Assistant notifications · \(assistant.unreadNotificationCount) unread")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Button("Mark all read") { Task { await assistant.markAllNotificationsRead() } }
                        .disabled(assistant.unreadNotificationCount == 0)
                }
                ForEach(receipts) { receipt in
                    let item = assistant.snapshot?.items.first { $0.id == receipt.itemId }
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .top) {
                            if receipt.read != true {
                                Circle().fill(Color.accentColor).frame(width: 6, height: 6).padding(.top, 5)
                            }
                            Text(receipt.title ?? item?.title ?? "Your morning brief is ready")
                                .font(.system(size: 12, weight: receipt.read == true ? .regular : .semibold))
                            Spacer()
                            Button(receipt.read == true ? "Mark unread" : "Mark read") {
                                Task { await assistant.markNotification(receipt.id, read: receipt.read != true) }
                            }
                        }
                        if let body = receipt.body ?? item?.body {
                            Text(body).font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        if let link = item?.link, let url = URL(string: link), ["https", "http"].contains(url.scheme) {
                            Link("Open source ↗", destination: url).font(.system(size: 12))
                        }
                    }
                    .padding(.vertical, 5)
                }
            }
            .buttonStyle(.link)
            .padding(12)
            .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
