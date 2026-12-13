import Foundation

/// REST + panel data types mirrored from `apps/server/src/protocol.ts`. Kept in
/// sync with the TS wire shapes (camelCase keys) so the existing web client and
/// the embedded server agree. Dependency-free.

// ── Diff viewer ──────────────────────────────────────────────────────────────

public enum FileStatus: String, Codable, Sendable {
    case modified, added, deleted, renamed, untracked
}

public struct DiffFile: Codable, Sendable, Equatable {
    public var path: String
    public var oldPath: String?
    public var status: FileStatus
    public var additions: Int
    public var deletions: Int
    public var binary: Bool
    public var diff: String
    public var truncated: Bool

    public init(path: String, oldPath: String?, status: FileStatus, additions: Int,
                deletions: Int, binary: Bool, diff: String, truncated: Bool) {
        self.path = path; self.oldPath = oldPath; self.status = status
        self.additions = additions; self.deletions = deletions; self.binary = binary
        self.diff = diff; self.truncated = truncated
    }
}

public struct DiffResult: Codable, Sendable, Equatable {
    public var git: Bool
    public var root: String?
    public var files: [DiffFile]
    public var truncatedFiles: Bool?

    public init(git: Bool, root: String? = nil, files: [DiffFile], truncatedFiles: Bool? = nil) {
        self.git = git; self.root = root; self.files = files; self.truncatedFiles = truncatedFiles
    }
}

/// One linked git worktree of a repo (from `git worktree list`).
public struct Worktree: Codable, Sendable, Equatable {
    public var path: String
    public var branch: String?
    public var head: String?
    public var main: Bool
    /// The lock reason when the worktree is locked. Agent CLIs record their pid
    /// here (e.g. Claude Code's "claude session <name> (pid 123 …)"), which is how
    /// a session is matched to a worktree its agent created for itself.
    public var lockedReason: String?

    public init(path: String, branch: String?, head: String?, main: Bool,
                lockedReason: String? = nil) {
        self.path = path; self.branch = branch; self.head = head; self.main = main
        self.lockedReason = lockedReason
    }
}

// ── Inline diff comments ─────────────────────────────────────────────────────

public enum CommentSide: String, Codable, Sendable {
    case old, new
}

public struct DiffComment: Codable, Sendable, Equatable {
    public var id: String
    public var sessionId: String
    public var file: String
    public var side: CommentSide
    public var line: Int
    public var endLine: Int
    public var body: String
    public var createdAt: Int
    /// The annotated diff line(s), each with its +/-/space marker intact, newline-joined
    /// — captured when the comment is staged so the review composer can quote exactly
    /// what the user highlighted (juancode-ck4). Optional/nil for comments staged
    /// without a diff snapshot (e.g. the REST path); decodes to nil for older rows.
    public var quote: String?
    /// When the comment was staged against a single commit's diff (juancode-5u2):
    /// the full sha + subject of that commit, so the review composer can label the
    /// group and the panel can scope rendering to the matching source. Nil for
    /// working-tree/base/PR comments.
    public var commitSha: String?
    public var commitSubject: String?

    public init(id: String, sessionId: String, file: String, side: CommentSide,
                line: Int, endLine: Int, body: String, createdAt: Int, quote: String? = nil,
                commitSha: String? = nil, commitSubject: String? = nil) {
        self.id = id; self.sessionId = sessionId; self.file = file; self.side = side
        self.line = line; self.endLine = endLine; self.body = body; self.createdAt = createdAt
        self.quote = quote
        self.commitSha = commitSha; self.commitSubject = commitSubject
    }
}

// ── 'Review with Claude' AI pass ─────────────────────────────────────────────

public enum ReviewSeverity: String, Codable, Sendable {
    case critical, high, medium, low, info
}

public struct ReviewFinding: Codable, Sendable, Equatable {
    public var file: String
    public var side: CommentSide
    public var line: Int?
    public var severity: ReviewSeverity
    public var title: String
    public var note: String

    public init(file: String, side: CommentSide, line: Int?, severity: ReviewSeverity,
                title: String, note: String) {
        self.file = file; self.side = side; self.line = line
        self.severity = severity; self.title = title; self.note = note
    }
}

public struct ReviewResult: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable { case ok, empty, error }
    public var status: Status
    public var findings: [ReviewFinding]
    public var summary: String?
    public var createdAt: Int
    public var error: String?

    public init(status: Status, findings: [ReviewFinding], summary: String?,
                createdAt: Int, error: String? = nil) {
        self.status = status; self.findings = findings; self.summary = summary
        self.createdAt = createdAt; self.error = error
    }
}

