import AppKit
import SwiftUI
import JuancodeClient

struct UsageAnalyticsSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var window = 30
    @State private var summary: AnalyticsSummary?
    @State private var loading = false
    @State private var error: String?
    @State private var confirmClear = false
    @State private var filter = "All"
    private let filters = ["All", "Views & Panels", "Shortcuts", "Actions"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Usage").font(.headline)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
            }.padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Window", selection: $window) {
                        Text("7d").tag(7)
                        Text("30d").tag(30)
                        Text("90d").tag(90)
                        Text("All").tag(0)
                    }.pickerStyle(.segmented).disabled(loading)
                    HStack {
                        Button("Refresh") { Task { await load() } }
                        Button("Copy JSON") { copyJSON() }.disabled(summary == nil)
                        Spacer()
                        Button("Clear UI Events", role: .destructive) { confirmClear = true }
                    }.disabled(loading)
                    if let error { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
                    if let summary {
                        if summary.sessions.total == 0 && summary.ui.topActions.isEmpty {
                            Text("No usage recorded in this window.").foregroundStyle(.secondary)
                        }
                        sessions(summary)
                        Divider()
                        providers(summary)
                        Divider()
                        actions(summary)
                        Divider()
                        daily(summary)
                    }
                }.padding(16)
            }
            Divider()
            Text("Strictly local — read from ~/.juancode/rust-core/juancoded-rust.db, never transmitted externally.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .frame(width: 560, height: 620)
        .task(id: window) { await load() }
        .alert("Clear UI events?", isPresented: $confirmClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear UI Events", role: .destructive) {
                Task {
                    loading = true
                    await model.core.analytics?.flush()
                    if await model.core.analytics?.clearEvents() == true {
                        await load()
                    } else {
                        error = "Could not clear UI events. Upgrade daemon (pnpm jc restart) or check its connection."
                        loading = false
                    }
                }
            }
        } message: {
            Text("Recorded UI events will be deleted for all time. Sessions history is preserved.")
        }
    }

    private func load() async {
        loading = true
        error = nil
        let result = await model.core.analytics?.fetchSummary(days: window == 0 ? nil : window)
        guard !Task.isCancelled else { return }
        summary = result
        if result == nil { error = "Upgrade daemon (pnpm jc restart) to view usage analytics. The daemon may be unreachable." }
        loading = false
    }

    private func copyJSON() {
        guard let summary, let data = try? JSONEncoder().encode(summary),
              let text = String(data: data, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func sessions(_ s: AnalyticsSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sessions").font(.headline)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]) {
                tile("Total", "\(s.sessions.total)")
                tile("Worktree", percent(s.sessions.worktree, of: s.sessions.total))
                tile("Dispatched", percent(s.sessions.dispatched, of: s.sessions.total))
                tile("Median duration", s.sessions.medianDurationMs.map { "\(Int($0 / 60000)) min" } ?? "—")
                tile("Resumes / sleeps", "\(s.lifecycle.resumed) / \(s.lifecycle.slept)")
                tile("Create / prompt failures", "\(s.lifecycle.createFailed) / \(s.sessions.promptFailures)")
            }
        }
    }

    private func percent(_ count: Int, of total: Int) -> String {
        total == 0 ? "0%" : "\(Int(Double(count) / Double(total) * 100))%"
    }

    private func tile(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.title3).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
    }

    private func providers(_ s: AnalyticsSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Providers & Models").font(.headline)
            ForEach(s.providers.sorted { $0.sessions > $1.sessions }, id: \.provider) { p in
                usageRow(p.provider, count: p.sessions, tokens: p.totalTokens, cost: p.costUsd,
                         maxCount: s.providers.map(\.sessions).max() ?? 1)
            }
            Text("Top models").font(.subheadline)
            ForEach(Array(s.models.sorted { $0.sessions > $1.sessions }.prefix(10)), id: \.model) { m in
                usageRow(m.model, count: m.sessions, tokens: m.totalTokens, cost: m.costUsd,
                         maxCount: s.models.map(\.sessions).max() ?? 1)
            }
        }
    }

    private func usageRow(_ name: String, count: Int, tokens: Int64, cost: Double, maxCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(name).lineLimit(1)
                Spacer()
                Text("\(count) sessions · \(tokens) tokens · est. \(cost, format: .currency(code: "USD"))")
                    .foregroundStyle(.secondary)
            }.font(.caption)
            ProgressView(value: Double(count), total: Double(max(1, maxCount)))
        }
    }

    private func actions(_ s: AnalyticsSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("UI Clicks & Shortcuts").font(.headline)
            Picker("Filter", selection: $filter) {
                ForEach(filters, id: \.self) { Text($0) }
            }.pickerStyle(.segmented)
            ForEach(Array(s.ui.topActions.filter { action in
                let view = action.name.hasPrefix("panel.") || action.name.hasPrefix("sheet.") || action.name.hasPrefix("map.panel.") || action.name.hasPrefix("map.sessionTab.")
                switch filter {
                case "Shortcuts": return action.kind == "shortcut"
                case "Views & Panels": return view && action.kind != "shortcut"
                case "Actions": return !view && action.kind != "shortcut"
                default: return true
                }
            }.sorted { $0.count > $1.count }.enumerated()), id: \.offset) { _, action in
                HStack {
                    Text(action.name)
                    if let source = action.source { Text(source).foregroundStyle(.secondary) }
                    Spacer()
                    Text("\(action.count)").monospacedDigit()
                }.font(.caption)
            }
        }
    }

    private func daily(_ s: AnalyticsSummary) -> some View {
        let peak = max(1, s.daily.map { max($0.sessions, $0.uiEvents) }.max() ?? 1)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Daily Activity").font(.headline)
            Text("Blue: sessions · Orange: UI events (UTC)").font(.caption).foregroundStyle(.secondary)
            ScrollView(.horizontal) {
                HStack(alignment: .bottom, spacing: 6) {
                    ForEach(s.daily, id: \.date) { day in
                        VStack {
                            HStack(alignment: .bottom, spacing: 2) {
                                Rectangle().fill(.blue).frame(width: 8, height: 70 * Double(day.sessions) / Double(peak))
                                Rectangle().fill(.orange).frame(width: 8, height: 70 * Double(day.uiEvents) / Double(peak))
                            }.frame(height: 70, alignment: .bottom)
                            Text(String(day.date.suffix(5))).font(.system(size: 8))
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(day.date): \(day.sessions) sessions, \(day.uiEvents) UI events")
                        .help("\(day.date): \(day.sessions) sessions, \(day.uiEvents) UI events")
                    }
                }
            }
        }
    }
}
