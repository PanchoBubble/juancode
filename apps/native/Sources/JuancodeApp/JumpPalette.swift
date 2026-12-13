import SwiftUI
import JuancodeCore
import JuancodeServices
import JuancodeDesktop

// MARK: - Session jump palette (juancode-dr0)
//
// A ⌘K fuzzy jump palette over every session (worktree sessions included): type to
// filter across title / folder / branch, rows show the live agent-state glyph the
// sidebar rows use, needs-attention sessions sort first (see JumpPalette.swift in
// JuancodeCore for the pure ranking), Return switches to the highlighted session.
// Distinct from the sidebar filter's body search — this jumps between
// sessions, it doesn't search inside them.
//
// It is also the map's search (juancode-l4im.63): chains, PRs and sessions kept off
// the field join the rows (`MapFind.paletteHits`), and a pick made on Agents at work
// travels there on the map instead of leaving it.

/// A palette row: a session, or one of the map's hits.
private enum JumpRow: Identifiable {
    case session(SessionMeta)
    case hit(MapFind.Hit)

    var id: String {
        switch self {
        case let .session(meta): "row:\(meta.id)"
        case let .hit(hit): hit.id
        }
    }
}

/// Presented as a sheet from `RootView`, toggled by `model.showingJumpPalette` (⌘K).
struct JumpPaletteView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var searchFocused: Bool

    /// Same population as the sidebar — literally: `sidebarUniverse` is where the
    /// own + discovered merge and its one-row-per-id rule live, which this needs as
    /// much as the sidebar does (the id→meta lookup below traps on a duplicate key).
    /// Here it is narrowed to the workspace, minus the pinned Oracle session and
    /// (always) the archived ones.
    private var visibleSessions: [SessionMeta] {
        model.sidebarUniverse.filter { meta in
            meta.cwd != OraclePaths.controlDir
                && Config.isUnderWorkspaceRoot(meta.cwd)
                && !meta.archived
        }
    }

    /// Ranked, filtered candidates — the pure core does the ordering; the query is
    /// matched against the title (double weight) and a folder/branch/path haystack,
    /// so typing a project or branch name surfaces its sessions.
    private var sessionResults: [SessionMeta] {
        let sessions = visibleSessions
        let byId = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        let candidates = sessions.map { meta in
            JumpCandidate(
                id: meta.id,
                title: meta.title,
                subtitle: "\(folderHint(meta)) \(meta.cwd)",
                key: SessionSortKey(
                    attention: sessionAttention(
                        live: model.isLive(meta.id),
                        activity: model.activity(meta.id),
                        unseenDone: model.unseenCompletions.contains(meta.id)),
                    updatedAt: meta.updatedAt,
                    createdAt: meta.createdAt))
        }
        return jumpResults(candidates, query: query).compactMap { byId[$0.id] }
    }

    /// Every PR the map's PRs panel lists: the viewer queue, then watched PRs outside it.
    private var prs: [(id: String, number: Int, title: String)] {
        var seen = Set<String>()
        return (model.viewerPrs.rows + model.trackedList.map(\.asViewerPr))
            .filter { seen.insert($0.id.lowercased()).inserted }
            .map { (id: $0.id, number: $0.pr.number, title: $0.pr.title) }
    }

    /// On the map its hits lead and stand in for their sessions' rows; elsewhere chains and
    /// PRs follow the sessions.
    private var results: [JumpRow] {
        let onMap = model.showingAgentMap
        let hits = MapFind.paletteHits(query, map: model.agentMap, prs: prs, onMap: onMap)
        let covered = Set(hits.compactMap(\.sessionId))
        let sessions = sessionResults.filter { !covered.contains($0.id) }.map(JumpRow.session)
        let found = hits.map(JumpRow.hit)
        return onMap ? found + sessions : sessions + found
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if results.isEmpty {
                noMatches
            } else {
                list
            }
            Divider()
            footer
        }
        .frame(width: 560, height: 460)
        // Keyboard-drive the list while the search field holds focus.
        .onKeyPress(.downArrow) { move(1); return .handled }
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onKeyPress(.return) { activateSelection(); return .handled }
        .onChange(of: query) { _, _ in selectedIndex = 0 }
        .onAppear { searchFocused = true }
    }

    // MARK: header / search

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.right.circle").font(.system(size: 12)).foregroundStyle(.secondary)
            TextField("Jump to a session, chain, PR or folder…", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .focused($searchFocused)
                .onSubmit { activateSelection() }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { idx, item in
                        row(item, selected: idx == selectedIndex)
                            .id(idx)
                            .onTapGesture { selectedIndex = idx; activateSelection() }
                    }
                }
            }
            .onChange(of: selectedIndex) { _, i in
                withAnimation(.easeOut(duration: 0.1)) { proxy.scrollTo(i, anchor: .center) }
            }
        }
    }

    @ViewBuilder
    private func row(_ item: JumpRow, selected: Bool) -> some View {
        switch item {
        case let .session(meta): sessionRow(meta, selected: selected)
        case let .hit(hit): hitRow(hit, selected: selected)
        }
    }

    private func hitRow(_ hit: MapFind.Hit, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Text(hit.kind)
                .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)
            Text(hit.label).font(.system(size: 13, weight: .medium)).lineLimit(1)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Color.accentColor.opacity(0.18) : Color.clear)
        .contentShape(Rectangle())
        .pointerCursor()
    }

    private func sessionRow(_ meta: SessionMeta, selected: Bool) -> some View {
        HStack(spacing: 10) {
            SessionStateGlyph(
                live: model.isLive(meta.id),
                activity: model.activity(meta.id),
                unseenDone: model.unseenCompletions.contains(meta.id),
                unread: model.unreadSessions.contains(meta.id))
            VStack(alignment: .leading, spacing: 2) {
                Text(meta.title.isEmpty ? "Untitled" : meta.title)
                    .font(.system(size: 13, weight: .medium)).lineLimit(1)
                HStack(spacing: 3) {
                    if meta.worktreePath != nil {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                    Text(folderHint(meta))
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if model.isExternal(meta.id) {
                Text("terminal")
                    .font(.system(size: 9, weight: .medium))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.15))
                    .clipShape(Capsule())
                    .foregroundStyle(.secondary)
                    .help("From your terminal — Return resumes it in juancode")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Color.accentColor.opacity(0.18) : Color.clear)
        .contentShape(Rectangle())
        .pointerCursor()
    }

    /// Folder/worktree hint under the title: the owning project's name, plus the
    /// worktree branch (or worktree dir until the branch loads) for worktree rows.
    private func folderHint(_ meta: SessionMeta) -> String {
        let project = model.worktreeRepoRoots[meta.cwd] ?? projectCwd(for: meta.cwd)
        let name = (project as NSString).lastPathComponent
        guard meta.worktreePath != nil else { return name }
        let branch = model.folderGitState(meta.cwd)?.branch
            ?? (meta.cwd as NSString).lastPathComponent
        return "\(name) · \(branch)"
    }

    private var footer: some View {
        HStack(spacing: 16) {
            PaletteKeyHint(key: "↑↓", label: "Navigate")
            PaletteKeyHint(key: "return", label: "Open")
            Spacer()
            Button("Close") { dismiss() }.clickCursor()
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .font(.system(size: 11))
    }

    private var noMatches: some View {
        VStack(spacing: 6) {
            Spacer()
            Text(query.isEmpty ? "No sessions yet." : "Nothing matches \"\(query)\".")
                .foregroundStyle(.secondary).font(.system(size: 12))
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: actions

    private func move(_ delta: Int) {
        guard !results.isEmpty else { return }
        selectedIndex = max(0, min(results.count - 1, selectedIndex + delta))
    }

    private func activateSelection() {
        let rows = results
        guard rows.indices.contains(selectedIndex) else { return }
        let meta: SessionMeta
        switch rows[selectedIndex] {
        case let .hit(hit):
            // Opens the map first when it is closed (a chain or PR picked from anywhere).
            model.agentMap(.go(hit))
            dismiss()
            return
        case let .session(m): meta = m
        }
        // On the map a session with a pebble is travelled to, keeping the map.
        if model.showingAgentMap, let s = model.agentMap.sessions.first(where: { $0.id == meta.id }) {
            model.agentMap(.go(.session(id: s.id, title: s.title)))
            dismiss()
            return
        }
        if model.isExternal(meta.id) {
            model.importExternalSession(meta.id)
        } else {
            // Selecting a pooled session just flips its keep-alive pane visible
            // (juancode-073); no remount, no replay.
            model.selection = meta.id
        }
        model.flashFocusRim() // flash the landed pane's rim (juancode-vz1)
        dismiss()
    }
}

/// Small keycap + label pair for a palette footer — shared palette chrome, used by
/// the jump palette and the prompt-template palette.
struct PaletteKeyHint: View {
    let key: String
    let label: String

    var body: some View {
        HStack(spacing: 5) {
            Text(key)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Color.secondary.opacity(0.18)).clipShape(RoundedRectangle(cornerRadius: 4))
            Text(label).foregroundStyle(.secondary)
        }
    }
}
