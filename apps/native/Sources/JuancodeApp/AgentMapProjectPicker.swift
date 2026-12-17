import JuancodeCore
import SwiftUI

// Two-section top-bar project/origin picker and purple Assistant origin pills + dotted tether
// threads for the Agents at work map. Keeps "where the work runs" (repo) separate from
// "where it started" (Assistant chat vs By hand).

enum AgentMapOriginStyle {
    /// Assistant origin purple: distinct from map state colors, used only for Assistant origin
    /// pills, origin rows in the picker, and dotted origin tether threads.
    static let purple = Color(red: 0.68, green: 0.54, blue: 0.96)
    static let popoverFill = Color(red: 0.135, green: 0.135, blue: 0.148)
}

/// Top-bar project filter chip title: shows "All projects · N repos" when >1 repo is live,
/// or the active repo and/or origin facet.
func agentMapProjectChipTitle(
    project: String?,
    origin: MapProjects.OriginFilter?,
    originTitle: String?,
    repoCount: Int
) -> String {
    let originLabel: String? = origin.map { filter in
        switch filter {
        case .byHand:
            return "By hand"
        case .assistant:
            let name = originTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "Assistant"
            return name.count > 18 ? String(name.prefix(17)) + "…" : name
        }
    }
    switch (project, originLabel) {
    case (nil, nil):
        return repoCount > 1 ? "All projects · \(repoCount) repos" : "All projects"
    case let (p?, nil):
        return MapProjects.name(p)
    case let (nil, o?):
        return origin == .byHand ? o : "From \(o)"
    case let (p?, o?):
        return "\(MapProjects.name(p)) · \(o)"
    }
}

/// Two-section top-bar project & origin picker popover:
/// - PROJECTS — WHERE THE WORK RUNS (repo summaries with chain/solo/Assistant-started subtitles)
/// - STARTED FROM (Assistant chats + By hand)
/// - Toggles: Show Assistant origin tethers & Follow the project selected in the sidebar
struct AgentMapProjectPicker: View {
    let groups: [MapProjects.Group]
    @Binding var project: String?
    @Binding var origin: MapProjects.OriginFilter?
    @Binding var showOriginTethers: Bool
    @Binding var followSidebar: Bool
    let sidebarProject: String?
    let fallbackOriginTitle: (String) -> String?

    @State private var open = false

    private var summaries: [MapProjects.ProjectSummary] { MapProjects.summaries(groups) }
    private var origins: [MapProjects.OriginSummary] { MapProjects.origins(groups) }

    private var activeOriginTitle: String? {
        guard case let .assistant(id) = origin else { return nil }
        return origins.first { $0.filter == .assistant(id) }?.title ?? fallbackOriginTitle(id)
    }

    private var chipTitle: String {
        agentMapProjectChipTitle(
            project: project,
            origin: origin,
            originTitle: activeOriginTitle,
            repoCount: summaries.count
        )
    }

    private var isFiltered: Bool { project != nil || origin != nil }

