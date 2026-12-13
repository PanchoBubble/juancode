// Linear ticket helpers shared by the Tickets panel (`EpicTicketsPanel`) and session launch.

import SwiftUI
import JuancodeDesktop

/// The rail owns one for as long as it is up, so the hourly refresh outlives a collapse.
typealias LinearTicketsStore = LinearTicketsModel

private func folderName(_ path: String) -> String { (path as NSString).lastPathComponent }

/// Pick the Linear team or project a repository's Tickets list. Suggestions come from
/// issues already tracked from it; nothing is mapped until one is clicked.
struct LinearTargetPicker: View {
    let store: LinearTicketsStore
    let root: String
    let suggestions: [LinearTicketTarget]
    let done: () -> Void
    @State private var filter = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Map \(folderName(root)) to")
                .font(.system(size: 12, weight: .semibold))
            TextField("Filter teams and projects", text: $filter)
                .textFieldStyle(.roundedBorder).font(.system(size: 11))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !shownSuggestions.isEmpty {
                        section("Suggested from issues tracked here", shownSuggestions)
                    }
                    section("Teams", shown.filter { if case .team = $0 { true } else { false } })
                    section("Projects", shown.filter { if case .project = $0 { true } else { false } })
                    if store.targetsLoading {
                        ProgressView().controlSize(.small).padding(6)
                    } else if let e = store.targetsError {
                        Text(e.message).font(.system(size: 11)).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true).padding(.vertical, 4)
                        Button("Retry") { Task { await store.loadTargets(force: true) } }.controlSize(.small)
                    }
                }
            }
            .frame(maxHeight: 320)
        }
        .padding(10)
        .frame(width: 280)
        .task { await store.loadTargets() }
    }

    private var current: LinearTicketTarget? { store.mappings[linearMappingKey(root)] }
    private func matching(_ t: LinearTicketTarget) -> Bool {
        let q = filter.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || t.label.localizedCaseInsensitiveContains(q)
    }
    private var shownSuggestions: [LinearTicketTarget] { suggestions.filter(matching) }
    private var shown: [LinearTicketTarget] {
        let suggested = Set(suggestions.map(\.identity))
        return store.targets.filter { !suggested.contains($0.identity) && matching($0) }
    }

    @ViewBuilder private func section(_ title: String, _ targets: [LinearTicketTarget]) -> some View {
        if !targets.isEmpty {
            Text(title).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                .padding(.top, 6).padding(.bottom, 2)
            ForEach(targets) { t in
                Button {
                    store.setMapping(t, for: root)
                    store.setShowAll(false)
                    done()
                } label: {
                    HStack {
                        Text(t.label).font(.system(size: 12)).lineLimit(1)
                        Spacer(minLength: 4)
                        if t.identity == current?.identity { Image(systemName: "checkmark").font(.system(size: 10)) }
                    }
                    .padding(.vertical, 3).padding(.horizontal, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickCursor()
            }
        }
    }
}

/// The seed prompt for a session started from a ticket's "Work on".
func linearTicketPrompt(_ t: LinearTicket) -> String {
    var s = "Please help me work on Linear ticket \(t.identifier) \"\(t.title)\": \(t.url)"
    if !t.branchName.isEmpty { s += " (Linear's branch name: \(t.branchName))" }
    return s + " — start by reading the ticket and its comments."
}
