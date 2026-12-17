import SwiftUI

/// Today's Sources list: one row per coverage entry, with the switch that turns reading on or off.
/// A switch never flips by itself; it opens the turn-on sheet or the turn-off dialog and follows the snapshot.
struct AssistantSourcesView: View {
    @Bindable var assistant: AssistantModel
    @Environment(\.openSettings) private var openSettings
    @AppStorage("settings.tab") private var settingsTab = "shortcuts"
    @State private var enabling: AssistantCoverage?
    @State private var disabling: AssistantCoverage?

    private static let order = ["gmail", "calendar", "slack", "github", "beads", "call", "chat"]

    private var rows: [AssistantCoverage] {
        assistant.sources.enumerated().sorted { a, b in
            let l = Self.order.firstIndex(of: a.element.sourceKind) ?? Self.order.count
            let r = Self.order.firstIndex(of: b.element.sourceKind) ?? Self.order.count
            return l == r ? a.offset < b.offset : l < r
        }.map(\.element)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sources").font(.system(size: 13, weight: .semibold))
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, coverage in
                    if index > 0 { Rectangle().fill(Color.appHairline(0.08)).frame(height: 1) }
                    row(coverage)
                }
            }
            Text("Read-only. Nothing is sent or changed in your accounts.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .sheet(item: $enabling) { coverage in
            TurnOnSheet(assistant: assistant, coverage: coverage) { enabling = nil }
        }
        .confirmationDialog(disabling?.reason?.hasPrefix("Source selection changed") == true
                            ? "Reset saved evidence for changed selection?"
                            : "Turn off \(disabling.map { Self.name($0.sourceKind) } ?? "")?",
                            isPresented: Binding(get: { disabling != nil }, set: { if !$0 { disabling = nil } }),
                            titleVisibility: .visible) {
            if let source = disabling {
                if source.reason?.hasPrefix("Source selection changed") == true {
                    Button("Delete old saved evidence and review…", role: .destructive) {
                        disabling = nil
                        Task {
                            if await assistant.resetSourceConsent(source) { enabling = source }
                        }
                    }
                } else {
                    Button("Turn off, keep what was saved") { turnOff(source, purge: false) }
                    Button("Turn off and delete what was saved", role: .destructive) { turnOff(source, purge: true) }
                }
            }
            Button("Cancel", role: .cancel) { disabling = nil }
        } message: {
            Text(disabling?.reason?.hasPrefix("Source selection changed") == true
                 ? "The source selection changed. Delete saved evidence from the previous selection, then review consent for the new selection. Your account is not changed."
                 : "The assistant stops reading it. Your account is not changed.")
        }
    }

    private func turnOff(_ source: AssistantCoverage, purge: Bool) {
        disabling = nil
        Task { await assistant.perform(.source(kind: source.sourceKind, accountId: source.accountId, enabled: false, purge: purge)) }
    }

    private func row(_ coverage: AssistantCoverage) -> some View {
        let state = state(coverage)
        return HStack(spacing: 10) {
            Image(systemName: Self.symbol(coverage.sourceKind))
                .foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.name(coverage.sourceKind)).font(.system(size: 13))
                HStack(spacing: 6) {
                    if let account = Self.account(coverage) { Text(account).foregroundStyle(.secondary) }
                    Text(state.text).foregroundStyle(state.tint)
                }
                .font(.caption).lineLimit(1)
            }
            Spacer(minLength: 8)
            control(coverage, state.control)
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .help(Self.details(coverage))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func control(_ coverage: AssistantCoverage, _ control: Control) -> some View {
        switch control {
        case let .toggle(on):
            Toggle(Self.name(coverage.sourceKind), isOn: Binding(get: { on }, set: { value in
                if value { enabling = coverage } else { disabling = coverage }
            }))
            .labelsHidden().toggleStyle(.switch).controlSize(.small)
            .disabled(assistant.busy)
        case .resetConsent:
            Button("Review changed selection…") { disabling = coverage }
                .controlSize(.small).disabled(assistant.busy).clickCursor()
        case .connect, .reconnect:
            Button(control == .connect ? "Connect…" : "Reconnect…") {
                settingsTab = "assistant"
                openSettings()
            }
            .controlSize(.small).clickCursor()
        case .importCall:
            Button("Import…") { Task { await assistant.importCall() } }
                .controlSize(.small).disabled(assistant.busy).clickCursor()
        case .none:
            EmptyView()
        }
    }

    enum Control: Equatable { case toggle(Bool), connect, reconnect, importCall, resetConsent, none }

    private func state(_ c: AssistantCoverage) -> (text: String, tint: Color, control: Control) {
        let last = AssistantModel.date(c.lastSuccessAt).map { relativeTime(Int($0.timeIntervalSince1970 * 1000)) }
        if c.status == "fixture" { return ("Sample data", .secondary, .none) }
        if c.sourceKind == "call" {
            let count = assistant.snapshot?.sources.filter { $0.sourceKind == "call" }.count ?? 0
            return (count == 0 ? "Nothing imported" : "\(count) document\(count == 1 ? "" : "s")", .secondary, .importCall)
        }
        if c.accountId == "unconfigured" { return ("Not connected", .secondary, .connect) }
        if c.reason?.hasPrefix("Source selection changed") == true {
            return ("Selection changed; consent required", .orange, .resetConsent)
        }
        switch c.status {
        case "disabled":
            return (c.sourceKind == "chat" ? "What you tell the assistant in Chat" : "Off", .secondary, .toggle(false))
        case "partial":
            return (last.map { "Partly up to date, last read \($0)" } ?? "Reading for the first time…", .secondary, .toggle(true))
        case "ok":
            return (last.map { "Updated \($0)" } ?? "On", .secondary, .toggle(true))
        case "stale":
            return ("Out of date, last read \(last ?? "never")", .orange, .toggle(true))
        case "unauthorized":
            return ("Access expired", .red, .reconnect)
        case "unavailable":
            return ("Connected. Restart the Oracle sidecar to finish.", .orange, .none)
        default:
            return (c.status.capitalized, .secondary, .none)
        }
    }

    static func name(_ kind: String) -> String {
        switch kind {
        case "gmail": "Gmail"
        case "calendar": "Google Calendar"
        case "slack": "Slack"
        case "github": "GitHub"
        case "beads": "Beads"
        case "call": "Call notes"
        case "chat": "Assistant chat"
        default: kind.capitalized
        }
    }

    static func symbol(_ kind: String) -> String {
        switch kind {
        case "gmail": "envelope"
        case "calendar": "calendar"
        case "slack": "number"
        case "github": "chevron.left.forwardslash.chevron.right"
        case "beads": "checklist"
        case "call": "phone"
        case "chat": "bubble.left"
        default: "circle"
        }
    }

    /// The account worth printing: none for placeholders and the owner's own chat.
    static func account(_ c: AssistantCoverage) -> String? {
        ["unconfigured", "owner", ""].contains(c.accountId) || c.sourceKind == "call" ? nil : c.accountId
    }

    /// Scope, dates and the sidecar's reason stay out of the row and go in its tooltip.
    private static func details(_ c: AssistantCoverage) -> String {
        var lines = [c.scope]
        if c.coveredFrom != nil || c.coveredTo != nil { lines.append("Covered: \(c.coveredFrom ?? "?") → \(c.coveredTo ?? "?")") }
        if let reason = c.reason { lines.append(reason) }
        return lines.joined(separator: "\n")
    }
}

