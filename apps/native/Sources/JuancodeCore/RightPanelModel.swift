import Foundation

/// The right panel's attention model (juancode-gxoe.4): ordering, progress and tab
/// counts for the Chains and PRs tabs and the collapsed strip, as pure functions so the
/// views stay thin. Design: docs/design/right-panel/README.md.
///
/// Nothing here reads live state itself. The caller passes what it knows in
/// `RightPanelLive`, keyed by the ids the book already uses.
public struct RightPanelLive: Sendable {
    /// The chain handoff history; only open `chain_ask` questions are read.
    public var handoffs: [ChainHandoff]
    /// Session rows by id. A member session absent here is treated as not started.
    public var sessions: [String: SessionMeta]
    /// Live activity by session id.
    public var activity: [String: SessionActivity]
    /// CI state of tracked PRs by chain-member ref (`TrackedPr.id`).
    public var prChecks: [String: PrChecks]

    public init(handoffs: [ChainHandoff] = [], sessions: [String: SessionMeta] = [:],
                activity: [String: SessionActivity] = [:], prChecks: [String: PrChecks] = [:]) {
        self.handoffs = handoffs
        self.sessions = sessions
        self.activity = activity
        self.prChecks = prChecks
    }
}

// MARK: - chains

/// Where one worker session of a chain stands, for the progress bar.
public enum RightPanelWorkState: Sendable, Equatable {
    case done, working, waitingOnYou, notStarted
}

/// The progress bar and its caption. The units are the chain's worker sessions
/// (planner / implementer / tester; every session in an unroled chain); the
/// orchestrator drives the chain and is not progress.
public struct ChainProgress: Sendable, Equatable {
    public var done = 0
    public var working = 0
    public var waiting = 0
    public var notStarted = 0

    public var total: Int { done + working + waiting + notStarted }

    /// "3 of 7 done · 2 working · 1 waiting on you"; zero buckets after "done" are left out.
    public var caption: String {
        guard total > 0 else { return "no sessions yet" }
        var parts = ["\(done) of \(total) done"]
        if working > 0 { parts.append("\(working) working") }
        if waiting > 0 { parts.append("\(waiting) waiting on you") }
        return parts.joined(separator: " · ")
    }
}

/// One stage of the Plan › Build › Test strip.
public struct RoleStage: Sendable, Equatable {
    public var total = 0
    public var done = 0
}

/// One chain card: what makes it need you, and its progress.
public struct ChainPanelRow: Sendable, Equatable, Identifiable {
    public var chain: Chain
    /// Open `chain_ask` questions from this chain's sessions, oldest first.
    public var questions: [ChainHandoff]
    /// Member PR refs whose CI is failing.
    public var failingPrs: [String]
    public var progress: ChainProgress
    public var plan: RoleStage
    public var build: RoleStage
    public var test: RoleStage

    public var id: String { chain.id }
    public var needsYou: Bool { !questions.isEmpty || !failingPrs.isEmpty }
}

/// The Chains tab: what needs you, then the running chains, then the inactive ones
/// (shown as "N inactive · Show").
public struct ChainsPanel: Sendable, Equatable {
    public var needsYou: [ChainPanelRow]
    public var running: [ChainPanelRow]
    public var inactive: [ChainPanelRow]
}

public func chainsPanel(_ book: ChainBook, live: RightPanelLive) -> ChainsPanel {
    let active = book.chains.filter(\.isActive).map { chainPanelRow($0, live: live) }
    return ChainsPanel(needsYou: active.filter(\.needsYou), running: active.filter { !$0.needsYou },
                       inactive: book.inactive.map { chainPanelRow($0, live: live) })
}

