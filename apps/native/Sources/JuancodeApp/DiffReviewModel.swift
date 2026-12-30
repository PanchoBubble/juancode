import Foundation
import Observation
import AppKit
import JuancodeCore
import JuancodeClient
import JuancodeDesktop

/// State behind the full-width diff-review panel (juancode-a5j), per session: which
/// base it diffs against, the diff it last loaded, the comments staged on it, and the
/// last thing it has to tell the user. Comments live here rather than in the panel's
/// view state so they survive the panel closing, a session switch, and every refresh.
///
/// Separate from the `DiffComment` basket on purpose: these carry the
/// plugin's labels and excerpt (`ReviewComment`) and are sent with its `formatReview`,
/// straight into the prompt, not through the message queue.
@MainActor
@Observable
final class DiffReviewModel {
    struct Snapshot: Equatable {
        var base: ReviewBase
        /// What the review message calls this diff: "working tree vs HEAD", …
        var label: String
        var files: [DiffFile]
        /// False when the session's cwd is not in a git repo.
        var git: Bool
    }

    struct Notice: Equatable {
        var text: String
        var isError: Bool
    }

    /// A pull request under review instead of a session: its diff is the PR's net
    /// diff against the branch it merges into (`gh pr diff`), and the review goes to
    /// the agent session tracking it.
    struct PrTarget: Equatable {
        var cwd: String
        var pr: PullRequest
        var intent: PrReviewIntent?
    }

    private(set) var prCommits: [String: [PrCommit]] = [:]
    private(set) var prCommitErrors: [String: String] = [:]
    private(set) var prCommitsLoading: Set<String> = []

    func loadPrCommits(_ id: String, reads: GitHubReads?) {
        guard let target = prTarget(id), !prCommitsLoading.contains(id) else { return }
        guard let reads else {
            prCommitErrors[id] = "This core cannot read PR commits."
            return
        }
        prCommitsLoading.insert(id)
        Task {
            defer { prCommitsLoading.remove(id) }
            do {
                prCommits[id] = try await reads.prCommits(url: target.pr.url)
                prCommitErrors[id] = nil
            } catch {
                prCommitErrors[id] = (error as? GitHubError)?.message ?? error.localizedDescription
            }
        }
    }

    /// Agent-requested reviews by review id. One restored from a draft has no files until
    /// it is fetched again.
    fileprivate(set) var artifacts: [String: ArtifactReview] = [:]
    private(set) var snapshots: [String: Snapshot] = [:]
    private(set) var errors: [String: String] = [:]
    private(set) var loading: Set<String> = []
    private(set) var sending: Set<String> = []
    private(set) var comments: [String: [ReviewComment]] = [:] {
        didSet { persistDrafts() }
    }
    var notices: [String: Notice] = [:]
    private var bases: [String: ReviewBase] = [:] { didSet { persistDrafts() } }
    private var prTargets: [String: PrTarget] = [:] { didSet { persistDrafts() } }
    /// Explicit recipients are per PR and survive closing the panel with its notes.
    private(set) var agentSessionIds: [String: String] = [:] { didSet { persistDrafts() } }
    private let draftStore: ReviewDraftStore
    private var canPersistDrafts = true
    private(set) var persistenceError: String?

    init(draftStore: ReviewDraftStore = ReviewDraftStore()) {
        self.draftStore = draftStore
        do {
            let saved = try draftStore.load()
            comments = saved.mapValues(\.comments)
            bases = saved.mapValues(\.base)
            agentSessionIds = saved.compactMapValues(\.agentSessionId)
            artifacts = saved.compactMapValues(\.artifact)
            prTargets = saved.compactMapValues { draft in
                guard let cwd = draft.cwd, let pr = draft.pr else { return nil }
                return PrTarget(cwd: cwd, pr: pr, intent: draft.intent)
            }
        } catch {
            canPersistDrafts = false // Preserve unreadable saved work for recovery.
            persistenceError = "Saved reviews could not be loaded: \(error.localizedDescription)"
        }
    }

