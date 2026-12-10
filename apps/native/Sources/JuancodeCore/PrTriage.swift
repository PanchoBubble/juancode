import Foundation

/// Reading a PR list once it is in hand: the triage question, the two orders, the
/// filters, and the viewer's cross-repo queue.
///
/// Nothing here fetches anything. Every `gh` call the desktop used to make in its own
/// process now belongs to the core (`juancoded_core::gh`, served under the `github`
/// capability), and `JuancodeClient.GitHubReads` is how this app asks it — including
/// for the triage answer, which arrives on `/api/prs` as `needsYou` and on
/// `/api/prs/viewer` as each row's `attention`, decided once in the daemon so the
/// phone and the desktop cannot disagree about which PR is on fire.
///
/// What is left here is the half that must not be a round trip: which rows a chip is
/// showing, what a filter box matches as you type, and how a compact age reads. Those
/// run per keystroke over a list already fetched, and a request per keystroke is not a
/// design — it is a stutter. They are pure functions over the wire types, they live in
/// `JuancodeCore` beside `PullRequest` itself (`RestModels.swift`) and the freshness
/// policy that paces the queue (`PrFreshness.swift`), and they have the daemon's own
/// `gh.rs` as their counterpart to be checked against.

// ── the page cap ─────────────────────────────────────────────────────────────

/// How many open PRs one list read returns. A folder whose list comes back exactly
/// this long may be truncated, which is when a caller that needs a *specific* branch's
/// PR asks for that branch instead of reading further down the page.
public let ghPrListLimit = 100

// ── reading a row ────────────────────────────────────────────────────────────

/// A PR's age as a single compact token ("4h", "2d", "3w", "1y") from gh's ISO8601
/// `createdAt`, or nil when the timestamp is missing or unparseable. Deliberately
/// coarse — the row needs "is this rotting?", not a duration. `now` is injected so the
/// expectations do not drift.
public func prAgeLabel(_ iso: String?, now: Date = Date()) -> String? {
    guard let iso, let created = parseIso8601(iso) else { return nil }
    let seconds = max(0, now.timeIntervalSince(created))
    // Rounded, not truncated: a fractional-second timestamp otherwise lands
    // 239.99 minutes after creation and reads as "3h" instead of "4h".
    let minutes = Int((seconds / 60).rounded())
    if minutes < 60 { return "\(max(1, minutes))m" }
    let hours = minutes / 60
    if hours < 24 { return "\(hours)h" }
    let days = hours / 24
    if days < 14 { return "\(days)d" }
    let weeks = days / 7
    if weeks < 52 { return "\(weeks)w" }
    return "\(days / 365)y"
}

/// gh emits `2026-08-05T12:34:56Z`; some fields carry fractional seconds. Try both.
/// Formatters are built once: a new one per call made every PR-panel render (sorts and
/// row ages) cost most of the main thread, so clicks waited. ISO8601DateFormatter is thread-safe.
nonisolated(unsafe) private let isoPlain = ISO8601DateFormatter()
nonisolated(unsafe) private let isoFractional: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()
public func parseIso8601(_ s: String) -> Date? {
    isoPlain.date(from: s) ?? isoFractional.date(from: s)
}

/// `owner`/`name` from a `https://github.com/<owner>/<repo>/pull/<n>` url, which is
/// what maps a cross-repo queue row back onto a local checkout for free whenever that
/// folder already has an open PR loaded. Nil for anything that is not a PR url.
public func repoSlug(fromPrUrl url: String) -> (owner: String, name: String)? {
    guard let rest = url.range(of: "github.com/", options: .caseInsensitive)
        .map({ String(url[$0.upperBound...]) }) else { return nil }
    let parts = rest.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count >= 3, parts[2] == "pull",
          !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
    return (String(parts[0]), String(parts[1]))
}

// ── filtering and ordering a list already in hand ────────────────────────────

/// The `--search` qualifiers for the Mine/Assigned/text filters, or nil when there is
/// nothing to scope and the page already covers the view.
public func prBackfillQuery(mine: Bool, assigned: Bool, query: String, viewer: String) -> String? {
    let text = query.trimmingCharacters(in: .whitespaces)
    var qualifiers = "state:open"
    if mine && !viewer.isEmpty { qualifiers += " author:\(viewer)" }
    if assigned && !viewer.isEmpty { qualifiers += " assignee:\(viewer)" }
    if !text.isEmpty { qualifiers += " \(text)" }
    return qualifiers == "state:open" ? nil : qualifiers
}

/// Union `extra` PRs into `base` by PR number: keep `base` exactly as-is — same
/// entries (they carry enrichment like `unresolvedComments` the backfill lacks),
/// same order, same identity — and append only the genuinely-new PRs from `extra`
/// (those newest-first among themselves). Preserving `base` order is deliberate:
/// the backfill lands ~seconds after the instant client-side filter, so a full
/// re-sort here would visibly reshuffle every already-shown row (the flash when
/// toggling Mine/Assigned). Appending keeps shown rows put and only folds the
/// older, beyond-the-firehose matches in at the end.
public func mergePrLists(_ base: [PullRequest], _ extra: [PullRequest]) -> [PullRequest] {
    let present = Set(base.map(\.number))
    let newcomers = extra
        .filter { !present.contains($0.number) }
        .sorted { $0.number > $1.number }
    return base + newcomers
}

/// Whether a PR matches a free-text filter, case-insensitively, over its title,
/// author, branch and number. An empty query matches everything. A query that is
/// digits (optionally `#`-prefixed) matches the PR number as a prefix, so "48"
/// finds #4821 — but it still also matches text, since "48" can legitimately appear
/// in a title.
public func prMatchesQuery(_ pr: PullRequest, _ query: String) -> Bool {
    let q = query.trimmingCharacters(in: .whitespaces).lowercased()
    guard !q.isEmpty else { return true }
    if pr.title.lowercased().contains(q) { return true }
    if pr.author.lowercased().contains(q) { return true }
    if pr.branch.lowercased().contains(q) { return true }
    let digits = q.hasPrefix("#") ? String(q.dropFirst()) : q
    guard !digits.isEmpty, digits.allSatisfy(\.isNumber) else { return false }
    return String(pr.number).hasPrefix(digits)
}

/// Order a folder's open PRs for the GitHub view: tracked PRs first (they are the ones
/// being actively driven), each band keeping its incoming newest-first order.
public func sortPrsTrackedFirst(_ prs: [PullRequest],
                                isTracked: (PullRequest) -> Bool) -> [PullRequest] {
    prs.filter(isTracked) + prs.filter { !isTracked($0) }
}

/// Order a folder's open PRs strictly by submit date, newest first. GitHub assigns PR
/// numbers sequentially at creation, so descending number *is* descending submit date
/// and there is no second field to fetch.
public func sortPrsBySubmitDate(_ prs: [PullRequest]) -> [PullRequest] {
    prs.sorted { $0.number > $1.number }
}
