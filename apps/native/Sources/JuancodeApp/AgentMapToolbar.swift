import JuancodeCore
import JuancodeServices
import SwiftUI

/// Hosted by the stable window toolbar; map arrivals must not dismiss its popovers.
struct AgentMapToolbar: View {
    @Environment(AppModel.self) private var model

    /// Available width for the map toolbar after accounting for the always-visible
    /// Back/Forward buttons, ToolsMenu, and (when collapsed) sidebar titlebar controls.
    static func width(workspaceWidth: CGFloat, sidebarVisible: Bool) -> CGFloat {
        let chrome: CGFloat = sidebarVisible ? 168 : 380
        return max(360, workspaceWidth - chrome)
    }

    var body: some View {
        AgentMapToolbarContent()
            .frame(width: Self.width(workspaceWidth: model.workspaceWidth,
                                     sidebarVisible: model.projectsSidebarVisible),
                   height: 28)
    }
}

/// Decoupled from `model.workspaceWidth` so width changes re-run `ViewThatFits`
/// layout without rebuilding the toolbar rows.
private struct AgentMapToolbarContent: View {
    @Environment(Shortcuts.self) private var shortcuts: Shortcuts?
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            Text("Agents at work").font(.system(size: 18, weight: .semibold))
                .foregroundStyle(AgentMapStyle.label).lineLimit(1).minimumScaleFactor(0.65)
            if let total = model.agentMapTotal, model.agentMapActivePanel != .architecture {
                Button { model.agentMapTotal = nil } label: {
                    HStack(spacing: 4) {
                        Text(total.rawValue)
                        Image(systemName: "xmark").font(.caption)
                    }.modifier(MapToolbarChip(on: true, tint: total == .open ? WorkspaceTheme.accent : SidebarStyle.working))
                }
                .buttonStyle(.plain).fixedSize().clickCursor().help("Clear \(total.rawValue) filter")
            } else {
                @Bindable var model = model
                MapProjectMenu(selection: $model.agentMapProject)
                    .frame(minWidth: 28, maxWidth: 118).help("Filter by project")
            }
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                row(compact: false)
                    .fixedSize(horizontal: true, vertical: false)
                row(compact: true)
            }
            AgentMapOpenSessionsBadge()
            let asks = WorkspaceNeedsYou(model, project: model.agentMapProject).count
            let open = model.agentMapInboxOpen == true
            action("Inbox", icon: "tray", count: asks, key: "⌥⌘I", command: .inbox,
                   on: open, tint: asks > 0 ? WorkspaceTheme.accent : .white)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(asks > 0 ? WorkspaceTheme.accent : WorkspaceTheme.text).fixedSize()
                .accessibilityLabel("Inbox, \(asks) need you")
                .accessibilityIdentifier("workspace.outputInbox.toggle")
        }
    }

    private func row(compact: Bool) -> some View {
        let search = shortcuts?.binding(for: .jumpPalette) ?? ShortcutAction.jumpPalette.defaultBinding
        let session = shortcuts?.binding(for: .newSessionSheet) ?? ShortcutAction.newSessionSheet.defaultBinding
        let prs = model.viewerPrs.rows.count
        let unseen = model.designs.unseenCount
        return HStack(spacing: compact ? 4 : 8) {
            if !compact {
                Button { model.showingJumpPalette = true } label: {
                    Image(systemName: "magnifyingglass").modifier(MapToolbarChip(on: false, tint: .white))
                }
                .buttonStyle(.plain).fixedSize().clickCursor().help("Search (\(search.display))")
                .accessibilityLabel("Search sessions, chains, PRs and History")
            }
            Button { model.workspaceEntry.open(.launcher) } label: {
                Image(systemName: "plus").modifier(MapToolbarChip(on: false, tint: .white))
            }
            .buttonStyle(.plain).fixedSize().clickCursor().help("New session (\(session.display))").accessibilityLabel("New session")
            if compact {
                Menu {
                    Button("Search (\(search.display))") { model.showingJumpPalette = true }
                    Button("Pull requests (⌘P)") { model.agentMap(.prs) }
                    Button("Designs (⌘D)") { model.agentMap(.designs) }
                    Button("Architecture") { model.agentMap(.architecture) }
                    Button("Tickets (⌘⇧T)") { model.agentMap(.tickets) }
                } label: {
                    Image(systemName: "ellipsis").modifier(MapToolbarChip(on: false, tint: .white))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .fixedSize().clickCursor().help("Map panels").accessibilityLabel("Map panels")
            }
            action("Pull requests", icon: "arrow.triangle.branch", count: prs, key: "⌘P", command: .prs,
                   on: model.agentMapActivePanel == .prs)
            action("Designs", icon: "square.grid.2x2", count: unseen, key: "⌘D", command: .designs,
                   on: model.agentMapActivePanel == .designs || unseen > 0)
            if !compact {
                action("Architecture", icon: "flowchart", command: .architecture, on: model.agentMapActivePanel == .architecture)
                action("Tickets", icon: "ticket", key: "⌘⇧T", command: .tickets, on: model.agentMapActivePanel == .tickets)
            }
        }
        .font(.system(size: 13, weight: .medium)).foregroundStyle(AgentMapStyle.label)
    }

    private func action(_ title: String, icon: String, count: Int? = nil, key: String? = nil, command: AgentMapCommand,
                        on: Bool, tint: Color = .white) -> some View {
        Button { model.agentMap(command) } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                if let count, count > 0 || command == .prs { Text("\(count)").monospacedDigit() }
            }.modifier(MapToolbarChip(on: on, tint: tint))
        }
        .buttonStyle(.plain).fixedSize().clickCursor().help(key.map { "\(title) (\($0))" } ?? title)
        .accessibilityLabel(count.map { "\(title), \($0)" } ?? title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct MapProjectMenu: View {
    @Binding var selection: String?
    @Environment(AppModel.self) private var model

    var body: some View {
        Menu {
            Picker("Project", selection: $selection) {
                Text("All projects").tag(String?.none)
                ForEach(projects, id: \.self) { path in
                    Text(MapProjects.name(path)).tag(Optional(path))
                }
            }.pickerStyle(.inline)
        } label: {
            HStack {
                Text(selection.map(MapProjects.name) ?? "All projects")
                    .lineLimit(1).minimumScaleFactor(0.8).font(.system(size: 14, weight: .medium))
                Image(systemName: "chevron.right").font(.caption)
            }.foregroundStyle(WorkspaceTheme.secondary)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).clickCursor()
    }

    private var projects: [String] {
        let roots = model.resultSessions.filter { $0.kind == .agent && !$0.archived }.map { model.repoRoot(forSession: $0) }
        return Set(roots).filter { !MapProjects.isControlPath($0, controlDir: OraclePaths.controlDir) && !model.isProjectHidden($0) }
            .sorted { MapProjects.name($0) < MapProjects.name($1) }
    }
}

/// Membership comes from `MapStore.liveSessionIds`; status and scope come from the map.
@MainActor struct AgentMapOpenSessions {
    let sessions: [MapSession]

    init(_ model: AppModel) {
        let live = model.mapStore.liveSessionIds
        let scoped = MapProjects.showing(model.agentMap, groups: model.mapStore.groups,
                                        project: model.agentMapProject)
        sessions = scoped.sessions.filter { live.contains($0.id) }
    }

    var count: Int { sessions.count }
}

struct AgentMapOpenSessionsBadge: View {
    @Environment(AppModel.self) private var model
    @State private var showing = false

    #if DEBUG
    @MainActor static var bodyEvaluations = 0
    #endif

    var body: some View {
        #if DEBUG
        let _ = { Self.bodyEvaluations += 1 }()
        #endif
        let count = model.mapStore.openSessionCount(project: model.agentMapProject)
        Button { showing.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: "bolt.fill").foregroundStyle(AgentMapStyle.color(.working))
                Text("\(count)").monospacedDigit()
            }
            .font(.system(size: 12, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
            .modifier(MapToolbarChip(on: showing, tint: .white))
        }
        .buttonStyle(.plain).fixedSize().clickCursor()
        .accessibilityLabel("\(count) active open sessions")
        .help("Active open sessions in the current map scope, including idle agents and those needing input")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            AgentMapOpenSessionsPopover(showing: $showing)
        }
    }
}

