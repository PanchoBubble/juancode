import SwiftUI
import UniformTypeIdentifiers

struct AssistantConnectionSettings: View {
    @State private var selection: Provider?
    @State private var notice: String?

    private enum Provider: String, Identifiable, CaseIterable {
        case gmail, calendar, slack

        var id: Self { self }
        var name: String {
            switch self {
            case .gmail: "Gmail"
            case .calendar: "Google Calendar"
            case .slack: "Slack"
            }
        }
    }

    var body: some View {
        Form {
            Section("Read-only connections") {
                ForEach(Provider.allCases) { provider in
                    Button("Connect \(provider.name)…") { selection = provider }
                }
                if let notice { Text(notice).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .sheet(item: $selection) { provider in
            SetupSheet(provider: provider) {
                notice = "\(provider.name) saved. Restart the Oracle sidecar, then open Assistant → Today → Source coverage to enable analysis."
                selection = nil
            }
        }
    }

    private struct SetupSheet: View {
        var provider: Provider
        var saved: () -> Void
        @Environment(\.dismiss) private var dismiss
        @State private var choosingFile = false
        @State private var file: URL?
        @State private var account = ""
        @State private var calendar = "primary"
        @State private var labels = "INBOX"
        @State private var from = Date.now.addingTimeInterval(-7 * 86_400)
        @State private var to = Date.now.addingTimeInterval(7 * 86_400)
        @State private var task: Task<Void, Never>?
        @State private var error: String?

        var body: some View {
            VStack(alignment: .leading, spacing: 16) {
                Text("Connect \(provider.name)").font(.title2)
                if provider == .slack {
                    Text("Install a custom Slack app with read-only history user scopes. If your workspace requires approval, ask a workspace owner or app manager. Import the approved grant with the channels and dates you want Juancode to read.")
                    Link("Open Slack app settings", destination: URL(string: "https://api.slack.com/apps")!)
                } else {
                    Text("Enable the \(provider.name) API in Google Cloud and download a Desktop app OAuth client JSON. A managed Workspace account may require administrator approval.")
                    Link("Open Google OAuth settings", destination: URL(string: "https://console.cloud.google.com/auth/clients")!)
                    TextField("Google account email", text: $account)
                    if provider == .gmail {
                        TextField("Gmail label IDs, comma-separated", text: $labels)
                    } else {
                        TextField("Calendar ID", text: $calendar)
                    }
                    DatePicker("Read from", selection: $from)
                    DatePicker("Read until", selection: $to)
                }
                HStack {
                    Button(provider == .slack ? "Choose Slack grant JSON…" : "Choose Google client JSON…") {
                        choosingFile = true
                    }
                    if let file { Text(file.lastPathComponent).lineLimit(1) }
                }
                Text("The JSON file must be owner-only (chmod 600).").font(.caption).foregroundStyle(.secondary)
                if let error { Text(error).foregroundStyle(.red) }
                if task != nil {
                    ProgressView("Waiting for \(provider.name) setup…").controlSize(.small)
                }
                HStack {
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(provider == .slack ? "Import grant" : "Continue in browser") { connect() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(file == nil || task != nil || (provider != .slack && (account.isEmpty || from >= to)))
                }
            }
            .padding(24)
            .frame(width: 520)
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.json]) { result in
                switch result {
                case let .success(url): file = url; error = nil
                case .failure: error = "Could not select the JSON file."
                }
            }
            .onDisappear { task?.cancel() }
        }

        private func connect() {
            guard let file else { return }
            var payload: [String: Any] = ["kind": provider.rawValue, "path": file.path]
            if provider != .slack {
                let dates = ISO8601DateFormatter()
                var selection: [String: Any] = [
                    "accountId": account.trimmingCharacters(in: .whitespacesAndNewlines),
                    "from": dates.string(from: from),
                    "to": dates.string(from: to)
                ]
                if provider == .gmail {
                    selection["labelIds"] = labels.split(separator: ",").map {
                        $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                } else {
                    selection["calendarId"] = calendar.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                payload["selection"] = selection
            }
            error = nil
            task = Task {
                defer { task = nil }
                do {
                    struct Result: Decodable { let saved: Bool }
                    let result: Result = try await NativeAssistantClient().request(
                        path: "connections", body: JSONSerialization.data(withJSONObject: payload)
                    )
                    guard result.saved else { throw AssistantFailure.invalidAction }
                    try Task.checkCancellation()
                    saved()
                } catch {
                    if !Task.isCancelled {
                        self.error = "Setup could not complete. Check that the sidecar is up to date, the JSON is owner-only, and provider approval was granted."
                    }
                }
            }
        }
    }
}