    var wipIds: [String] { comments.keys.filter { !comments($0).isEmpty }.sorted() }

    private func persistDrafts() {
        guard canPersistDrafts else { return }
        let saved = Dictionary(uniqueKeysWithValues: wipIds.map { id in
            var artifact = artifacts[id]
            artifact?.files = []
            return (id, SavedReviewDraft(comments: comments(id), base: base(id),
                                         cwd: prTargets[id]?.cwd, pr: prTargets[id]?.pr,
                                         agentSessionId: agentSessionIds[id], intent: prTargets[id]?.intent,
                                         artifact: artifact))
        })
        do {
            try draftStore.save(saved)
            persistenceError = nil
        } catch {
            persistenceError = "Review notes could not be saved: \(error.localizedDescription)"
        }
    }
    @ObservationIgnored fileprivate var watchTokens: [String: WorktreeWatchToken] = [:]
    /// Review ids the Worktree viewer is showing: their diff follows edits even while
    /// the full-width review is closed.
    @ObservationIgnored fileprivate var liveInViewer: [String: Int] = [:]
    @ObservationIgnored fileprivate var inFlight: Set<String> = []
    /// A reload asked for while one was in flight, run when it lands.
    @ObservationIgnored fileprivate var reloadQueued: Set<String> = []

    fileprivate func setArtifact(_ artifact: ArtifactReview) {
        artifacts[artifact.targetId] = artifact
        store(.init(base: .head, label: artifact.label, files: artifact.files, git: true),
              error: nil, for: artifact.targetId)
    }

    func base(_ id: String) -> ReviewBase { bases[id] ?? .head }
    func snapshot(_ id: String) -> Snapshot? { snapshots[id] }
    func comments(_ id: String) -> [ReviewComment] { comments[id] ?? [] }
    func prTarget(_ id: String) -> PrTarget? { prTargets[id] }

    func chooseAgent(_ sessionId: String?, for id: String) {
        agentSessionIds[id] = sessionId
        notices[id] = nil
    }

    /// The review id a PR's comments and diff live under — distinct from every
    /// session id, and from the GitHub view's own basket key for the PR.
    static func prReviewId(cwd: String, number: Int) -> String {
        "pr:" + TrackedPr.key(cwd: cwd, number: number)
    }

    func add(_ comment: ReviewComment, to id: String) {
        comments[id, default: []].append(comment)
    }

    func edit(_ commentId: String, text: String, in id: String, explicitlySubmitted: Bool = false) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            // Only an explicit submission may delete saved work; autosave preserves it.
            if explicitlySubmitted { delete(commentId, in: id) }
            return
        }
        guard let i = comments[id]?.firstIndex(where: { $0.id == commentId }) else { return }
        comments[id]?[i].text = text
    }

    /// Move a staged comment between the agent and GitHub.
    func setForGitHub(_ on: Bool, _ commentId: String, in id: String) {
        guard let i = comments[id]?.firstIndex(where: { $0.id == commentId }) else { return }
        comments[id]?[i].forGitHub = on ? true : nil
    }

    func delete(_ commentId: String, in id: String) {
        comments[id]?.removeAll { $0.id == commentId }
    }

    func say(_ text: String, isError: Bool = false, in id: String) {
        notices[id] = Notice(text: text, isError: isError)
    }

    fileprivate func setPrTarget(_ target: PrTarget, for id: String) { prTargets[id] = target }
    fileprivate func setBase(_ base: ReviewBase, for id: String) { bases[id] = base }
    fileprivate func setLoading(_ on: Bool, _ id: String) {
        if on { loading.insert(id) } else { loading.remove(id) }
    }
    fileprivate func setSending(_ on: Bool, _ id: String) {
        if on { sending.insert(id) } else { sending.remove(id) }
    }
    fileprivate func store(_ snapshot: Snapshot?, error: String?, for id: String) {
        if let snapshot { snapshots[id] = snapshot }
        errors[id] = error
    }
    fileprivate func clearSnapshot(_ id: String) { snapshots[id] = nil }
    fileprivate func removeSent(_ ids: Set<String>, from id: String) {
        comments[id]?.removeAll { ids.contains($0.id) }
    }
}

