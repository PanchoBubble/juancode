import JuancodeCore
import JuancodeWire
import SwiftUI

// The PRs panel on the Agents at work map (juancode-l4im.9). Design: designs/pebbles-v2-fable.fig,
// frames 'PRs open' and 'PR review'. It reads the rail's own queue (`viewerPrs`, tracked PRs
// and `viewerPrDecisionIDs`) and the map's PR watch links: no second PR store. Approvals
// stay in the watcher's terminal; nothing here approves anything.

/// One PR as the map's panel shows it: the rail's queue row, its watch and where the watcher sits.
struct MapPrRow: Identifiable {
    let row: ViewerPr
    /// The local checkout of its repo, when juancode has one open.
    let cwd: String?
    let tracked: TrackedPr?
    /// The pebble that watches it on this map (a successor stands for its lineage).
    let watcher: String?
    let watcherTitle: String?
    /// The watcher's chains, outermost first.
    let chains: [String]
    let needsYou: Bool
    var id: String { row.id }
    var pr: PullRequest { row.pr }
}

enum MapPrScope: Hashable {
    case chain(String), onMap, all

    func contains(_ r: MapPrRow) -> Bool {
        switch self {
        case let .chain(name): r.chains.contains(name)
        case .onMap: r.watcher != nil
        case .all: true
        }
    }
}

extension TrackedPr {
    /// A queue row for a watched PR the viewer queue does not list, from what the watch holds
    /// (no author, age or check counts: the poller does not keep them).
    var asViewerPr: ViewerPr {
        let nwo = repoNwo ?? repoSlug(fromPrUrl: url).map { "\($0.owner)/\($0.name)" }
            ?? (cwd as NSString).lastPathComponent
        let pr = PullRequest(number: number, title: title, url: url, branch: branch, draft: false,
                             checks: snapshot.checks, author: "")
        return ViewerPr(pr: pr, repo: nwo, reason: .mine)
    }
}

struct AgentMapPrsPanel: View {
    let rows: [MapPrRow]
    /// The selected session's outermost chain, when it has one: the first scope chip.
    let chain: String?
    @Binding var scope: MapPrScope
    @Binding var selectedPr: String?
    let fetchedAt: Date?
    let review: (MapPrRow) -> Void
    let openTerminal: (MapPrRow) -> Void
    let showOnMap: (MapPrRow) -> Void
    let close: () -> Void

