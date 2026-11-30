import SwiftUI
import AppKit
import JuancodeCore
import JuancodeClient
import JuancodeDesktop

/// The full-width diff-review panel (juancode-a5j): the session's diff with a file
/// tree beside it, comments on single lines or ranges, and every comment sent as one
/// review message into the session the window shows. A native port of the
/// `diff-review` Claude Code plugin, whose side pane Claude Code caps at ~61 columns;
/// here it takes the whole detail area.
///
/// The keyboard is vim's, with Space as leader — j/k with counts, gg/G, ⌃D/⌃U, ]c/[c
/// hunks, gt/gT files, V visual, gcc / gc to comment, ]d/[d comments, Enter edits,
/// dd/x deletes, ␣w sends, ␣n toggles the tree, ⌃H/⌃L move between tree and diff.
/// Telescope-style finders open over the diff: ⌃P / ␣ff fuzzy-find a changed file,
/// ␣fg / ␣/ grep every changed line of the review; / ? n N search the open file.
/// Keys arrive through `ReviewKeyCatcher`, an AppKit first responder, so ⌃-keys and
/// counts reach the panel intact and none of them leak into the pty underneath.
///
/// The pure half — rows, anchoring, the message, the key parser — is
/// `JuancodeCore/LineReview.swift`; loading and sending are `DiffReviewModel.swift`.
struct DiffReviewPanel: View {
    @Environment(AppModel.self) private var model
    let sessionId: String

    private enum Focus { case diff, tree }
    private let prCommitsPath = "\u{0}pr-commits"

    /// A cursor stop in the diff: a row (code line, hunk header or note) or a comment
    /// — plus the open comment editor, which is in the list (not drawn beside it) so
    /// the lazy stack sees it come and go.
    private enum Item: Hashable {
        case row(Int)
        case comment(String)
        case draft
        /// A PR's GitHub review thread (by node id), read-only bar reply and resolve.
        case thread(String)
    }

    /// A reply being written to a GitHub thread.
    private struct ThreadReply: Equatable {
        var threadId: String
        var serial: Int
        var text = ""
    }

    /// A PR conversation comment, or (as `generalDraft`) a general comment for the
    /// agent, new or replacing staged comment `editId`.
    private struct GlobalCommentDraft: Equatable {
        var serial: Int
        var text = ""
        var editId: String?
    }

    /// A comment being written: over rows `from...to`, or replacing comment `editId`.
    private struct Draft: Equatable {
        /// Distinct per opened editor, so the editor knows to take the keyboard again.
        var serial: Int
        var from: Int
        var to: Int
        var editId: String?
        var text: String
        /// Opened with `r`: saved as a GitHub review comment, not one for the agent.
        var toGitHub = false
    }

    /// An open prompt: a finder over the diff, or vim's `/` `?` in the status bar.
    private enum Prompt: Equatable {
        case files
        case text
        case search(backward: Bool)
    }

    /// The last accepted `/` or `?` — what n/N step through.
    private struct Search: Equatable {
        var pattern: String
        var backward: Bool
    }

    /// A grep hit whose file is still rendering: the cursor goes to `row` once it has
    /// — or to GitHub thread `thread`, when the jump was to one.
    private struct Jump: Equatable {
        var path: String
        var row: Int
        var thread: String? = nil
    }

    @AppStorage("diffReview.treeShown") private var treeShown = true
    @AppStorage("diffReview.treeWidth") private var treeWidth: Double = 300

    @AppStorage("reviewMarkdownPreview") private var markdownPreview = true
    @State private var focus: Focus = .diff
    @State private var selectedPath: String?
    @State private var collapsedDirs: Set<String> = []
    @State private var treeCursor: String?
    @State private var cursorColumn = 0
    @State private var fullContext = false
    @State private var contextLoading = false
    @State private var cursor: Item?
    /// The other end of a visual selection; non-nil means visual mode.
    @State private var anchor: Item?
    @State private var draft: Draft?
    @State private var draftSerial = 0
    @State private var parser = ReviewKeyParser()
    @State private var rendered: RenderedReviewFile?
    @State private var markdownLines: [Int: ReviewMarkdownLine] = [:]
    @State private var viewportHeight: CGFloat = 600
    /// Center the next cursor scroll (⌃D/⌃U, gg/G, file and hunk jumps).
    @State private var centerNextScroll = false
    @State private var keyToken = 0
    @State private var frames = RowFrameStore()
    @State private var prompt: Prompt?
    @State private var promptText = ""
    /// Distinct per opened prompt, so its field takes the keyboard again.
    @State private var promptSerial = 0
    @State private var pickerAt = 0
    @State private var fileHits: [ReviewFileHit] = []
    @State private var grepIndex: [ReviewGrepFile] = []
    @State private var grepHits: [ReviewGrepHit] = []
    @State private var search: Search?
    /// Matches of `search` are highlighted; Esc in normal mode turns it off, n/N on.
    @State private var searchHighlighted = false
    /// Where the cursor was when `/` or `?` opened — Esc puts it back.
    @State private var searchOrigin: Item?
    @State private var pendingJump: Jump?
    /// A PR review also draws the PR's GitHub threads under their lines.
    @AppStorage("diffReview.showGitHubThreads") private var showThreads = true
    /// Resolved threads draw folded to one line until opened.
    @State private var expandedThreads: Set<String> = []
    @State private var reply: ThreadReply?
    @State private var replySerial = 0
    /// Threads with a reply or a resolve on its way to GitHub.
    @State private var threadBusy: Set<String> = []
    @State private var globalCommentDraft: GlobalCommentDraft?
    /// `C`: a general comment, on the change and no line.
    @State private var generalDraft: GlobalCommentDraft?
    @State private var globalCommentSerial = 0
    @State private var postingGlobalComment = false

    private let rowHeight: CGFloat = 18
    private let dragSpace = "diff-review-lines"

    // MARK: - Derived

    private var review: DiffReviewModel { model.diffReview }
    /// Set when this reviews a pull request rather than a session.
    private var prTarget: DiffReviewModel.PrTarget? { review.prTarget(sessionId) }
    private var snapshot: DiffReviewModel.Snapshot? { review.snapshot(sessionId) }
    private var files: [DiffFile] { snapshot?.files ?? [] }
    private var allComments: [ReviewComment] { review.comments(sessionId) }
    private var generalComments: [ReviewComment] { allComments.filter(\.isGeneral) }
    private var file: DiffFile? { files.first { $0.path == selectedPath } }
    private var fileComments: [ReviewComment] {
        guard let path = selectedPath else { return [] }
        return allComments.filter { $0.path == path }
    }
    private var prTimelineKey: String? {
        prTarget.map { TrackedPr.key(cwd: $0.cwd, number: $0.pr.number) }
    }
    private var prTimeline: PrTimeline? {
        prTimelineKey.flatMap { model.github.timelines[$0] }
    }
    private var globalComments: [PrGlobalComment] { prGlobalComments(prTimeline) }
    private var globalCommentsLoading: Bool {
        prTimelineKey.map { model.github.loading.contains($0) } ?? false
    }
    private var isShowingGlobalComments: Bool {
        prTarget != nil && selectedPath == prGlobalCommentsPath
    }
    /// The PR's inline threads, when this reviews a PR and they are shown.
    private var prThreads: [PrReviewThread] {
        guard showThreads, let t = prTarget else { return [] }
        let key = TrackedPr.key(cwd: t.cwd, number: t.pr.number)
        return (model.github.timelines[key]?.threads ?? []).filter { !$0.comments.isEmpty }
    }
    private var fileThreads: [PrReviewThread] {
        guard let path = selectedPath else { return [] }
        return prThreads.filter { $0.path == path }
    }
    private func thread(_ id: String) -> PrReviewThread? { prThreads.first { $0.id == id } }
    private var treeRows: [ReviewTreeRow] { reviewTreeRows(files, collapsed: collapsedDirs) }
    private var treeRowIDs: [String] {
        (prTarget == nil ? [] : [prGlobalCommentsPath, prCommitsPath]) + treeRows.map(\.id)
    }
    private var realFileOrder: [String] { reviewFileOrder(files) }
    private var fileOrder: [String] {
        prTarget == nil ? realFileOrder : [prGlobalCommentsPath, prCommitsPath] + realFileOrder
    }
    private var isVisual: Bool { anchor != nil }
    private var isMarkdown: Bool {
        guard let file, !file.binary else { return false }
        return ["md", "markdown", "mdown", "mkd"].contains((file.path as NSString).pathExtension.lowercased())
    }
    private var showingMarkdown: Bool { markdownPreview && isMarkdown }
    private var isFinderOpen: Bool { prompt == .files || prompt == .text }

    /// What the diff highlights: the pattern being typed at `/`, else the last search.
    private var highlightPattern: String? {
        if case .search = prompt { return promptText.isEmpty ? nil : promptText }
        return searchHighlighted ? search?.pattern : nil
    }

    /// The diff's cursor stops, top to bottom: comments whose line has left the diff,
    /// then each row followed by the comments that end on it. An open editor sits
    /// under the last line it covers, or in place of the comment it edits.
    private var items: [Item] {
        var out = stops
        guard let d = draft else { return out }
        if let id = d.editId, let at = out.firstIndex(of: .comment(id)) {
            out[at] = .draft
        } else if d.editId == nil, let at = out.firstIndex(of: .row(d.to)) {
            out.insert(.draft, at: at + 1)
        }
        return out
    }

    private var stops: [Item] {
        guard let rf = rendered else { return [] }
        let comments = fileComments
        let keys = Set(rf.rows.compactMap { $0.line.map(reviewLineKey) })
        var byKey: [String: [ReviewComment]] = [:]
        for c in comments { byKey[c.endKey, default: []].append(c) }
        var out: [Item] = comments.filter { !keys.contains($0.endKey) }.map { .comment($0.id) }
        // GitHub's threads hang under their line, ahead of your own comments on it;
        // an outdated one, or one whose line is not in this diff, heads the file.
        var threadsAt: [Int: [String]] = [:]
        for t in fileThreads {
            if let i = githubThreadRow(t, in: rf.rows) {
                threadsAt[i, default: []].append(t.id)
            } else {
                out.append(.thread(t.id))
            }
        }
        for (i, row) in rf.rows.enumerated() {
            out.append(.row(i))
            for id in threadsAt[i] ?? [] { out.append(.thread(id)) }
            if let line = row.line {
                for c in byKey[reviewLineKey(line)] ?? [] { out.append(.comment(c.id)) }
            }
        }
        return out
    }

