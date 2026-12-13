// The right panel's PRs tab (state C, juancode-gxoe.9): filter chips, then the queue
// grouped by how much it needs you — a decision card for each tracked PR whose agent
// stopped on you, then review requested, mine · waiting, and merged today folded.
// Grouping is `prPanelGroups` (JuancodeCore/RightPanelModel.swift); this is the view.
// Under the URL field, the "Sort:" pull-down and the queue's freshness (juancode-bgji):
// any sort but Needs you is one flat list (`prPanelFlat`) with a trailing age.

import AppKit
import SwiftUI
import JuancodeClient
import JuancodeCore

struct PrsPanel: View {
    @Environment(AppModel.self) private var model
    @Binding var slice: ViewerPrSlice
    /// Merged-today rows; nothing supplies them until juancode-gxoe.3 lands, and the
    /// group stays hidden while this is empty.
    var mergedToday: [ViewerPr] = []
    @State private var showMerged = false
    @State private var urlText = ""
    @State private var urlError: String?
    @State private var opening = false
    /// The row whose Session popover is open, and whether it was "New session" (a
    /// separate session even on a tracked PR). Here so R/S/G on a focused row reach it.
    @State private var session: PrSessionTarget?
    /// ⌘1–⌘5 write the same key from `PanelKeyView` while the panel has focus.
    @AppStorage(PrSort.storageKey) private var sortRaw = PrSort.needsYou.rawValue
    private var sort: PrSort { PrSort(rawValue: sortRaw) ?? .needsYou }
    @AppStorage(RightRailPrefs.scopeKey("prs")) private var scopeRaw: String?
    private var scope: RightRailPrefs.Scope { RightRailPrefs.Scope(raw: scopeRaw) }

    private var queue: ViewerPrResult {
        scopedViewerPrs(model.viewerPrs, scope: scope, folderForRepo: model.folder(forRepo:))
    }

    private var scopedMergedToday: [ViewerPr] {
        scopedViewerPrRows(mergedToday, scope: scope, folderForRepo: model.folder(forRepo:))
    }

