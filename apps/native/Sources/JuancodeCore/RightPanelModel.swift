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
    var live = live // narrow to open questions once, not once per chain
    live.handoffs = live.handoffs.filter { $0.isOpen && $0.isQuestion }
    let active = book.chains.filter(\.isActive).map { chainPanelRow($0, live: live) }
    return ChainsPanel(needsYou: active.filter(\.needsYou), running: active.filter { !$0.needsYou },
                       inactive: book.inactive.map { chainPanelRow($0, live: live) })
}

public func chainPanelRow(_ chain: Chain, live: RightPanelLive) -> ChainPanelRow {
    let questions = live.handoffs
        .filter { $0.chainSlug == chain.slug && $0.isOpen && $0.isQuestion }
        .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    let asking = Set(questions.compactMap { $0.source.sessionId })
    let failing = chain.members.filter { $0.kind == .trackedPr && live.prChecks[$0.ref] == .failing }
    var row = ChainPanelRow(chain: chain, questions: questions, failingPrs: failing.map(\.ref),
                            progress: ChainProgress(), plan: RoleStage(), build: RoleStage(),
                            test: RoleStage())
    // A handed-over worker counts once, as its latest successor (juancode-hd99.9).
    let replaced = Set(chain.members.compactMap { live.sessions[$0.ref]?.successorOf })
    for m in progressMembers(chain) where !replaced.contains(m.ref) {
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

/// The members a chain's progress counts: its sessions minus the orchestrator, and
/// once any has a role, only those with one.
func progressMembers(_ chain: Chain) -> [ChainMember] {
    let sessions = chain.members.filter { $0.kind == .session && $0.role != "orchestrator" }
    let hasRoles = sessions.contains { $0.role != nil }
    return hasRoles ? sessions.filter { $0.role != nil } : sessions
}

/// `chainPanelRow(...).progress` is complete (`total > 0 && done >= total`), read
/// without activity, handoffs or PR checks: done depends on none of them, so the
/// sidebar can ask this without busy/idle ticks invalidating its grouping
/// (juancode-kelq.1).
public func chainProgressComplete(_ chain: Chain, exited: (String) -> Bool) -> Bool {
    let members = progressMembers(chain)
    return !members.isEmpty && members.allSatisfy { $0.done == true || exited($0.ref) }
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

/// Narrow viewer PR rows to `scope`: `.project(path)` keeps only rows whose repo maps
/// to `path`; `.all` and `.epic` leave the list untouched (PRs are not epic-scoped).
public func scopedViewerPrRows(_ rows: [ViewerPr], scope: RightRailPrefs.Scope,
                               folderForRepo: (String) -> String?) -> [ViewerPr] {
    guard case .project(let project) = scope else { return rows }
    return rows.filter { folderForRepo($0.repo) == project }
}

/// Narrow a viewer PR queue to `scope`, preserving `available`, `viewer` and `error`.
public func scopedViewerPrs(_ result: ViewerPrResult, scope: RightRailPrefs.Scope,
                            folderForRepo: (String) -> String?) -> ViewerPrResult {
    guard case .project = scope else { return result }
    var out = result
    out.rows = scopedViewerPrRows(result.rows, scope: scope, folderForRepo: folderForRepo)
    return out
}

/// The PRs panel's "Sort:" pull-down (juancode-bgji). `needsYou` is the grouped view
/// above; every other order is one flat list.
public enum PrSort: String, Sendable, CaseIterable, Identifiable {
    case needsYou, recentlyUpdated, recentlyOpened, mostThreads, ciFailingFirst
    public var id: String { rawValue }
    /// Remembered app-wide, not per filter chip.
    public static let storageKey = "prs.panel.sort"

    /// The stamp a row shows at its end: when it last changed under Recently updated,
    /// when it opened everywhere else (docs/design/pr-row-meta decision 3).
    public func stamp(_ pr: PullRequest) -> String? {
        self == .recentlyUpdated ? pr.updatedAt : pr.createdAt
    }

    /// Order `rows` for a flat sort: pinned rows stay on top in input order (a stopped
    /// agent outranks any sort), the rest newest / most threads / failing CI first. Ties
    /// and missing stamps preserve input order, missing stamps last.
    public func sorted<Row>(_ rows: [Row], pr: (Row) -> PullRequest,
                            isPinned: (Row) -> Bool = { _ in false }) -> [Row] {
        let pinned = rows.filter(isPinned)
        func stamp(_ p: PullRequest) -> Double? { self.stamp(p).flatMap(parseIso8601)?.timeIntervalSince1970 }
        func key(_ p: PullRequest) -> Double? {
            switch self {
            case .needsYou: nil
            case .mostThreads: Double(p.unresolvedComments)
            case .recentlyUpdated, .recentlyOpened: stamp(p)
            // failing, then pending, then passing / none.
            case .ciFailingFirst: p.checks == .failing ? 2 : p.checks == .pending ? 1 : 0
            }
        }
        /// Descending, missing last; nil when the two do not differ.
        func before(_ x: Double?, _ y: Double?) -> Bool? {
            switch (x, y) {
            case let (x?, y?) where x != y: x > y
            case (_?, nil): true
            case (nil, _?): false
            default: nil
            }
        }
        // Keys are computed once per row, not per comparison.
        let rest = rows.filter { !isPinned($0) }.enumerated()
            .map {
                let p = pr($0.element)
                return (i: $0.offset, row: $0.element, key: key(p),
                        tie: self == .ciFailingFirst ? p.updatedAt.flatMap(parseIso8601)?.timeIntervalSince1970 : nil)
            }
            .sorted { a, b in
                if let r = before(a.key, b.key) { return r }
                // CI failing first breaks ties by most recently updated.
                if let r = before(a.tie, b.tie) { return r }
                return a.i < b.i
            }
            .map(\.row)
        return pinned + rest
    }
}

/// The flat list for a sort other than `needsYou`: the rows in `slice`, decision rows
/// pinned on top (a stopped agent outranks any sort), the rest newest / most threads /
/// failing CI first. Ties and missing stamps keep the queue's own order, missing stamps last.
public func prPanelFlat(_ result: ViewerPrResult, slice: ViewerPrSlice, sort: PrSort,
                        decisions: Set<String> = []) -> [ViewerPr] {
    let rows = viewerPrRows(result, slice: slice, decisions: decisions)
    return sort.sorted(rows, pr: \.pr) { decisions.contains($0.id) }
}

/// The queue's age older than this reads as stale: two foreground intervals, so a
/// missed tick or a sleep shows.
public let viewerPrStaleAfter: TimeInterval = 2 * viewerPrRefreshInterval

/// What the PRs panel's "Updated …" label says about the queue it is showing.
public enum PrQueueFreshness: Equatable, Sendable {
    case refreshing
    /// `stale` once the last good fetch is older than `viewerPrStaleAfter`.
    case updated(age: TimeInterval, stale: Bool)
    /// The last fetch failed; `age` is the last good one's, nil when there never was one.
    case failed(age: TimeInterval?, reason: String)
    /// Nothing fetched yet and nothing in flight.
    case never
}

public func prQueueFreshness(fetchedAt: Date?, now: Date, loading: Bool,
                             error: String?) -> PrQueueFreshness {
    if loading { return .refreshing }
    let age = fetchedAt.map { max(0, now.timeIntervalSince($0)) }
    if let error { return .failed(age: age, reason: error) }
    guard let age else { return .never }
    return .updated(age: age, stale: age > viewerPrStaleAfter)
}

/// "just now", "4m ago", "2h ago", "3d ago".
public func freshnessAgo(_ age: TimeInterval) -> String {
    let minutes = Int(age / 60)
    if minutes < 1 { return "just now" }
    if minutes < 60 { return "\(minutes)m ago" }
    if minutes < 24 * 60 { return "\(minutes / 60)h ago" }
    return "\(minutes / (24 * 60))d ago"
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
    rightPanelCounts(chainsPanel(book, live: live), prs: prs, decisions: decisions)
}

/// The same counts from a `ChainsPanel` the caller already built.
public func rightPanelCounts(_ panel: ChainsPanel, prs: ViewerPrResult,
                             decisions: Set<String> = []) -> RightPanelCounts {
    let queueRed = prs.available && prs.rows.contains { $0.reason == .mine && $0.pr.checks == .failing }
    return RightPanelCounts(
        chains: panel.needsYou.count,
        prs: viewerPrsNeedingYou(prs, decisions: decisions),
        ciFailing: queueRed || panel.needsYou.contains { !$0.failingPrs.isEmpty })
}

// MARK: - the Chain tab beside a followed session (juancode-lrb3.3)

/// Where the followed session sits in its chain: the path up to the orchestrator
/// (top first), what it dispatched or handed off to, and the rest.
public struct ChainSessionPlace: Sendable, Equatable {
    public var above: [String] = []
    public var below: [String] = []
    public var more: [String] = []
}

/// `parents` maps a session id to the session that started it (`SessionMeta.parentSessionId`).
/// Only the chain's session members are placed; a parent cycle stops the walk.
public func chainSessionPlace(_ chain: Chain, session: String,
                              parents: [String: String]) -> ChainSessionPlace {
    let members = chain.members.filter { $0.kind == .session }.map(\.ref)
    let inChain = Set(members)
    var above: [String] = []
    var seen: Set<String> = [session]
    var cur = parents[session]
    while let p = cur, seen.insert(p).inserted {
        if inChain.contains(p) { above.insert(p, at: 0) }
        cur = parents[p]
    }
    if let orch = chain.members.first(where: { $0.kind == .session && $0.role == "orchestrator" })?.ref,
       orch != session, !above.contains(orch) {
        above.insert(orch, at: 0)
    }
    var below: [String] = []
    var frontier: Set<String> = [session]
    while !frontier.isEmpty {
        let next = members.filter { m in
            !seen.contains(m) && !below.contains(m) && parents[m].map(frontier.contains) == true
        }
        below += next
        frontier = Set(next)
    }
    let placed = Set(above + below + [session])
    return ChainSessionPlace(above: above, below: below, more: members.filter { !placed.contains($0) })
}

/// The Chain tab's foldable sections; `head` folds the whole chain block.
public enum ChainPanelSection: String, CaseIterable, Sendable {
    case head, brief, tickets, sessions, notes
}

/// Which sections are folded, stored per chain as a comma-separated string.
public struct ChainPanelFold: Sendable, Equatable {
    public var folded: Set<ChainPanelSection>

    public init(raw: String) {
        folded = Set(raw.split(separator: ",").compactMap { ChainPanelSection(rawValue: String($0)) })
    }

    public var raw: String { folded.map(\.rawValue).sorted().joined(separator: ",") }

    public func isFolded(_ s: ChainPanelSection) -> Bool { folded.contains(s) }

    /// A click flips one section; ⌥-click folds every section when any is open, else opens them all.
    public mutating func toggle(_ s: ChainPanelSection, all: Bool) {
        if all {
            let every = Set(ChainPanelSection.allCases)
            folded = folded == every ? [] : every
        } else if folded.contains(s) {
            folded.remove(s)
        } else {
            folded.insert(s)
        }
    }
}

/// Notes the strip badges: agents' notes (not yours, not summaries) newer than `seenAt`.
public func unseenChainNotes(_ notes: [ChainNote], seenAt: Int) -> Int {
    notes.filter { $0.at > seenAt && !$0.byYou && !$0.isSummary }.count
}
