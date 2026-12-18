import Foundation
import JuancodeCore
import JuancodeServices
import JuancodeWire
import MarkdownUI
import SwiftUI

/// Group before filtering: a project filter must never split a finished swarm.
enum AgentMapHistory {
    static func swarm(for session: String, in book: ChainBook) -> (id: String, title: String)? {
        guard var chain = book.chain(forSession: session) else { return nil }
        var seen: Set<String> = [chain.slug]
        while let parent = chain.parent.flatMap({ book[$0] }), seen.insert(parent.slug).inserted {
            chain = parent
        }
        return (chain.id, chain.name)
    }

    struct Entry: Identifiable {
        let id: String
        let title: String
        let swarm: Bool
        let sessions: [SessionMeta]
        let results: [AttentionItem]
        let updatedAt: Int

        var finalReply: AttentionItem? {
            results.first { $0.result?.role == "orchestrator" } ?? results.first
        }

        func matches(project: String?, kind: String, projectOf: (SessionMeta) -> String) -> Bool {
            (kind == "All" || (kind == "Swarms") == swarm)
                && (project == nil || sessions.contains { projectOf($0) == project })
        }
    }

    /// Sessions still active on the map: anything not both finished and exited (`!MapExit.settled`).
    static func activeSessionIds(in map: AgentMap) -> Set<String> {
        Set(map.sessions.filter { !MapExit.settled($0.status) }.map(\.id))
    }

    static func entries(sessions: [SessionMeta], results: [AttentionItem], active: Set<String>,
                        chain: (String) -> (id: String, title: String)?) -> [Entry] {
        let newest = results.sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
        let bySession = Dictionary(newest.map { ($0.sessionId, $0) }, uniquingKeysWith: { first, _ in first })
        let snapshots = newest.compactMap { $0.result?.session }
        let rows = dedupedSessionIds(sessions + snapshots, id: \.id).filter { $0.kind == .agent }
        func group(_ session: SessionMeta) -> (id: String, title: String)? {
            if let current = chain(session.id) { return current }
            guard let result = bySession[session.id]?.result,
                  let id = result.chainId else { return nil }
            return (id, result.chainName ?? session.title)
        }
        let grouped = Dictionary(grouping: rows) { row in
            group(row).map { "swarm:" + $0.id } ?? "session:" + row.id
        }
        return grouped.compactMap { id, members -> Entry? in
            guard members.allSatisfy({ !active.contains($0.id) }),
                  let first = members.max(by: { ($0.updatedAt, $0.id) < ($1.updatedAt, $1.id) }) else { return nil }
            let ids = Set(members.map(\.id))
            let outputs = newest.filter { ids.contains($0.sessionId) }
            guard !outputs.isEmpty || members.allSatisfy({ $0.status == .exited || $0.archived }) else { return nil }
            let swarm = group(first)
            return Entry(id: id, title: swarm?.title ?? first.title, swarm: swarm != nil,
                         sessions: members.sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) },
                         results: outputs, updatedAt: max(first.updatedAt, Int(outputs.first?.createdAt ?? 0)))
        }.sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
    }
}

struct AgentMapHistoryButton: View {
    var title = "Show more in History"
    @State private var showing = false

    var body: some View {
        Button(title) { showing = true }
            .buttonStyle(.plain)
            .mapHintTarget("history") { showing = true }
            .sheet(isPresented: $showing) { AgentMapHistoryView() }
    }
}