    var body: some View {
        let decisions = model.viewerPrDecisionIDs
        let groups = prPanelGroups(queue, slice: slice, decisions: decisions, mergedToday: scopedMergedToday)
        let flat = sort == .needsYou ? nil : prPanelFlat(queue, slice: slice, sort: sort, decisions: decisions)
        VStack(alignment: .leading, spacing: 0) {
            chips(decisions)
            urlField
            sortBar
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if flat?.isEmpty ?? (groups.decisionNeeded.isEmpty && groups.reviewRequested.isEmpty
                            && groups.mineWaiting.isEmpty && groups.mergedToday.isEmpty) {
                            if queue.available && slice == .needsYou {
                                let n = queue.rows.count
                                EmptyPanelState(icon: "arrow.triangle.pull", title: "Nothing needs you",
                                                text: n > 0 ? "\(n) PR\(n == 1 ? " is" : "s are") waiting on others; CI is green."
                                                            : "No open PRs of yours, no reviews waiting.") {
                                    if n > 0 { EmptyPanelLink(title: "Show all \(n)") { slice = .all } }
                                }
                            } else {
                                Text(emptyText).font(.system(size: 12)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 10).padding(.vertical, 8)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if let flat {
                            ForEach(flat) { r in
                                Group {
                                    if decisions.contains(r.id) { DecisionCard(row: r, open: open) }
                                    else { prLine(r, stamp: sort.stamp(r.pr), updated: sort == .recentlyUpdated) }
                                }
                                .id(r.id).panelRowFocus(.prs, id: r.id)
                            }
                        } else {
                            section("Decision needed", groups.decisionNeeded) { DecisionCard(row: $0, open: open) }
                            section("Review requested", groups.reviewRequested) { prLine($0) }
                            section("Mine · waiting", groups.mineWaiting) { prLine($0) }
                            if !groups.mergedToday.isEmpty { merged(groups.mergedToday) }
                        }
                    }
                    .padding(.bottom, 6)
                }
                .panelNavigationRows(flat.map(flatNavigationRows) ?? navigationRows(groups))
                .panelNavigationScroll(.prs, proxy: proxy)
            }
        }
        // Floored to one search a minute inside `refreshViewerPrs`.
        .onAppear {
            model.refreshViewerPrs()
            model.resolveRepoIdentities()
        }
        .onChange(of: scope, initial: true) {
            if case .project(let path) = scope { model.resolveRepoIdentity(for: path) }
        }
        // ⌘V anywhere on the tab: a pasted PR URL opens like the field's.
        .onPasteCommand(of: [.url, .plainText]) { providers in
            guard let p = providers.first else { return }
            _ = p.loadObject(ofClass: NSString.self) { text, _ in
                guard let text = text as? String else { return }
                Task { @MainActor in urlText = text; openUrl() }
            }
        }
    }

    // MARK: Open by URL

    /// "Review a PR by URL": any github.com PR, in any repo, opens in the diff review
    /// (`reviewPr(at:)`, read by URL, no checkout needed).
    private var urlField: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "link").font(.system(size: 10)).foregroundStyle(.secondary)
                TextField("Paste a PR URL to review", text: $urlText)
                    .textFieldStyle(.plain).font(.system(size: 11))
                    .disabled(opening)
                    .onSubmit(openUrl)
                    .onChange(of: urlText) { _, _ in urlError = nil }
                if opening { ProgressView().controlSize(.mini) }
            }
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.appHairline(0.14)))
            if let urlError {
                Text(urlError).font(.system(size: 10)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10).padding(.bottom, 4)
    }

    // MARK: Sort and freshness

    private var sortBar: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(Array(PrSort.allCases.enumerated()), id: \.element) { i, s in
                    Button { sortRaw = s.rawValue } label: {
                        if s == sort { Image(systemName: "checkmark") }
                        Text(sortTitle(s))
                        Text(verbatim: "\(sortSubtitle(s)) · ⌘\(i + 1)")
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary)
                    Text("Sort:").foregroundStyle(.secondary)
                    Text(sortTitle(sort))
                }
                .font(.system(size: 11))
            }
            .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
            .clickCursor()
            .help("Order the list (⌘1–⌘5 while the panel has focus)")
            Spacer(minLength: 4)
            TimelineView(.periodic(from: .now, by: 30)) { ctx in freshness(at: ctx.date) }
            // Rows show the updated age only here, marked with the same pencil (pr-row-meta 6).
            if sort == .recentlyUpdated {
                Text("✎ times: last updated").font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
        .padding(.horizontal, 10).padding(.bottom, 4)
    }

    private func sortTitle(_ s: PrSort) -> String {
        switch s {
        case .needsYou: "Needs you"
        case .recentlyUpdated: "Recently updated"
        case .recentlyOpened: "Recently opened"
        case .mostThreads: "Most unresolved threads"
        case .ciFailingFirst: "CI failing first"
        }
    }

    private func sortSubtitle(_ s: PrSort) -> String {
        switch s {
        case .needsYou: "Grouped by what's waiting on you"
        case .recentlyUpdated: "Newest push, comment or CI change"
        case .recentlyOpened: "Newest PR first"
        case .mostThreads: "Most open review threads first"
        case .ciFailingFirst: "Failing checks, then pending, then the rest"
        }
    }

    @ViewBuilder private func freshness(at now: Date) -> some View {
        let state = prQueueFreshness(fetchedAt: model.viewerPrsFetchedAt, now: now,
                                     loading: model.viewerPrsLoading, error: queue.error)
        let (text, warn): (String, Bool) = switch state {
        case .refreshing: ("Refreshing…", false)
        case let .updated(age, stale): ("Updated \(freshnessAgo(age))", stale)
        case let .failed(age, reason): ((age.map { "\(freshnessAgo($0)) · " } ?? "") + reason, true)
        case .never: ("", false)
        }
        HStack(spacing: 5) {
            Text(text).font(.system(size: 10)).foregroundStyle(warn ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .lineLimit(1).truncationMode(.middle)
                .help(freshnessHelp)
            Button { model.refreshViewerPrs(force: true) } label: {
                if state == .refreshing { ProgressView().controlSize(.mini).frame(width: 12, height: 12) }
                else { Image(systemName: "arrow.clockwise").font(.system(size: 10)) }
            }
            .buttonStyle(.borderless).clickCursor()
            .disabled(state == .refreshing)
            .help(warn ? "Retry now (⌘R)" : "Refresh now (⌘R)")
        }
    }

    private var freshnessHelp: String {
        let cadence = "Refreshes every \(Int(viewerPrRefreshInterval / 60)) min while the app is in front, "
            + "every \(Int(viewerPrBackgroundRefreshInterval / 60)) in the background."
        guard let at = model.viewerPrsFetchedAt else { return cadence }
        let n = queue.rows.count
        return "Fetched \(at.formatted(date: .omitted, time: .standard)) · \(n) PR\(n == 1 ? "" : "s")\n\(cadence)"
    }

    private func openUrl() {
        guard !opening, !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let address = githubPrAddress(urlText) else {
            urlError = "Not a GitHub PR URL (https://github.com/owner/repo/pull/123)."
            return
        }
        review(address, clearField: true)
    }

    /// The one review entry point: the pasted URL and a row's Review both land here.
    private func review(_ address: PrAddress, clearField: Bool = false) {
        guard !opening else { return }
        opening = true
        Task {
            let failure = await model.reviewPr(at: address)
            opening = false
            if let failure { urlError = failure } else if clearField { urlText = "" }
        }
    }

    // MARK: Row actions

    private func prLine(_ r: ViewerPr, merged: Bool = false, stamp: String? = nil, updated: Bool = false) -> some View {
        PrLine(row: r, merged: merged, stamp: stamp ?? r.pr.createdAt, updated: updated, session: $session) { act($0, r) }
    }

    private func act(_ action: PrRowAction, _ r: ViewerPr) {
        switch action {
        case .review:
            if let a = githubPrAddress(r.pr.url) { review(a) }
        case .session, .newSession:
            session = PrSessionTarget(id: r.id, newSession: action == .newSession)
        case .github:
            if let url = URL(string: r.pr.url) { NSWorkspace.shared.open(url) }
        }
    }

    /// R / S / G on the keyboard-focused row (design 2·B); Return opens it.
    private func rowActions(_ r: ViewerPr, merged: Bool = false) -> [PanelRowAction] {
        var out = [PanelRowAction(id: "review", label: "Review diff (r)") { act(.review, r) }]
        if !merged { out.append(PanelRowAction(id: "session", label: "Session (s)") { act(.session, r) }) }
        out.append(PanelRowAction(id: "github", label: "Open on GitHub (g)") { act(.github, r) })
        return out
    }

    // MARK: Chips

    private func chips(_ decisions: Set<String>) -> some View {
        HStack(spacing: 4) {
            ForEach(ViewerPrSlice.allCases) { s in
                let n = viewerPrCount(queue, slice: s, decisions: decisions)
                let on = s == slice
                Button { slice = s } label: {
                    Text(verbatim: "\(title(s)) \(n)")
                        .font(.system(size: 10, weight: on ? .semibold : .regular).monospacedDigit())
                        .foregroundStyle(s == .needsYou && n > 0 ? AnyShapeStyle(.orange)
                                         : on ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4)
                            .fill(on ? Color.primary.opacity(0.12) : .clear))
                }
                .buttonStyle(.plain)
                .clickCursor()
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
    }

    private func title(_ s: ViewerPrSlice) -> String {
        switch s {
        case .all: "All"
        case .mine: "Mine"
        case .review: "Review"
        case .needsYou: "Needs you"
        }
    }

    private var emptyText: String {
        guard queue.available else { return queue.error ?? "Loading your queue…" }
        switch slice {
        case .all: return "Nothing on your plate: no open PRs of yours, no reviews waiting."
        case .mine: return "No open PRs of yours."
        case .review: return "No reviews waiting on you."
        case .needsYou:
            let n = queue.rows.count
            return "Nothing needs you." + (n > 0 ? " \(n) PR\(n == 1 ? " is" : "s are") waiting on others under All." : "")
        }
    }

    // MARK: Groups

    @ViewBuilder
    private func section<Row: View>(_ name: String, _ rows: [ViewerPr],
                                    @ViewBuilder row: @escaping (ViewerPr) -> Row) -> some View {
        if !rows.isEmpty {
            header("\(name) · \(rows.count)")
            ForEach(rows) { r in
                row(r).id(r.id).panelRowFocus(.prs, id: r.id)
            }
        }
    }

    private func header(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 9, weight: .semibold)).tracking(0.4)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 3)
    }

    @ViewBuilder private func merged(_ rows: [ViewerPr]) -> some View {
        Button { withAnimation(.easeOut(duration: 0.15)) { showMerged.toggle() } } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.merge").font(.system(size: 10)).foregroundStyle(.purple)
                Text(verbatim: "\(rows.count) merged today").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(showMerged ? "Hide" : "Show").font(.system(size: 11)).foregroundStyle(.tint)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickCursor()
        .id("merged").panelRowFocus(.prs, id: "merged")
        if showMerged {
            ForEach(rows) { r in prLine(r, merged: true).id(r.id).panelRowFocus(.prs, id: r.id) }
        }
    }

    private func navigationRows(_ g: PrPanelGroups) -> [PanelNavigationRow] {
        let open = g.decisionNeeded + g.reviewRequested + g.mineWaiting
        var rows = open.enumerated().map { i, r in
            PanelNavigationRow(id: r.id, actions: rowActions(r), isInitial: i == 0, open: { self.open(r) })
        }
        if !g.mergedToday.isEmpty {
            rows.append(PanelNavigationRow(id: "merged", open: { showMerged.toggle() }))
            if showMerged {
                rows += g.mergedToday.map { r in
                    PanelNavigationRow(id: r.id, actions: rowActions(r, merged: true), open: { self.open(r) })
                }
            }
        }
        return rows
    }

    private func flatNavigationRows(_ rows: [ViewerPr]) -> [PanelNavigationRow] {
        rows.enumerated().map { i, r in
            PanelNavigationRow(id: r.id, actions: rowActions(r), isInitial: i == 0, open: { self.open(r) })
        }
    }

    /// The GitHub view when juancode has the repo open, github.com otherwise — as the
    /// queue popover does.
    private func open(_ row: ViewerPr) {
        if let cwd = model.folder(forRepo: row.repo) {
            model.github.navOrder = queue.rows.compactMap { item in
                model.folder(forRepo: item.repo).map { GitHubModel.PrNavRow(cwd: $0, pr: item.pr) }
            }
            model.github.select(cwd: cwd, pr: row.pr)
            model.openGitHub(scope: cwd)
        } else if let url = URL(string: row.pr.url) {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Row

enum PrRowAction { case review, session, newSession, github }

struct PrSessionTarget: Equatable {
    let id: String
    let newSession: Bool
    var fixComments: Bool? = nil
}

/// One PR, one line: state · #number title · stack position · CI · threads · review ·
/// the watching agent's badge. Hovered, an untracked row floats Review and Session over
/// its facts; a click on the row opens it on GitHub (juancode-g41v). The map's PRs panel
/// reuses it with its own selection and tap (juancode-l4im.32).
struct PrLine: View {
    @Environment(AppModel.self) private var model
    let row: ViewerPr
    var merged = false
    /// ISO8601 stamp the row ends with ("4m", "3d"): when it opened, or under Recently
    /// updated when it last changed.
    var stamp: String?
    /// The stamp is the updated age: drawn with a pencil and never orange.
    var updated = false
    /// The watch when the caller already has it (the map lists watched PRs with no checkout).
    var knownTracked: TrackedPr?
    @Binding var session: PrSessionTarget?
    /// The map's selected PR; nil uses the panel's keyboard focus.
    var selected: Bool?
    /// A click on the row; nil opens it on GitHub.
    var tap: (() -> Void)?
    /// The map's "show on map": G moves there, so the menu offers it under G (juancode-l4im.51).
    var showOnMap: (() -> Void)?
    let act: (PrRowAction) -> Void
    @State private var hovering = false

    private var pr: PullRequest { row.pr }
    private var cwd: String? { model.folder(forRepo: row.repo) }
    private var tracked: TrackedPr? { knownTracked ?? cwd.flatMap { model.trackedPr(cwd: $0, number: pr.number) } }
    private var dispatchingChat: String? {
        tracked.flatMap { model.chain(forSession: $0.sessionId) }.flatMap(model.dispatchingChat(of:))
    }
    private var showingSession: Binding<Bool> {
        Binding(get: { session?.id == row.id }, set: { if !$0, session?.id == row.id { session = nil } })
    }
    private var noCheckout: String { "Open a checkout of \(row.repo) in juancode to start a session on this PR. Review and GitHub work without one." }

    var body: some View {
        HStack(spacing: 6) {
            PrStatusGlyph(pr: pr, merged: merged)
            // The title takes every point the trailing facts leave (no Spacer and its gaps).
            PrNumberTitle(pr: pr, weight: .regular)
                .frame(maxWidth: .infinity, alignment: .leading)
            // The facts never give way on hover, so the title and its neighbours hold still
            // (juancode-y9po.1); a tracked PR's watcher badge opens its details instead.
            if !merged {
                PrFacts(row: row, tracked: tracked, showsStatus: false, showsWatcher: false)
                if let t = tracked { PrWatcherBadge(tracked: t, pr: pr, act: act) }
                if let age = prAgeLabel(stamp) { PrAge(age: age, updated: updated) }
            }
        }
        .padding(.horizontal, 10).frame(height: 26)
        // Untracked rows keep Review / Session on hover, floated over the facts.
        .overlay(alignment: .trailing) {
            if tracked == nil, hovering || showingSession.wrappedValue {
                actions.padding(2)
                    .background(RoundedRectangle(cornerRadius: 5).fill(.regularMaterial))
                    .padding(.trailing, 8)
            }
        }
        // The tap lives on a background layer so a press on Review/Session never reaches the row.
        .background { Color.clear.contentShape(Rectangle()).onTapGesture { click() } }
        // The tap is a background gesture, so tell VoiceOver the row is a button (juancode-wu2t).
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { click() }
        .focusEffectDisabled()
        .modifier(SelectableRowBackground(selected: selected ?? model.panelNavigation.isFocused(.prs, row: row.id)))
        .onHover { hovering = $0 }
        .help("\(row.repo) #\(pr.number)\(pr.draft ? " (draft)" : "")\n\(pr.title)" + prAgesHelp(pr))
        .contextMenu { menu }
        .popover(isPresented: showingSession, arrowEdge: .leading) {
            PrSessionPopover(row: row, newSession: session?.newSession ?? false,
                             fixComments: session?.fixComments, cwd: cwd) { session = nil }
        }
    }

    private func click() { if let tap { tap() } else { act(.github) } }

    private var actions: some View {
        HStack(spacing: 4) {
            actionButton("Review", help: "Review the diff in juancode (R)") {
                Image(systemName: "doc.text.magnifyingglass")
            } action: { act(.review) }
            if !merged {
                actionButton("Session", help: cwd == nil ? noCheckout : "Start a session on #\(pr.number)… (S)") {
                    Image(systemName: "play")
                } action: { act(.session) }
                .disabled(cwd == nil)
            }
        }
        .fixedSize()
    }

    private func actionButton(_ title: String, help: String, @ViewBuilder icon: () -> some View,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                icon().font(.system(size: 9))
                Text(title).font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 6).frame(height: 18)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.1)))
            .contentShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain).clickCursor()
        .help(help)
    }

    /// Design decision 10: the three row actions with their keys, then the rest.
    @ViewBuilder private var menu: some View {
        Button("Review Diff (R)") { act(.review) }
        Button(tracked != nil ? "Ask the Watching Agent… (S)" : "Session on #\(pr.number)… (S)") { act(.session) }
            .disabled(merged)
        if let showOnMap {
            Button("Show on Map (G)") { showOnMap() }
            Button("Open on GitHub") { act(.github) }
        } else {
            Button("Open on GitHub (G)") { act(.github) }
        }
        Divider()
        Button("New Session on #\(pr.number)…") { act(.newSession) }
            .disabled(merged)
        Button("Reveal Watching Session") { if let t = tracked { model.revealInSidebar(t.sessionId) } }
            .disabled(tracked == nil)
        Button("Open Dispatching Chat") { if let c = dispatchingChat { model.openFromPanel(session: c) } }
            .disabled(dispatchingChat == nil)
        if let cwd, !merged {
            if let t = tracked {
                Button("Stop Tracking") { model.untrackPr(t.id) }
                    .disabled(!model.supports(.trackedPrs) || model.isTrackPending(t))
            } else {
                Button("Track PR") { model.trackPr(pr, cwd: cwd) }
                    .disabled(!model.supports(.trackedPrs))
            }
        }
        Divider()
        Button("Copy PR URL") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(pr.url, forType: .string)
        }
    }
}

