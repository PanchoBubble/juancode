import SwiftUI
import JuancodeCore
import JuancodeServices

extension AppModel {
    /// The project a cwd groups under: git's worktree→repo map, else the
    /// `<repo>-worktrees/<name>` heuristic, tried on the cwd and then each parent, so
    /// a session in a worktree's subfolder (`slot-02/apps/native`) joins its repo.
    func sidebarProjectKey(_ cwd: String) -> String {
        var path = cwd
        while path.count > 1 {
            if let root = worktreeRepoRoots[path] { return root }
            let folded = projectCwd(for: path)
            if folded != path { return folded }
            path = (path as NSString).deletingLastPathComponent
        }
        return worktreeRepoRoots[cwd] ?? cwd
    }

    /// The rail's tiles, from the sessions the expanded sidebar lists by default
    /// (unarchived, ours, in the workspace, project not removed).
    func collapsedRailLayout() -> CollapsedRail.Layout {
        var keys: [String: String?] = [:]
        func key(_ cwd: String) -> String? {
            if let hit = keys[cwd] { return hit }
            let k = cwd != OraclePaths.controlDir && Config.isUnderWorkspaceRoot(cwd)
                ? sidebarProjectKey(cwd) : nil
            let kept = k.flatMap { isProjectHidden($0) ? nil : $0 }
            keys[cwd] = kept
            return kept
        }
        let rows = sidebarUniverse.compactMap { m -> (project: String, live: Bool, busy: Bool)? in
            guard !m.archived, !isExternal(m.id), let project = key(m.cwd) else { return nil }
            let live = isLive(m.id)
            return (project, live, live && activity(m.id) == .busy)
        }
        return CollapsedRail.layout(rows, order: projectOrder)
    }
}