    // MARK: - Body

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .overlay(alignment: .top) { if isFinderOpen { finder } }
            Divider()
            statusBar
        }
        .background(Color.appSurface)
        .background {
            ReviewKeyCatcher(token: keyToken &+ model.diffReviewFocusToken,
                             enabled: !model.oracleDockExpanded && draft == nil && prompt == nil
                                 && reply == nil && globalCommentDraft == nil && generalDraft == nil,
                             onKey: handle).frame(width: 0, height: 0)
        }
        .onAppear {
            if snapshot == nil { model.loadDiffReview(sessionId) }
            syncSelection()
        }
        .task(id: sessionId) {
            guard prTarget != nil else { return }
            // URL-only reviews have no checkout watcher; refresh while the review is visible.
            while !Task.isCancelled {
                review.loadPrCommits(sessionId, reads: model.core.github)
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
        .onDisappear { saveDraft(); saveGeneralDraft() }
        .onChange(of: snapshot) { _, _ in syncSelection() }
        // The Worktree viewer and this review are one review state: the file open here
        // is the file open there.
        .onChange(of: selectedPath) { _, path in
            guard let checkout = worktreeCheckout, let path, path != prGlobalCommentsPath else { return }
            model.worktreeViews.update(checkout) { $0.select(path) }
        }
        .onChange(of: draft == nil && prompt == nil && reply == nil && globalCommentDraft == nil
                  && generalDraft == nil) { _, closed in
            if closed { keyToken &+= 1 }
        }
        .onChange(of: promptText) { _, _ in promptTextChanged() }
        .perfTrackBody()
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "text.bubble").foregroundStyle(.secondary)
            if let pr = prTarget?.pr {
                Text("Review PR #\(pr.number)").font(.system(size: 12, weight: .semibold))
                Text(pr.title)
                    .font(.system(size: 11)).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: 360, alignment: .leading)
                    .help(pr.title)
            } else {
                Text("Review").font(.system(size: 12, weight: .semibold))
                Picker("", selection: Binding(
                    get: { review.base(sessionId) },
                    set: { base in
                        if let checkout = worktreeCheckout {
                            model.worktreeViews.update(checkout) { $0.comparison = base }
                        }
                        model.loadDiffReview(sessionId, base: base)
                        keyToken &+= 1
                    }
                )) {
                    ForEach(ReviewBase.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("What to diff against")
            }
            if let snapshot {
                Text(snapshot.label)
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            if review.loading.contains(sessionId) { ProgressView().controlSize(.small) }
            Spacer(minLength: 8)
            if prTarget != nil { agentMenu }
            if !files.isEmpty {
                let adds = files.reduce(0) { $0 + $1.additions }
                let dels = files.reduce(0) { $0 + $1.deletions }
                HStack(spacing: 6) {
                    Text("\(files.count) file\(files.count == 1 ? "" : "s")").foregroundStyle(.secondary)
                    Text("+\(adds)").foregroundStyle(VimSyntaxPalette.diffAdd)
                    Text("−\(dels)").foregroundStyle(VimSyntaxPalette.diffRemove)
                }
                .font(.system(size: 11)).fixedSize()
            }
            if prTarget != nil, showThreads { threadSummary }
            if prTarget != nil {
                let open = prThreads.filter { !$0.isResolved }.count
                Button { showThreads.toggle(); keyToken &+= 1 } label: {
                    Label(showThreads ? "\(open)" : "",
                          systemImage: showThreads ? "bubble.left.and.bubble.right.fill"
                                                   : "bubble.left.and.bubble.right")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(showThreads ? Color.purple : .secondary)
                .help(showThreads ? "Hide the PR's GitHub comments (\(open) unresolved)"
                                  : "Show the PR's GitHub comments under their lines")
                .clickCursor()
            }
            Button { model.loadDiffReview(sessionId); keyToken &+= 1 } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Refresh the diff (R)")
            .clickCursor()
            let count = allComments.count
            let toGitHub = allComments.filter(\.isForGitHub).count
            Button {
                sendReview()
            } label: {
                Label(sendLabel(count: count, toGitHub: toGitHub), systemImage: "paperplane")
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .disabled((count == 0 && !hasDraftText) || review.sending.contains(sessionId))
            .help(prTarget == nil
                  ? "Send every comment to the session as one review message (s or ␣w)"
                  : "Post the r comments on GitHub as one review, and queue the rest on the chosen agent session (s or ␣w)")
            .clickCursor()
            Button { model.closeDiffReview() } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Close the review (q) — comments are kept")
                .clickCursor()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.appPanel)
    }

    private var agentMenu: some View {
        Menu {
            Button("Use automatic recipient") {
                review.chooseAgent(nil, for: sessionId)
                keyToken &+= 1
            }
            Divider()
            if model.diffReviewAgentSessions.isEmpty {
                Text("Start an agent session to send it review notes")
            }
            ForEach(model.diffReviewAgentSessions, id: \.id) { session in
                Button {
                    review.chooseAgent(session.id, for: sessionId)
                    keyToken &+= 1
                } label: {
                    Text("\(session.title) · \(session.provider.rawValue) · \(session.cwd)")
                }
            }
        } label: {
            Text(agentMenuTitle).lineLimit(1).truncationMode(.middle).frame(maxWidth: 180)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(review.sending.contains(sessionId))
        .help("Choose the agent session that receives your review notes")
    }

    private var agentMenuTitle: String {
        switch model.prReviewDelivery(sessionId) {
        case .session(let id):
            let title = model.diffReviewAgentSessions.first { $0.id == id }?.title ?? "Unavailable session"
            return "Agent: \(title)"
        case .chooseSession: return "Agent: Choose session…"
        }
    }

    private func sendLabel(count: Int, toGitHub: Int) -> String {
        if count == 0 { return "Send review" }
        let agent = count - toGitHub
        if toGitHub == 0 { return "Send \(count) comment\(count == 1 ? "" : "s")" }
        if agent == 0 { return "Post \(toGitHub) on GitHub" }
        return "Send \(agent) · \(toGitHub) on GitHub"
    }

    /// The PR's threads at a glance, wherever the cursor is: how many are still open
    /// and how many are resolved. Clicking the open count steps to the next open one,
    /// across files.
    @ViewBuilder
    private var threadSummary: some View {
        let all = prThreads
        let open = all.filter { !$0.isResolved }.count
        let resolved = all.count - open
        if !all.isEmpty {
            HStack(spacing: 8) {
                Button { jumpToNextOpenThread() } label: {
                    HStack(spacing: 3) {
                        Image(systemName: open > 0 ? "exclamationmark.bubble.fill" : "checkmark.bubble.fill")
                        Text("\(open) open")
                    }
                    .foregroundStyle(open > 0 ? Color.orange : .secondary)
                }
                .buttonStyle(.borderless)
                .disabled(open == 0)
                .help(open > 0 ? "Jump to the next unresolved GitHub thread" : "No unresolved GitHub threads")
                .clickCursor()
                HStack(spacing: 3) {
                    Image(systemName: "checkmark.circle.fill")
                    Text("\(resolved) resolved")
                }
                .foregroundStyle(resolved > 0 ? Color.green : .secondary)
                .help("\(resolved) resolved GitHub thread\(resolved == 1 ? "" : "s")")
            }
            .font(.system(size: 11))
            .fixedSize()
        }
    }

    /// Step to the next unresolved thread after the cursor, in file order then line
    /// order, wrapping around.
    private func jumpToNextOpenThread() {
        let order = fileOrder
        let open = prThreads.filter { !$0.isResolved && order.contains($0.path) }
        guard !open.isEmpty else { return }
        func rank(_ t: PrReviewThread) -> (Int, Int) {
            (order.firstIndex(of: t.path) ?? 0, t.isOutdated ? -1 : (t.line ?? -1))
        }
        let sorted = open.sorted { rank($0) < rank($1) }
        var next = sorted.first!
        if let path = selectedPath, let here = order.firstIndex(of: path) {
            let line: Int
            switch cursor {
            case .thread(let id)?: line = thread(id).map { rank($0).1 } ?? -2
            case .row(let i)?:
                let rows = rendered?.rows ?? []
                line = rows.indices.contains(i) ? rows[i].line.flatMap { $0.newLine ?? $0.oldLine } ?? -2 : -2
            default: line = -2
            }
            if let after = sorted.first(where: { rank($0) > (here, line) }) { next = after }
        }
        focus = .diff
        anchor = nil
        if next.path == selectedPath, items.contains(.thread(next.id)) {
            centerNextScroll = true
            cursor = .thread(next.id)
        } else {
            pendingJump = Jump(path: next.path, row: 0, thread: next.id)
            openFile(next.path)
        }
        keyToken &+= 1
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if let error = review.errors[sessionId], snapshot == nil {
            centered(error)
        } else if snapshot == nil {
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading the diff…").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if snapshot?.git == false {
            centered("Not a git repository — nothing to review.")
        } else if files.isEmpty, prTarget == nil {
            centered("No changes (\(snapshot?.label ?? "")).")
        } else {
            HStack(spacing: 0) {
                if treeShown {
                    treePane.frame(width: CGFloat(treeWidth))
                    DragResizeHandle(axis: .vertical, value: $treeWidth, min: 180, max: 640, invert: false)
                }
                diffPane.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func centered(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12)).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Tree

    private var treePane: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if prTarget != nil {
                        globalCommentsTreeRow.id(prGlobalCommentsPath)
                        commitsTreeRow.id(prCommitsPath)
                    }
                    if let prTarget {
                        ReviewRiskSection(prURL: prTarget.pr.url, files: files, openFile: openFile)
                    }
                    ForEach(treeRows) { row in
                        treeRow(row).id(row.id)
                    }
                }
                .padding(.vertical, 6)
            }
            .onChange(of: treeCursor) { _, id in
                if let id, focus == .tree { proxy.scrollTo(id) }
            }
        }
        .background(Color.appPanel)
        .overlay(alignment: .top) {
            if focus == .tree { Rectangle().fill(Color.accentColor).frame(height: 2) }
        }
    }

    private var commitsTreeRow: some View {
        let isCursor = focus == .tree && treeCursor == prCommitsPath
        return HStack(spacing: 5) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                .font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 10)
            Text("Commits").font(.system(size: 11.5))
            Spacer(minLength: 4)
            if review.prCommitsLoading.contains(sessionId) {
                ProgressView().controlSize(.mini)
            } else if let commits = review.prCommits[sessionId] {
                Text("\(commits.count)").font(.system(size: 9.5)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(selectedPath == prCommitsPath ? Color.appSelection : Color.clear)
        .overlay(alignment: .leading) {
            if isCursor { Rectangle().fill(Color.accentColor).frame(width: 2) }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            openFile(prCommitsPath)
            keyToken &+= 1
        }
        .clickCursor()
    }

    private var globalCommentsTreeRow: some View {
        let isSelected = isShowingGlobalComments
        let isCursor = focus == .tree && treeCursor == prGlobalCommentsPath
        return HStack(spacing: 5) {
            Image(systemName: "text.bubble")
                .font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 10)
            Text("Description & comments").font(.system(size: 11.5))
            Spacer(minLength: 4)
            if globalCommentsLoading, prTimeline == nil {
                ProgressView().controlSize(.mini)
            } else if !globalComments.isEmpty {
                Text("\(globalComments.count)").font(.system(size: 9.5)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(isSelected ? Color.appSelection : Color.clear)
        .overlay(alignment: .leading) {
            if isCursor { Rectangle().fill(Color.accentColor).frame(width: 2) }
        }
        .background(isCursor ? Color.appHairline(0.06) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            treeCursor = prGlobalCommentsPath
            openGlobalComments()
            keyToken &+= 1
        }
        .help("PR description, issue comments and review summaries")
        .clickCursor()
    }

    private func treeRow(_ row: ReviewTreeRow) -> some View {
        let isSelected = row.file?.path == selectedPath && row.file != nil
        let isCursor = focus == .tree && row.id == treeCursor
        let comments = row.file.map { f in allComments.filter { $0.path == f.path }.count } ?? 0
        let threads = row.file.map { f in prThreads.filter { $0.path == f.path && !$0.isResolved }.count } ?? 0
        return HStack(spacing: 5) {
            if row.isDirectory {
                Image(systemName: row.isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 8)).foregroundStyle(.secondary).frame(width: 10)
                Image(systemName: "folder").font(.system(size: 10)).foregroundStyle(.secondary)
            } else if let f = row.file {
                Text(statusLetter(f.status))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(statusColor(f.status))
                    .frame(width: 10)
            }
            Text(row.name)
                .font(.system(size: 11.5, weight: row.isDirectory ? .medium : .regular,
                              design: row.isDirectory ? .default : .monospaced))
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if threads > 0 {
                Text("◆\(threads)").font(.system(size: 9.5)).foregroundStyle(Color.purple)
                    .help("\(threads) unresolved GitHub thread\(threads == 1 ? "" : "s")")
            }
            if comments > 0 {
                Text("●\(comments)").font(.system(size: 9.5)).foregroundStyle(Color.accentColor)
            }
            if row.additions > 0 {
                Text("+\(row.additions)").font(.system(size: 9.5)).foregroundStyle(VimSyntaxPalette.diffAdd)
            }
            if row.deletions > 0 {
                Text("−\(row.deletions)").font(.system(size: 9.5)).foregroundStyle(VimSyntaxPalette.diffRemove)
            }
        }
        .padding(.leading, 8 + CGFloat(row.depth) * 12)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
        .background(isSelected ? Color.appSelection : Color.clear)
        .overlay(alignment: .leading) {
            if isCursor { Rectangle().fill(Color.accentColor).frame(width: 2) }
        }
        .background(isCursor ? Color.appHairline(0.06) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            treeCursor = row.id
            if row.isDirectory {
                toggleDir(row.id)
                focus = .tree
            } else if let path = row.file?.path {
                openFile(path)
            }
            keyToken &+= 1
        }
        .clickCursor()
    }

    // MARK: - Diff

    private var diffPane: some View {
        VStack(spacing: 0) {
            generalCommentsStrip
            filePane
        }
    }

    /// Staged general comments (`C`) and their editor, above whatever file is open.
    @ViewBuilder
    private var generalCommentsStrip: some View {
        if generalDraft != nil || !generalComments.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(generalComments) { c in
                    if generalDraft?.editId == c.id { generalEditor } else { generalCommentRow(c) }
                }
                if generalDraft != nil, generalDraft?.editId == nil { generalEditor }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.appPanel)
            Divider()
        }
    }

    private func generalCommentRow(_ c: ReviewComment) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "text.bubble").font(.system(size: 11)).foregroundStyle(.secondary)
            Text(c.text).font(.system(size: 12)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { openGeneralDraft(editing: c) } label: { Image(systemName: "pencil") }
                .buttonStyle(.borderless).help("Edit").clickCursor()
            Button { review.delete(c.id, in: sessionId); keyToken &+= 1 } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless).help("Delete").clickCursor()
        }
    }

    private var generalEditor: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("General comment, not on any line").font(.system(size: 10)).foregroundStyle(.secondary)
            ReviewDraftEditor(
                text: Binding(get: { generalDraft?.text ?? "" }, set: { generalDraft?.text = $0 }),
                focusToken: generalDraft?.serial ?? 0,
                onSubmit: { saveGeneralDraft(explicitlySubmitted: true) },
                onSend: sendReview,
                onCancel: { generalDraft = nil })
                .frame(height: 64)
                .background(Color.appSurface)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor.opacity(0.6)))
            HStack(spacing: 8) {
                Button("Comment") { saveGeneralDraft(explicitlySubmitted: true) }
                    .controlSize(.small)
                    .disabled((generalDraft?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .clickCursor()
                Button("Cancel") { generalDraft = nil }.controlSize(.small).clickCursor()
                Text("⏎ save · ⌘⏎ save & send · ⇧⏎ newline · esc cancel")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
        }
    }

    @ViewBuilder
    private var filePane: some View {
        if prTarget != nil, selectedPath == prCommitsPath {
            PrReviewCommitsView(commits: review.prCommits[sessionId],
                                loading: review.prCommitsLoading.contains(sessionId),
                                error: review.prCommitErrors[sessionId]) {
                review.loadPrCommits(sessionId, reads: model.core.github)
            }
        } else if isShowingGlobalComments {
            globalCommentsPane
        } else {
            VStack(spacing: 0) {
                if let file { fileHeader(file) }
                Divider()
                if let rf = rendered, rf.path == file?.path {
                    diffLines(rf)
                } else {
                    Text("Rendering…").font(.system(size: 11)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            // Parse + highlight off-main, once per file content.
            .task(id: file.map { "\($0.path)\u{0}\($0.diff)\u{0}\(fullContext)\u{0}\(snapshot?.base.rawValue ?? "")" }) {
                guard let file else { rendered = nil; return }
                let previous = rendered
                let generation = (previous?.generation ?? 0) &+ 1
                contextLoading = fullContext
                var expandedRows: [ReviewRow]?
                if fullContext {
                    do {
                        let source: String
                        if file.status == .deleted {
                            source = ""
                        } else if let target = prTarget, let reads = model.core.github {
                            source = try await reads.prFile(cwd: target.cwd, number: target.pr.number, file: file)
                        } else if prTarget == nil, snapshot?.base != .staged,
                                  let cwd = model.gitCwd(of: sessionId) {
                            source = try await model.core.readFile(cwd: cwd, path: file.path)
                        } else {
                            throw ReviewContextError.mismatch
                        }
                        expandedRows = try reviewExpandedRows(for: file, source: source)
                    } catch {
                        guard !Task.isCancelled else { return }
                        contextLoading = false
                        fullContext = false
                        review.say(error.localizedDescription, isError: true, in: sessionId)
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                let rows = expandedRows
                let out = await Task.detached(priority: .userInitiated) {
                    let rendered = RenderedReviewFile.compute(file, generation: generation, expandedRows: rows)
                    let isMarkdown = ["md", "markdown", "mdown", "mkd"].contains((file.path as NSString).pathExtension.lowercased())
                    let previews = isMarkdown ? ReviewMarkdownLine.lines(in: rendered.rows, deleted: file.status == .deleted) : [:]
                    return (rendered, previews)
                }.value
                guard !Task.isCancelled else { return }
                contextLoading = false
                rendered = out.0
                markdownLines = out.1
                frames.reset()
                restoreCursor(after: previous, in: out.0)
            }
        }
    }

    private var globalCommentsPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "text.bubble").foregroundStyle(.secondary)
                Text("PR description & comments").font(.system(size: 12, weight: .semibold))
                if prTimeline != nil {
                    Text("\(globalComments.count)").font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 8)
                if globalCommentsLoading { ProgressView().controlSize(.mini) }
                Button { model.loadDiffReview(sessionId) } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh PR description and comments")
                .clickCursor()
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(Color.appBand)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let timeline = prTimeline {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Description", systemImage: "text.alignleft")
                                .font(.system(size: 12, weight: .semibold))
                            if timeline.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text("No description provided.")
                                    .font(.system(size: 12)).foregroundStyle(.secondary)
                            } else {
                                CommentMarkdown(text: timeline.body)
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.appPanelElevated))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.appHairline(0.15)))
                    }
                    if prTimeline == nil {
                        VStack(spacing: 8) {
                            if globalCommentsLoading { ProgressView().controlSize(.small) }
                            Text(globalCommentsLoading ? "Loading PR description and comments…" : "PR description and comments are not loaded.")
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                            if !globalCommentsLoading {
                                Button("Retry") { model.loadDiffReview(sessionId) }
                                    .controlSize(.small).clickCursor()
                            }
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 60)
                    } else if globalComments.isEmpty {
                        VStack(spacing: 6) {
                            Text("No PR-wide comments yet.").font(.system(size: 12))
                            Text("Issue comments and non-empty review summaries appear here.")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 60)
                    } else {
                        ForEach(globalComments) { comment in
                            PrGlobalCommentBox(comment: comment)
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: 900, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            if let d = globalCommentDraft {
                globalCommentEditor(d)
            } else {
                Button { openGlobalCommentDraft() } label: {
                    Label("Add a PR comment", systemImage: "plus.bubble")
                }
                .controlSize(.small)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.appPanel)
                .clickCursor()
            }
        }
    }

    private func globalCommentEditor(_ d: GlobalCommentDraft) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Comment on this pull request").font(.system(size: 10)).foregroundStyle(.secondary)
            ReviewDraftEditor(
                text: Binding(get: { globalCommentDraft?.text ?? "" },
                              set: { globalCommentDraft?.text = $0 }),
                focusToken: d.serial,
                onSubmit: submitGlobalComment,
                onSend: submitGlobalComment,
                onCancel: { globalCommentDraft = nil })
                .frame(height: 72)
                .background(Color.appSurface)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor.opacity(0.6)))
            HStack(spacing: 8) {
                Button("Comment") { submitGlobalComment() }
                    .controlSize(.small)
                    .disabled(postingGlobalComment
                              || d.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .clickCursor()
                Button("Cancel") { globalCommentDraft = nil }
                    .controlSize(.small).disabled(postingGlobalComment).clickCursor()
                if postingGlobalComment { ProgressView().controlSize(.mini) }
                Text("⏎ post · ⇧⏎ newline · esc cancel")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .background(Color.appPanel)
    }

    private func fileHeader(_ file: DiffFile) -> some View {
        HStack(spacing: 8) {
            Text(statusLetter(file.status))
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(statusColor(file.status))
            Text(file.oldPath.map { "\($0) → \(file.path)" } ?? file.path)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 6)
            Group {
                if contextLoading { ProgressView().controlSize(.mini) }
                Button {
                    anchor = nil
                    fullContext.toggle()
                    keyToken &+= 1
                } label: {
                    Label(fullContext ? "Changes only" : "Full context",
                          systemImage: fullContext ? "arrow.up.and.down.righttriangle.up.righttriangle.down" : "arrow.up.and.down")
                }
                .controlSize(.small)
                .disabled(contextLoading || file.binary || file.truncated || (prTarget == nil && snapshot?.base == .staged)
                          || draft != nil || reply != nil)
                .help("Show or hide unchanged code between diff hunks. PR context comes from the PR head.")
                .clickCursor()
            }
            if isMarkdown {
                Picker("Markdown view", selection: $markdownPreview) {
                    Text("Diff").tag(false)
                    Text("Rendered").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .help("Review source lines or formatted Markdown with the same Vim keys. Rendered mode keeps removed lines visible as source.")
                .disabled(draft != nil || reply != nil || prompt != nil)
                .onChange(of: markdownPreview) { _, _ in
                    anchor = nil
                    parser.reset()
                    keyToken &+= 1
                }
            }
            if let at = realFileOrder.firstIndex(of: file.path) {
                Text("\(at + 1)/\(realFileOrder.count)").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            Text("+\(file.additions)").font(.system(size: 10)).foregroundStyle(VimSyntaxPalette.diffAdd)
            Text("−\(file.deletions)").font(.system(size: 10)).foregroundStyle(VimSyntaxPalette.diffRemove)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.appBand)
    }

    private func diffLines(_ rf: RenderedReviewFile) -> some View {
        let list = items
        let positions = Dictionary(uniqueKeysWithValues: list.enumerated().map { ($1, $0) })
        let selected = selectedRows(list, positions: positions)
        let byId = Dictionary(fileComments.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let commentedKeys = Set(fileComments.map(\.endKey))
        let pattern = highlightPattern
        let previews = showingMarkdown ? markdownLines : [:]
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(list, id: \.self) { item in
                        switch item {
                        case .row(let i):
                            let row = rf.rows[i]
                            VStack(alignment: .leading, spacing: 0) {
                                if let preview = previews[i], let line = row.line {
                                    ReviewMarkdownLineView(
                                        preview: preview, line: line,
                                        selected: selected.contains(i) || (cursor == item && focus == .diff),
                                        hasComment: commentedKeys.contains(reviewLineKey(line)),
                                        highlighted: pattern.map { reviewRowMatches(row, pattern: $0) } ?? false,
                                        onComment: { click(row: i); openDraft() })
                                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(dragSpace)) }
                                            action: { frames.set(i, $0) }
                                        .contentShape(Rectangle())
                                        .onTapGesture { click(row: i) }
                                } else {
                                    ReviewRowView(
                                        generation: rf.generation, index: i, row: row, text: rf.text[i],
                                        isCursor: cursor == item && focus == .diff,
                                        column: cursorColumn,
                                        isSelected: selected.contains(i),
                                        hasComment: row.line.map { commentedKeys.contains(reviewLineKey($0)) } ?? false,
                                        highlight: pattern.flatMap { reviewRowMatches(row, pattern: $0) ? $0 : nil })
                                        .equatable()
                                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(dragSpace)) }
                                            action: { frames.set(i, $0) }
                                        .contentShape(Rectangle())
                                        .onTapGesture { click(row: i) }
                                }
                            }
                            .id(item)
                        case .draft:
                            if let d = draft { draftEditor(d).id(item) }
                        case .thread(let id):
                            if let t = thread(id) {
                                VStack(alignment: .leading, spacing: 0) {
                                    GitHubThreadBox(
                                        thread: t,
                                        contentInset: showingMarkdown ? 28 : ReviewRowView.codeInset,
                                        isCursor: cursor == item && focus == .diff,
                                        expanded: expandedThreads.contains(id),
                                        busy: threadBusy.contains(id),
                                        canReply: t.comments.first?.databaseId != nil,
                                        onSelect: { cursor = item; anchor = nil; focus = .diff; keyToken &+= 1 },
                                        onToggle: { toggleThread(id) },
                                        onReply: { cursor = item; openReply(id) },
                                        onResolve: { setResolved(t, !t.isResolved) })
                                    if let r = reply, r.threadId == id { replyEditor(r) }
                                }
                                .id(item)
                            }
                        case .comment(let id):
                            if let c = byId[id] {
                                ReviewCommentBox(
                                    comment: c,
                                    contentInset: showingMarkdown ? 28 : ReviewRowView.codeInset,
                                    isCursor: cursor == item && focus == .diff,
                                    isOrphan: rf.rows.allSatisfy { $0.line.map(reviewLineKey) != c.endKey },
                                    onSelect: { cursor = item; anchor = nil; focus = .diff; keyToken &+= 1 },
                                    onEdit: { cursor = item; beginEdit(c) },
                                    onDelete: { deleteComment(c.id) })
                                .id(item)
                            }
                        }
                    }
                }
                .padding(.horizontal, showingMarkdown ? 28 : 0)
                .padding(.top, showingMarkdown ? 16 : 0)
                .frame(maxWidth: showingMarkdown ? 1000 : .infinity, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.bottom, 40)
                .coordinateSpace(name: dragSpace)
                .simultaneousGesture(dragSelect)
            }
            .background(Color.appSurface)
            // A fresh scroll position per file: gt lands at the top of the next one.
            .id(rf.path)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
            // A new file's scroll view is born with its cursor already set (a grep hit
            // deep in the file), so there is no change to see: center it on arrival.
            .onAppear {
                guard centerNextScroll, let item = cursor else { return }
                centerNextScroll = false
                DispatchQueue.main.async { proxy.scrollTo(item, anchor: .center) }
            }
            .onChange(of: cursor) { _, item in
                guard let item else { return }
                if centerNextScroll {
                    centerNextScroll = false
                    proxy.scrollTo(item, anchor: .center)
                } else {
                    proxy.scrollTo(item)
                }
            }
            .onChange(of: draft?.serial) { _, serial in
                if serial != nil { proxy.scrollTo(Item.draft) }
            }
        }
    }

    /// The reply box under a GitHub thread. Enter posts, ⇧Enter is a newline, Esc
    /// cancels.
    private func replyEditor(_ r: ThreadReply) -> some View {
        let busy = threadBusy.contains(r.threadId)
        return VStack(alignment: .leading, spacing: 5) {
            Text("Reply on GitHub").font(.system(size: 10)).foregroundStyle(.secondary)
            ReviewDraftEditor(
                text: Binding(get: { reply?.text ?? "" }, set: { reply?.text = $0 }),
                focusToken: r.serial,
                onSubmit: submitReply,
                onSend: submitReply,
                onCancel: cancelReply)
                .frame(height: 64)
                .background(Color.appPanel)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.purple.opacity(0.6)))
            HStack(spacing: 8) {
                Button("Reply") { submitReply() }
                    .controlSize(.small)
                    .disabled(busy || r.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .clickCursor()
                Button("Cancel") { cancelReply() }.controlSize(.small).clickCursor()
                if busy { ProgressView().controlSize(.mini) }
                Text("⏎ post · ⇧⏎ newline · esc cancel")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.appPanelElevated))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.purple.opacity(0.35)))
        .padding(.leading, showingMarkdown ? 28 : ReviewRowView.codeInset)
        .padding(.trailing, 16)
        .padding(.vertical, 4)
    }

    /// The comment editor, right under the commented lines. Enter saves, ⇧Enter is a
    /// newline, Esc cancels.
    private func draftEditor(_ d: Draft) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(draftLabel(d)).font(.system(size: 10)).foregroundStyle(.secondary)
            ReviewDraftEditor(
                text: Binding(get: { draft?.text ?? "" }, set: { draft?.text = $0 }),
                focusToken: d.serial,
                onSubmit: { saveDraft(explicitlySubmitted: true) },
                onSend: sendReview,
                onCancel: cancelDraft)
                .frame(height: 64)
                .background(Color.appPanel)
                .overlay(RoundedRectangle(cornerRadius: 4)
                    .stroke((d.toGitHub ? Color.purple : Color.accentColor).opacity(0.6)))
            HStack(spacing: 8) {
                Button("Comment") { saveDraft(explicitlySubmitted: true) }
                    .controlSize(.small)
                    .disabled((draft?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .clickCursor()
                Button("Cancel") { cancelDraft() }.controlSize(.small).clickCursor()
                Text("⏎ save · ⌘⏎ save & send · ⇧⏎ newline · esc cancel")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.appPanelElevated))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor.opacity(0.35)))
        .padding(.leading, showingMarkdown ? 28 : ReviewRowView.codeInset)
        .padding(.trailing, 16)
        .padding(.vertical, 4)
    }

    private func draftLabel(_ d: Draft) -> String {
        if let id = d.editId, let c = allComments.first(where: { $0.id == id }) {
            return "Edit comment on \(c.location)"
        }
        let kind = d.toGitHub ? "GitHub review comment" : "Comment"
        guard let rf = rendered, let path = selectedPath,
              let c = makeReviewComment(path: path, rows: rf.rows, from: d.from, to: d.to, text: "")
        else { return kind }
        return "\(kind) on \(c.location)"
    }

    // MARK: - Status bar

    private var statusBar: some View {
        HStack(spacing: 10) {
            Text(modeName)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 3).fill(modeColor.opacity(0.25)))
                .foregroundStyle(modeColor)
            if !parser.pending.isEmpty {
                Text(parser.pending.replacingOccurrences(of: " ", with: "␣"))
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            }
            if let notice = review.notices[sessionId] {
                Text(notice.text)
                    .font(.system(size: 11))
                    .foregroundStyle(notice.isError ? Color.red : .secondary)
                    .lineLimit(1).truncationMode(.tail)
            }
            if case .search(let backward) = prompt {
                HStack(spacing: 2) {
                    Text(backward ? "?" : "/").font(.system(size: 12, design: .monospaced))
                    ReviewPromptField(
                        text: $promptText, placeholder: "search this file", focusToken: promptSerial,
                        onSubmit: acceptPrompt, onCancel: cancelPrompt, onMove: { _ in })
                        .frame(minWidth: 160, maxWidth: 360)
                }
            }
            Spacer(minLength: 8)
            Text(prompt != nil
                 ? "⏎ accept · esc cancel"
                 : isShowingGlobalComments
                    ? "⏎ / gcc add PR comment · C general comment · gt/gT file · R refresh · ␣n tree · q / esc esc close"
                    : "h/l move · w/b/e word · 0/$ line · gcc comment · C general comment · r GitHub comment · V select · ]c/[c hunk · gt/gT file · ]d/[d comment · dd delete · ⌃P/␣ff files · ␣fg grep · / ? n N search · s send · ␣n tree · q / esc esc close")
                .font(.system(size: 10)).foregroundStyle(.tertiary)
                .lineLimit(1).truncationMode(.head)
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
        .background(Color.appPanel)
    }

    private var modeName: String {
        if draft != nil || reply != nil || globalCommentDraft != nil || generalDraft != nil { return "INSERT" }
        if case .search = prompt { return "SEARCH" }
        if prompt != nil { return "FIND" }
        if focus == .tree { return "TREE" }
        return isVisual ? "VISUAL" : "NORMAL"
    }

    private var modeColor: Color {
        if draft != nil || reply != nil || globalCommentDraft != nil || generalDraft != nil { return .green }
        if prompt != nil { return .purple }
        if focus == .tree { return .blue }
        return isVisual ? .orange : .secondary
    }

    // MARK: - Selection sync

    /// Keep the selection valid as the diff reloads; default to the first real file.
    /// The checkout whose Worktree viewer shares this review's open file and
    /// comparison; nil for a PR review, which has no checkout of its own.
    private var worktreeCheckout: String? {
        guard prTarget == nil, let meta = model.sessions.first(where: { $0.id == sessionId }) else { return nil }
        return model.worktreeContext(for: meta)?.checkout
    }

    private func syncSelection() {
        let order = fileOrder
        if selectedPath == nil || !order.contains(selectedPath!) {
            let shared = worktreeCheckout.flatMap { model.worktreeViews.state($0).selectedPath }
            selectedPath = shared.flatMap { order.contains($0) ? $0 : nil }
                ?? reviewInitialSelection(realFileOrder, includePrComments: prTarget != nil)
            cursor = nil
            anchor = nil
            draft = nil
            globalCommentDraft = nil
        }
        if treeCursor == nil || !treeRowIDs.contains(treeCursor!) {
            treeCursor = selectedPath
        }
    }

    /// After a re-render: on the same file, keep the cursor on the same line (found
    /// again by its line key); on a new file, start at its first code line.
    private func restoreCursor(after previous: RenderedReviewFile?, in now: RenderedReviewFile) {
        if let jump = pendingJump, jump.path == now.path, !now.rows.isEmpty {
            pendingJump = nil
            anchor = nil
            draft = nil
            centerNextScroll = true
            cursor = jump.thread.map(Item.thread) ?? .row(min(jump.row, now.rows.count - 1))
            return
        }
        if let previous, previous.path == now.path {
            if case .row(let i)? = cursor, previous.rows.indices.contains(i) {
                if let line = previous.rows[i].line,
                   let at = reviewRowIndex(forKey: reviewLineKey(line), in: now.rows) {
                    cursor = .row(at)
                } else {
                    cursor = .row(min(i, max(0, now.rows.count - 1)))
                }
            }
            if case .row(let i)? = anchor, !now.rows.indices.contains(i) { anchor = nil }
            if let d = draft, !now.rows.indices.contains(d.to) { draft = nil }
            return
        }
        anchor = nil
        draft = nil
        centerNextScroll = true
        cursor = now.rows.firstIndex { $0.line != nil }.map(Item.row) ?? (now.rows.isEmpty ? nil : .row(0))
    }

    private func openFile(_ path: String) {
        if path == prCommitsPath {
            rendered = nil
            pendingJump = nil
            reply = nil
        }
        if path != selectedPath {
            selectedPath = path
            cursorColumn = 0
            cursor = nil
            anchor = nil
            draft = nil
            globalCommentDraft = nil
        }
        treeCursor = path
        focus = .diff
    }

    private func openGlobalComments() {
        guard prTarget != nil else { return }
        selectedPath = prGlobalCommentsPath
        treeCursor = prGlobalCommentsPath
        cursor = nil
        anchor = nil
        draft = nil
        reply = nil
        pendingJump = nil
        focus = .diff
    }

    private func toggleDir(_ id: String) {
        if collapsedDirs.contains(id) { collapsedDirs.remove(id) } else { collapsedDirs.insert(id) }
    }

    // MARK: - Mouse

    private func click(row i: Int) {
        guard draft == nil else { return }
        focus = .diff
        anchor = nil
        parser.reset()
        cursor = .row(i)
        keyToken &+= 1
    }

    /// Press on a line and drag across others: the rows light up as a visual
    /// selection, and letting go opens the comment editor under them. A press that
    /// never leaves its row is a click, which the row's own tap handles.
    private var dragSelect: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(dragSpace))
            .onChanged { value in
                guard draft == nil,
                      let start = frames.row(at: value.startLocation),
                      let now = frames.row(at: value.location) else { return }
                guard now != start || anchor != nil else { return }
                focus = .diff
                anchor = .row(start)
                cursor = .row(now)
            }
            .onEnded { value in
                guard draft == nil, case .row(let start)? = anchor else { return }
                let now = frames.row(at: value.location) ?? start
                cursor = .row(now)
                if now == start { anchor = nil; keyToken &+= 1; return }
                openDraft()
            }
    }

    // MARK: - Keys

    private func handle(_ key: ReviewKey) -> Bool {
        // An editor is open but the keyboard is back here (a click elsewhere): Esc
        // still cancels it, and nothing else acts on the diff behind it.
        guard draft == nil else {
            if key == .escape { cancelDraft() }
            return true
        }
        guard prompt == nil else {
            if key == .escape { cancelPrompt() }
            return true
        }
        guard reply == nil else {
            if key == .escape { cancelReply() }
            return true
        }
        guard globalCommentDraft == nil else {
            if key == .escape { globalCommentDraft = nil }
            return true
        }
        guard generalDraft == nil else {
            if key == .escape { generalDraft = nil }
            return true
        }
        guard let command = parser.feed(key, visual: isVisual && focus == .diff) else { return true }
        if command == .close, key == .escape {
            model.closeDiffReview()
            return true
        }
        switch command {
        case .findFiles:
            openPrompt(.files)
        case .findText:
            openPrompt(.text)
        case .searchForward, .searchBackward:
            focus = .diff
            openPrompt(.search(backward: command == .searchBackward))
        case .searchNext, .searchPrev:
            focus = .diff
            searchStep(next: command == .searchNext)
        case .send:
            sendReview()
        case .generalComment:
            openGeneralDraft()
        case .toggleTree:
            treeShown.toggle()
            if !treeShown { focus = .diff }
        case .focusTree:
            treeShown = true
            focus = .tree
            treeCursor = selectedPath ?? treeCursor
        case .focusDiff:
            focus = .diff
        case .refresh:
            model.loadDiffReview(sessionId)
        default:
            if focus == .tree { treeCommand(command) } else { diffCommand(command) }
        }
        return true
    }

    private func diffCommand(_ command: ReviewKeyCommand) {
        if selectedPath == prCommitsPath {
            switch command {
            case .nextFile(let n): stepFile(n)
            case .prevFile(let n): stepFile(-n)
            case .close: model.closeDiffReview()
            default: break
            }
            return
        }
        if isShowingGlobalComments {
            switch command {
            case .nextFile(let n): stepFile(n)
            case .prevFile(let n): stepFile(-n)
            case .comment, .githubComment, .activate: openGlobalCommentDraft()
            case .close: model.closeDiffReview()
            default: break
            }
            return
        }
        let list = items
        guard !list.isEmpty else {
            if case .close = command { model.closeDiffReview() }
            if case .nextFile(let n) = command { stepFile(n) }
            if case .prevFile(let n) = command { stepFile(-n) }
            return
        }
        let at = cursor.flatMap { list.firstIndex(of: $0) } ?? 0
        let half = max(1, Int(viewportHeight / rowHeight / 2))
        switch command {
        case .down(let n): cursor = list[min(list.count - 1, at + n)]
        case .up(let n): cursor = list[max(0, at - n)]
        case .halfPageDown:
            centerNextScroll = true
            cursor = list[min(list.count - 1, at + half)]
        case .halfPageUp:
            centerNextScroll = true
            cursor = list[max(0, at - half)]
        case .top:
            centerNextScroll = true
            cursor = list[0]
        case .bottom:
            centerNextScroll = true
            cursor = list[list.count - 1]
        case .goToLine(let n):
            guard let rf = rendered else { return }
            let hit = rf.rows.firstIndex { ($0.line?.newLine ?? $0.line?.oldLine ?? -1) >= n }
            centerNextScroll = true
            cursor = .row(hit ?? max(0, rf.rows.count - 1))
        case .nextHunk(let n): jump(n, forward: true, in: list, from: at, where: isHunk)
        case .prevHunk(let n): jump(n, forward: false, in: list, from: at, where: isHunk)
        case .nextComment:
            if !jump(1, forward: true, in: list, from: at, where: isComment) { sayNoComments() }
        case .prevComment:
            if !jump(1, forward: false, in: list, from: at, where: isComment) { sayNoComments() }
        case .nextFile(let n): stepFile(n)
        case .prevFile(let n): stepFile(-n)
        case .toggleVisual:
            anchor = anchor == nil ? (cursor ?? list[at]) : nil
        case .comment:
            openDraft()
        case .githubComment:
            if prTarget == nil {
                review.say("r posts a review comment on GitHub — open a PR's review for that", isError: true, in: sessionId)
            } else if anchor == nil, case .comment(let id)? = cursor,
                      let c = allComments.first(where: { $0.id == id }) {
                // On a staged comment, r moves it between the agent and GitHub.
                review.setForGitHub(!c.isForGitHub, id, in: sessionId)
                review.say(c.isForGitHub ? "Comment goes to the agent" : "Comment goes to GitHub", in: sessionId)
            } else {
                openDraft(toGitHub: true)
            }
        case .activate:
            if case .thread(let id)? = cursor {
                openReply(id)
            } else if case .comment(let id)? = cursor, let c = allComments.first(where: { $0.id == id }) {
                beginEdit(c)
            } else {
                openDraft()
            }
        case .deleteComment:
            deleteUnderCursor(list, at: at)
        case .escape:
            if anchor == nil { searchHighlighted = false }
            anchor = nil
        case .close:
            model.closeDiffReview()
        case .left, .right, .columns, .wordForward, .wordBackward, .wordEnd, .lineStart, .lineEnd:
            if case .row(let i)? = cursor, let rf = rendered, rf.rows.indices.contains(i),
               let line = rf.rows[i].line {
                cursorColumn = reviewColumn(in: line.text, from: cursorColumn, command: command)
            }
        case .send, .generalComment, .toggleTree, .focusTree, .focusDiff, .refresh,
             .findFiles, .findText, .searchForward, .searchBackward, .searchNext, .searchPrev:
            break
        }
    }

    private func treeCommand(_ command: ReviewKeyCommand) {
        let rows = treeRows
        let ids = treeRowIDs
        guard !ids.isEmpty else { return }
        let at = ids.firstIndex(of: treeCursor ?? "") ?? 0
        let id = ids[at]
        let row = rows.first { $0.id == id }
        switch command {
        case .down(let n): treeCursor = ids[min(ids.count - 1, at + n)]
        case .up(let n): treeCursor = ids[max(0, at - n)]
        case .halfPageDown: treeCursor = ids[min(ids.count - 1, at + 10)]
        case .halfPageUp: treeCursor = ids[max(0, at - 10)]
        case .top: treeCursor = ids[0]
        case .bottom: treeCursor = ids[ids.count - 1]
        case .activate, .comment:
            if id == prCommitsPath {
                openFile(prCommitsPath)
            } else if id == prGlobalCommentsPath {
                openGlobalComments()
            } else if let row {
                if row.isDirectory { toggleDir(row.id) } else if let p = row.file?.path { openFile(p) }
            }
        case .right:
            if id == prCommitsPath {
                openFile(prCommitsPath)
            } else if id == prGlobalCommentsPath {
                selectedPath = prGlobalCommentsPath
            } else if let row {
                if row.isDirectory {
                    if row.isCollapsed { toggleDir(row.id) } else { treeCursor = ids[min(ids.count - 1, at + 1)] }
                } else if let p = row.file?.path {
                    selectedPath = p
                }
            }
        case .left:
            guard let row, let rowAt = rows.firstIndex(where: { $0.id == row.id }) else { return }
            if row.isDirectory, !row.isCollapsed {
                toggleDir(row.id)
            } else if let parent = rows[..<rowAt].last(where: { $0.isDirectory && $0.depth < row.depth }) {
                treeCursor = parent.id
            }
        case .nextFile(let n): stepFile(n); treeCursor = selectedPath
        case .prevFile(let n): stepFile(-n); treeCursor = selectedPath
        case .escape, .close: focus = .diff
        default: break
        }
    }

    private func isHunk(_ item: Item) -> Bool {
        guard case .row(let i) = item, let rf = rendered, rf.rows.indices.contains(i),
              case .hunk = rf.rows[i] else { return false }
        return true
    }

    private func isComment(_ item: Item) -> Bool {
        switch item {
        case .comment, .thread: return true
        default: return false
        }
    }

    /// Move the cursor to the `n`th stop matching `test` past `from`. False if none.
    @discardableResult
    private func jump(_ n: Int, forward: Bool, in list: [Item], from: Int,
                      where test: (Item) -> Bool) -> Bool {
        var at = from
        var moved = false
        for _ in 0..<max(1, n) {
            let range = forward ? Array((at + 1)..<list.count) : Array((0..<at).reversed())
            guard let hit = range.first(where: { test(list[$0]) }) else { break }
            at = hit
            moved = true
        }
        if moved {
            centerNextScroll = true
            cursor = list[at]
        }
        return moved
    }

    private func sayNoComments() {
        review.say("no comments in this file", isError: true, in: sessionId)
    }

    private func stepFile(_ by: Int) {
        let order = fileOrder
        guard !order.isEmpty else { return }
        let at = selectedPath.flatMap { order.firstIndex(of: $0) } ?? 0
        let next = order[min(order.count - 1, max(0, at + by))]
        let kept = focus
        if next != selectedPath { openFile(next) }
        focus = kept
    }

    /// The rows a new comment would cover: the visual selection, or the cursor's row.
    private func selectedRows(_ list: [Item], positions: [Item: Int]) -> Set<Int> {
        if let d = draft, d.editId == nil { return Set(min(d.from, d.to)...max(d.from, d.to)) }
        guard let anchor, let cursor, let a = positions[anchor], let c = positions[cursor] else { return [] }
        return Set(list[min(a, c)...max(a, c)].compactMap { if case .row(let i) = $0 { return i } else { return nil } })
    }

    // MARK: - Finders and search

    /// The picker over the diff: a query field, then the ranked files or grep hits.
    /// ⏎ opens the highlighted one; ↑↓ ⌃N/⌃P Tab move; Esc (or a click outside) cancels.
    private var finder: some View {
        let isFiles = prompt == .files
        let count = isFiles ? fileHits.count : grepHits.count
        return ZStack(alignment: .top) {
            Color.black.opacity(0.12)
                .contentShape(Rectangle())
                .onTapGesture { cancelPrompt() }
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: isFiles ? "doc.text.magnifyingglass" : "text.magnifyingglass")
                        .foregroundStyle(.secondary)
                    ReviewPromptField(
                        text: $promptText,
                        placeholder: isFiles ? "Find a changed file" : "Grep every changed line",
                        focusToken: promptSerial,
                        onSubmit: acceptPrompt, onCancel: cancelPrompt, onMove: movePicker)
                    Text(isFiles || !promptText.isEmpty ? "\(count)" : "")
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if isFiles {
                                ForEach(Array(fileHits.enumerated()), id: \.element.id) { i, hit in
                                    fileHitRow(hit, isCurrent: i == pickerAt)
                                        .id(i)
                                        .onTapGesture { pickerAt = i; acceptPrompt() }
                                }
                            } else {
                                ForEach(Array(grepHits.enumerated()), id: \.element.id) { i, hit in
                                    grepHitRow(hit, isCurrent: i == pickerAt)
                                        .id(i)
                                        .onTapGesture { pickerAt = i; acceptPrompt() }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(height: min(420, CGFloat(count) * 22 + 8))
                    .onChange(of: pickerAt) { _, at in proxy.scrollTo(at) }
                }
                if count == 0 {
                    Text(isFiles ? "No changed file matches." : promptText.isEmpty
                         ? "Type to search the text of every changed file." : "No changed line matches.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .padding(10)
                }
                Divider()
                Text("⏎ open · ↑↓ ⌃N/⌃P move · esc cancel")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 4)
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.appPanelElevated))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.appHairline(0.2)))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
            .frame(maxWidth: 820)
            .padding(.horizontal, 40)
            .padding(.top, 24)
        }
    }

    private func fileHitRow(_ hit: ReviewFileHit, isCurrent: Bool) -> some View {
        let f = hit.file
        let comments = allComments.filter { $0.path == f.path }.count
        return HStack(spacing: 6) {
            Text(statusLetter(f.status))
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(statusColor(f.status))
                .frame(width: 10)
            Text(reviewHighlighted(f.path, hit.ranges, foreground: .accentColor))
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1).truncationMode(.head)
            Spacer(minLength: 6)
            if comments > 0 {
                Text("●\(comments)").font(.system(size: 10)).foregroundStyle(Color.accentColor)
            }
            Text("+\(f.additions)").font(.system(size: 10)).foregroundStyle(VimSyntaxPalette.diffAdd)
            Text("−\(f.deletions)").font(.system(size: 10)).foregroundStyle(VimSyntaxPalette.diffRemove)
        }
        .pickerRow(isCurrent: isCurrent)
    }

    private func grepHitRow(_ hit: ReviewGrepHit, isCurrent: Bool) -> some View {
        // Drop the indent so the match is not pushed off the end of the row.
        let lead = hit.line.text.prefix { $0 == " " }.count
        let text = String(hit.line.text.dropFirst(lead))
        let ranges = hit.ranges.map { ($0.lowerBound - lead)..<($0.upperBound - lead) }
        return HStack(spacing: 6) {
            Text(hit.location)
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.head)
                .frame(maxWidth: 300, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            Text(hit.line.kind == .insert ? "+" : hit.line.kind == .delete ? "-" : " ")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(hit.line.kind == .insert ? VimSyntaxPalette.diffAdd
                                 : hit.line.kind == .delete ? VimSyntaxPalette.diffRemove : .secondary)
            Text(reviewHighlighted(text, ranges, background: ReviewRowView.matchColor))
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .pickerRow(isCurrent: isCurrent)
    }

    private func openPrompt(_ kind: Prompt) {
        parser.reset()
        promptSerial &+= 1
        pickerAt = 0
        searchOrigin = nil
        switch kind {
        case .files: fileHits = reviewFileFinder(files, query: "")
        case .text: grepIndex = reviewGrepIndex(files); grepHits = []
        case .search: searchOrigin = cursor
        }
        promptText = ""
        prompt = kind
    }

    private func promptTextChanged() {
        pickerAt = 0
        switch prompt {
        case .files: fileHits = reviewFileFinder(files, query: promptText)
        case .text: grepHits = reviewGrep(grepIndex, query: promptText)
        case .search(let backward):
            // Incremental, like vim's incsearch: every keystroke searches from where
            // `/` was typed, so deleting a character walks back.
            cursor = searchOrigin
            guard !promptText.isEmpty, let rf = rendered,
                  let hit = reviewSearch(rf.rows, pattern: promptText, from: cursorRow(), forward: !backward)
            else { return }
            centerNextScroll = true
            cursor = .row(hit.row)
        case nil: break
        }
    }

    private func movePicker(_ by: Int) {
        let count = prompt == .files ? fileHits.count : grepHits.count
        pickerAt = min(max(0, count - 1), max(0, pickerAt + by))
    }

    private func acceptPrompt() {
        let kind = prompt
        let text = promptText
        let fileHit = fileHits.indices.contains(pickerAt) ? fileHits[pickerAt] : nil
        let grepHit = grepHits.indices.contains(pickerAt) ? grepHits[pickerAt] : nil
        closePrompt()
        switch kind {
        case .files:
            if let fileHit { openFile(fileHit.file.path) }
        case .text:
            if let grepHit { jump(to: grepHit, query: text) }
        case .search(let backward):
            guard !text.isEmpty else { return }
            search = Search(pattern: text, backward: backward)
            searchHighlighted = true
            let found = rendered.map { $0.rows.contains { reviewRowMatches($0, pattern: text) } } ?? false
            review.say(found ? "\(backward ? "?" : "/")\(text)" : "E486: Pattern not found: \(text)",
                       isError: !found, in: sessionId)
        case nil: break
        }
    }

    private func cancelPrompt() {
        if case .search = prompt, let origin = searchOrigin { cursor = origin }
        closePrompt()
    }

    private func closePrompt() {
        prompt = nil
        promptText = ""
        searchOrigin = nil
        grepIndex = []
        grepHits = []
        fileHits = []
    }

    /// Open a grep hit's file with the cursor centered on its row. The query becomes
    /// the search, so n/N step through the rest of that file's matches.
    private func jump(to hit: ReviewGrepHit, query: String) {
        search = Search(pattern: query, backward: false)
        searchHighlighted = true
        anchor = nil
        if hit.path == selectedPath, let rf = rendered, rf.path == hit.path, rf.rows.indices.contains(hit.row) {
            focus = .diff
            centerNextScroll = true
            cursor = .row(hit.row)
            return
        }
        pendingJump = Jump(path: hit.path, row: hit.row)
        openFile(hit.path)
    }

    /// n / N: the last search's next match, in its direction (N reverses it).
    private func searchStep(next: Bool) {
        guard let search else {
            review.say("E35: No previous regular expression", isError: true, in: sessionId)
            return
        }
        searchHighlighted = true
        let forward = search.backward ? !next : next
        guard let rf = rendered,
              let hit = reviewSearch(rf.rows, pattern: search.pattern, from: cursorRow(), forward: forward) else {
            review.say("E486: Pattern not found: \(search.pattern)", isError: true, in: sessionId)
            return
        }
        if hit.wrapped {
            review.say("search hit \(forward ? "BOTTOM, continuing at TOP" : "TOP, continuing at BOTTOM")",
                       isError: true, in: sessionId)
        } else {
            review.say("\(search.backward ? "?" : "/")\(search.pattern)", in: sessionId)
        }
        centerNextScroll = true
        cursor = .row(hit.row)
    }

    /// The row a search starts from: the cursor's, or for a comment the row it hangs
    /// from; -1 (before the top) with no cursor.
    private func cursorRow() -> Int {
        switch cursor {
        case .row(let i)?: return i
        case .comment?, .draft?, .thread?:
            let list = items
            guard let at = cursor.flatMap({ list.firstIndex(of: $0) }) else { return -1 }
            for item in list[..<at].reversed() { if case .row(let i) = item { return i } }
            return -1
        case nil: return -1
        }
    }

    // MARK: - Comments

    private func openGlobalCommentDraft() {
        guard prTarget != nil, !postingGlobalComment else { return }
        if globalCommentDraft == nil {
            globalCommentSerial &+= 1
            globalCommentDraft = GlobalCommentDraft(serial: globalCommentSerial)
        }
        parser.reset()
    }

    private func submitGlobalComment() {
        guard let d = globalCommentDraft, let target = prTarget, !postingGlobalComment else { return }
        let body = d.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        postingGlobalComment = true
        Task {
            let error = await model.github.postReply(cwd: target.cwd, pr: target.pr,
                                                     replyTargetId: nil, body: body)
            postingGlobalComment = false
            if let error {
                review.say("Comment not posted: \(error). Your text is kept.", isError: true, in: sessionId)
            } else {
                if globalCommentDraft?.serial == d.serial { globalCommentDraft = nil }
                review.say("Comment posted on GitHub", in: sessionId)
            }
        }
    }

    private func openDraft(toGitHub: Bool = false) {
        guard !contextLoading else { return }
        // On a GitHub thread, "comment here" means reply to it.
        if anchor == nil, case .thread(let id)? = cursor {
            openReply(id)
            return
        }
        // On a comment, "comment here" means edit that one — the plugin's `openDraft`.
        if anchor == nil, case .comment(let id)? = cursor,
           let c = allComments.first(where: { $0.id == id }) {
            beginEdit(c)
            return
        }
        guard let rf = rendered, let path = selectedPath else { return }
        let list = items
        let positions = Dictionary(uniqueKeysWithValues: list.enumerated().map { ($1, $0) })
        var rows = selectedRows(list, positions: positions)
        if rows.isEmpty, case .row(let i)? = cursor { rows = [i] }
        guard let lo = rows.min(), let hi = rows.max(),
              makeReviewComment(path: path, rows: rf.rows, from: lo, to: hi, text: "") != nil else {
            review.say("move onto a code line to comment", isError: true, in: sessionId)
            return
        }
        // The editor goes under the last CODE line of the range, where the comment
        // will render once saved.
        if toGitHub, fullContext, let file {
            let originalKeys = Set(reviewRows(for: file).compactMap { $0.line.map(reviewLineKey) })
            guard (lo...hi).allSatisfy({ i in
                rf.rows[i].line.map { originalKeys.contains(reviewLineKey($0)) } ?? true
            }) else {
                review.say("GitHub comments must be on lines in the PR diff. Use gcc to comment for the agent on expanded context.",
                           isError: true, in: sessionId)
                return
            }
        }
        let last = (lo...hi).last { rf.rows[$0].line != nil } ?? hi
        draftSerial &+= 1
        draft = Draft(serial: draftSerial, from: lo, to: last, editId: nil, text: "", toGitHub: toGitHub)
        parser.reset()
    }

    private func openGeneralDraft(editing c: ReviewComment? = nil) {
        if draft != nil { saveDraft() }
        draftSerial &+= 1
        generalDraft = GlobalCommentDraft(serial: draftSerial, text: c?.text ?? "", editId: c?.id)
        parser.reset()
    }

    private func saveGeneralDraft(explicitlySubmitted: Bool = false) {
        guard let d = generalDraft else { return }
        generalDraft = nil
        let text = d.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = d.editId {
            review.edit(id, text: text, in: sessionId, explicitlySubmitted: explicitlySubmitted)
            return
        }
        guard !text.isEmpty else { return }
        review.add(.general(text), to: sessionId)
        let n = allComments.count
        review.say("\(n) comment\(n == 1 ? "" : "s") staged — s sends", in: sessionId)
    }

    private func beginEdit(_ c: ReviewComment) {
        guard !contextLoading, let rf = rendered else { return }
        let at = reviewRowIndex(forKey: c.endKey, in: rf.rows) ?? 0
        draftSerial &+= 1
        draft = Draft(serial: draftSerial, from: at, to: at, editId: c.id, text: c.text,
                      toGitHub: c.isForGitHub)
        anchor = nil
        parser.reset()
    }

    private func saveDraft(explicitlySubmitted: Bool = false) {
        guard let d = draft else { return }
        let text = d.text.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { draft = nil; anchor = nil }
        if let id = d.editId {
            review.edit(id, text: text, in: sessionId, explicitlySubmitted: explicitlySubmitted)
            if explicitlySubmitted && text.isEmpty { cursor = .row(d.to) }
            return
        }
        guard !text.isEmpty else { return }
        guard let rf = rendered, let path = selectedPath,
              var c = makeReviewComment(path: path, rows: rf.rows, from: d.from, to: d.to, text: text)
        else { return }
        if d.toGitHub { c.forGitHub = true }
        review.add(c, to: sessionId)
        cursor = .row(d.to)
        let n = allComments.count
        review.say("\(n) comment\(n == 1 ? "" : "s") staged — s sends", in: sessionId)
    }

    private var hasDraftText: Bool {
        !(draft?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// s, ␣w or the Send button: a comment still being typed is saved first, so ⌘⏎
    /// from the editor sends it along with the rest.
    private func sendReview() {
        if draft != nil { saveDraft(explicitlySubmitted: true) }
        if generalDraft != nil { saveGeneralDraft(explicitlySubmitted: true) }
        model.sendDiffReview(sessionId)
        keyToken &+= 1
    }

    // MARK: - GitHub threads

    private func toggleThread(_ id: String) {
        if expandedThreads.remove(id) == nil { expandedThreads.insert(id) }
    }

    private func openReply(_ id: String) {
        guard let t = thread(id), t.comments.first?.databaseId != nil else {
            review.say("GitHub gave this thread no reply target — reply on github.com", isError: true, in: sessionId)
            return
        }
        // Replying opens a folded (resolved) thread so you see what you answer.
        expandedThreads.insert(id)
        replySerial &+= 1
        reply = ThreadReply(threadId: id, serial: replySerial)
    }

    private func cancelReply() {
        reply = nil
    }

    private func submitReply() {
        guard let r = reply, let target = prTarget, let t = thread(r.threadId),
              let root = t.comments.first?.databaseId, !threadBusy.contains(r.threadId) else { return }
        let body = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        threadBusy.insert(r.threadId)
        Task {
            // GitHub threads replies under the thread's first comment.
            let error = await model.github.postReply(cwd: target.cwd, pr: target.pr,
                                                     replyTargetId: root, body: body)
            threadBusy.remove(r.threadId)
            if let error {
                review.say("Reply not posted: \(error). Your text is kept.", isError: true, in: sessionId)
            } else {
                if reply?.threadId == r.threadId { reply = nil }
                review.say("Reply posted on GitHub", in: sessionId)
            }
        }
    }

    private func setResolved(_ t: PrReviewThread, _ resolved: Bool) {
        guard let target = prTarget, !threadBusy.contains(t.id) else { return }
        threadBusy.insert(t.id)
        Task {
            let error = await model.github.setThreadResolved(cwd: target.cwd, pr: target.pr,
                                                             threadId: t.id, resolved: resolved)
            threadBusy.remove(t.id)
            if let error {
                review.say(error, isError: true, in: sessionId)
            } else {
                if resolved { expandedThreads.remove(t.id) }
                review.say(resolved ? "Thread resolved on GitHub" : "Thread reopened on GitHub", in: sessionId)
            }
        }
    }

    private func cancelDraft() {
        draft = nil
        anchor = nil
    }

    private func deleteComment(_ id: String) {
        review.delete(id, in: sessionId)
        if cursor == .comment(id), let rf = rendered,
           let c = allComments.first(where: { $0.id == id }) {
            cursor = reviewRowIndex(forKey: c.endKey, in: rf.rows).map(Item.row)
        }
        keyToken &+= 1
    }

    private func deleteUnderCursor(_ list: [Item], at: Int) {
        if case .comment(let id)? = cursor {
            // Land on the line the comment hung from.
            let above = list[..<at].last { if case .row = $0 { return true } else { return false } }
            review.delete(id, in: sessionId)
            cursor = above
            return
        }
        guard case .row(let i)? = cursor, let rf = rendered, let line = rf.rows[i].line,
              let c = fileComments.last(where: { $0.endKey == reviewLineKey(line) }) else {
            review.say("no comment on this line", isError: true, in: sessionId)
            return
        }
        review.delete(c.id, in: sessionId)
    }

    // MARK: - Status styling

    private func statusLetter(_ s: FileStatus) -> String {
        switch s {
        case .modified: return "M"
        case .added: return "A"
        case .deleted: return "D"
        case .renamed: return "R"
        case .untracked: return "U"
        }
    }

    private func statusColor(_ s: FileStatus) -> Color {
        switch s {
        case .modified: return .orange
        case .added, .untracked: return VimSyntaxPalette.diffAdd
        case .deleted: return VimSyntaxPalette.diffRemove
        case .renamed: return .blue
        }
    }
}

// MARK: - Render model

/// One file's review rows with their highlighted text, computed off-main. Equality is
/// a generation stamp, like `RenderedFileDiff`.
struct RenderedReviewFile: Equatable, Sendable {
    let generation: Int
    let path: String
    let rows: [ReviewRow]
    /// Index-aligned with `rows`: syntax colours + intraline washes for code lines,
    /// the plain text of headers and notes.
    let text: [AttributedString]

    static func == (a: Self, b: Self) -> Bool { a.generation == b.generation }

    /// Pure — safe to run in `Task.detached`.
    static func compute(_ file: DiffFile, generation: Int, expandedRows: [ReviewRow]? = nil) -> RenderedReviewFile {
        let rows = reviewRows(for: file)
        // `RenderedFileDiff` already has the Changes panel's highlighting (syntax,
        // marker tint, word-level intraline); its lines are ours in the same order.
        let highlighted = RenderedFileDiff.compute(diff: file.diff, path: file.path, generation: 0).rendered
        var k = 0
        let text = rows.map { row -> AttributedString in
            switch row {
            case .hunk(let header): return AttributedString(header)
            case .note(let note): return AttributedString(note)
            case .line(let line):
                defer { k += 1 }
                guard k < highlighted.count else { return AttributedString(line.text) }
                // Drop the leading +/-/space marker: the row draws its own column.
                var s = highlighted[k]
                if !s.characters.isEmpty {
                    s.removeSubrange(s.startIndex..<s.index(afterCharacter: s.startIndex))
                }
                return s
            }
        }
        if let expandedRows {
            let byKey = Dictionary(rows.enumerated().compactMap { i, row in
                row.line.map { (reviewLineKey($0), text[i]) }
            }, uniquingKeysWith: { first, _ in first })
            let expandedText = expandedRows.map { row -> AttributedString in
                switch row {
                case .line(let line):
                    if let known = byKey[reviewLineKey(line)], String(known.characters) == line.text {
                        return known
                    }
                    return VimSyntaxPalette.attributed(line.text, tokens: highlightLine(line.text, path: file.path))
                case .hunk(let header): return AttributedString(header)
                case .note(let note): return AttributedString(note)
                }
            }
            return RenderedReviewFile(generation: generation, path: file.path, rows: expandedRows, text: expandedText)
        }
        return RenderedReviewFile(generation: generation, path: file.path, rows: rows, text: text)
    }
}

/// Row frames in the diff's coordinate space, for hit-testing a drag. A reference
/// type on purpose: frames change on every scroll, and recording them must not
/// re-render the panel.
@MainActor
final class RowFrameStore {
    private var frames: [Int: CGRect] = [:]

    func set(_ row: Int, _ frame: CGRect) { frames[row] = frame }
    func reset() { frames = [:] }

    /// The row under `point`, else the nearest one by height (a drag past the ends or
    /// over a comment box).
    func row(at point: CGPoint) -> Int? {
        if let hit = frames.first(where: { $0.value.minY <= point.y && point.y < $0.value.maxY }) {
            return hit.key
        }
        return frames.min { abs($0.value.midY - point.y) < abs($1.value.midY - point.y) }?.key
    }
}

// MARK: - Rows

/// One diff row: old and new line numbers, a ● when a comment hangs from it, the
/// +/- marker and the highlighted code. Equatable on what changes its look, so a
/// cursor move redraws two rows, not the file.
private struct ReviewRowView: View, Equatable {
    let generation: Int
    let index: Int
    let row: ReviewRow
    let text: AttributedString
    let isCursor: Bool
    let column: Int
    let isSelected: Bool
    let hasComment: Bool
    /// The search pattern this row matches, highlighted in its text; nil when none.
    let highlight: String?

    static let matchColor = Color.yellow.opacity(0.38)

    /// Where code starts — comment boxes and the editor line up with it.
    static let codeInset: CGFloat = 4 + 44 + 44 + 14 + 14

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.generation == b.generation && a.index == b.index && a.isCursor == b.isCursor
            && a.isSelected == b.isSelected && a.hasComment == b.hasComment && a.highlight == b.highlight
            && (!a.isCursor || a.column == b.column)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            switch row {
            case .hunk:
                Text(text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Color.accentColor.opacity(0.8))
                    .padding(.leading, 88 + 28)
                    .padding(.vertical, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .note:
                Text(text)
                    .font(.system(size: 11)).italic()
                    .foregroundStyle(.secondary)
                    .padding(.leading, 88 + 28)
                    .padding(.vertical, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .line(let line):
                number(line.oldLine)
                number(line.newLine)
                Text(hasComment ? "●" : " ")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 14)
                Text(marker(line.kind))
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(markerColor(line.kind))
                    .frame(width: 14, alignment: .leading)
                Text(codeText)
                    .font(.system(size: 12.5, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // The cursor bar is an overlay, not an HStack child: a Rectangle has no text
        // baseline, so under .firstTextBaseline its bottom sat on the code's first
        // baseline and, on a wrapped row, it rose a line above the code, pushing the
        // code's second line down over the next row.
        .padding(.leading, 4)
        .frame(minHeight: 18)
        .background(background)
        .overlay(alignment: .leading) {
            Rectangle().fill(isCursor ? Color.accentColor : Color.clear).frame(width: 3)
        }
        .overlay(isSelected ? Color.accentColor.opacity(0.20) : Color.clear)
        .overlay(isCursor ? Color.appHairline(0.07) : Color.clear)
    }

    private var codeText: AttributedString {
        var code = highlight.map {
            reviewHighlighted(text, reviewSmartcaseRanges($0, in: String(text.characters)), background: Self.matchColor)
        } ?? text
        if isCursor, !code.characters.isEmpty {
            let at = min(max(0, column), code.characters.count - 1)
            code = reviewHighlighted(code, [at..<(at + 1)], foreground: Color.appSurface, background: .accentColor)
        }
        return code
    }

    private func number(_ n: Int?) -> some View {
        Text(n.map(String.init) ?? "")
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.tertiary)
            .frame(width: 40, alignment: .trailing)
            .padding(.trailing, 4)
    }

    private var background: Color {
        switch row {
        case .hunk: return Color.appBand
        case .note: return .clear
        case .line(let l):
            switch l.kind {
            case .insert: return Color.green.opacity(0.11)
            case .delete: return Color.red.opacity(0.11)
            case .context: return .clear
            }
        }
    }

    private func marker(_ kind: DiffLine.Kind) -> String {
        switch kind {
        case .insert: return "+"
        case .delete: return "-"
        case .context: return " "
        }
    }

    private func markerColor(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .insert: return VimSyntaxPalette.diffAdd
        case .delete: return VimSyntaxPalette.diffRemove
        case .context: return .secondary
        }
    }
}

/// A staged comment, inline under the line it ends on: a rounded box with where it
/// points and what it says.
private struct ReviewCommentBox: View {
    let comment: ReviewComment
    var contentInset: CGFloat = ReviewRowView.codeInset
    let isCursor: Bool
    /// Its line has left the diff (it is still sent).
    let isOrphan: Bool
    let onSelect: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: comment.isForGitHub ? "arrow.triangle.pull" : "text.bubble.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(comment.isForGitHub ? Color.purple : Color.accentColor)
                    if comment.isForGitHub {
                        Text("GitHub · pending").font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.purple)
                    }
                    Text(comment.location)
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    if isOrphan {
                        Text("line no longer in the diff").font(.system(size: 10)).foregroundStyle(.orange)
                    }
                }
                Text(comment.text)
                    .font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: onEdit) { Image(systemName: "pencil").font(.system(size: 10)) }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .help("Edit (⏎)")
                .clickCursor()
            Button(action: onDelete) { Image(systemName: "xmark").font(.system(size: 10)) }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .help("Delete (dd)")
                .clickCursor()
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.appPanelElevated))
        .overlay(RoundedRectangle(cornerRadius: 6)
            .stroke(isCursor ? Color.accentColor : Color.appHairline(0.15), lineWidth: isCursor ? 1.5 : 1))
        .padding(.leading, contentInset)
        .padding(.trailing, 16)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onEdit)
        .onTapGesture(perform: onSelect)
    }
}

