import JuancodeWire
import SwiftUI

/// The desktop PR panel's queue (`/api/prs/viewer`): your PRs and the reviews you owe, grouped
/// like the Mac's (`prPanelGroups`). A row whose tracking agent stopped on you is a decision;
/// tracked rows keep their shepherd's state, and tapping one opens that session.
struct PrListView: View {
    let core: RemoteCore
    let open: (String) -> Void
    @AppStorage(ViewerPrSlice.storageKey) private var sliceRaw: String?
    @Environment(\.openURL) private var openURL

    private var slice: ViewerPrSlice { ViewerPrSlice(storedRaw: sliceRaw) }

    var body: some View {
        let queue = core.viewerPrs ?? ViewerPrResult(available: false)
        let decisions = core.viewerPrDecisionIDs
        let groups = prPanelGroups(queue, slice: slice, decisions: decisions)
        let empty = groups.decisionNeeded.isEmpty && groups.reviewRequested.isEmpty && groups.mineWaiting.isEmpty
        List {
            Picker("Show", selection: Binding(get: { slice }, set: { sliceRaw = $0.rawValue })) {
                ForEach(ViewerPrSlice.allCases) { s in
                    Text("\(title(s)) \(viewerPrCount(queue, slice: s, decisions: decisions))").tag(s)
                }
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            if let error = queue.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Tok.waiting)
            }
            if empty {
                Text(emptyText(queue)).font(.callout).foregroundStyle(Tok.secondary)
                if queue.available, slice == .needsYou, !queue.rows.isEmpty {
                    Button("Show all \(queue.rows.count)") { sliceRaw = ViewerPrSlice.all.rawValue }
                }
            }
            section("Decision needed", groups.decisionNeeded, decisions)
            section("Review requested", groups.reviewRequested, decisions)
            section("Mine · waiting", groups.mineWaiting, decisions)
        }
        .refreshable { await core.refreshViewerPrs() }
        .task { await core.refreshViewerPrs() }
        .overlay { if core.viewerPrs == nil { ProgressView() } }
    }

    @ViewBuilder
    private func section(_ title: String, _ rows: [ViewerPr], _ decisions: Set<String>) -> some View {
        if !rows.isEmpty {
            Section(title) {
                ForEach(rows) { r in
                    let tracked = core.tracked(r)
                    let session = tracked?.sessionId.flatMap { id in core.sessions.first { $0.id == id } }
                    Button {
                        if let session { open(session.id) } else if let url = URL(string: r.pr.url) { openURL(url) }
                    } label: { row(r, tracked: tracked, attention: r.queueAttentionLabel(decisions: decisions)) }
                        .swipeActions {
                            if let url = URL(string: r.pr.url) { Link("GitHub", destination: url) }
                        }
                        .contextMenu {
                            if let url = URL(string: r.pr.url) { Link("Open on GitHub", destination: url) }
                            if let session { Button("Open shepherd session") { open(session.id) } }
                        }
                }
            }
        }
    }

    private func row(_ r: ViewerPr, tracked: TrackedPrInfo?, attention: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(attention == nil ? checksColor(r.pr.checks) : Tok.waiting).frame(width: 8, height: 8)
                Text(verbatim: "\(r.repo) #\(r.pr.number)").font(.caption.monospaced()).foregroundStyle(Tok.secondary)
                if r.pr.draft { Text("draft").font(.caption2).foregroundStyle(Tok.secondary) }
                Spacer()
                if let tracked {
                    Label(tracked.state.replacingOccurrences(of: "_", with: " "), systemImage: "eye")
                        .font(.caption2).foregroundStyle(tracked.needsAttention ? Tok.waiting : Tok.blue)
                }
            }
            Text(r.pr.title).foregroundStyle(Tok.text).lineLimit(2)
            HStack(spacing: 10) {
                Label(r.pr.checkCount > 0 ? "\(r.pr.passedCount)/\(r.pr.checkCount)" : "CI \(r.pr.checks.rawValue)",
                      systemImage: checksIcon(r.pr.checks))
                    .foregroundStyle(checksColor(r.pr.checks))
                if r.pr.unresolvedComments > 0 {
                    Label("\(r.pr.unresolvedComments)", systemImage: "bubble.left").foregroundStyle(Tok.secondary)
                }
                if let attention { Text(attention).foregroundStyle(Tok.waiting) }
                if !r.pr.author.isEmpty, r.reason == .reviewRequested {
                    Text(r.pr.author).lineLimit(1).foregroundStyle(Tok.secondary)
                }
            }
            .font(.caption)
            ForEach(tracked?.decisions ?? []) { d in
                Label(d.message, systemImage: "exclamationmark.bubble").font(.caption)
                    .foregroundStyle(Tok.waiting).lineLimit(3)
            }
        }
        .padding(.vertical, 2)
    }

    private func title(_ s: ViewerPrSlice) -> String {
        switch s {
        case .all: "All"
        case .mine: "Mine"
        case .review: "Review"
        case .needsYou: "Needs you"
        }
    }

    private func emptyText(_ queue: ViewerPrResult) -> String {
        if core.viewerPrs == nil { return "" }
        if !queue.available { return core.connected ? "The Mac could not read your PR queue." : "Not connected." }
        return slice == .needsYou ? "Nothing needs you." : "No PRs here."
    }

    private func checksColor(_ checks: PrChecks) -> Color {
        switch checks {
        case .passing: .green
        case .failing: .red
        case .pending: Tok.blue
        case .none: Tok.secondary
        }
    }

    private func checksIcon(_ checks: PrChecks) -> String {
        switch checks {
        case .passing: "checkmark.circle"
        case .failing: "xmark.circle"
        case .pending: "clock"
        case .none: "circle.dashed"
        }
    }
}

extension RemoteCore {
    /// The tracked PR behind a queue row, matched by repo and number as the desktop does.
    func tracked(_ row: ViewerPr) -> TrackedPrInfo? {
        trackedPrs.first { $0.number == row.pr.number && $0.repo?.lowercased() == row.repo.lowercased() }
    }

    /// `AppModel.viewerPrDecisionIDs`: rows whose tracking agent holds a decision or sits at a prompt.
    var viewerPrDecisionIDs: Set<String> {
        Set((viewerPrs?.rows ?? []).filter { row in
            guard let t = tracked(row) else { return false }
            return t.state == "needs_decision" || t.sessionId.map { activity[$0] == .waitingInput } == true
        }.map(\.id))
    }

    /// The dock badge: queue rows that want you, as the Mac's toolbar badge counts them.
    var viewerPrsNeedingYou: Int {
        viewerPrs.map { JuancodeWire.viewerPrsNeedingYou($0, decisions: viewerPrDecisionIDs) } ?? 0
    }
}