extension AppModel {

    // MARK: - Open / close

    /// Open the review over `sessionId`, else the session the window shows, loading its diff and
    /// following edits to it while open.
    func openDiffReview(_ sessionId: String? = nil) {
        beginNavigationChange()
        defer { endNavigationChange() }
        guard let id = sessionId ?? currentSessionId else { return }
        // The review sits over Agents at work, on the session asked for.
        if !showingAgentMap { openOnAgentMap(id) }
        diffReviewPrId = nil
        diffReviewOverGitHub = false
        diffReviewSessionId = id
        showingDiffReview = true
        loadDiffReview(id)
        diffReviewFocusToken &+= 1
    }

    /// Open the review over a pull request: the PR's diff against its base branch,
    /// with the same keys and comments as a session's, sent to the agent tracking it.
    func openPrDiffReview(_ pr: PullRequest, cwd: String, intent: PrReviewIntent? = nil) {
        beginNavigationChange()
        defer { endNavigationChange() }
        let id = DiffReviewModel.prReviewId(cwd: cwd, number: pr.number)
        diffReview.setPrTarget(.init(cwd: cwd, pr: pr,
                                     intent: intent ?? diffReview.prTarget(id)?.intent), for: id)
        diffReviewPrId = id
        diffReviewSessionId = nil
        if !showingDiffReview { diffReviewOverGitHub = showingGitHub }
        showingDiffReview = true
        loadDiffReview(id)
        diffReviewFocusToken &+= 1
    }

    /// Close the review and hand the keyboard back to the session's terminal — or,
    /// for a PR review, back to the GitHub view it was opened from. Staged comments
    /// stay for next time.
    func closeDiffReview() {
        beginNavigationChange()
        defer { endNavigationChange() }
        guard showingDiffReview else { return }
        showingDiffReview = false
        for id in Array(diffReview.watchTokens.keys) where diffReview.liveInViewer[id] == nil {
            stopWatchingDiffReview(id)
        }
        // Closing uncovers the map (it was never unmounted). A session's review hands the
        // keyboard back to that terminal; the map takes it after a PR's.
        if diffReviewOverGitHub { showingGitHub = true }
        else if diffReviewSessionId != nil { focusTerminal() }
    }

    /// ⌘⇧D: over a PR's detail in the GitHub view it reviews that PR, anywhere else
    /// the session the window shows.
    func toggleDiffReview() {
        if showingDiffReview {
            closeDiffReview()
        } else if showingGitHub, let (cwd, pr) = selectedGitHubPr {
            openPrDiffReview(pr, cwd: cwd)
        } else {
            openDiffReview()
        }
    }

    /// The tracked PR at `url`, whichever checkout tracks it.
    func trackedPr(url: String) -> TrackedPr? {
        tracked.values.first { $0.url.caseInsensitiveCompare(url) == .orderedSame }
    }

    /// The review the panel shows: the open PR's, else the session's.
    var diffReviewTargetId: String? { diffReviewPrId ?? diffReviewSessionId }

    var diffReviewAgentSessions: [SessionMeta] {
        sessions.filter { $0.kind == .agent && !$0.archived && !isExternal($0.id) }
    }

    func reopenDiffReview(_ id: String) {
        if diffReview.artifacts[id] != nil {
            showArtifactReview(id)
        } else if let target = diffReview.prTarget(id) {
            openPrDiffReview(target.pr, cwd: target.cwd, intent: target.intent)
        } else if sessions.contains(where: { $0.id == id }) {
            openOnAgentMap(id)
            openDiffReview(id)
        } else {
            errorMessage = "This review's session is no longer available. Its notes are still saved."
        }
    }