private struct PrGlobalCommentBox: View {
    let comment: PrGlobalComment

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 10)).foregroundStyle(.purple)
                Text("@\(comment.author)").font(.system(size: 11, weight: .semibold))
                if let kindLabel {
                    Text(kindLabel)
                        .font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.12)))
                }
                if let at = comment.createdAt {
                    Text(relativeTime(at)).font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 4)
                if let url = URL(string: comment.url) {
                    Button { NSWorkspace.shared.open(url) } label: {
                        Image(systemName: "arrow.up.right.square").font(.system(size: 10))
                    }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help("Open on github.com")
                    .clickCursor()
                }
            }
            CommentMarkdown(text: comment.body)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.appPanelElevated))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.appHairline(0.15)))
    }

    private var icon: String {
        switch comment.kind {
        case .comment: return "text.bubble.fill"
        case .review: return "arrow.triangle.pull"
        }
    }

    private var kindLabel: String? {
        guard case .review(let state) = comment.kind else { return nil }
        let label = state.replacingOccurrences(of: "_", with: " ").lowercased()
        return label.isEmpty ? "review" : label
    }
}

/// The row a GitHub thread hangs under: its `line` on the new side, or for a thread
/// on a removed line, the old side. Nil for an outdated thread (its line is from an
/// older push) or a line this diff does not show.
private func githubThreadRow(_ t: PrReviewThread, in rows: [ReviewRow]) -> Int? {
    guard !t.isOutdated, let n = t.line else { return nil }
    return rows.firstIndex { $0.line.map { $0.kind != .delete && $0.newLine == n } ?? false }
        ?? rows.firstIndex { $0.line.map { $0.kind == .delete && $0.oldLine == n } ?? false }
}

