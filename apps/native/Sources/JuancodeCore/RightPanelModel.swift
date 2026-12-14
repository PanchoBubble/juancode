import Foundation

/// The chains' attention model (juancode-gxoe.4): progress and what needs you per chain,
/// and the PR sort orders, as pure functions so the views stay thin.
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