    private func prReviewIntent(_ target: DiffReviewModel.PrTarget) -> PrReviewIntent {
        if let intent = target.intent { return intent }
        if PrAddress.isRemote(cwd: target.cwd) { return .review }
        return .resolve(author: target.pr.author,
                        viewer: prsByCwd[target.cwd]?.viewer ?? viewerPrs.viewer)
    }

    func prReviewDelivery(_ id: String) -> PrReviewDelivery {
        guard let target = diffReview.prTarget(id) else { return .chooseSession }
        // Keep an invalid explicit choice visible rather than silently rerouting its notes.
        let tracked = PrAddress.isRemote(cwd: target.cwd)
            ? trackedPr(url: target.pr.url)
            : trackedPr(cwd: target.cwd, number: target.pr.number)
        return .resolve(chosenSessionId: diffReview.agentSessionIds[id],
                        trackedSessionId: tracked?.sessionId, intent: prReviewIntent(target))
    }

    // MARK: - Loading

    /// Load (or reload) a session's review diff against `base` (default: its current
    /// one). A base change drops the old snapshot so the panel never shows one base's
    /// files under another's label; a plain reload keeps it on screen meanwhile.
    func loadDiffReview(_ id: String, base: ReviewBase? = nil) {
        let review = diffReview
        if let artifact = review.artifacts[id] {
            // A snapshot never changes, so one load is enough.
            if review.snapshot(id) == nil { loadArtifactReview(artifact.id) }
            return
        }
        if let base, base != review.base(id) {
            review.setBase(base, for: id)
            review.clearSnapshot(id)
        }
        if review.inFlight.contains(id) {
            review.reloadQueued.insert(id)
            return
        }
        if let reason = core.unavailableReason(.changes) {
            review.store(nil, error: reason, for: id)
            return
        }
        let wanted = review.base(id)
        review.inFlight.insert(id)
        review.setLoading(true, id)
        if let target = review.prTarget(id) {
            review.loadPrCommits(id, reads: core.github)
            // The PR's inline threads, drawn under their lines, are the GitHub view's
            // conversation — the same cache, refreshed with the diff.
            github.loadDetail(cwd: target.cwd, pr: target.pr)
            Task {
                var snapshot: DiffReviewModel.Snapshot?
                var failure: String?
                if let reads = core.github {
                    do {
                        let d = try await reads.prDiff(cwd: target.cwd, number: target.pr.number)
                        snapshot = .init(base: wanted, label: "PR #\(target.pr.number) vs its base branch",
                                         files: d.files, git: d.git)
                    } catch let e as GitHubError {
                        failure = e.message
                    } catch {
                        failure = error.localizedDescription
                    }
                } else {
                    failure = core.unavailableReason(.github) ?? "This core cannot read a PR's diff."
                }
                review.inFlight.remove(id)
                review.setLoading(false, id)
                review.store(snapshot, error: failure, for: id)
                if review.reloadQueued.remove(id) != nil { loadDiffReview(id) }
            }
            return
        }
        Task {
            await resolveAgentWorktree(id)
            var snapshot: DiffReviewModel.Snapshot?
            var failure: String?
            if let cwd = gitCwd(of: id) {
                do {
                    snapshot = try await fetchReviewDiff(cwd: cwd, base: wanted)
                } catch {
                    failure = reviewLoadError(error, base: wanted)
                }
                startWatchingDiffReview(id, cwd: cwd)
            } else {
                failure = "This session has no working directory to diff."
            }
            review.inFlight.remove(id)
            review.setLoading(false, id)
            // The base moved while this was in flight: its answer is for the old one.
            if review.base(id) == wanted { review.store(snapshot, error: failure, for: id) }
            if review.reloadQueued.remove(id) != nil { loadDiffReview(id) }
        }
    }

