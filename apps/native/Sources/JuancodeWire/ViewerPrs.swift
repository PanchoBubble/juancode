import Foundation

// The viewer's PR queue as `/api/prs/viewer` answers it, and the pure reads over it the
// desktop PR panel and the phone share (moved from JuancodeCore/PrTriage.swift and
// RightPanelModel.swift so the iOS app, which links only this module, draws the same
// groups from the same rows).

// ── the triage answer, as the core spells it ─────────────────────────────────

/// Why a PR is waiting on the viewer, most urgent first. `rank` orders the pinned
/// triage group; `label` is what the row shows.
///
/// A mirror of the daemon's `PrAttentionReason`, decoded from the wire rather than
/// decided here: the rule is four clauses with a priority between them, and two
/// surfaces that implemented it separately would eventually disagree about the same
/// PR. The label travels on the wire too, so a client that decodes a reason it does
/// not know still has words for it.
public enum PrAttentionReason: String, Codable, Sendable, CaseIterable {
    /// Yours, and a reviewer asked for changes — the ball is squarely with you.
    case changesRequested
    /// Yours, and CI is red, so it cannot merge.
    case ciFailing
    /// Yours, with review threads still open.
    case unresolved
    /// Someone asked you, or a team of yours, to review it.
    case reviewRequested

    /// The words the core chose for this reason.
    public var label: String {
        switch self {
        case .changesRequested: return "changes requested"
        case .ciFailing: return "CI failing"
        case .unresolved: return "unresolved threads"
        case .reviewRequested: return "review requested"
        }
    }

    public var rank: Int {
        switch self {
        case .changesRequested: return 0
        case .ciFailing: return 1
        case .unresolved: return 2
        case .reviewRequested: return 3
        }
    }
}

/// One row of the pinned triage list, as `/api/prs` answers it: the PR, the folder it
/// came from, and why it is there.
public struct NeedsYouRow: Codable, Sendable, Equatable {
    public var cwd: String
    public var pr: PullRequest
    public var reason: PrAttentionReason
    /// The reason spelled the way the core spells it. Preferred over `reason.label`
    /// when present, so the daemon stays the one place these four strings live.
    public var label: String?

    public init(cwd: String, pr: PullRequest, reason: PrAttentionReason, label: String? = nil) {
        self.cwd = cwd; self.pr = pr; self.reason = reason; self.label = label
    }

    /// What the row draws.
    public var text: String { label ?? reason.label }
}

/// Merge the per-folder triage answers into the one pinned list the global view draws,
/// in the core's own order: by reason, then newest first.
///
/// The fan-out is here and not in the daemon on purpose, and it is the one rule from
/// `prs_needing_you` this side keeps: a list is one `gh` call per folder and never a
/// route that walks every folder the client happens to have open, because `fork+exec`
/// costs a quarter of a second on this machine and five folders in series is more than
/// a second before GitHub has been asked anything. Each folder's rows were decided by
/// the core; this only interleaves them.
public func mergeNeedsYou(_ byFolder: [[NeedsYouRow]]) -> [NeedsYouRow] {
    var rows: [NeedsYouRow] = []
    for folder in byFolder { rows.append(contentsOf: folder) }
    rows.sort { a, b in
        a.reason.rank == b.reason.rank ? a.pr.number > b.pr.number : a.reason.rank < b.reason.rank
    }
    return rows
}

// ── the viewer's own queue ───────────────────────────────────────────────────

/// Why a PR is in your queue. A PR you authored that also lists you as a reviewer is
/// yours — authorship wins, so each PR appears once.
public enum ViewerPrReason: String, Codable, Sendable, Equatable {
    case mine
    case reviewRequested
}

/// One row of the viewer queue: the PR, the repo it lives in (`owner/name` — these
/// rows span repos, so the folder name a folder-scoped row shows does not exist here),
/// why it is on your plate, and whether it wants something from you.
public struct ViewerPr: Codable, Sendable, Equatable, Identifiable {
    public var pr: PullRequest
    public var repo: String
    public var reason: ViewerPrReason
    /// Why this row wants the viewer, or nil when it does not — decided by the core,
    /// which is also the only side that can tell a review request apart from a PR that
    /// merely lists you, because the request is what put the row in its bucket.
    public var attention: PrAttentionReason?
    public var attentionLabel: String?

