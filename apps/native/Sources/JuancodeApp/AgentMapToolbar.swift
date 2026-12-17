import JuancodeCore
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
/// layout without rebuilding both toolbar rows and `MapProjects.showing`.
private struct AgentMapToolbarContent: View {
    @Environment(AppModel.self) private var model
    @AppStorage("agentMap.originTethers.v2") private var showOriginTethers = false
    @AppStorage("agentMap.followSidebar") private var followSidebar = false
    @AppStorage("agentMap.liveOnly") private var liveOnly = false

    var body: some View {
        HStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                row(compact: false)
                    .fixedSize(horizontal: true, vertical: false)
                row(compact: true)
            }
            Spacer(minLength: 0)
            AgentMapOpenSessionsBadge()
        }
    }

    private func row(compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 8) {
            if !compact {
                Text("Agents at work").font(.system(size: 14, weight: .semibold))
            }
            AgentMapProjectPicker(
                groups: model.mapStore.groups,
                project: Binding(get: { model.agentMapProject }, set: { model.agentMapProject = $0 }),
                origin: Binding(get: { model.agentMapOrigin }, set: { model.agentMapOrigin = $0 }),
                showOriginTethers: $showOriginTethers, followSidebar: $followSidebar,
                sidebarProject: model.agentMapSidebarProject,
                fallbackOriginTitle: { id in model.sessions.first { $0.id == id }?.title })
            if !compact {
                Text(summary).font(.system(size: 12)).foregroundStyle(AgentMapStyle.labelDim)
            }
            Spacer(minLength: 0)
            action(compact ? "+" : "+ New", key: compact ? nil : "⌘N", command: .compose(addTask: false))
                .fixedSize()
                .accessibilityLabel("New session").help("New session (⌘N)")
            Button { model.showingJumpPalette = true } label: {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                    if !compact { Text("Search…"); Text("⌘K").foregroundStyle(AgentMapStyle.labelDim) }
                }
                .modifier(MapToolbarChip(on: false, tint: .white))
            }
            .buttonStyle(.plain).fixedSize().help("Search sessions, chains, PRs and History (⌘K)")
            .accessibilityLabel("Search sessions, chains, PRs and History")
            let asks = model.agentMap.tally[.needsYou] ?? 0
            action("Needs you \(asks)", command: .needsYou,
                   on: asks > 0, tint: AgentMapStyle.color(.needsYou))
                .fixedSize()
            if compact {
                Menu {
                    Button("Pull requests (⌘P)") { model.agentMap(.prs) }
                    Button("Designs (⌘D)") { model.agentMap(.designs) }
                    Button("Tickets (⌘⇧T)") { model.agentMap(.tickets) }
                    Button("Oracle (⌘J)") { model.agentMap(.assistant) }
                } label: { Image(systemName: "ellipsis") }
                .menuIndicator(.hidden).fixedSize().help("Map panels")
            } else {
                action("PRs \(model.viewerPrs.rows.count)", key: "⌘P", command: .prs,
                       on: model.agentMapActivePanel == .prs)
                let unseen = model.designs.unseenCount
                action(unseen > 0 ? "Designs \(unseen)" : "Designs", key: "⌘D", command: .designs,
                       on: model.agentMapActivePanel == .designs || unseen > 0,
                       tint: unseen > 0 ? .accentColor : .white)
                action("Tickets", key: "⌘⇧T", command: .tickets, on: model.agentMapActivePanel == .tickets)
                action("Oracle", key: "⌘J", command: .assistant, on: model.agentMapAssistantOpen)
            }
        }
        .font(.system(size: 12)).foregroundStyle(AgentMapStyle.label)
    }

    private var summary: String {
        let filtered = MapProjects.showing(model.agentMap, groups: model.mapStore.groups,
                                           project: model.agentMapProject, origin: model.agentMapOrigin)
        let map = liveOnly ? AgentMapGeometry.active(filtered, keeping: model.agentMapSelection) : filtered
        func chainCount(_ chains: [MapChain]) -> Int {
            chains.count + chains.reduce(0) { $0 + chainCount($1.subchains) + $1.roots.reduce(0) { $0 + sub($1) } }
        }
        func sub(_ session: MapSession) -> Int {
            chainCount(session.subchains) + session.children.reduce(0) { $0 + sub($1) }
        }
        func sessionCount(_ session: MapSession) -> Int {
            1 + session.children.reduce(0) { $0 + sessionCount($1) }
                + session.subchains.reduce(0) { $0 + chainSessionCount($1) }
        }
        func chainSessionCount(_ chain: MapChain) -> Int {
            chain.roots.reduce(0) { $0 + sessionCount($1) }
                + chain.subchains.reduce(0) { $0 + chainSessionCount($1) }
        }
        let chains = chainCount(map.chains)
        let solos = map.unchained.reduce(0) { $0 + sessionCount($1) }
        return "\(chains) \(liveOnly ? "active" : "open") chains · \(solos) solo"
    }

    private func action(_ title: String, key: String? = nil, command: AgentMapCommand,
                        on: Bool = false, tint: Color = .white) -> some View {
        Button { model.agentMap(command) } label: {
            HStack(spacing: 6) {
                Text(title)
                if let key { Text(key).font(.system(size: 10.5)).foregroundStyle(AgentMapStyle.labelDim) }
            }
            .modifier(MapToolbarChip(on: on, tint: tint))
        }
        .buttonStyle(.plain).clickCursor().help([title, key].compactMap { $0 }.joined(separator: " "))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Membership comes from `MapStore.liveSessionIds`; status and scope come from the map.
@MainActor struct AgentMapOpenSessions {
    let sessions: [MapSession]

    init(_ model: AppModel) {
        let live = model.mapStore.liveSessionIds
        let scoped = MapProjects.showing(model.agentMap, groups: model.mapStore.groups,
                                        project: model.agentMapProject, origin: model.agentMapOrigin)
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
        let count = model.mapStore.openSessionCount(project: model.agentMapProject, origin: model.agentMapOrigin)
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

    private var scope: String {
        let origin = model.agentMapOrigin.flatMap { filter in
            MapProjects.origins(model.mapStore.groups).first { $0.filter == filter }?.title
        }
        return agentMapProjectChipTitle(project: model.agentMapProject, origin: model.agentMapOrigin,
                                        originTitle: origin, repoCount: 0)
    }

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
        content.padding(.horizontal, 10).frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6).fill(tint.opacity(on ? 0.10 : 0.05)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(tint.opacity(on ? 0.50 : 0.1)))
    }
}