private struct AgentMapOpenSessionsPopover: View {
    @Environment(AppModel.self) private var model
    @Binding var showing: Bool

    var body: some View {
        let open = AgentMapOpenSessions(model)
        VStack(alignment: .leading, spacing: 8) {
            Text("Active open sessions · \(open.count)").font(.headline)
            Text(scope).font(.caption).foregroundStyle(.secondary)
            Divider()
            if open.sessions.isEmpty {
                Text("No active open sessions in this scope.")
                    .foregroundStyle(.secondary).padding(.vertical, 8)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(open.sessions) { session in
                            Button {
                                showing = false
                                model.agentMap(.terminal(session.id))
                            } label: {
                                HStack(spacing: 8) {
                                    Circle().fill(AgentMapStyle.color(session.status.state))
                                        .frame(width: 7, height: 7)
                                    ProviderIcon(provider: session.provider, size: 14, tint: session.provider.brandColor)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(session.title).fontWeight(.medium).lineLimit(1)
                                        Text(detail(session)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                    Text(AgentMapStyle.name(session.status.state))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 8).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).clickCursor()
                        }
                    }
                }
                .frame(maxHeight: 360)
            }
        }
        .padding(12).frame(width: 360)
    }

    private var scope: String { model.agentMapProject.map(MapProjects.name) ?? "All projects" }

    private func detail(_ session: MapSession) -> String {
        let group = model.mapStore.groups.first { $0.sessions.contains(session.id) }
        let project = group?.sessionProjects[session.id] ?? group?.project
        return [project.map(MapProjects.name), session.provider.rawValue].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct MapToolbarChip: ViewModifier {
    let on: Bool
    let tint: Color
    func body(content: Content) -> some View {
        content.padding(.horizontal, 8).frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 6).fill(on ? tint.opacity(0.18) : WorkspaceTheme.raised))
    }
}