/// A GitHub review thread, inline under its line: every comment in it, with Reply
/// and Resolve. A resolved thread folds to its first line until opened.
private struct GitHubThreadBox: View {
    let thread: PrReviewThread
    var contentInset: CGFloat = ReviewRowView.codeInset
    let isCursor: Bool
    let expanded: Bool
    let busy: Bool
    let canReply: Bool
    let onSelect: () -> Void
    let onToggle: () -> Void
    let onReply: () -> Void
    let onResolve: () -> Void

    private var folded: Bool { thread.isResolved && !expanded }
    private var location: String { thread.line.map { "\(thread.path):\($0)" } ?? thread.path }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "bubble.left.and.bubble.right.fill").font(.system(size: 9))
                    .foregroundStyle(.purple)
                Text(location)
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.head)
                if thread.isResolved { chip("resolved", .green) }
                if thread.isOutdated { chip("outdated", .orange) }
                if folded, let first = thread.comments.first {
                    Text("@\(first.author): \(firstLine(first.body))")
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    if thread.comments.count > 1 {
                        Text("+\(thread.comments.count - 1)").font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: 4)
                if busy { ProgressView().controlSize(.mini) }
                if thread.isResolved {
                    Button(folded ? "Show" : "Fold", action: onToggle)
                        .buttonStyle(.borderless).font(.system(size: 10)).clickCursor()
                }
                if canReply {
                    Button("Reply", action: onReply)
                        .buttonStyle(.borderless).font(.system(size: 10)).clickCursor()
                        .help("Reply on GitHub (⏎ or gcc on the thread)")
                }
                Button(thread.isResolved ? "Unresolve" : "Resolve", action: onResolve)
                    .buttonStyle(.borderless).font(.system(size: 10)).clickCursor()
                    .disabled(busy)
                if let url = thread.comments.first.flatMap({ URL(string: $0.url) }) {
                    Button { NSWorkspace.shared.open(url) } label: {
                        Image(systemName: "arrow.up.right.square").font(.system(size: 10))
                    }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help("Open the thread on github.com")
                    .clickCursor()
                }
            }
            if !folded {
                ForEach(thread.comments) { c in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("@\(c.author)").font(.system(size: 11, weight: .semibold))
                            if let ms = c.createdAt {
                                Text(relativeTime(ms)).font(.system(size: 10)).foregroundStyle(.tertiary)
                            }
                        }
                        CommentMarkdown(text: c.body)
                    }
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.appPanelElevated))
        .overlay(RoundedRectangle(cornerRadius: 6)
            .stroke(isCursor ? Color.accentColor : Color.purple.opacity(0.35), lineWidth: isCursor ? 1.5 : 1))
        .opacity(thread.isResolved && !isCursor ? 0.75 : 1)
        .padding(.leading, contentInset)
        .padding(.trailing, 16)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }

    private func chip(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.16)))
    }

    private func firstLine(_ body: String) -> String {
        body.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }
}