/// A pasted PR URL, accepted only on github.com (the core also takes enterprise hosts;
/// this field is for github.com PRs).
private func githubPrAddress(_ text: String) -> PrAddress? {
    guard let a = PrAddress(parsing: text), a.host.lowercased() == "github.com" else { return nil }
    return a
}

/// The trailing facts a row and the decision card share.
struct PrFacts: View {
    @Environment(AppModel.self) private var model
    let row: ViewerPr
    let tracked: TrackedPr?
    /// Threads and CI; off where `PrStatusGlyph` already draws them.
    var showsStatus = true
    /// The watching agent's provider icon; off where `PrWatcherBadge` takes its slot.
    var showsWatcher = true

    private var pr: PullRequest { row.pr }

    var body: some View {
        HStack(spacing: 6) {
            if let stack, let at = stack.position(of: pr.number), stack.size > 1 {
                Text(verbatim: "\(at)/\(stack.size)")
                    .font(.system(size: 9, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.08)))
                    .help("Position \(at) of \(stack.size) in its stack")
            }
            if showsStatus, pr.unresolvedComments > 0 {
                HStack(spacing: 1) {
                    Image(systemName: "bubble.left")
                    Text(verbatim: "\(pr.unresolvedComments)").monospacedDigit()
                }
                .font(.system(size: 10)).foregroundStyle(.orange)
                .help("\(pr.unresolvedComments) unresolved review thread\(pr.unresolvedComments == 1 ? "" : "s")")
            }
            if showsStatus { ci }
            review
            if showsWatcher, let provider, let t = tracked {
                Button { model.revealInSidebar(t.sessionId) } label: {
                    ProviderIcon(provider: provider, size: 11, tint: provider.brandColor)
                }
                .buttonStyle(.plain).clickCursor()
                .help("Watching this PR: reveal its session")
            }
        }
        .fixedSize()
    }

    private var stack: PrStack? {
        let cwd = model.folder(forRepo: row.repo)
        return PrStack.containing(pr, in: (cwd.flatMap { model.prs($0)?.prs } ?? []) + model.viewerPrs.rows.map(\.pr))
    }

    /// The watching session's provider; only tracked PRs have one.
    private var provider: ProviderId? {
        guard let t = tracked else { return nil }
        return model.sessions.first { $0.id == t.sessionId }?.provider
    }

    @ViewBuilder private var ci: some View {
        let help = pr.checkCount > 0 ? "CI \(pr.passedCount)/\(pr.checkCount) passed" : "No CI"
        Group {
            switch pr.checks {
            case .passing: Image(systemName: "checkmark.circle").foregroundStyle(.green)
            case .failing: Image(systemName: "xmark.circle").foregroundStyle(.red)
            case .pending: Image(systemName: "arrow.trianglehead.2.clockwise").foregroundStyle(.orange)
            case .none: Image(systemName: "circle.dashed").foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 10))
        .help(help).accessibilityLabel(help)
    }

    @ViewBuilder private var review: some View {
        switch pr.reviewDecisionKind {
        case .approved:
            Image(systemName: "hand.thumbsup").font(.system(size: 10)).foregroundStyle(.green)
                .help("Approved")
        case .changesRequested:
            Image(systemName: "plus.forwardslash.minus").font(.system(size: 10)).foregroundStyle(.red)
                .help("Changes requested")
        // Pending is the default; drawing it was noise (design decision 5).
        case .reviewRequired, .none:
            EmptyView()
        }
    }
}

