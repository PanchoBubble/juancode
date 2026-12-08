import SwiftUI

/// Tracked PRs, live from the core's `trackedPrs` frames: the ones that need you first.
struct PrListView: View {
    let core: RemoteCore
    let open: (String) -> Void

    private var prs: [TrackedPrInfo] {
        core.trackedPrs.enumerated()
            .sorted { ($0.element.needsAttention ? 0 : 1, $0.offset) < ($1.element.needsAttention ? 0 : 1, $1.offset) }
            .map(\.element)
    }

    var body: some View {
        if core.trackedPrs.isEmpty {
            ContentUnavailableView("No tracked PRs", systemImage: "arrow.triangle.pull",
                                   description: Text(core.connected ? "Track a PR on the Mac to watch it here." : "Not connected."))
        } else {
            List(prs) { pr in
                let session = pr.sessionId.flatMap { id in core.sessions.first { $0.id == id } }
                Button { if let session { open(session.id) } } label: { row(pr) }
                    .disabled(session == nil)
                    .swipeActions {
                        if let url = URL(string: pr.url) { Link("GitHub", destination: url) }
                    }
                    .contextMenu {
                        if let url = URL(string: pr.url) { Link("Open on GitHub", destination: url) }
                        if let session { Button("Open shepherd session") { open(session.id) } }
                    }
            }
        }
    }

    private func row(_ pr: TrackedPrInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(color(pr)).frame(width: 8, height: 8)
                Text([pr.repo, "#\(pr.number)"].compactMap { $0 }.joined(separator: " "))
                    .font(.caption.monospaced()).foregroundStyle(Tok.secondary)
                Spacer()
                if let polled = pr.lastPolledAt {
                    Text(Date(timeIntervalSince1970: Double(polled) / 1000), style: .relative)
                        .font(.caption2).foregroundStyle(Tok.secondary)
                }
            }
            Text(pr.title).foregroundStyle(Tok.text).lineLimit(2)
            HStack(spacing: 10) {
                Label("CI \(pr.checks)", systemImage: checksIcon(pr.checks)).foregroundStyle(checksColor(pr.checks))
                Text(pr.state.replacingOccurrences(of: "_", with: " "))
                    .foregroundStyle(pr.state == "needs_decision" ? Tok.waiting : Tok.secondary)
                if let branch = pr.branch, !branch.isEmpty { Text(branch).lineLimit(1).foregroundStyle(Tok.secondary) }
            }
            .font(.caption)
            ForEach(pr.decisions) { d in
                Label(d.message, systemImage: "exclamationmark.bubble").font(.caption)
                    .foregroundStyle(Tok.waiting).lineLimit(3)
            }
        }
        .padding(.vertical, 2)
    }

    private func color(_ pr: TrackedPrInfo) -> Color {
        pr.state == "needs_decision" || !pr.decisions.isEmpty ? Tok.waiting : checksColor(pr.checks)
    }

    private func checksColor(_ checks: String) -> Color {
        switch checks {
        case "passing": .green
        case "failing": .red
        case "pending": Tok.blue
        default: Tok.secondary
        }
    }

    private func checksIcon(_ checks: String) -> String {
        switch checks {
        case "passing": "checkmark.circle"
        case "failing": "xmark.circle"
        case "pending": "clock"
        default: "circle.dashed"
        }
    }
}