// MARK: - Highlighting

/// `text` with the character-offset `ranges` coloured — a match in a diff row or a
/// picker result.
private func reviewHighlighted(_ text: AttributedString, _ ranges: [Range<Int>],
                               foreground: Color? = nil, background: Color? = nil) -> AttributedString {
    var out = text
    let chars = out.characters
    for r in ranges where r.lowerBound >= 0 {
        guard let lo = chars.index(chars.startIndex, offsetBy: r.lowerBound, limitedBy: chars.endIndex),
              let hi = chars.index(lo, offsetBy: r.count, limitedBy: chars.endIndex) else { continue }
        if let foreground {
            out[lo..<hi].foregroundColor = foreground
            out[lo..<hi].inlinePresentationIntent = .stronglyEmphasized
        }
        if let background { out[lo..<hi].backgroundColor = background }
    }
    return out
}

private func reviewHighlighted(_ text: String, _ ranges: [Range<Int>],
                               foreground: Color? = nil, background: Color? = nil) -> AttributedString {
    reviewHighlighted(AttributedString(text), ranges, foreground: foreground, background: background)
}

private extension View {
    /// A finder result row; the current one is tinted and barred like the tree cursor.
    func pickerRow(isCurrent: Bool) -> some View {
        padding(.horizontal, 10).padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isCurrent ? Color.appSelection : Color.clear)
            .overlay(alignment: .leading) {
                if isCurrent { Rectangle().fill(Color.accentColor).frame(width: 2) }
            }
            .contentShape(Rectangle())
    }
}