    private func fetchReviewDiff(cwd: String, base: ReviewBase) async throws -> DiffReviewModel.Snapshot {
        switch base {
        case .head:
            let d = try await core.diff(cwd: cwd)
            return .init(base: base, label: base.label(), files: d.files, git: d.git)
        case .staged:
            let d = try await core.stagedDiff(cwd: cwd)
            return .init(base: base, label: base.label(), files: d.files, git: d.git)
        case .main:
            do {
                let d = try await core.baseDiff(cwd: cwd, base: nil)
                return .init(base: base, label: base.label(ref: d.base), files: d.result.files,
                             git: d.result.git)
            } catch let error where error.localizedDescription.contains("No base branch") {
                // No main branch to find: the working tree vs HEAD, labelled as such —
                // what the plugin does.
                let d = try await core.diff(cwd: cwd)
                return .init(base: base, label: base.label(ref: nil), files: d.files, git: d.git)
            }
        }
    }

    private func reviewLoadError(_ error: Error, base: ReviewBase) -> String {
        let text = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        if base == .staged, text.contains("404") {
            return "This juancoded predates staged diffs — `pnpm daemon:upgrade` restarts it on the current build."
        }
        return text
    }

    // MARK: - Live refresh

    /// Re-diff when the session's tree changes, while the panel is open. Shares the
    /// app's FSEvents streams (one per tree).
    private func startWatchingDiffReview(_ id: String, cwd: String) {
        guard isDiffReviewLive(id), diffReview.watchTokens[id] == nil else { return }
        let token = worktreeWatchers.watch(path: cwd) { [weak self] in
            Task { @MainActor in
                guard let self, self.isDiffReviewLive(id) else { return }
                self.loadDiffReview(id)
            }
        }
        if let token { diffReview.watchTokens[id] = token }
    }

    private func isDiffReviewLive(_ id: String) -> Bool {
        showingDiffReview || diffReview.liveInViewer[id] != nil
    }

    /// The Worktree viewer is showing session `id`'s review diff: load it on `base`
    /// and keep it following edits until `endWorktreeLiveReview`. Counted, so two
    /// viewers on one session (rail and expand) do not stop each other's watch.
    func beginWorktreeLiveReview(_ id: String, base: ReviewBase) {
        diffReview.liveInViewer[id, default: 0] += 1
        loadDiffReview(id, base: base)
    }

    func endWorktreeLiveReview(_ id: String) {
        guard let n = diffReview.liveInViewer[id] else { return }
        if n > 1 { diffReview.liveInViewer[id] = n - 1; return }
        diffReview.liveInViewer[id] = nil
        if !showingDiffReview { stopWatchingDiffReview(id) }
    }

    private func stopWatchingDiffReview(_ id: String) {
        diffReview.watchTokens.removeValue(forKey: id)?.cancel()
    }

    // MARK: - Sending

    /// Send every staged comment as one review message into the session's prompt —
    /// a bracketed paste and a separate Enter, so the multi-line message lands whole
    /// before it submits. The comments are cleared only once the paste is delivered;
    /// a refusal keeps them and says why.
    /// `onlyGitHub`: nil sends everything; true only the GitHub comments, false only
    /// the agent's (the review drawer's Submit chevron).
    /// Who an Ask goes to: a session review's own session, or the PR review's chosen
    /// or tracking agent. Nil means the reviewer must choose one; an Ask never starts a
    /// session.
    func diffReviewAskRecipient(_ id: String) -> SessionMeta? {
        var to = diffReview.artifacts[id]?.sessionId ?? id
        if diffReview.prTarget(id) != nil {
            guard case .session(let s) = prReviewDelivery(id) else { return nil }
            to = s
        }
        return diffReviewAgentSessions.first { $0.id == to }
    }