// MARK: - Decision card

/// Failing check names + passed/total counts shown on a decision card once check-run
/// detail has landed.
struct DecisionCardChecks: Equatable {
    let failingNames: [String]
    let moreFailing: Int
    let passed: Int
    let total: Int
}

/// Extract distinct failing check names (up to `limit`) and passed/total counts from
/// check-run detail. Returns nil when `runs` is nil or holds no failing checks so the
/// card falls back to the PR summary counts.
func decisionCardChecks(from runs: [PrCheckRow]?, limit: Int = 3) -> DecisionCardChecks? {
    guard let runs else { return nil }
    var seen: Set<String> = []
    var names: [String] = []
    for run in runs where run.failed {
        let name = run.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = name.isEmpty ? "(unnamed check)" : name
        if seen.insert(display).inserted { names.append(display) }
    }
    guard !names.isEmpty else { return nil }
    let cap = max(1, limit)
    let shown = Array(names.prefix(cap))
    let more = max(0, names.count - shown.count)
    let passed = runs.filter { $0.outcome == .pass }.count
    return DecisionCardChecks(failingNames: shown, moreFailing: more, passed: passed, total: runs.count)
}

/// A tracked PR whose agent stopped on you: failing checks, the watching session, the
/// agent's question, and Push fix / Retry CI / Open PR.
private struct DecisionCard: View {
    @Environment(AppModel.self) private var model
    let row: ViewerPr
    let open: (ViewerPr) -> Void