// ── Beads (bd) issues ────────────────────────────────────────────────────────

public struct BeadsIssue: Codable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var status: String
    public var priority: Int
    public var issueType: String
    public var parent: String?
    public var dependencyCount: Int
    public var dependentCount: Int
    public var ready: Bool
    public var blocked: Bool
    /// Ids of the open issues this one waits on (`bd blocked`'s `blocked_by`).
    public var blockedBy: [String]
    /// ISO8601 timestamp of the last update (`bd list`'s `updated_at`), nil when absent.
    public var updatedAt: String?

    public init(id: String, title: String, status: String, priority: Int, issueType: String,
                parent: String?, dependencyCount: Int, dependentCount: Int, ready: Bool, blocked: Bool,
                blockedBy: [String] = [], updatedAt: String? = nil) {
        self.id = id; self.title = title; self.status = status; self.priority = priority
        self.issueType = issueType; self.parent = parent
        self.dependencyCount = dependencyCount; self.dependentCount = dependentCount
        self.ready = ready; self.blocked = blocked; self.blockedBy = blockedBy
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, status, priority, issueType, parent, dependencyCount, dependentCount
        case ready, blocked, blockedBy, updatedAt
    }

    /// `blockedBy` and `updatedAt` are newer than the wire shape: frames without them still decode.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        status = try c.decode(String.self, forKey: .status)
        priority = try c.decode(Int.self, forKey: .priority)
        issueType = try c.decode(String.self, forKey: .issueType)
        parent = try c.decodeIfPresent(String.self, forKey: .parent)
        dependencyCount = try c.decode(Int.self, forKey: .dependencyCount)
        dependentCount = try c.decode(Int.self, forKey: .dependentCount)
        ready = try c.decode(Bool.self, forKey: .ready)
        blocked = try c.decode(Bool.self, forKey: .blocked)
        blockedBy = try c.decodeIfPresent([String].self, forKey: .blockedBy) ?? []
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
    }
}

public struct BeadsResult: Codable, Sendable, Equatable {
    public var available: Bool
    public var issues: [BeadsIssue]
    public var error: String?

    public init(available: Bool, issues: [BeadsIssue], error: String? = nil) {
        self.available = available; self.issues = issues; self.error = error
    }
}

// ── Open pull requests ───────────────────────────────────────────────────────

public enum PrChecks: String, Codable, Sendable {
    case passing, failing, pending, none
}

/// GitHub's rolled-up review verdict for a PR (`reviewDecision`). Only the three
/// states GitHub reports; anything else (including no reviewers at all) is absent.
public enum PrReviewDecision: String, Codable, Sendable {
    case approved = "APPROVED"
    case changesRequested = "CHANGES_REQUESTED"
    case reviewRequired = "REVIEW_REQUIRED"
}

/// Canonical membership returned by GitHub's read-only stack API.
public struct PrStackMetadata: Codable, Sendable, Equatable {
    public var id: String
    public var number: Int
    public var size: Int
    public var entries: [PrStackEntry]

    public init(id: String, number: Int, size: Int, entries: [PrStackEntry]) {
        self.id = id; self.number = number; self.size = size; self.entries = entries
    }
}

public struct PrStackEntry: Codable, Sendable, Equatable {
    public var position: Int
    public var number: Int
    public var title: String
    public var url: String
    public var branch: String
    public var state: String

    public init(position: Int, number: Int, title: String, url: String,
                branch: String, state: String) {
        self.position = position; self.number = number; self.title = title
        self.url = url; self.branch = branch; self.state = state
    }
}

