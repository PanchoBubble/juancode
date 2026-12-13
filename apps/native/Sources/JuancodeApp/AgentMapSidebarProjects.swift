import SwiftUI
import JuancodeCore

/// The sidebar's PROJECTS filter while the map is open (juancode-l4im.27, frame 'Overview'):
/// All projects, then one row per project with its pebble count. Picking one shows only that
/// project's chains and sessions; nothing else moves. The rail below stays complete.
struct AgentMapSidebarProjects: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let counts = MapProjects.counts(model.agentMapProjectGroups(model.agentMap))
        // The map's project accents (juancode-l4im.60) show only where it draws them: All projects, several on the map.
        let accents = model.agentMapProject == nil && counts.count > 1
        let picked = model.agentMapProject
        VStack(alignment: .leading, spacing: 1) {
            Text("PROJECTS").font(.system(size: 10, weight: .semibold)).tracking(1)
                .foregroundStyle(SidebarStyle.textFaint)
                .padding(.horizontal, 4).padding(.bottom, 5)
            row("All projects", count: nil, on: picked == nil) { model.agentMapProject = nil }
            ForEach(counts, id: \.project) { c in
                row(MapProjects.name(c.project), count: c.count, on: picked == c.project, accent: accents ? c.project : nil) {
                    model.agentMapProject = c.project
                }
                    .help(c.project)
            }
            // A remembered project with nothing on the map still shows, so the filter can be undone.
            if let picked, !counts.contains(where: { $0.project == picked }) {
                row(MapProjects.name(picked), count: 0, on: true) { model.agentMapProject = nil }
            }
        }
        .padding(.horizontal, SidebarStyle.margin - 4).padding(.top, 10).padding(.bottom, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Projects on the map")
    }

    private func row(_ title: String, count: Int?, on: Bool, accent: String? = nil, action: @escaping () -> Void) -> some View {
        ProjectFilterRow(title: title, count: count, on: on, accent: accent, action: action)
    }
}

private struct ProjectFilterRow: View {
    let title: String
    let count: Int?
    let on: Bool
    let accent: String?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: SidebarStyle.rowSpacing) {
                if let accent { ProjectAccentLabel(project: accent, showsName: false) }
                Text(title).font(.system(size: 12, weight: on ? .semibold : .regular))
                    .foregroundStyle(SidebarStyle.textStrong).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                if let count {
                    Text("\(count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(SidebarStyle.textFaint)
                }
            }
            .padding(.horizontal, SidebarStyle.rowPadX + 2)
            .frame(height: SidebarStyle.rowHeight)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(on ? SidebarStyle.selection : hovering ? SidebarStyle.headerOpen : .clear))
        }
        .buttonStyle(.plain).clickCursor()
        .onHover { hovering = $0 }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The sidebar foot (juancode-l4im.44, every Pebbles v2 frame): '+ New session' and
/// '+ New chain', which starts a lead session as a chain through Start Chain.
struct SidebarNewActions: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            action("New session", help: "Start a session (⌘⇧N)") { model.quickNewSession() }
            action("New chain", help: "Start a lead session as a new chain") {
                model.startLoop(cwd: model.showingAgentMap ? model.agentMapProject : nil)
            }
        }
        .padding(.horizontal, SidebarStyle.margin).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func action(_ title: String, help: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 6) {
                Image(systemName: "plus").font(.system(size: 9, weight: .semibold))
                Text(title).font(.system(size: 11.5))
            }
            .foregroundStyle(SidebarStyle.textDim)
            .padding(.horizontal, 4).frame(height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickCursor().help(help)
    }
}