    private var chipTint: Color {
        if let project { return AgentMapStyle.project(project) }
        if case .assistant = origin { return AgentMapOriginStyle.purple }
        return .white
    }

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 6) {
                if let project {
                    Circle().fill(AgentMapStyle.project(project)).frame(width: 6, height: 6)
                } else if case .assistant = origin {
                    Image(systemName: "sparkles")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(AgentMapOriginStyle.purple)
                }
                Text(chipTitle)
                    .font(.system(size: 12, weight: isFiltered ? .semibold : .regular))
                    .foregroundStyle(AgentMapStyle.label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(AgentMapStyle.labelDim)
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6).fill(chipTint.opacity(isFiltered ? 0.14 : 0.05)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(chipTint.opacity(isFiltered ? 0.45 : 0.1)))
        }
        .buttonStyle(.plain)
        .clickCursor()
        .help(helpText)
        .accessibilityLabel("Project filter: \(chipTitle)")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            popoverContent
                .environment(\.colorScheme, .dark)
        }
    }

    private var helpText: String {
        if let project, let origin {
            let from = origin == .byHand ? "started by hand" : "started from \(activeOriginTitle ?? "Assistant")"
            return "Filtered to \(project) (\(from))"
        }
        if let project { return "Filtered to \(project)" }
        if let origin {
            return origin == .byHand ? "Filtered to work started by hand" : "Filtered to work started from \(activeOriginTitle ?? "Assistant")"
        }
        return "Filter the map by repository or where work started"
    }

    private var popoverContent: some View {
        let totalSessions = summaries.reduce(0) { $0 + $1.sessionCount }
        let totalChains = groups.filter { $0.isChain && !$0.isAssistantOnly }.count
        let totalSolos = groups.filter { !$0.isChain && !$0.isAssistantOnly }.count
        let allSubtitle: String = {
            var parts: [String] = []
            if summaries.count > 0 { parts.append("\(summaries.count) repo\(summaries.count == 1 ? "" : "s")") }
            if totalChains > 0 { parts.append("\(totalChains) chain\(totalChains == 1 ? "" : "s")") }
            if totalSolos > 0 { parts.append("\(totalSolos) solo") }
            return parts.isEmpty ? "No repo sessions yet" : parts.joined(separator: " · ")
        }()

        return VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    sectionHeader("PROJECTS — WHERE THE WORK RUNS")

                    PickerRow(
                        title: "All projects",
                        subtitle: allSubtitle,
                        count: totalSessions,
                        selected: project == nil,
                        leading: {
                            Image(systemName: "square.grid.2x2")
                                .font(.system(size: 10.5))
                                .foregroundStyle(AgentMapStyle.labelDim)
                                .frame(width: 12)
                        },
                        action: {
                            followSidebar = false
                            project = nil
                            open = false
                        }
                    )

                    ForEach(summaries) { summary in
                        PickerRow(
                            title: MapProjects.name(summary.project),
                            subtitle: summary.subtitle,
                            count: summary.sessionCount,
                            selected: project == summary.project,
                            leading: {
                                Circle()
                                    .fill(AgentMapStyle.project(summary.project))
                                    .frame(width: 7, height: 7)
                                    .frame(width: 12)
                            },
                            action: {
                                followSidebar = false
                                project = summary.project
                                open = false
                            }
                        )
                    }

                    if let picked = project, !summaries.contains(where: { $0.project == picked }) {
                        PickerRow(
                            title: MapProjects.name(picked),
                            subtitle: "No live sessions · click to clear",
                            count: 0,
                            selected: true,
                            leading: {
                                Circle()
                                    .fill(AgentMapStyle.project(picked).opacity(0.6))
                                    .frame(width: 7, height: 7)
                                    .frame(width: 12)
                            },
                            action: {
                                followSidebar = false
                                project = nil
                                open = false
                            }
                        )
                    }

                    Divider()
                        .background(Color.white.opacity(0.08))
                        .padding(.vertical, 6)

                    HStack {
                        sectionHeader("STARTED FROM")
                        Spacer()
                        if origin != nil {
                            Button("Clear") {
                                origin = nil
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(AgentMapOriginStyle.purple)
                            .clickCursor()
                            .padding(.trailing, 8)
                        }
                    }

                    if origins.isEmpty && origin == nil {
                        Text("No live work on the map")
                            .font(.system(size: 11))
                            .foregroundStyle(AgentMapStyle.labelDim)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                    } else {
                        ForEach(origins) { entry in
                            let isAssistant: Bool = {
                                if case .assistant = entry.filter { return true }
                                return false
                            }()
                            PickerRow(
                                title: entry.title,
                                subtitle: entry.subtitle,
                                count: entry.sessionCount,
                                selected: origin == entry.filter,
                                accent: isAssistant ? AgentMapOriginStyle.purple : nil,
                                leading: {
                                    if isAssistant {
                                        Image(systemName: "sparkles")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(AgentMapOriginStyle.purple)
                                            .frame(width: 12)
                                    } else {
                                        Image(systemName: "terminal")
                                            .font(.system(size: 10))
                                            .foregroundStyle(AgentMapStyle.labelDim)
                                            .frame(width: 12)
                                    }
                                },
                                action: {
                                    origin = origin == entry.filter ? nil : entry.filter
                                    open = false
                                }
                            )
                        }

                        if let pickedOrigin = origin, !origins.contains(where: { $0.filter == pickedOrigin }) {
                            let staleTitle: String = switch pickedOrigin {
                            case .byHand: "By hand"
                            case let .assistant(id): fallbackOriginTitle(id) ?? "Assistant"
                            }
                            PickerRow(
                                title: staleTitle,
                                subtitle: "No live sessions · click to clear",
                                count: 0,
                                selected: true,
                                accent: pickedOrigin == .byHand ? nil : AgentMapOriginStyle.purple,
                                leading: {
                                    Image(systemName: pickedOrigin == .byHand ? "terminal" : "sparkles")
                                        .font(.system(size: 10))
                                        .foregroundStyle(pickedOrigin == .byHand ? AgentMapStyle.labelDim : AgentMapOriginStyle.purple)
                                        .frame(width: 12)
                                },
                                action: {
                                    origin = nil
                                    open = false
                                }
                            )
                        }
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 6)
            }
            .frame(maxHeight: 360)

            Divider().background(Color.white.opacity(0.08))

            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: $showOriginTethers) {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10))
                            .foregroundStyle(AgentMapOriginStyle.purple)
                        Text("Show Assistant origin tethers")
                            .font(.system(size: 11.5))
                            .foregroundStyle(AgentMapStyle.label)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .tint(AgentMapOriginStyle.purple)

                Toggle(isOn: Binding(
                    get: { followSidebar },
                    set: { on in
                        followSidebar = on
                        if on, let sidebarProject { project = sidebarProject }
                    }
                )) {
                    Text("Follow the project selected in the sidebar")
                        .font(.system(size: 11.5))
                        .foregroundStyle(AgentMapStyle.label)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(width: 316)
        .background(AgentMapOriginStyle.popoverFill)
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .tracking(0.8)
            .foregroundStyle(AgentMapStyle.labelDim)
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 3)
    }
}

private struct PickerRow<Leading: View>: View {
    let title: String
    let subtitle: String
    let count: Int
    let selected: Bool
    var accent: Color? = nil
    @ViewBuilder let leading: () -> Leading
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 8) {
                leading()
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(AgentMapStyle.label)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(AgentMapStyle.labelDim)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Text("\(count)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(selected ? (accent ?? AgentMapStyle.label) : AgentMapStyle.labelDim)
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(accent ?? AgentMapStyle.label)
                    .opacity(selected ? 1 : 0)
                    .frame(width: 12)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(selected
                          ? (accent ?? Color.white).opacity(0.12)
                          : hovering ? Color.white.opacity(0.06) : .clear)
            )
        }
        .buttonStyle(.plain)
        .clickCursor()
        .onHover { hovering = $0 }
    }
}

