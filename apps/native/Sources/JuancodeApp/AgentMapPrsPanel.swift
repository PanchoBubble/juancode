import AppKit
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
    /// Track a PR by its URL (juancode-l4im.21): nil on success, else why not.
    let track: (String) async -> String?
    /// The right panel's tab strip (juancode-l4im.41).
    let tabs: AgentMapPanelTabs

    @FocusState private var focused: Bool
    @State private var tracking = false
    @State private var trackText = ""
    @State private var trackError: String?
    @State private var trackBusy = false
    /// The row whose Session popover is open (Today's `PrLine` draws it).
    @State private var prSession: PrSessionTarget?

    var body: some View {
        let inScope = rows.filter(scope.contains)
        let needs = inScope.filter(\.needsYou), waiting = inScope.filter { !$0.needsYou }
        let fyi = rows.filter { !scope.contains($0) }
        VStack(alignment: .leading, spacing: 0) {
            tabs
            chips
            Rectangle().fill(AgentMapStyle.groundEdge).frame(height: 1)
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Pull requests").font(.system(size: 17, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                                .lineLimit(1)
                            Text(summary(inScope.count, needs.count)).font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 4) {
                            if let fetchedAt, let age = prAgeLabel(ISO8601DateFormatter().string(from: fetchedAt)) {
                                Text("updated \(age) ago").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                            }
                            Button("+ Track a PR URL") { tracking.toggle() }
                                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Color.accentColor).clickCursor()
                        }
                        .fixedSize()
                    }
                    .padding(.bottom, 6)
                    if tracking { trackField }
                    if !needs.isEmpty {
                        sectionTitle("Needs you", needs.count)
                        ForEach(needs) { card($0) }
                    }
                    if !waiting.isEmpty {
                        sectionTitle("Waiting", waiting.count)
                        VStack(spacing: 0) {
                            ForEach(Array(waiting.enumerated()), id: \.element.id) { i, r in
                                if i > 0 { Rectangle().fill(AgentMapStyle.groundEdge).frame(height: 1).padding(.horizontal, 10) }
                                line(r)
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
                            Text("outside this scope").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
                            Spacer(minLength: 8)
                            Button("Show all \(rows.count)") { scope = .all }
                                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Color.accentColor).clickCursor()
                                .fixedSize()
                        }
                        VStack(spacing: 0) { ForEach(fyi) { line($0) } }
                    }
                }
                .padding(16)
            }
            .onChange(of: selectedPr) { _, id in if let id { proxy.scrollTo(id) } }
            }
            Spacer(minLength: 0)
            Text("↑ ↓ rows · ↩ open agent · R review · G show on map · esc back to map")
                .font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim).padding(16)
        }
        .focusable().focused($focused).focusEffectDisabled()
        .task { focused = true }
        .onKeyPress(keys: [.upArrow, .downArrow, .return, "r", "g"]) { press in
            // Typing a URL into the Track field must not move rows or open reviews.
            guard !tracking, press.modifiers.isEmpty else { return .ignored }
            let order = needs + waiting + fyi
            let at = order.firstIndex { $0.id == selectedPr }
            switch press.key {
            case .upArrow, .downArrow:
                let step = press.key == .upArrow ? -1 : 1
                guard !order.isEmpty else { return .ignored }
                selectedPr = order[at.map { max(0, min(order.count - 1, $0 + step)) } ?? (step > 0 ? 0 : order.count - 1)].id
            case .return: if let at { openTerminal(order[at]) } else { return .ignored }
            case "r": if let at { review(order[at]) } else { return .ignored }
            default: if let at { showOnMap(order[at]) } else { return .ignored }
            }
            return .handled
        }
        .background(AgentMapStyle.canvas)
        .overlay(alignment: .leading) { Rectangle().fill(AgentMapStyle.groundEdge).frame(width: 1) }
    }

    private var trackField: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField("https://github.com/owner/repo/pull/123", text: $trackText)
                    .textFieldStyle(.roundedBorder).font(.system(size: 11)).disabled(trackBusy)
                    .onSubmit(submitTrack).onChange(of: trackText) { _, _ in trackError = nil }
                Button("Track", action: submitTrack).controlSize(.small).disabled(trackBusy || trackText.isEmpty)
            }
            if let trackError {
                Text(trackError).font(.system(size: 10)).foregroundStyle(AgentMapStyle.color(.needsYou))
            }
        }
    }

    private func submitTrack() {
        trackBusy = true
        Task {
            trackError = await track(trackText)
            trackBusy = false
            if trackError == nil {
                trackText = ""
                tracking = false
                focused = true
            }
        }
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
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text("Scope").font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim).fixedSize()
                if let chain { chip("\(chain) · \(rows.filter(MapPrScope.chain(chain).contains).count)", .chain(chain)) }
                chip("On this map · \(rows.filter(MapPrScope.onMap.contains).count)", .onMap)
                chip("All · \(rows.count)", .all)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
    }

    private func chip(_ title: String, _ s: MapPrScope) -> some View {
        let on = s == scope
        return Button { scope = s } label: {
            Text(title).font(.system(size: 11, weight: on ? .semibold : .regular)).lineLimit(1).fixedSize()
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
        var parts = [r.row.repo]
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
            // Today's row pieces (juancode-l4im.32): glyph, #number chip and title, facts, age.
            HStack(spacing: 6) {
                PrStatusGlyph(pr: r.pr)
                PrNumberTitle(pr: r.pr, weight: .semibold).frame(maxWidth: .infinity, alignment: .leading)
                if let (text, color) = ci(r.pr) {
                    Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(color).lineLimit(1).fixedSize()
                }
                PrFacts(row: r.row, tracked: r.tracked, showsStatus: false)
                if let age = prAgeLabel(r.pr.createdAt) { PrAge(age: age, updated: false).fixedSize() }
            }
            Text(facts(r)).font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
            Text("\(r.watcherTitle ?? "The watcher") \(ask.map { "asks: \($0)" } ?? "is waiting at a prompt")")
                .font(.system(size: 11)).foregroundStyle(AgentMapStyle.label).fixedSize(horizontal: false, vertical: true)
            let buttons = HStack(spacing: 8) {
                Button("Open terminal") { openTerminal(r) }.buttonStyle(.borderedProminent).disabled(r.tracked == nil)
                Button("Review") { review(r) }.buttonStyle(.bordered)
                Button("On map") { showOnMap(r) }.buttonStyle(.bordered).disabled(r.watcher == nil)
            }
            let note = Text("approve in the terminal").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim).fixedSize()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    buttons.fixedSize()
                    Spacer(minLength: 4)
                    note
                }
                VStack(alignment: .leading, spacing: 6) {
                    buttons
                    note
                }
            }
            .controlSize(.small)
        }
        .padding(12)
        .contentShape(Rectangle())
        .onTapGesture { selectedPr = r.id }
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(selected ? 0.06 : 0.03)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(selected ? 0.35 : 0.12)))
        .id(r.id)
    }

    /// Waiting and FYI rows are Today's PR rows (juancode-l4im.32): a click selects, so the
    /// map draws that PR's watch link; R, ↩ and G act on the selection.
    private func line(_ r: MapPrRow) -> some View {
        PrLine(row: r.row, stamp: r.pr.createdAt, knownTracked: r.tracked, session: $prSession, selected: r.id == selectedPr,
               tap: { selectedPr = r.id }, showOnMap: r.watcher == nil ? nil : { showOnMap(r) }) { act($0, r) }
            .id(r.id)
    }

    private func act(_ action: PrRowAction, _ r: MapPrRow) {
        switch action {
        case .review: review(r)
        case .session, .newSession:
            prSession = PrSessionTarget(id: r.id, newSession: action == .newSession)
        case .github: if let url = URL(string: r.pr.url) { NSWorkspace.shared.open(url) }
        }
    }
}
