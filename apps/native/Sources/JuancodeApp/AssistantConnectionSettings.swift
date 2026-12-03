import SwiftUI
import UniformTypeIdentifiers

struct AssistantConnectionSettings: View {
    @Bindable var assistant: AssistantModel
    @State private var selection: Provider?
    @State private var notice: String?
    @AppStorage("assistant.sampleData") private var sampleData = false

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
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                AssistantViews(assistant: assistant, inSettings: true)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Accounts").font(.system(size: 13, weight: .semibold))
                    HStack {
                        ForEach(Provider.allCases) { provider in
                            Button("Connect \(provider.name)…") { selection = provider }
                        }
                    }
                    if let notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
                    Text("Read-only. Juancode never sends or changes anything in these accounts.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Developer").font(.system(size: 13, weight: .semibold))
                    Toggle("Use sample data", isOn: $sampleData)
                    Text("Shows a made-up plan. No accounts are read.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(20)
        }
        .frame(width: 560, height: 560)
        .sheet(item: $selection) { provider in
            SetupSheet(provider: provider) {
                notice = "\(provider.name) connected. Restart the Oracle sidecar, then turn it on under Sources above."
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
                    TextField("Google account email (optional: read from Google after consent)", text: $account)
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
                Text(provider == .slack
                     ? "The JSON file must be owner-only (chmod 600)."
                     : "Defaults to ~/.juancode/google-oauth-client.json. The JSON file must be owner-only (chmod 600).")
                    .font(.caption).foregroundStyle(.secondary)
                if let error { Text(error).foregroundStyle(.red) }
                if task != nil {
                    ProgressView("Waiting for \(provider.name) setup…").controlSize(.small)
                }
                HStack {
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(provider == .slack ? "Import grant" : "Continue in browser") { connect() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(task != nil || (provider == .slack ? file == nil : from >= to))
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
            // Mail cannot arrive from the future, so a far end date only keeps Gmail from going stale.
            .onAppear { if provider == .gmail { to = .now.addingTimeInterval(365 * 86_400) } }
            .onDisappear { task?.cancel() }
        }

        private func connect() {
            var payload: [String: Any] = ["kind": provider.rawValue]
            if let file { payload["path"] = file.path } else if provider == .slack { return }
            if provider != .slack {
                let dates = ISO8601DateFormatter()
                var selection: [String: Any] = [
                    "from": dates.string(from: from),
                    "to": dates.string(from: to)
                ]
                let email = account.trimmingCharacters(in: .whitespacesAndNewlines)
                if !email.isEmpty { selection["accountId"] = email }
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