    public init(pr: PullRequest, repo: String, reason: ViewerPrReason,
                attention: PrAttentionReason? = nil, attentionLabel: String? = nil) {
        self.pr = pr; self.repo = repo; self.reason = reason
        self.attention = attention; self.attentionLabel = attentionLabel
    }

    /// Stable across refetches and unique within a queue (a repo cannot have two open
    /// PRs with the same number).
    public var id: String { "\(repo)#\(pr.number)" }
}

/// The viewer queue as one fetch: `available: false` when gh is missing,
/// unauthenticated, or the search failed, so the UI can stay quiet rather than claim
/// an empty queue.
public struct ViewerPrResult: Codable, Sendable, Equatable {
    public var available: Bool
    public var rows: [ViewerPr]
    public var viewer: String
    public var error: String?

    public init(available: Bool, rows: [ViewerPr] = [], viewer: String = "",
                error: String? = nil) {
        self.available = available; self.rows = rows; self.viewer = viewer; self.error = error
    }

    /// PRs you authored.
    public var mine: [ViewerPr] { rows.filter { $0.reason == .mine } }
    /// PRs waiting on your review.
    public var reviewing: [ViewerPr] { rows.filter { $0.reason == .reviewRequested } }
}

/// Which slice of the queue a surface is showing — the four questions the toolbar
/// badge's chips ask: everything, the ones you wrote, the ones you owe a review, and
/// the ones that actually want something today.
public enum ViewerPrSlice: String, Sendable, CaseIterable, Identifiable {
    case all, mine, review, needsYou
    public var id: String { rawValue }

    /// The preference key every surface showing the global queue shares, so the chip
    /// you picked in one is the chip the other opens on.
    public static let storageKey = "github.queue.filter"

    /// What a surface opens on before anyone has picked a chip: the rows that want you.
    /// A queue that opens on everything makes you find the fire yourself.
    public static let attentionDefault: ViewerPrSlice = .needsYou

    /// The slice a stored preference names. No preference (a fresh install), or one a
    /// newer or older build wrote that this build cannot read, is the attention default;
    /// anything the user actually picked — All included — is honoured as is.
    public init(storedRaw: String?) {
        self = storedRaw.flatMap(ViewerPrSlice.init(rawValue:)) ?? .attentionDefault
    }
}

// ── what wants you, as the queue reads it ────────────────────────────────────

/// Why a queue row wants the viewer: the core's reason for the PR itself, or a
/// tracking agent on it that stopped for a decision only you can make.
///
/// The decision is the one fact the daemon's `attention` cannot carry, because it
/// lives in the tracked-PR engine and the agent's own session, not on GitHub. It is
/// read from what is already known — a tracked PR in `needsDecision`, or its agent
/// sitting at a prompt — never inferred from checks that are merely running or a
/// state nobody has reported yet.
public enum ViewerPrAttention: Equatable, Sendable {
    /// A tracking agent is blocked on you: it escalated a change it must not make
    /// alone, or it is waiting at a prompt.
    case decisionNeeded
    /// The core's own reason (changes requested, CI failing, open threads, a review
    /// you owe).
    case pr(PrAttentionReason)

    /// Lower is more urgent. An agent stopped on you outranks everything the core
    /// ranks: until you answer, nothing on that PR moves.
    public var rank: Int {
        switch self {
        case .decisionNeeded: return -1
        case .pr(let reason): return reason.rank
        }
    }
}

public extension ViewerPr {
    /// Why this row wants you, given the ids (`ViewerPr.id`) of rows whose tracking
    /// agent is waiting on a decision. Nil when nothing known asks anything of you.
    func queueAttention(decisions: Set<String> = []) -> ViewerPrAttention? {
        if decisions.contains(id) { return .decisionNeeded }
        return attention.map(ViewerPrAttention.pr)
    }