public struct PullRequest: Codable, Sendable, Equatable {
    public var number: Int
    public var title: String
    public var url: String
    public var branch: String
    /// Base branch used to identify PR stacks; absent on older daemons.
    public var baseBranch: String?
    public var stack: PrStackMetadata?
    /// True with nil stack means GitHub explicitly reports no stack membership.
    public var stackKnown: Bool?
    public var isCrossRepository: Bool?
    public var draft: Bool
    public var checks: PrChecks
    /// Total number of CI checks (`statusCheckRollup` entries), 0 when none —
    /// shown in the row instead of a "passing/failing" phrase; `checks` still
    /// carries the rolled-up colour.
    public var checkCount: Int
    /// Number of checks that concluded successfully (SUCCESS / skipped / neutral —
    /// anything not failing and not still running). Drives the `passed/total` badge
    /// alongside `checkCount`. 0 when there are no checks.
    public var passedCount: Int
    /// Count of unresolved review threads ("active" conversations) on the PR, 0
    /// when none or when it couldn't be fetched. Populated via a GraphQL call
    /// alongside the list fetch.
    public var unresolvedComments: Int
    /// GitHub login of the PR author (empty if unknown).
    public var author: String
    /// GitHub logins of the PR's assignees (empty when none) — powers the
    /// "Assigned to me" filter alongside `author` for "Mine".
    public var assignees: [String]
    /// ISO8601 creation timestamp as gh reports it, or nil when unknown. Rendered as
    /// a compact age ("2d") on the row — how long a PR has been sitting is what says
    /// whether it's rotting, and the PR number alone can't tell you.
    public var createdAt: String?
    /// ISO8601 time of the PR's last change (push, comment, CI), nil from older
    /// daemons. Drives the PRs panel's "Recently updated" sort.
    public var updatedAt: String?
    /// GitHub's rolled-up review verdict, raw. Kept as a string so an unrecognised
    /// value can never fail decoding of the whole list; read `reviewDecisionKind`.
    public var reviewDecision: String?
    /// Logins (users) and slugs (teams) with a review requested on this PR — powers
    /// "your review is requested" triage.
    public var reviewRequests: [String]
    /// Logins that submitted a review. GitHub clears reviewRequests after they do;
    /// optional so lists from older daemons still decode.
    public var reviewers: [String]?
    /// Pending and submitted reviewers, without duplicates, for assignment display.
    public var assignedReviewers: [String] {
        reviewRequests + (reviewers ?? []).filter { reviewer in
            !reviewRequests.contains { $0.caseInsensitiveCompare(reviewer) == .orderedSame }
        }
    }
    /// Size of the PR's diff against its base, as gh reports it. Optional so a frame
    /// from a client that predates these fields still decodes (the `trackPr` path
    /// carries a whole `PullRequest` over the wire). Read `diffCounts`.
    public var additions: Int?
    public var deletions: Int?
    public var changedFiles: Int?

    /// The PR's diff size for the shared files/+/− badge, or nil when gh never
    /// reported it (an older client's frame, or a PR GitHub hasn't sized yet).
    public var diffCounts: DiffCounts? {
        guard additions != nil || deletions != nil || changedFiles != nil else { return nil }
        let counts = DiffCounts(files: changedFiles ?? 0, additions: additions ?? 0,
                                deletions: deletions ?? 0)
        return counts.isEmpty ? nil : counts
    }

    /// The typed review verdict, or nil when absent/unrecognised.
    public var reviewDecisionKind: PrReviewDecision? {
        PrReviewDecision(rawValue: (reviewDecision ?? "").uppercased())
    }

    public init(number: Int, title: String, url: String, branch: String,
                draft: Bool, checks: PrChecks, author: String, assignees: [String] = [],
                checkCount: Int = 0, passedCount: Int = 0, unresolvedComments: Int = 0,
                createdAt: String? = nil, updatedAt: String? = nil, reviewDecision: String? = nil,
                reviewRequests: [String] = [], reviewers: [String] = [], additions: Int? = nil,
                deletions: Int? = nil, changedFiles: Int? = nil,
                baseBranch: String? = nil, isCrossRepository: Bool? = nil,
                stack: PrStackMetadata? = nil, stackKnown: Bool? = nil) {
        self.number = number; self.title = title; self.url = url; self.branch = branch
        self.baseBranch = baseBranch; self.isCrossRepository = isCrossRepository
        self.stack = stack; self.stackKnown = stackKnown
        self.draft = draft; self.checks = checks; self.author = author; self.assignees = assignees
        self.checkCount = checkCount; self.passedCount = passedCount
        self.unresolvedComments = unresolvedComments
        self.createdAt = createdAt; self.updatedAt = updatedAt; self.reviewDecision = reviewDecision
        self.reviewRequests = reviewRequests; self.reviewers = reviewers
        self.additions = additions; self.deletions = deletions
        self.changedFiles = changedFiles
    }
}

public struct PrListResult: Codable, Sendable, Equatable {
    public var available: Bool
    public var prs: [PullRequest]
    public var viewer: String?
    public var error: String?

    public init(available: Bool, prs: [PullRequest], viewer: String? = nil, error: String? = nil) {
        self.available = available; self.prs = prs; self.viewer = viewer; self.error = error
    }
}

// ── Git actions (commit / push / PR) ─────────────────────────────────────────