    /// Ask one question about selected lines (juancode-y9po.3): only this text is
    /// queued on the recipient; staged notes stay staged and nothing goes to GitHub.
    /// Returns the recipient once the core confirmed the write, nil on failure.
    func askDiffReviewAgent(_ id: String, comment: ReviewComment, hunk: String?) async -> SessionMeta? {
        let review = diffReview
        guard let to = diffReviewAskRecipient(id) else {
            review.say("Choose an agent session to ask. Your question is kept.", isError: true, in: id)
            return nil
        }
        var revision = review.snapshot(id)?.label ?? review.base(id).label()
        if let pr = review.prTarget(id)?.pr { revision = "PR #\(pr.number) \(pr.url), \(revision)" }
        let text = formatReviewQuestion(comment, hunk: hunk, revision: revision)
        guard await queuePrompt(sessionId: to.id, text: text) else {
            review.say("Question not sent to \(to.title). It is kept in the editor.", isError: true, in: id)
            return nil
        }
        return to
    }

    func sendDiffReview(_ id: String, onlyGitHub: Bool? = nil) {
        let review = diffReview
        let staged = review.comments(id).filter { c in onlyGitHub.map { c.isForGitHub == $0 } ?? true }
        guard !staged.isEmpty else {
            review.say("No comments yet: gcc on a line, V then gc, or C for a general one", isError: true, in: id)
            return
        }
        guard !review.sending.contains(id) else { return }
        if let artifact = review.artifacts[id] {
            sendArtifactReview(artifact, staged: staged)
            return
        }
        if let target = review.prTarget(id) {
            sendPrDiffReview(id, target: target, staged: staged)
            return
        }
        guard let session = liveSession(id), session.isRunning else {
            review.say("Session isn't running — start it to send the review. Your comments are kept.",
                       isError: true, in: id)
            return
        }
        let label = review.snapshot(id)?.label ?? review.base(id).label()
        let text = formatReview(staged, baseLabel: label)
        let sent = Set(staged.map(\.id))
        review.setSending(true, id)
        review.say("Sending \(staged.count) comment\(staged.count == 1 ? "" : "s")…", in: id)
        session.submit(text) { outcome in
            Task { @MainActor in
                review.setSending(false, id)
                switch outcome {
                case .delivered:
                    // By id: a comment staged while the paste was in flight was not in it.
                    review.removeSent(sent, from: id)
                    review.say("Sent \(sent.count) comment\(sent.count == 1 ? "" : "s") to the session", in: id)
                    // Hand the window back to the agent so its answer is in view. Only
                    // if the review still shows this session: a switch meanwhile wins.
                    if self.diffReviewTargetId == id { self.closeDiffReview() }
                case .rejected(let reason), .aborted(let reason):
                    review.say("Review not sent: \(reason). Your comments are kept.", isError: true, in: id)
                }
            }
        }
    }

    /// A PR review goes to the chosen agent, an author's existing tracker, or a
    /// fresh session. Sending comments does not start tracking. Comments are cleared
    /// only once delivery is confirmed.
    ///
    /// Comments staged with `r` go to GitHub instead, first, as one COMMENT review; the
    /// rest then go to the agent. A GitHub failure stops there with everything kept.
    private func sendPrDiffReview(_ id: String, target: DiffReviewModel.PrTarget,
                                  staged: [ReviewComment]) {
        let review = diffReview
        let pr = target.pr
        let toGitHub = staged.filter(\.isForGitHub)
        let toAgent = staged.filter { !$0.isForGitHub }
        review.setSending(true, id)
        Task {
            if !toGitHub.isEmpty {
                let n = toGitHub.count
                review.say("Posting \(n) review comment\(n == 1 ? "" : "s") on GitHub…", in: id)
                guard let reads = core.github else {
                    review.setSending(false, id)
                    review.say(core.unavailableReason(.github) ?? "This core cannot write to GitHub.",
                               isError: true, in: id)
                    return
                }
                do {
                    try await reads.submitReview(cwd: target.cwd, number: pr.number,
                                                 comments: toGitHub.compactMap(githubReviewComment))
                } catch {
                    review.setSending(false, id)
                    let text = (error as? GitHubError)?.message ?? error.localizedDescription
                    review.say("GitHub review not posted: \(text). Your comments are kept.",
                               isError: true, in: id)
                    return
                }
                review.removeSent(Set(toGitHub.map(\.id)), from: id)
                // They come back as threads under their lines.
                github.loadDetail(cwd: target.cwd, pr: pr)
                review.say("Posted \(n) review comment\(n == 1 ? "" : "s") on GitHub", in: id)
            }
            guard !toAgent.isEmpty else {
                review.setSending(false, id)
                return
            }
            await queueAgentReview(id, target: target, staged: toAgent)
        }
    }