    /// The words a row shows for `queueAttention`, the core's own label preferred.
    func queueAttentionLabel(decisions: Set<String> = []) -> String? {
        switch queueAttention(decisions: decisions) {
        case nil: return nil
        case .decisionNeeded: return "decision needed"
        case .pr(let reason): return attentionLabel ?? reason.label
        }
    }
}

/// The rows in `slice`, the ones that want you first (by `ViewerPrAttention.rank`) and
/// each group otherwise keeping the queue's own order, which is GitHub's
/// `sort:updated`. `decisions` are the rows whose tracking agent is waiting on you.
public func viewerPrRows(_ result: ViewerPrResult, slice: ViewerPrSlice,
                         decisions: Set<String> = []) -> [ViewerPr] {
    let ranked = result.rows.map { ($0, $0.queueAttention(decisions: decisions)) }
    let kept = ranked.filter { row, attention in
        switch slice {
        case .all: return true
        case .mine: return row.reason == .mine
        case .review: return row.reason == .reviewRequested
        case .needsYou: return attention != nil
        }
    }
    return kept.enumerated().sorted { a, b in
        let ra = a.element.1?.rank ?? Int.max
        let rb = b.element.1?.rank ?? Int.max
        return ra == rb ? a.offset < b.offset : ra < rb
    }.map(\.element.0)
}

/// How many rows a slice holds — the chip counts, and for `needsYou` the badge's tint:
/// a queue that is merely long is not a queue that is on fire. Zero for every slice
/// until the queue has actually landed, so a failed search never claims a number.
public func viewerPrCount(_ result: ViewerPrResult, slice: ViewerPrSlice,
                          decisions: Set<String> = []) -> Int {
    guard result.available else { return 0 }
    return viewerPrRows(result, slice: slice, decisions: decisions).count
}

/// How many rows in the queue actually want something from you — CI red, changes
/// requested or open threads on yours, every review you owe, and every tracking agent
/// waiting on your decision.
public func viewerPrsNeedingYou(_ result: ViewerPrResult, decisions: Set<String> = []) -> Int {
    viewerPrCount(result, slice: .needsYou, decisions: decisions)
}

/// The queue's numbers for a badge: what is actionable, kept apart from the quiet
/// rest. A badge that shows the total in the alarm colour cries wolf over every PR
/// that is merely open; one that shows only the actionable count hides how big the
/// plate is. All zero until the queue has landed.
public struct ViewerPrTally: Equatable, Sendable {
    /// Rows that want you (the `needsYou` slice).
    public var actionable: Int
    /// Every row in the queue.
    public var total: Int
    public var mine: Int
    public var reviewing: Int

    public init(actionable: Int = 0, total: Int = 0, mine: Int = 0, reviewing: Int = 0) {
        self.actionable = actionable; self.total = total
        self.mine = mine; self.reviewing = reviewing
    }

    /// Rows on your plate that ask nothing of you right now.
    public var quiet: Int { max(0, total - actionable) }
}

public func viewerPrTally(_ result: ViewerPrResult, decisions: Set<String> = []) -> ViewerPrTally {
    guard result.available else { return ViewerPrTally() }
    return ViewerPrTally(actionable: viewerPrsNeedingYou(result, decisions: decisions),
                         total: result.rows.count,
                         mine: result.mine.count,
                         reviewing: result.reviewing.count)
}

/// Group a queue by repo for display: repos in first-appearance order (so the
/// freshest-updated repo leads), each keeping its incoming row order.
public func groupViewerPrsByRepo(_ rows: [ViewerPr]) -> [(repo: String, rows: [ViewerPr])] {
    var order: [String] = []
    var byRepo: [String: [ViewerPr]] = [:]
    for row in rows {
        if byRepo[row.repo] == nil { order.append(row.repo) }
        byRepo[row.repo, default: []].append(row)
    }
    return order.map { (repo: $0, rows: byRepo[$0] ?? []) }
}

// ── the PR panel's groups ──────────────────────────────────────────────────

/// The PRs tab's groups, in the order the design lists them. The iOS PRs screen uses these.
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
