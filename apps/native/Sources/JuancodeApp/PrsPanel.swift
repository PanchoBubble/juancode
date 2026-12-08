// The right panel's PRs tab (state C, juancode-gxoe.9): filter chips, then the queue
// grouped by how much it needs you — a decision card for each tracked PR whose agent
// stopped on you, then review requested, mine · waiting, and merged today folded.
// Grouping is `prPanelGroups` (JuancodeCore/RightPanelModel.swift); this is the view.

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

    private var queue: ViewerPrResult { model.viewerPrs }

    var body: some View {
        let decisions = model.viewerPrDecisionIDs
        let groups = prPanelGroups(queue, slice: slice, decisions: decisions, mergedToday: mergedToday)
        VStack(alignment: .leading, spacing: 0) {
            chips(decisions)
            urlField
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if groups.decisionNeeded.isEmpty && groups.reviewRequested.isEmpty
                            && groups.mineWaiting.isEmpty && groups.mergedToday.isEmpty {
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
                        section("Decision needed", groups.decisionNeeded) { DecisionCard(row: $0, open: open) }
                        section("Review requested", groups.reviewRequested) { PrLine(row: $0, open: open) }
                        section("Mine · waiting", groups.mineWaiting) { PrLine(row: $0, open: open) }
                        if !groups.mergedToday.isEmpty { merged(groups.mergedToday) }
                    }
                    .padding(.bottom, 6)
                }
                .panelNavigationRows(navigationRows(groups))
                .panelNavigationScroll(.prs, proxy: proxy)
            }
        }
        // Floored to one search a minute inside `refreshViewerPrs`.
        .onAppear { model.refreshViewerPrs() }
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

    private func openUrl() {
        guard !opening, !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let address = githubPrAddress(urlText) else {
            urlError = "Not a GitHub PR URL (https://github.com/owner/repo/pull/123)."
            return
        }
        opening = true
        Task {
            let failure = await model.reviewPr(at: address)
            opening = false
            if let failure { urlError = failure } else { urlText = "" }
        }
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
        .id("merged").panelRowFocus(.prs, id: "merged")
        if showMerged {
            ForEach(rows) { r in PrLine(row: r, merged: true, open: open).id(r.id).panelRowFocus(.prs, id: r.id) }
        }
    }

    private func navigationRows(_ g: PrPanelGroups) -> [PanelNavigationRow] {
        let open = g.decisionNeeded + g.reviewRequested + g.mineWaiting
        var rows = open.enumerated().map { i, r in
            PanelNavigationRow(id: r.id, isInitial: i == 0, open: { self.open(r) })
        }
        if !g.mergedToday.isEmpty {
            rows.append(PanelNavigationRow(id: "merged", open: { showMerged.toggle() }))
            if showMerged { rows += g.mergedToday.map { r in PanelNavigationRow(id: r.id, open: { self.open(r) }) } }
        }
        return rows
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

/// One PR, one line: state · #number title · stack position · CI · threads · review ·
/// the watching session's provider. The eye on hover starts or stops tracking.
private struct PrLine: View {
    @Environment(AppModel.self) private var model
    let row: ViewerPr
    var merged = false
    let open: (ViewerPr) -> Void
    @State private var hovering = false
    @State private var showSession = false

    private var pr: PullRequest { row.pr }
    private var cwd: String? { model.folder(forRepo: row.repo) }
    private var tracked: TrackedPr? { cwd.flatMap { model.trackedPr(cwd: $0, number: pr.number) } }

    var body: some View {
        Button { open(row) } label: {
            HStack(spacing: 6) {
                Image(systemName: merged ? "arrow.triangle.merge" : "arrow.triangle.pull")
                    .font(.system(size: 10))
                    .foregroundStyle(merged ? Color.purple : pr.draft ? Color.secondary : Color.green)
                Text(verbatim: "#\(pr.number) \(pr.title)")
                    .font(.system(size: 12))
                    .foregroundStyle(pr.draft ? .secondary : .primary)
                    .lineLimit(1).truncationMode(.tail)
                    .panelRowLinks(session: tracked?.sessionId, hovering: hovering || showSession,
                                   actions: merged ? [] : sessionActions)
                Spacer(minLength: 4)
                if !merged { PrFacts(row: row, tracked: tracked, hovering: hovering) }
            }
            .padding(.horizontal, 10).frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .modifier(SelectableRowBackground(selected: model.panelNavigation.isFocused(.prs, row: row.id)))
        .onHover { hovering = $0 }
        .help("\(row.repo) #\(pr.number)\(pr.draft ? " (draft)" : "")\n\(pr.title)")
        .contextMenu {
            Button("Start Session on #\(pr.number)…") { showSession = true }
                .disabled(merged || cwd == nil)
            Button("Review Diff") {
                if let a = githubPrAddress(pr.url) { Task { _ = await model.reviewPr(at: a) } }
            }
        }
        .popover(isPresented: $showSession, arrowEdge: .leading) {
            if let cwd { PrSessionPopover(row: row, cwd: cwd) { showSession = false } }
        }
    }

    /// The hover pill's own tiles: start an agent on this PR and, with unresolved threads,
    /// fix its comments (the same popover, Fix comments preset on). Both need a checkout
    /// of the repo open in juancode; without one they stay visible, disabled, saying why.
    private var sessionActions: [RowHoverLink] {
        let why = cwd == nil ? " (needs a checkout of \(row.repo) open in juancode)" : ""
        var tiles = [RowHoverLink(symbol: "play.fill", help: "Start a session on #\(pr.number)…" + why,
                                  enabled: cwd != nil) { showSession = true }]
        if pr.unresolvedComments > 0 {
            let n = pr.unresolvedComments
            tiles.insert(RowHoverLink(symbol: "text.bubble",
                                      help: "Fix \(n) unresolved comment\(n == 1 ? "" : "s")…" + why,
                                      enabled: cwd != nil) { showSession = true }, at: 0)
        }
        return tiles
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
    var hovering = false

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
            if pr.unresolvedComments > 0 {
                HStack(spacing: 1) {
                    Image(systemName: "bubble.left")
                    Text(verbatim: "\(pr.unresolvedComments)").monospacedDigit()
                }
                .font(.system(size: 10)).foregroundStyle(.orange)
                .help("\(pr.unresolvedComments) unresolved review thread\(pr.unresolvedComments == 1 ? "" : "s")")
            }
            ci
            review
            if hovering || tracked != nil, let cwd = model.folder(forRepo: row.repo) { eye(cwd) }
            if let provider { ProviderIcon(provider: provider, size: 11, tint: provider.brandColor) }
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
        case .reviewRequired, .none:
            Image(systemName: "eye").font(.system(size: 10)).foregroundStyle(.secondary)
                .help("Review pending")
        }
    }

    private func eye(_ cwd: String) -> some View {
        let t = tracked
        return Button {
            if let t { model.untrackPr(t.id) } else { model.trackPr(pr, cwd: cwd) }
        } label: {
            Image(systemName: t == nil ? "eye.circle" : "eye.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(t == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
        }
        .buttonStyle(.plain)
        .clickCursor()
        .disabled(!model.supports(.trackedPrs) || t.map(model.isTrackPending) == true)
        .help(model.unavailable(.trackedPrs) ?? (t == nil ? "Track: an agent watches this PR" : "Stop tracking this PR"))
        .accessibilityLabel(t == nil ? "Track PR" : "Stop tracking PR")
    }
}

// MARK: - Decision card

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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.pull").font(.system(size: 10)).foregroundStyle(.green)
                Text(verbatim: "#\(pr.number) \(pr.title)")
                    .font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                PrFacts(row: row, tracked: tracked)
            }
            Text(verbatim: "\(row.repo) · \(pr.branch) → \(pr.baseBranch ?? "main")")
                .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if pr.checks == .failing {
                Label("\(pr.checkCount - pr.passedCount) failing · \(pr.passedCount)/\(pr.checkCount) passed",
                      systemImage: "xmark")
                    .font(.system(size: 11)).foregroundStyle(.red)
            }
            if let t = tracked {
                Button { model.openTrackingSession(t) } label: {
                    HStack(spacing: 5) {
                        if let s = session { ProviderIcon(provider: s.provider, size: 11, tint: s.provider.brandColor) }
                        Text(session?.title ?? "Tracking agent").font(.system(size: 11)).lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .help("Open the watching session")
            }
            Text(question).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button("Push fix", action: pushFix).buttonStyle(.borderedProminent)
                Button("Retry CI", action: retryCi).buttonStyle(.bordered)
                    .disabled(cwd == nil || pr.checks != .failing)
                Button { open(row) } label: { Label("Open PR", systemImage: "arrow.up.right.square") }
                    .buttonStyle(.bordered)
            }
            .controlSize(.small)
            .disabled(tracked.map(model.isTrackPending) ?? true)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.orange.opacity(0.35)))
        .padding(.horizontal, 8).padding(.vertical, 2)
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