// MARK: - AppKit bridges

/// The panel's keyboard: an invisible first responder that turns key-downs into
/// `ReviewKey`s. AppKit rather than `.onKeyPress` so ⌃D/⌃H and friends arrive as
/// themselves, and so the window key monitor can recognise it and stand aside.
struct ReviewKeyCatcher: NSViewRepresentable {
    /// A change takes first responder.
    let token: Int
    /// False while an editor or the Oracle overlay owns the keyboard.
    let enabled: Bool
    let onKey: (ReviewKey) -> Bool

    final class Coordinator { var token: Int? }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ReviewKeyCatcherView { ReviewKeyCatcherView() }

    func updateNSView(_ view: ReviewKeyCatcherView, context: Context) {
        view.onKey = onKey
        view.enabled = enabled
        guard enabled else {
            // Reopening the review must restore focus even if its token is unchanged.
            context.coordinator.token = nil
            return
        }
        guard context.coordinator.token != token else { return }
        context.coordinator.token = token
        DispatchQueue.main.async { [weak view] in
            guard let view, view.enabled, let window = view.window else { return }
            window.makeFirstResponder(view)
        }
    }
}

final class ReviewKeyCatcherView: NSView {
    var enabled = true
    var onKey: ((ReviewKey) -> Bool)?