public struct GitState: Codable, Sendable, Equatable {
    public var git: Bool
    public var branch: String?
    public var detached: Bool
    public var upstream: String?
    public var ahead: Int
    public var behind: Int
    public var dirty: Bool
    public var remote: Bool
    /// The repo's default branch (`main`), absent from older daemons or when git was
    /// never told one. Lets a caller tell a checkout on the default branch from one off it.
    public var defaultBranch: String?

    public init(git: Bool, branch: String?, detached: Bool, upstream: String?,
                ahead: Int, behind: Int, dirty: Bool, remote: Bool, defaultBranch: String? = nil) {
        self.git = git; self.branch = branch; self.detached = detached; self.upstream = upstream
        self.ahead = ahead; self.behind = behind; self.dirty = dirty; self.remote = remote
        self.defaultBranch = defaultBranch
    }
}

public extension GitState {
    /// What a caller draws when a core could not answer: not a repo, so no branch,
    /// nothing dirty, nothing to push. The same shape a genuinely non-git cwd gets, so
    /// the panel has one empty state and not two.
    static var unknown: GitState {
        GitState(git: false, branch: nil, detached: false, upstream: nil,
                 ahead: 0, behind: 0, dirty: false, remote: false)
    }
}

public struct CommitResult: Codable, Sendable, Equatable {
    public var sha: String
    public var subject: String
    public init(sha: String, subject: String) { self.sha = sha; self.subject = subject }
}

public struct PushResult: Codable, Sendable, Equatable {
    public var branch: String
    public var output: String
    public init(branch: String, output: String) { self.branch = branch; self.output = output }
}

/// A branch diffed against a base ref: the ref actually used (e.g. `origin/main`)
/// plus the diff against the merge-base, so the panel can label what it is
/// comparing against.
public struct BaseDiffResult: Codable, Sendable, Equatable {
    /// The base ref the diff was computed against (empty when not a git repo).
    public var base: String
    public var result: DiffResult
    public init(base: String, result: DiffResult) {
        self.base = base; self.result = result
    }
}

/// One commit in the ChangesPanel's commit picker (juancode-5u2), newest first.
public struct RecentCommit: Codable, Sendable, Equatable, Identifiable {
    public var id: String { sha }
    public var sha: String         // full %H
    public var shortSha: String    // %h
    public var subject: String     // %s
    public var relativeAge: String // %cr, e.g. "3 hours ago"
    /// Whether the commit is in `<base>..HEAD`, i.e. not on the base branch yet.
    public var aheadOfBase: Bool

    public init(sha: String, shortSha: String, subject: String, relativeAge: String,
                aheadOfBase: Bool) {
        self.sha = sha; self.shortSha = shortSha; self.subject = subject
        self.relativeAge = relativeAge; self.aheadOfBase = aheadOfBase
    }
}

/// The outcome of a discard: the worktree-relative path acted on — never the one the
/// caller asked for, always the one the core validated — and whether it ran.
public struct RevertResult: Codable, Sendable, Equatable {
    public var path: String
    public var reverted: Bool
    public init(path: String, reverted: Bool) { self.path = path; self.reverted = reverted }
}

public struct CommitMessageResult: Codable, Sendable, Equatable {
    public var message: String
    public init(message: String) { self.message = message }
}

public struct PrCreateResult: Codable, Sendable, Equatable {
    public var url: String
    public var created: Bool
    public init(url: String, created: Bool) { self.url = url; self.created = created }
}

// ── Full-text search ─────────────────────────────────────────────────────────

/// A session matched by full-text search, plus a highlighted scrollback snippet.
/// Encodes as `SessionMeta` fields + a `snippet` (matching the TS `SearchHit`).
public struct SearchHit: Codable, Sendable, Equatable {
    public var meta: SessionMeta
    public var snippet: String

    public init(meta: SessionMeta, snippet: String) {
        self.meta = meta; self.snippet = snippet
    }

    // Flatten SessionMeta into the same object as `snippet`, matching
    // `interface SearchHit extends SessionMeta { snippet }`.
    public init(from decoder: Decoder) throws {
        meta = try SessionMeta(from: decoder)
        snippet = try decoder.container(keyedBy: SnippetKey.self).decode(String.self, forKey: .snippet)
    }

    public func encode(to encoder: Encoder) throws {
        try meta.encode(to: encoder)
        var c = encoder.container(keyedBy: SnippetKey.self)
        try c.encode(snippet, forKey: .snippet)
    }

    private enum SnippetKey: String, CodingKey { case snippet }
}