struct AgentMapHistoryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var project: String?
    @State private var kind = "All"
    @State private var expanded: String?

    private var entries: [AgentMapHistory.Entry] {
        let active = AgentMapHistory.activeSessionIds(in: model.agentMap)
        return AgentMapHistory.entries(sessions: model.sessions, results: model.savedResults, active: active) { id in
            AgentMapHistory.swarm(for: id, in: model.chains)
        }
    }

    var body: some View {
        let all = entries
        let filtered = all.filter { entry in
            entry.matches(project: project, kind: kind, projectOf: historyProject)
        }
        let days = Dictionary(grouping: filtered) { entry in
            Int(Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double(entry.updatedAt) / 1000)).timeIntervalSince1970 * 1000)
        }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("History").font(.system(size: 16, weight: .semibold))
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).keyboardShortcut(.cancelAction).accessibilityLabel("Close History")
            }
            HStack {
                Picker("Project", selection: $project) {
                    Text("All projects").tag(String?.none)
                    ForEach(Array(Set(all.flatMap { $0.sessions.map(historyProject).filter { !$0.isEmpty } })).sorted(), id: \.self) { path in
                        Text(MapProjects.name(path)).tag(Optional(path))
                    }
                }.labelsHidden()
                Picker("Results", selection: $kind) {
                    ForEach(["All", "Swarms", "Solo"], id: \.self) { Text($0).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if filtered.isEmpty { Text("No recent results in this scope.").foregroundStyle(.secondary).padding() }
                    ForEach(days.keys.sorted(by: >), id: \.self) { day in
                        HStack {
                            Text(SidebarHistory.label(day)).fontWeight(.semibold)
                            Spacer()
                            Text("\(days[day, default: []].count) results").foregroundStyle(.secondary)
                        }.font(.system(size: 12)).padding(.top, 8)
                        ForEach(days[day, default: []]) { entry in row(entry) }
                    }
                }
            }
        }
        .padding(16).frame(minWidth: 440, idealWidth: 560, maxWidth: 680, minHeight: 420, idealHeight: 600)
        .foregroundStyle(AgentMapStyle.label).background(AgentMapStyle.canvas)
        .accessibilityIdentifier("map.history")
    }

    private func row(_ entry: AgentMapHistory.Entry) -> some View {
        let failed = entry.sessions.contains { MapExit.failed($0) }
        return VStack(alignment: .leading, spacing: 8) {
            Button { expanded = expanded == entry.id ? nil : entry.id } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        // Only settled entries reach History, so a failure here needs nothing: grey, ended early (juancode-jx9m.15).
                        Image(systemName: failed ? "minus.circle" : "checkmark")
                            .foregroundStyle(AgentMapStyle.color(failed ? .exited : .done))
                            .help(failed ? "Ended early" : "Done")
                        Text(entry.title).fontWeight(.semibold).lineLimit(1)
                        Spacer()
                        Text(Date(timeIntervalSince1970: Double(entry.updatedAt) / 1000), style: .relative)
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                        Image(systemName: expanded == entry.id ? "chevron.down" : "chevron.right")
                    }
                    Text(detail(entry)).font(.system(size: 10)).foregroundStyle(.secondary)
                    if let output = entry.finalReply?.result?.output {
                        Text(OutputInbox.stripANSI(output)).lineLimit(2).foregroundStyle(.secondary)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).hintTarget { expanded = entry.id }
            if expanded == entry.id {
                if let result = entry.finalReply {
                    Button("Read final reply") { dismiss(); model.openSavedOutput(id: result.id) }
                        .buttonStyle(.plain)
                    if let output = result.result?.output {
                        Markdown(OutputInbox.stripANSI(output)).markdownTheme(.assistantChat).textSelection(.enabled)
                    }
                }
                ForEach(entry.sessions, id: \.id) { session in
                    Button {
                        dismiss()
                        model.agentMap(.terminal(session.id))
                    } label: {
                        HStack {
                            Text(session.title).lineLimit(1)
                            Spacer()
                            Text(session.provider.rawValue).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain).mapHintTarget("session:" + session.id) {
                        dismiss(); model.agentMap(.terminal(session.id))
                    }
                }
            }
        }
        .font(.system(size: 12)).padding(10)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.05)))
    }

    private func historyProject(_ session: SessionMeta) -> String {
        guard !MapProjects.isControlPath(session.cwd, controlDir: OraclePaths.controlDir) else { return "" }
        return model.repoRoot(forSession: session)
    }

    private func detail(_ entry: AgentMapHistory.Entry) -> String {
        let projects = Set(entry.sessions.map(historyProject).filter { !$0.isEmpty }.map(MapProjects.name)).sorted().joined(separator: ", ")
        return projects + " · " + (entry.swarm ? "\(entry.sessions.count) sessions" : "Solo · \(entry.sessions.first?.provider.rawValue ?? "")")
    }
}
