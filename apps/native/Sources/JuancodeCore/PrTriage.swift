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
    fastIso8601(s) ?? isoPlain.date(from: s) ?? isoFractional.date(from: s)
}

/// `YYYY-MM-DDTHH:MM:SS(.f+)?(Z|±HH:MM)` straight from the UTF-8 bytes. ISO8601DateFormatter
/// clones ICU symbol tables on every call on macOS 27 (xctrace: ~100 ms idle on the PRs panel).
/// Anything else, or any out-of-range field, returns nil so the formatter decides.
private func fastIso8601(_ s: String) -> Date? {
    var s = s
    return s.withUTF8 { b -> Date? in
        let n = b.count
        guard n >= 20 else { return nil }
        func digits(_ at: Int, _ len: Int) -> Int? {
            var v = 0
            for i in at..<(at + len) {
                let d = Int(b[i]) - 48
                guard d >= 0, d <= 9 else { return nil }
                v = v * 10 + d
            }
            return v
        }
        guard b[4] == 45, b[7] == 45, b[10] == 84, b[13] == 58, b[16] == 58,
              let y = digits(0, 4), let mo = digits(5, 2), let d = digits(8, 2),
              let h = digits(11, 2), let mi = digits(14, 2), let sec = digits(17, 2),
              (1...12).contains(mo), d >= 1, h < 24, mi < 60, sec < 60 else { return nil }
        let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
        let dim = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][mo - 1]
        guard d <= dim else { return nil }
        var i = 19
        var frac = 0.0
        if b[i] == 46 {
            var scale = 0.1
            i += 1
            let start = i
            while i < n, b[i] >= 48, b[i] <= 57 { frac += Double(b[i] - 48) * scale; scale /= 10; i += 1 }
            guard i > start else { return nil }
        }
        var offset = 0
        if i == n - 1, b[i] == 90 {
            offset = 0
        } else if i == n - 6, b[i] == 43 || b[i] == 45, b[i + 3] == 58,
                  let oh = digits(i + 1, 2), let om = digits(i + 4, 2), oh < 24, om < 60 {
            offset = (oh * 60 + om) * 60 * (b[i] == 45 ? -1 : 1)
        } else {
            return nil
        }
        // Days since 1970-01-01 (Howard Hinnant's days_from_civil).
        let yy = mo <= 2 ? y - 1 : y
        let era = yy / 400
        let yoe = yy - era * 400
        let doy = (153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let days = era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468
        let secs = days * 86400 + h * 3600 + mi * 60 + sec - offset
        return Date(timeIntervalSince1970: Double(secs) + frac)
    }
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
