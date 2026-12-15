// PR row pieces shared by the map's PRs panel (AgentMapPrsPanel) and the session
// views: one-line rows, their facts, number/title and age.

import AppKit
import SwiftUI
import JuancodeClient
import JuancodeCore

extension PrSort {
    var title: String {
        switch self {
        case .needsYou: "Needs you"
        case .recentlyUpdated: "Recently updated"
        case .recentlyOpened: "Recently opened"
        case .mostThreads: "Most unresolved threads"
        case .ciFailingFirst: "CI failing first"
        }
    }

    var subtitle: String {
        switch self {
        case .needsYou: "Grouped by what's waiting on you"
        case .recentlyUpdated: "Newest push, comment or CI change"
        case .recentlyOpened: "Newest PR first"
        case .mostThreads: "Most open review threads first"
        case .ciFailingFirst: "Failing checks, then pending, then the rest"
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
        .background {
            Rectangle().fill(selected == true ? WorkspaceTheme.selection : WorkspaceTheme.text.opacity(hovering ? 0.06 : 0))
                .allowsHitTesting(false)
        }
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

/// The trailing facts of a PR row.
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
            case .pending: Image(systemName: "arrow.trianglehead.2.clockwise").foregroundStyle(WorkspaceTheme.inProgress)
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