private struct TurnOnSheet: View {
    @Bindable var assistant: AssistantModel
    let coverage: AssistantCoverage
    let close: () -> Void

    var body: some View {
        let name = AssistantSourcesView.name(coverage.sourceKind)
        VStack(alignment: .leading, spacing: 16) {
            Text("Turn on \(name)?").font(.title3.weight(.semibold))
            Text("The assistant will read \(name)\(AssistantSourcesView.account(coverage).map { " for \($0)" } ?? "") and use it to plan your day.")
            VStack(alignment: .leading, spacing: 8) {
                Label("Text it reads is sent to Claude for analysis.", systemImage: "arrow.up.forward.app")
                Label("Short excerpts are saved on this Mac. Most expire after 30 days.", systemImage: "internaldrive")
                Label("It never sends messages or starts agents.", systemImage: "hand.raised")
            }
            if let disclosure = assistant.snapshot?.disclosure {
                DisclosureGroup("Full details") {
                    Text(disclosure).font(.caption).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let error = assistant.error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { close() }.keyboardShortcut(.cancelAction)
                Button("Turn on") {
                    Task {
                        await assistant.perform(.source(kind: coverage.sourceKind, accountId: coverage.accountId, enabled: true, purge: false))
                        if assistant.error == nil { close() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(assistant.busy)
            }
        }
        .padding(24).frame(width: 420)
    }
}
