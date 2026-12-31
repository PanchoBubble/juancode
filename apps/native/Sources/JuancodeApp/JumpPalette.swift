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
    case workspace(WorkspaceJumpItem)

    var id: String {
        switch self {
        case let .session(meta): "row:\(meta.id)"
        case let .hit(hit): hit.id
        case let .workspace(item): item.id
        }
    }
}

private struct WorkspaceJumpItem: Identifiable {
    enum Destination {
        case view(MapPanelTab), map, tool(ShortcutAction), ticket(String, String), design(String, String)
        case architectureDoc(String, String)
    }
    var id: String
    var title: String
    var detail: String
    var icon: String
    var destination: Destination
}

/// Presented as a sheet from `RootView`, toggled by `model.showingJumpPalette` (⌘K).
struct JumpPaletteView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(OracleModel.self) private var oracle

    @State private var query = ""
    @State private var selectedIndex = 0
    @State private var activated = false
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

    /// Static views, tools, tickets and designs searched alongside chains and sessions.
    private var workspaceResults: [WorkspaceJumpItem] {
        var items: [WorkspaceJumpItem] = [
            .init(id: "view:designs", title: "Designs", detail: "Browse design files", icon: "square.grid.2x2", destination: .view(.designs)),
            .init(id: "view:architecture", title: "Architecture", detail: "Project diagrams", icon: "flowchart", destination: .view(.architecture)),
            .init(id: "view:tickets", title: "Tickets", detail: "Browse by epic", icon: "ticket", destination: .view(.tickets)),
            .init(id: "view:map", title: "Map", detail: "Agents at work", icon: "point.3.connected.trianglepath.dotted", destination: .map),
            .init(id: "view:prs", title: "PRs", detail: "Pull requests", icon: "arrow.triangle.branch", destination: .view(.prs)),
            .init(id: "view:assistant", title: "Assistant", detail: "Daily brief", icon: "sparkles", destination: .view(.assistant)),
        ]
        let tools: [ShortcutAction] = [.newSessionSheet, .quickWorkspaceInput, .quickOpen, .promptTemplates,
            .sessionTemplates, .oracle, .openEditor, .toggleChanges]
        items += tools.map { .init(id: "tool:" + $0.rawValue, title: $0.title, detail: "Tool", icon: "wrench.and.screwdriver", destination: .tool($0)) }
        for (project, result) in model.beadsByCwd {
            items += result.issues.map {
                .init(id: "ticket:\(project):\($0.id)", title: "\($0.id)  \($0.title)",
                      detail: project, icon: "ticket", destination: .ticket(project, $0.id))
            }
        }
        for (project, docs) in model.designs.docs {
            items += docs.map {
                .init(id: "design:" + $0.path, title: $0.name, detail: project, icon: "doc.richtext",
                      destination: .design(project, $0.path))
            }
        }
        for (project, docs) in model.designs.architectureDocs {
            items += docs.map {
                .init(id: "architecture:" + $0.path, title: $0.name, detail: project, icon: "flowchart",
                      destination: .architectureDoc(project, $0.path))
            }
        }
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return Array(items.lazy.filter { item in words.allSatisfy { (item.title + " " + item.detail).localizedCaseInsensitiveContains($0) } }.prefix(100))
    }

    /// Lookup across every known session (owned + discovered) so chain recency and
    /// off-map chain display names see members outside `visibleSessions`.
    private var sessionsById: [String: SessionMeta] {
        var out: [String: SessionMeta] = [:]
        for meta in model.sessions { out[meta.id] = meta }
        for meta in model.sidebarUniverse where out[meta.id] == nil { out[meta.id] = meta }
        return out
    }

    private func chainDisplayName(_ chain: Chain, byId: [String: SessionMeta]) -> String {
        let firstMember = chain.members.first { $0.kind == .session }
        let meta = firstMember.flatMap { byId[$0.ref] }
        let project = meta.map { URL(fileURLWithPath: projectCwd(for: $0.cwd)).lastPathComponent } ?? ""
        let metaTitle = meta?.title.trimmingCharacters(in: .whitespaces)
        let title = (metaTitle?.isEmpty == false ? metaTitle : nil) ?? firstMember?.title
        return ChainFold.displayName(chain.name, project: project, firstMemberTitle: title)
    }

    private var results: [JumpRow] {
        let onMap = model.showingAgentMap
        let byId = sessionsById
        let updatedAt = byId.mapValues { max($0.updatedAt, $0.createdAt) }
        let hits = MapFind.paletteHits(
            query,
            map: model.agentMap,
            prs: prs,
            chains: model.chains,
            sessionUpdatedAt: updatedAt,
            chainDisplayName: { chainDisplayName($0, byId: byId) },
            onMap: onMap
        )
        let chainRows = hits.filter { if case .chain = $0 { return true }; return false }.map(JumpRow.hit)
        let prRows = hits.filter { if case .pr = $0 { return true }; return false }.map(JumpRow.hit)
        let sessionHits = hits.filter { $0.sessionId != nil }
        let covered = Set(sessionHits.compactMap(\.sessionId))
        let uncoveredSessions = sessionResults.filter { !covered.contains($0.id) }
        let sessionRows: [JumpRow]
        if onMap {
            let combined: [(row: JumpRow, lastUse: Int, createdAt: Int, id: String)] =
                sessionHits.map { hit in
                    let sid = hit.sessionId ?? hit.id
                    return (JumpRow.hit(hit), updatedAt[sid] ?? 0, byId[sid]?.createdAt ?? 0, sid)
                } + uncoveredSessions.map { meta in
                    (JumpRow.session(meta), max(meta.updatedAt, meta.createdAt), meta.createdAt, meta.id)
                }
            sessionRows = combined.sorted { a, b in
                if a.lastUse != b.lastUse { return a.lastUse > b.lastUse }
                if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
                return a.id < b.id
            }.map(\.row)
        } else {
            sessionRows = uncoveredSessions.map(JumpRow.session)
        }
        let workspace = workspaceResults
        let isCommand: (WorkspaceJumpItem) -> Bool = { $0.id.hasPrefix("view:") || $0.id.hasPrefix("tool:") }
        return chainRows
            + sessionRows
            + workspace.filter(isCommand).map(JumpRow.workspace)
            + prRows
            + workspace.filter { !isCommand($0) }.map(JumpRow.workspace)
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
        .frame(width: 620, height: 460)
        .foregroundStyle(WorkspaceTheme.text)
        .background(WorkspaceTheme.panel)
        // Keyboard-drive the list while the search field holds focus.
        .onKeyPress(.downArrow) { move(1); return .handled }
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onKeyPress(.return) { activateSelection(); return .handled }
        .onChange(of: query) { _, _ in selectedIndex = 0 }
        .task(id: model.showingAgentMap) {
            if !model.showingAgentMap { await model.designs.poll(projects: model.designProjects) }
        }
        .onAppear {
            searchFocused = true
            for project in model.trackableFolders { model.loadBeads(project) }
        }

    }

    // MARK: header / search

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.right.circle").font(.system(size: 12)).foregroundStyle(.secondary)
            TextField("Search chains, sessions, designs, tickets, views and tools…", text: $query)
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
                LazyVStack(spacing: 0) {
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
        case let .workspace(item):
            HStack(spacing: 10) {
                Image(systemName: item.icon).foregroundStyle(WorkspaceTheme.accent).frame(width: 18)
                Text(item.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Spacer()
                Text(item.detail).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(selected ? WorkspaceTheme.selection : .clear)
            .contentShape(Rectangle())
        }
    }

    private func hitRow(_ hit: MapFind.Hit, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: hit.kind == "PR" ? "arrow.triangle.branch" : "point.3.connected.trianglepath.dotted")
                .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.accent).frame(width: 18)
            Text(hit.kind).font(.system(size: 10)).foregroundStyle(WorkspaceTheme.secondary)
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
            Button("Close") { dismiss(); if model.workspaceEntry.surface == nil { model.focusTerminal() } }.clickCursor()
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
        guard !activated, rows.indices.contains(selectedIndex) else { return }
        activated = true
        let meta: SessionMeta
        switch rows[selectedIndex] {
        case let .workspace(item):
            dismiss()
            switch item.destination {
            case let .view(tab):
                switch tab {
                case .designs: model.agentMap(.designs)
                case .architecture: model.agentMap(.architecture)
                case .tickets: model.agentMap(.tickets)
                case .prs: model.agentMap(.prs)
                case .assistant: model.agentMap(.brief)
                }
            case .map: model.openAgentMap()
            case let .tool(action): performShortcut(action, model: model, oracle: oracle)
            case let .ticket(project, id):
                model.agentMap(.ticket(WorkspaceTicketKey(project: project, ticket: id)))
            case let .design(project, path):
                model.agentMap(.design(project, path))
            case let .architectureDoc(project, path):
                model.agentMap(.architectureDoc(project, path))
            }
            return
        case let .hit(hit):
            if case let .chain(slug, _) = hit,
               MapNavigation.members(ofChain: slug, in: model.agentMap).isEmpty {
                model.openChain(slug: slug)
            } else {
                // Opens the map first when it is closed (a chain or PR picked from anywhere).
                model.agentMap(.go(hit))
            }
            dismiss()
            return
        case let .session(m): meta = m
        }
        // On the map a session with a pebble is travelled to, keeping the map.
        if model.showingAgentMap, let s = model.agentMap.sessions.first(where: { $0.id == meta.id }) {
            model.agentMap(.go(.session(id: s.id, title: s.title)))
            dismiss()
            model.focusTerminal()
            return
        }
        if model.isExternal(meta.id) {
            model.importExternalSession(meta.id)
        } else {
            // Selecting a pooled session just flips its keep-alive pane visible
            // (juancode-073); no remount, no replay.
            model.selectSidebarSession(meta.id)
        }
        model.focusTerminal()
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