/// The projects sidebar collapsed to a 56pt icon rail (juancode-jx9m.13,
/// designs/sidebar-collapsed-history-status.fig "Collapsed sidebar / A"): open and
/// working totals, a tile per open project with the header's two counts as corner
/// badges, then Assistant, Oracle and My tasks. Any tile brings the sidebar back.
struct CollapsedSidebarRail: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        let layout = model.collapsedRailLayout()
        VStack(spacing: 4) {
            Button { model.toggleProjectsSidebar() } label: {
                Image(systemName: "sidebar.left").font(.system(size: 13))
                    .foregroundStyle(SidebarStyle.titlebarGlyph).frame(width: 40, height: 24)
                    .contentShape(Rectangle())
            }
            .help("Expand Sidebar")
            .accessibilityLabel("Expand Sidebar")
            hairline
            total(layout.open, "OPEN", WorkspaceTheme.accent, help: "Open sessions across every project")
            total(layout.working, "WORKING", SidebarStyle.working, help: "Sessions working right now")
            hairline
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 4) {
                    ForEach(layout.tiles, id: \.project) { projectTile($0) }
                    if layout.idle > 0 {
                        Button("+\(layout.idle) idle") { model.projectsSidebarVisible = true }
                            .font(.system(size: 10)).foregroundStyle(SidebarStyle.textFaint)
                            .help("\(layout.idle) idle project\(layout.idle == 1 ? "" : "s"): expand the sidebar")
                    }
                }
            }
            Spacer(minLength: 8)
            bottomTiles
        }
        .buttonStyle(.plain)
        .clickCursor()
        .padding(.top, 6).padding(.bottom, 12)
        .frame(width: 56)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(SidebarStyle.surface.ignoresSafeArea())
        .overlay(alignment: .trailing) { SidebarStyle.columnDivider.frame(width: 1).ignoresSafeArea() }
    }

    private var hairline: some View {
        Rectangle().fill(SidebarStyle.columnDivider).frame(width: 28, height: 1).padding(.vertical, 2)
    }

    private func total(_ count: Int, _ label: String, _ color: Color, help: String) -> some View {
        VStack(spacing: 1) {
            Text("\(count)").font(.system(size: 13, weight: .bold).monospacedDigit())
            Text(label).font(.system(size: 8, weight: .semibold))
        }
        .foregroundStyle(color)
        .frame(width: 44).padding(.vertical, 5)
        .background(color.opacity(0.18), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .help("\(count) · \(help)")
        .accessibilityElement(children: .combine)
    }

    /// The project the window is on: the map's focused project, else the selected session's.
    private var currentProject: String? {
        if model.showingAgentMap, case let .project(root)? = model.agentMapFocusScope { return root }
        guard !model.showingAgentMap, let id = model.selection, let cwd = model.liveSession(id)?.meta.cwd
        else { return nil }
        return model.sidebarProjectKey(cwd)
    }

    private func projectTile(_ tile: CollapsedRail.Tile) -> some View {
        let current = currentProject == tile.project
        return Button {
            model.projectsSidebarVisible = true
            _ = model.pickOnAgentMap(.project(tile.project))
        } label: {
            Text(tile.initials)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(SidebarStyle.projectName)
                .frame(width: 40, height: 40)
                .background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    if current {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(SidebarStyle.projectName, lineWidth: 1)
                    }
                }
                .frame(width: 56, height: 50)
                .overlay(alignment: .topTrailing) {
                    if tile.open > 0 { badge(tile.open, fill: WorkspaceTheme.accent, ink: AgentMapStyle.badgeInk) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if tile.working > 0 {
                        badge(tile.working, fill: SidebarStyle.workingPill, ink: SidebarStyle.working,
                              stroke: SidebarStyle.working)
                    }
                }
                .contentShape(Rectangle())
        }
        .help("\(tile.name) · \(tile.open) open · \(tile.working) working")
        .accessibilityLabel("\(tile.name), \(tile.open) open, \(tile.working) working")
    }

    private func badge(_ count: Int, fill: Color, ink: Color, stroke: Color? = nil) -> some View {
        Text("\(count)")
            .font(.system(size: 9, weight: .bold).monospacedDigit())
            .foregroundStyle(ink)
            .padding(.horizontal, 4)
            .frame(minWidth: 17, minHeight: 15)
            .background(fill, in: Capsule())
            .overlay { if let stroke { Capsule().strokeBorder(stroke, lineWidth: 1) } }
            .fixedSize()
            .padding(.trailing, 2)
    }

    @ViewBuilder private var bottomTiles: some View {
        let assistant = oracle.assistant
        let unread = assistant.unreadNotificationCount
        let at = AssistantGroup.briefStatus(assistant.snapshot).at
        let chats = oracle.orderedChats
        let liveChats = chats.count { $0.status == .running && !$0.dormant }
        let tasks = assistant.tasks.count
        iconTile("sun.max", tint: AssistantGroup.amber, fill: AssistantGroup.amber.opacity(0.14),
                 count: unread, badgeFill: AssistantGroup.amber, badgeInk: AgentMapStyle.badgeInk,
                 help: (["Assistant", "Daily brief"] + [at].compactMap { $0 } + (unread > 0 ? ["\(unread) unread"] : []))
                    .joined(separator: " · ")) {
            assistant.briefSection = .brief
            if model.showingAgentMap { model.agentMap(.brief) } else { model.showingBrief = true }
        }
        iconTile("sparkles", tint: .purple, fill: WorkspaceTheme.raised,
                 count: liveChats, badgeFill: WorkspaceTheme.accent.opacity(0.3), badgeInk: WorkspaceTheme.accent,
                 help: "Oracle · \(liveChats) open · \(chats.count) saved chats") {
            UserDefaults.standard.set(false, forKey: "sidebar.assistantCollapsed")
            model.projectsSidebarVisible = true
        }
        iconTile("checklist", tint: SidebarStyle.projectName, fill: WorkspaceTheme.raised,
                 count: tasks, badgeFill: Color.appHairline(0.2), badgeInk: SidebarStyle.projectName,
                 help: "My tasks · \(tasks)") {
            UserDefaults.standard.set(false, forKey: "sidebar.myTasks.collapsed")
            model.projectsSidebarVisible = true
        }
    }

    private func iconTile(_ symbol: String, tint: Color, fill: Color, count: Int, badgeFill: Color,
                          badgeInk: Color, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15)).foregroundStyle(tint)
                .frame(width: 40, height: 40)
                .background(fill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .frame(width: 56, height: 48)
                .overlay(alignment: .topTrailing) {
                    if count > 0 { badge(count, fill: badgeFill, ink: badgeInk) }
                }
                .contentShape(Rectangle())
        }
        .help(help)
        .accessibilityLabel(help)
    }
}