    var body: some View {
        let inScope = rows.filter(scope.contains)
        let needs = inScope.filter(\.needsYou), waiting = inScope.filter { !$0.needsYou }
        let fyi = rows.filter { !scope.contains($0) }
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("PRs \(rows.count)").font(.system(size: 12, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                    .padding(.horizontal, 11).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.1)))
                Spacer()
                Text("esc").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)) }
                    .buttonStyle(.plain).foregroundStyle(AgentMapStyle.labelDim).clickCursor().help("Close PRs (Esc)")
            }
            .padding(16)
            chips.padding(.horizontal, 16).padding(.bottom, 14)
            Rectangle().fill(AgentMapStyle.groundEdge).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Pull requests").font(.system(size: 17, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                            Text(summary(inScope.count, needs.count)).font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                        }
                        Spacer()
                        if let fetchedAt, let age = prAgeLabel(ISO8601DateFormatter().string(from: fetchedAt)) {
                            Text("updated \(age) ago").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                        }
                    }
                    .padding(.bottom, 6)
                    if !needs.isEmpty {
                        sectionTitle("Needs you", needs.count)
                        ForEach(needs) { card($0) }
                    }
                    if !waiting.isEmpty {
                        sectionTitle("Waiting", waiting.count)
                        VStack(spacing: 0) {
                            ForEach(Array(waiting.enumerated()), id: \.element.id) { i, r in
                                if i > 0 { Rectangle().fill(AgentMapStyle.groundEdge).frame(height: 1).padding(.horizontal, 12) }
                                waitingRow(r)
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.1)))
                    }
                    if inScope.isEmpty {
                        Text(rows.isEmpty ? "No open PRs of yours, no reviews waiting." : "No PRs in this scope.")
                            .font(.system(size: 12)).foregroundStyle(AgentMapStyle.labelDim).padding(.vertical, 8)
                    }
                    if !fyi.isEmpty {
                        HStack(alignment: .firstTextBaseline) {
                            sectionTitle("FYI", fyi.count)
                            Text("outside this scope").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                            Spacer()
                            Button("Show all \(rows.count)") { scope = .all }
                                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Color.accentColor).clickCursor()
                        }
                        ForEach(fyi) { fyiRow($0) }
                    }
                }
                .padding(16)
            }
            Spacer(minLength: 0)
            Text("Approvals happen in the watcher's terminal · esc back to map")
                .font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim).padding(16)
        }
        .background(AgentMapStyle.canvas)
        .overlay(alignment: .leading) { Rectangle().fill(AgentMapStyle.groundEdge).frame(width: 1) }
    }

    private func summary(_ n: Int, _ needs: Int) -> String {
        let place = switch scope {
        case let .chain(name): "in \(name)"
        case .onMap: "on this map"
        case .all: "in all"
        }
        return "\(n) \(place) · \(needs) need\(needs == 1 ? "s" : "") you"
    }

    // MARK: Scope

    private var chips: some View {
        HStack(spacing: 6) {
            Text("Scope").font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
            if let chain { chip("\(chain) · \(rows.filter(MapPrScope.chain(chain).contains).count)", .chain(chain)) }
            chip("On this map · \(rows.filter(MapPrScope.onMap.contains).count)", .onMap)
            chip("All · \(rows.count)", .all)
            Spacer(minLength: 0)
        }
    }

    private func chip(_ title: String, _ s: MapPrScope) -> some View {
        let on = s == scope
        return Button { scope = s } label: {
            Text(title).font(.system(size: 11, weight: on ? .semibold : .regular)).lineLimit(1)
                .foregroundStyle(on ? AgentMapStyle.label : AgentMapStyle.labelDim)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(on ? Color.white.opacity(0.14) : .clear))
                .overlay(Capsule().strokeBorder(Color.white.opacity(on ? 0.2 : 0.1)))
        }
        .buttonStyle(.plain).clickCursor()
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: Rows

    private func sectionTitle(_ name: String, _ n: Int) -> some View {
        HStack(spacing: 6) {
            Circle().fill(AgentMapStyle.labelDim).frame(width: 4, height: 4)
            Text(name).font(.system(size: 11, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
            Text("\(n)").font(.system(size: 11).monospacedDigit()).foregroundStyle(AgentMapStyle.labelDim)
        }
        .padding(.top, 6)
    }

    private func facts(_ r: MapPrRow) -> String {
        var parts = ["#\(r.pr.number)", r.row.repo]
        if r.pr.unresolvedComments > 0 { parts.append("\(r.pr.unresolvedComments) comment\(r.pr.unresolvedComments == 1 ? "" : "s")") }
        if let w = r.watcherTitle { parts.append("watched by \(w)") }
        return parts.joined(separator: " · ")
    }

    private func ci(_ pr: PullRequest) -> (String, Color)? {
        switch pr.checks {
        case .failing where pr.checkCount == 0: ("CI failed", AgentMapStyle.color(.needsYou))
        case .passing where pr.checkCount == 0: ("checks passing", AgentMapStyle.labelDim)
        case .failing: ("CI failed \(pr.checkCount - pr.passedCount)/\(pr.checkCount)", AgentMapStyle.color(.needsYou))
        case .pending: ("checks running", AgentMapStyle.labelDim)
        case .passing: ("checks \(pr.passedCount)/\(pr.checkCount)", AgentMapStyle.labelDim)
        case .none: nil
        }
    }

    private func card(_ r: MapPrRow) -> some View {
        let selected = r.id == selectedPr
        let ask = r.tracked?.notifications.last?.message
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(r.pr.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(AgentMapStyle.label).lineLimit(1)
                Spacer(minLength: 8)
                if let (text, color) = ci(r.pr) { Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(color) }
                if let age = prAgeLabel(r.pr.updatedAt) {
                    Text(age).font(.system(size: 10).monospacedDigit()).foregroundStyle(AgentMapStyle.labelDim)
                }
            }
            Text(facts(r)).font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
            Text("\(r.watcherTitle ?? "The watcher") \(ask.map { "asks: \($0)" } ?? "is waiting at a prompt")")
                .font(.system(size: 11)).foregroundStyle(AgentMapStyle.label).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Open terminal") { openTerminal(r) }.buttonStyle(.borderedProminent).disabled(r.tracked == nil)
                Button("Review") { review(r) }.buttonStyle(.bordered)
                Button("On map") { showOnMap(r) }.buttonStyle(.bordered).disabled(r.watcher == nil)
                Spacer()
                Text("approve in the terminal").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
            }
            .controlSize(.small)
        }
        .padding(12)
        .contentShape(Rectangle())
        .onTapGesture { selectedPr = r.id }
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(selected ? 0.06 : 0.03)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(selected ? 0.35 : 0.12)))
    }

    private func waitingRow(_ r: MapPrRow) -> some View {
        let selected = r.id == selectedPr
        return HStack(alignment: .top, spacing: 10) {
            PrStatusGlyph(pr: r.pr)
            VStack(alignment: .leading, spacing: 3) {
                Text(r.pr.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(AgentMapStyle.label).lineLimit(1)
                Text(["#\(r.pr.number)", r.row.attentionLabel ?? ci(r.pr)?.0].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                if let age = prAgeLabel(r.pr.updatedAt) {
                    Text(age).font(.system(size: 10).monospacedDigit()).foregroundStyle(AgentMapStyle.labelDim)
                }
                if let w = r.watcherTitle {
                    Text(w).font(.system(size: 11)).foregroundStyle(AgentMapStyle.label).lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .contentShape(Rectangle())
        .background(selected ? Color.white.opacity(0.06) : .clear)
        .onTapGesture { selectedPr = r.id }
        .contextMenu {
            Button("Review") { review(r) }
            Button("Open Terminal") { openTerminal(r) }.disabled(r.tracked == nil)
            Button("Show on Map") { showOnMap(r) }.disabled(r.watcher == nil)
        }
        .accessibilityAddTraits(.isButton)
    }

    private func fyiRow(_ r: MapPrRow) -> some View {
        HStack(spacing: 8) {
            Text("#\(r.pr.number) \(r.pr.title)").font(.system(size: 11)).foregroundStyle(AgentMapStyle.label).lineLimit(1)
            Spacer(minLength: 8)
            Text(r.row.attentionLabel ?? ci(r.pr)?.0 ?? (r.pr.draft ? "draft" : ""))
                .font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { selectedPr = r.id }
        .contextMenu { Button("Review") { review(r) } }
    }
}