    private func queueAgentReview(_ id: String, target: DiffReviewModel.PrTarget,
                                  staged: [ReviewComment]) async {
        let review = diffReview
        let pr = target.pr
        let label = review.snapshot(id)?.label ?? "PR #\(pr.number)"
        let prompt = diffReviewPrompt(number: pr.number, url: pr.url,
                                      feedback: formatReview(staged, baseLabel: label),
                                      intent: prReviewIntent(target))
        let sent = Set(staged.map(\.id))
        let delivery = prReviewDelivery(id)
        if delivery == .chooseSession {
            await startAgentReview(id, target: target, sent: sent, prompt: prompt)
            return
        }
        review.say("Queueing \(sent.count) comment\(sent.count == 1 ? "" : "s")…", in: id)
        let ok: Bool
        switch delivery {
        case .session(let sessionId):
            guard diffReviewAgentSessions.contains(where: { $0.id == sessionId }) else {
                review.setSending(false, id)
                review.say("The PR's tracking session is unavailable. Your comments are kept.",
                           isError: true, in: id)
                return
            }
            ok = await queuePrompt(sessionId: sessionId, text: prompt)
        case .chooseSession:
            return
        }
        review.setSending(false, id)
        guard ok else {
            review.say("Review not sent for PR #\(pr.number). Your comments are kept.",
                       isError: true, in: id)
            return
        }
        review.removeSent(sent, from: id)
        review.say("Queued \(sent.count) comment\(sent.count == 1 ? "" : "s") on the agent session",
                   in: id)
        if diffReviewPrId == id { closeDiffReview() }
    }

    /// No agent was chosen and no session tracks the PR: the review goes to a NEW
    /// session started in the PR's checkout, with the review as its opening prompt.
    /// It is not tracked (sending comments never starts tracking). A PR opened from a
    /// URL starts in a fresh worktree of a known checkout of its repo, else in the home
    /// folder (the prompt carries the PR URL, so `gh` still reaches it).
    private func startAgentReview(_ id: String, target: DiffReviewModel.PrTarget,
                                  sent: Set<String>, prompt: String) async {
        let review = diffReview
        var cwd = target.cwd
        var isolate = false
        if let address = PrAddress(cwd: target.cwd) {
            if let checkout = await localCheckout(of: address) {
                cwd = checkout
                isolate = true
            } else {
                cwd = NSHomeDirectory()
            }
        }
        review.say("Starting a new session for \(sent.count) comment\(sent.count == 1 ? "" : "s")…", in: id)
        let session = await create(provider: .claude, cwd: cwd, skipPermissions: true,
                                   isolateWorktree: isolate, initialInput: prompt)
        review.setSending(false, id)
        guard let session else {
            // `create` already put the reason in `errorMessage`.
            review.say("Review not sent for PR #\(target.pr.number): the session did not start. Your comments are kept.",
                       isError: true, in: id)
            return
        }
        review.removeSent(sent, from: id)
        review.say("Sent \(sent.count) comment\(sent.count == 1 ? "" : "s") to a new session", in: id)
        if diffReviewPrId == id {
            closeDiffReview()
            revealSession(session.id)
        }
    }

