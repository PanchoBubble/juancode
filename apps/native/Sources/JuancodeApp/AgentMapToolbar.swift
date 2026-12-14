import JuancodeCore
import SwiftUI

/// Hosted by the stable window toolbar; map arrivals must not dismiss its popovers.
struct AgentMapToolbar: View {
    @Environment(AppModel.self) private var model
    @AppStorage("agentMap.originTethers.v2") private var showOriginTethers = false
    @AppStorage("agentMap.followSidebar") private var followSidebar = false
    @AppStorage("agentMap.liveOnly") private var liveOnly = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(compact: false)
            row(compact: true)
        }
        .frame(width: max(440, model.workspaceWidth - 100), height: 28)
    }

    private func row(compact: Bool) -> some View {
        HStack(spacing: 8) {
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
            action("+ New", key: "⌘N", command: .compose(addTask: false))
            Button { model.showingJumpPalette = true } label: {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                    if !compact { Text("Search…"); Text("⌘K").foregroundStyle(AgentMapStyle.labelDim) }
                }
                .modifier(MapToolbarChip(on: false, tint: .white))
            }
            .buttonStyle(.plain).help("Search sessions, chains, PRs and History (⌘K)")
            .accessibilityLabel("Search sessions, chains, PRs and History")
            let asks = model.agentMap.tally[.needsYou] ?? 0
            action("Needs you \(asks)", command: .needsYou,
                   on: asks > 0, tint: AgentMapStyle.color(.needsYou))
            if compact {
                Menu {
                    Button("Pull requests (⌘P)") { model.agentMap(.prs) }
                    Button("Designs (⌘D)") { model.agentMap(.designs) }
                    Button("Tickets (⌘⇧T)") { model.agentMap(.tickets) }
                    Button("Assistant (⌘J)") { model.agentMap(.assistant) }
                } label: { Image(systemName: "ellipsis") }
                .menuIndicator(.hidden).help("Map panels")
            } else {
                action("PRs \(model.viewerPrs.rows.count)", key: "⌘P", command: .prs,
                       on: model.agentMapActivePanel == .prs)
                let unseen = model.designs.unseenCount
                action(unseen > 0 ? "Designs \(unseen)" : "Designs", key: "⌘D", command: .designs,
                       on: model.agentMapActivePanel == .designs || unseen > 0,
                       tint: unseen > 0 ? .accentColor : .white)
                action("Tickets", key: "⌘⇧T", command: .tickets, on: model.agentMapActivePanel == .tickets)
                action("Assistant", key: "⌘J", command: .assistant, on: model.agentMapActivePanel == .assistant)
            }
        }
        .font(.system(size: 12)).foregroundStyle(AgentMapStyle.label)
        .fixedSize(horizontal: true, vertical: false)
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
        let chains = chainCount(map.chains)
        let solos = map.unchained.reduce(0) { $0 + AgentMapScene.count($1) }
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

private struct MapToolbarChip: ViewModifier {
    let on: Bool
    let tint: Color
    func body(content: Content) -> some View {
        content.padding(.horizontal, 10).frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6).fill(tint.opacity(on ? 0.10 : 0.05)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(tint.opacity(on ? 0.50 : 0.1)))
    }
}