    /// Catchers currently in a window — at most one per window, since the panel is.
    private static let all = NSHashTable<ReviewKeyCatcherView>.weakObjects()

    /// The open review panel's catcher in `window`, if it has one.
    static func mounted(in window: NSWindow) -> ReviewKeyCatcherView? {
        all.allObjects.first { $0.window === window && $0.enabled }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { Self.all.add(self) } else { Self.all.remove(self) }
    }

    override var acceptsFirstResponder: Bool { enabled }

    override func keyDown(with event: NSEvent) {
        guard enabled else { super.keyDown(with: event); return }
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        // ⌘/⌥ combos are the menus' and the system's.
        guard !mods.contains(.command), !mods.contains(.option) else {
            super.keyDown(with: event)
            return
        }
        if event.keyCode == 53 && event.isARepeat { return }
        guard let key = Self.reviewKey(event, control: mods.contains(.control)) else { return }
        _ = onKey?(key)
    }

    static func reviewKey(_ event: NSEvent, control: Bool) -> ReviewKey? {
        switch event.keyCode {
        case 53: return .escape
        case 36, 76: return .enter
        case 125: return .down
        case 126: return .up
        case 123: return .left
        case 124: return .right
        case 116: return .pageUp
        case 121: return .pageDown
        case 115: return .home
        case 119: return .end
        default: break
        }
        if control {
            guard let c = event.charactersIgnoringModifiers?.lowercased().first else { return nil }
            return .ctrl(c)
        }
        guard let c = event.characters?.first else { return nil }
        return .char(c)
    }
}