    private var pr: PullRequest { row.pr }
    private var cwd: String? { model.folder(forRepo: row.repo) }
    private var tracked: TrackedPr? { cwd.flatMap { model.trackedPr(cwd: $0, number: pr.number) } }
    private var session: SessionMeta? { tracked.flatMap { t in model.sessions.first { $0.id == t.sessionId } } }
    private var checkRuns: [PrCheckRow]? { cwd.flatMap { model.checkRuns(cwd: $0, number: pr.number) } }

    private var checksTaskKey: String {
        let key = cwd.map { TrackedPr.key(cwd: $0, number: pr.number) }
        let stale = key.map { model.prCheckRunsStale.contains($0) } ?? false
        return "\(key ?? "")|\(pr.checks.rawValue)|\(pr.passedCount)/\(pr.checkCount)|\(stale)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.pull").font(.system(size: 10)).foregroundStyle(.green)
                PrNumberTitle(pr: pr, weight: .semibold)
                Spacer(minLength: 4)
                PrFacts(row: row, tracked: tracked)
                if let age = prAgeLabel(pr.createdAt) { PrAge(age: age, updated: false) }
            }
            Text(verbatim: "\(row.repo) · \(pr.branch) → \(pr.baseBranch ?? "main")")
                .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if pr.checks == .failing {
                failingChecksView
            }
            if let t = tracked {
                Button { model.openTrackingSession(t) } label: {
                    HStack(spacing: 5) {
                        if let s = session { ProviderIcon(provider: s.provider, size: 11, tint: s.provider.brandColor) }
                        Text(session?.title ?? "Tracking agent").font(.system(size: 11)).lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .clickCursor()
                .help("Open the watching session")
            }
            Text(question).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button("Push fix", action: pushFix).buttonStyle(.borderedProminent).clickCursor()
                Button("Retry CI", action: retryCi).buttonStyle(.bordered)
                    .disabled(cwd == nil || pr.checks != .failing)
                    .clickCursor()
                Button { open(row) } label: { Label("Open PR", systemImage: "arrow.up.right.square") }
                    .buttonStyle(.bordered).clickCursor()
            }
            .controlSize(.small)
            .disabled(tracked.map(model.isTrackPending) ?? true)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.orange.opacity(0.35)))
        .padding(.horizontal, 8).padding(.vertical, 2)
        .task(id: checksTaskKey) {
            guard pr.checks == .failing, let cwd else { return }
            model.loadPrCheckRuns(cwd: cwd, number: pr.number, version: "\(pr.passedCount)/\(pr.checkCount)")
        }
    }

    @ViewBuilder private var failingChecksView: some View {
        if let detail = decisionCardChecks(from: checkRuns) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(detail.failingNames.enumerated()), id: \.offset) { idx, name in
                    let isLast = idx == detail.failingNames.count - 1 && detail.moreFailing == 0
                    HStack(spacing: 4) {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(.red)
                        Text(verbatim: name).font(.system(size: 11)).foregroundStyle(.red)
                            .lineLimit(1).truncationMode(.tail)
                            .help(name)
                        if isLast {
                            Spacer(minLength: 4)
                            Text(verbatim: "\(detail.passed)/\(detail.total) passed")
                                .font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                                .fixedSize()
                        }
                    }
                }
                if detail.moreFailing > 0 {
                    HStack(spacing: 4) {
                        Text(verbatim: "+\(detail.moreFailing) more failing")
                            .font(.system(size: 10)).foregroundStyle(.red.opacity(0.85))
                            .padding(.leading, 13)
                        Spacer(minLength: 4)
                        Text(verbatim: "\(detail.passed)/\(detail.total) passed")
                            .font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
            }
        } else {
            Label("\(pr.checkCount - pr.passedCount) failing · \(pr.passedCount)/\(pr.checkCount) passed",
                  systemImage: "xmark")
                .font(.system(size: 11)).foregroundStyle(.red)
        }
    }

    private var question: String {
        if let note = tracked?.notifications.last?.message { return "Agent asks: \(note)" }
        return "The agent is waiting at a prompt."
    }

    /// The owner decided: tell the agent to go ahead and close the open decisions.
    private func pushFix() {
        guard let t = tracked else { return }
        send(t, "Go ahead: make the fix, commit it and push to `\(t.branch)`.")
    }

    /// Re-run the failed jobs, and tell the agent so it waits for them instead of fixing.
    private func retryCi() {
        guard let t = tracked, let cwd else { return }
        model.github.rerunChecks(cwd: cwd, pr: pr, failedOnly: true)
        send(t, "I re-ran the failed CI jobs. Wait for them; fix only if they fail again.")
    }

    private func send(_ t: TrackedPr, _ text: String) {
        Task {
            guard await model.queuePrompt(sessionId: t.sessionId, text: text) else { return }
            for n in t.notifications { model.resolveNotification(prId: t.id, notificationId: n.id) }
        }
    }
}