public func chainPanelRow(_ chain: Chain, live: RightPanelLive) -> ChainPanelRow {
    let questions = live.handoffs
        .filter { $0.chainSlug == chain.slug && $0.isQuestion && $0.isOpen }
        .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    let asking = Set(questions.compactMap { $0.source.sessionId })
    let failing = chain.members.filter { $0.kind == .trackedPr && live.prChecks[$0.ref] == .failing }
    let hasRoles = chain.members.contains { $0.kind == .session && $0.role != "orchestrator" && $0.role != nil }

    var row = ChainPanelRow(chain: chain, questions: questions, failingPrs: failing.map(\.ref),
                            progress: ChainProgress(), plan: RoleStage(), build: RoleStage(),
                            test: RoleStage())
    for m in chain.members where m.kind == .session && m.role != "orchestrator" {
        if hasRoles && m.role == nil { continue }
        let state = workState(m, live: live, asking: asking)
        switch state {
        case .done: row.progress.done += 1
        case .working: row.progress.working += 1
        case .waitingOnYou: row.progress.waiting += 1
        case .notStarted: row.progress.notStarted += 1
        }
        switch m.role {
        case "planner": row.plan.total += 1; row.plan.done += state == .done ? 1 : 0
        case "implementer": row.build.total += 1; row.build.done += state == .done ? 1 : 0
        case "tester": row.test.total += 1; row.test.done += state == .done ? 1 : 0
        default: break
        }
    }
    return row
}

/// Done wins: a member flagged done, or a session that exited, is finished whatever else
/// is on record. An idle session counts as not started: the model has no history to tell
/// "between tasks" from "never ran" (shortcut: upgrade when sessions carry a first-busy stamp).
func workState(_ m: ChainMember, live: RightPanelLive, asking: Set<String>) -> RightPanelWorkState {
    if m.done == true || live.sessions[m.ref]?.status == .exited { return .done }
    if asking.contains(m.ref) || live.activity[m.ref] == .waitingInput { return .waitingOnYou }
    if live.activity[m.ref] == .busy { return .working }
    return .notStarted
}

// MARK: - PRs

/// The PRs tab's groups, in the order the design lists them.
public struct PrPanelGroups: Sendable, Equatable {
    public var decisionNeeded: [ViewerPr] = []
    public var reviewRequested: [ViewerPr] = []
    public var mineWaiting: [ViewerPr] = []
    /// Folded by default. The queue only holds open PRs, so the caller supplies these.
    public var mergedToday: [ViewerPr] = []
}

/// `slice` is the chip (All / Mine / Review / Needs you); `decisions` are the
/// `ViewerPr.id`s whose tracking agent waits on you. A PR lands in one group, the
/// decision group first, and within a group the ones wanting you most lead.
public func prPanelGroups(_ result: ViewerPrResult, slice: ViewerPrSlice,
                          decisions: Set<String> = [], mergedToday: [ViewerPr] = []) -> PrPanelGroups {
    var groups = PrPanelGroups()
    for row in viewerPrRows(result, slice: slice, decisions: decisions) {
        if decisions.contains(row.id) { groups.decisionNeeded.append(row) }
        else if row.reason == .reviewRequested { groups.reviewRequested.append(row) }
        else { groups.mineWaiting.append(row) }
    }
    switch slice {
    case .all: groups.mergedToday = mergedToday
    case .mine: groups.mergedToday = mergedToday.filter { $0.reason == .mine }
    case .review: groups.mergedToday = mergedToday.filter { $0.reason == .reviewRequested }
    case .needsYou: break
    }
    return groups
}

// MARK: - tab counts

/// The orange counts on the tabs and the collapsed strip. Tickets has no count, by design.
public struct RightPanelCounts: Sendable, Equatable {
    public var chains: Int
    public var prs: Int
    /// A PR's CI is red: the collapsed strip shows a red dot instead of the PRs count.
    public var ciFailing: Bool
}

public func rightPanelCounts(_ book: ChainBook, live: RightPanelLive, prs: ViewerPrResult,
                             decisions: Set<String> = []) -> RightPanelCounts {
    let panel = chainsPanel(book, live: live)
    let queueRed = prs.available && prs.rows.contains { $0.reason == .mine && $0.pr.checks == .failing }
    return RightPanelCounts(
        chains: panel.needsYou.count,
        prs: viewerPrsNeedingYou(prs, decisions: decisions),
        ciFailing: queueRed || panel.needsYou.contains { !$0.failingPrs.isEmpty })
}