    /// A project checkout this app knows whose `origin` is `address`'s repo.
    private func localCheckout(of address: PrAddress) async -> String? {
        var seen = Set<String>()
        let projects = sessions.map { projectCwd(for: $0.cwd) }.filter { seen.insert($0).inserted }
        return await Task.detached(priority: .userInitiated) {
            projects.first { dir in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                process.arguments = ["-C", dir, "remote", "get-url", "origin"]
                let out = Pipe()
                process.standardOutput = out
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return false }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return process.terminationStatus == 0
                    && address.isRepo(remote: String(decoding: data, as: UTF8.self))
            }
        }.value
    }
}

// MARK: - Agent-requested reviews (juancode-geyo)

extension AppModel {
    /// An agent asked for this review: fetch its snapshot and bring it up. False when the
    /// owner cannot see it.
    func openArtifactReview(_ id: String) async -> Bool {
        do {
            let artifact = try await artifactRequest(id)
            // The app can outlive its last window.
            guard let window = hostWindow else { return false }
            diffReview.setArtifact(artifact)
            showArtifactReview(artifact.targetId)
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return true
        } catch {
            errorMessage = "The review could not be opened: \(error.localizedDescription)"
            return false
        }
    }

    private func showArtifactReview(_ targetId: String) {
        beginNavigationChange()
        defer { endNavigationChange() }
        diffReviewPrId = targetId
        diffReviewSessionId = nil
        if !showingDiffReview { diffReviewOverGitHub = showingGitHub }
        showingDiffReview = true
        loadDiffReview(targetId)
        diffReviewFocusToken &+= 1
    }

    private func loadArtifactReview(_ id: String) {
        let review = diffReview
        let targetId = ArtifactReview.targetPrefix + id
        review.setLoading(true, targetId)
        Task {
            do {
                review.setArtifact(try await artifactRequest(id))
            } catch {
                review.store(nil, error: error.localizedDescription, for: targetId)
            }
            review.setLoading(false, targetId)
        }
    }

    /// Read a saved review, or submit `feedback` on it.
    private func artifactRequest(_ id: String, feedback: String? = nil) async throws -> ArtifactReview {
        guard let base = core.httpBaseURL,
              let url = URL(string: "\(base)/api/reviews/\(id)\(feedback == nil ? "" : "/submit")") else {
            throw URLError(.unsupportedURL)
        }
        var request = URLRequest(url: url)
        if let feedback {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["text": feedback])
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "ArtifactReview", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: String(decoding: data, as: UTF8.self)])
        }
        return try JSONDecoder().decode(ArtifactReview.self, from: data)
    }

    /// The daemon records the feedback and queues it on the asking session, which gets it
    /// between turns, or when it is reopened if it has stopped.
    private func sendArtifactReview(_ artifact: ArtifactReview, staged: [ReviewComment]) {
        let review = diffReview
        let id = artifact.targetId
        review.setSending(true, id)
        review.say("Sending \(staged.count) comment\(staged.count == 1 ? "" : "s")…", in: id)
        Task {
            do {
                _ = try await artifactRequest(artifact.id,
                                              feedback: formatReview(staged, baseLabel: artifact.label))
                // Only what was sent: a comment edited meanwhile stays staged.
                review.removeSent(Set(review.comments(id).filter(staged.contains).map(\.id)), from: id)
                if isLive(artifact.sessionId) {
                    review.say("Feedback queued on the session that asked", in: id)
                    if diffReviewTargetId == id { closeDiffReview() }
                } else {
                    review.say("The session that asked has stopped. Your feedback is saved and goes in when it is reopened.", in: id)
                }
            } catch {
                review.say("Feedback not sent: \(error.localizedDescription). Your comments are kept.",
                           isError: true, in: id)
            }
            review.setSending(false, id)
        }
    }
}