/// `#28194` in a chip with tabular digits, then the title; only the title truncates
/// (docs/design/pr-row-meta option 2·B, owner's pick over the muted prefix).
struct PrNumberTitle: View {
    let pr: PullRequest
    let weight: Font.Weight

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: "#\(pr.number)")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.08)))
                .fixedSize()
            Text(verbatim: pr.title).font(.system(size: 12, weight: weight))
                .foregroundStyle(pr.draft ? .secondary : .primary)
                .lineLimit(1).truncationMode(.tail)
        }
    }
}

/// The row's one age: opened by default, orange from two weeks; under Recently updated the
/// updated age behind a pencil, under an hour a little brighter (pr-row-meta 2, 3, 5).
struct PrAge: View {
    let age: String
    let updated: Bool

    var body: some View {
        // prAgeLabel turns 14 days into "2w", so weeks and years are exactly "two weeks or more".
        let old = !updated && (age.hasSuffix("w") || age.hasSuffix("y"))
        HStack(spacing: 2) {
            if updated { Image(systemName: "pencil").font(.system(size: 8)) }
            Text(verbatim: age).font(.system(size: 10).monospacedDigit())
        }
        .foregroundStyle(old ? AnyShapeStyle(.orange)
                         : updated && age.hasSuffix("m") ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
    }
}

/// "\nOpened 3d ago · updated 4m ago" for a row's tooltip (pr-row-meta 4).
private func prAgesHelp(_ pr: PullRequest) -> String {
    let parts = [prAgeLabel(pr.createdAt).map { "Opened \($0) ago" }, prAgeLabel(pr.updatedAt).map { "updated \($0) ago" }]
        .compactMap { $0 }
    return parts.isEmpty ? "" : "\n" + parts.joined(separator: " · ")
}