/// The comment editor: a plain NSTextView where Enter saves, ⌘Enter saves and sends,
/// ⇧Enter (or ⌥Enter) is a newline and Esc cancels. Takes focus as soon as it is on screen.
private struct ReviewDraftEditor: NSViewRepresentable {
    @Binding var text: String
    /// A change takes the keyboard. SwiftUI may reuse this view for the next draft,
    /// so "focus when first made" is not enough.
    let focusToken: Int
    let onSubmit: () -> Void
    /// ⌘⏎: save and send the whole review.
    let onSend: () -> Void
    let onCancel: () -> Void

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ReviewDraftEditor
        var focusedToken: Int?
        init(_ parent: ReviewDraftEditor) { self.parent = parent }

        func textDidChange(_ note: Notification) {
            guard let view = note.object as? NSTextView else { return }
            parent.text = view.string
        }

        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                let flags = NSApp.currentEvent?.modifierFlags ?? []
                if flags.contains(.command) {
                    parent.onSend()
                } else if flags.contains(.shift) || flags.contains(.option) {
                    view.insertNewlineIgnoringFieldEditor(nil)
                } else {
                    parent.onSubmit()
                }
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        let view = NSTextView(frame: .zero)
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        scroll.documentView = view
        view.delegate = context.coordinator
        view.font = .systemFont(ofSize: 12)
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 4, height: 4)
        view.string = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView else { return }
        if view.string != text { view.string = text }
        if context.coordinator.focusedToken != focusToken {
            context.coordinator.focusedToken = focusToken
            Self.focus(view, attempts: 20)
        }
    }

    /// Make `view` first responder once it is in a window — a LazyVStack can mount it
    /// a pass or two after it is made.
    private static func focus(_ view: NSTextView, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(attempts == 20 ? 0 : 50)) { [weak view] in
            guard let view else { return }
            if let window = view.window {
                window.makeFirstResponder(view)
                view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
            } else if attempts > 0 {
                focus(view, attempts: attempts - 1)
            }
        }
    }
}

/// A finder's query field (and `/`'s): ⏎ accepts, Esc cancels, ↑↓ ⌃N/⌃P Tab/⇧Tab move
/// the picker, and Backspace on an empty query cancels, as in the plugin. Takes the
/// keyboard whenever `focusToken` changes; the panel's catcher takes it back on close.
private struct ReviewPromptField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusToken: Int
    let onSubmit: () -> Void
    let onCancel: () -> Void
    let onMove: (Int) -> Void

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ReviewPromptField
        var focusedToken: Int?
        init(_ parent: ReviewPromptField) { self.parent = parent }

        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
            // ⌃N / ⌃P arrive as these through the standard key bindings.
            case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertTab(_:)):
                parent.onMove(1)
            case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.insertBacktab(_:)):
                parent.onMove(-1)
            case #selector(NSResponder.deleteBackward(_:)) where textView.string.isEmpty:
                parent.onCancel()
            default:
                return false
            }
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        field.placeholderString = placeholder
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        field.placeholderString = placeholder
        if context.coordinator.focusedToken != focusToken {
            context.coordinator.focusedToken = focusToken
            Self.focus(field, attempts: 20)
        }
    }

    /// Make `field` first responder once it is in a window, as `ReviewDraftEditor` does.
    private static func focus(_ field: NSTextField, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(attempts == 20 ? 0 : 50)) { [weak field] in
            guard let field else { return }
            if let window = field.window {
                window.makeFirstResponder(field)
            } else if attempts > 0 {
                focus(field, attempts: attempts - 1)
            }
        }
    }
}
