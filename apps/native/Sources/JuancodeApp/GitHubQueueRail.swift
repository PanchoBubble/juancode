// The right rail supports full-height tabs and an optional stack of independently
// visible, reorderable panels. Visited destinations stay mounted in either layout
// so filters, scroll positions and review drafts survive navigation.

import AppKit
import SwiftUI
import JuancodeCore
import JuancodeClient

enum RightRailPanel: String, CaseIterable, Identifiable {
    case worktree, prs, tickets, chains, designs
    /// The retired Diff panel's name for Worktree.
    static var diff: RightRailPanel { .worktree }
    var id: String { rawValue }
    /// Overview's queues; Worktree is its own tab, and Designs follows the selected
    /// project, so neither takes a scope line or a strip button.
    var isQueue: Bool { self != .worktree && self != .designs }
    var focusTarget: PanelFocusTarget? {
        switch self {
        case .prs: .prs
        case .chains: .chains
        case .tickets: .linearTickets
        case .worktree, .designs: nil
        }
    }
    var title: String {
        switch self {
        case .worktree: "Worktree"
        case .prs: "PRs"
        case .chains: "Chains"
        case .tickets: "Tickets"
        case .designs: "Designs"
        }
    }
    var icon: String {
        switch self {
        case .worktree: "folder"
        case .prs: "arrow.triangle.pull"
        case .chains: "link"
        case .tickets: "checklist"
        case .designs: "paintpalette"
        }
    }
}

struct RightRailPanels: View {
    @Environment(AppModel.self) private var model
    /// Shared with the old popover's key, so the chip you lived on carries over; a
    /// fresh install (nothing stored) opens on what needs you.
    @AppStorage(ViewerPrSlice.storageKey) private var filterRaw: String?
    // Observed so a shortcut's write (`RightRailPrefs.setOpen`) re-renders the rail;
    // the state is read whole through `RightRailPrefs.state`.
    @AppStorage(RightRailPrefs.viewKey) private var viewRaw: String?
    @AppStorage(RightRailPrefs.queueKey) private var queueRaw: String?
    @AppStorage(RightRailPrefs.orderKey) private var orderRaw: String?
    @AppStorage(RightRailPrefs.stackedKey) private var stacked = false
    @AppStorage(RightRailPrefs.visibleKey) private var visibleRaw: String?
    @AppStorage(RightRailPrefs.stackOrderKey) private var stackOrderRaw: String?
    @AppStorage(RightRailPrefs.stackSizesKey) private var sizesRaw = "{}"
    @AppStorage(RightRailPrefs.followKey) private var follow = false
    @AppStorage(RightRailPrefs.panelCollapsedKey) private var panelCollapsed = false
    /// RootView's drag width: the collapsed panel keeps laying out at it, hidden.
    @AppStorage("oracle.sessionRail.width") private var railWidth: Double = 340
    @AppStorage(RightRailPrefs.scopeKey("chains")) private var chainsScopeRaw: String?
    @AppStorage(RightRailPrefs.scopeKey("prs")) private var prsScopeRaw: String?
    @AppStorage(RightRailPrefs.scopeKey("tickets")) private var ticketsScopeRaw: String?
    /// Commit / Push / Create PR on the selected checkout. Here so a write's note
    /// outlives a tab switch.
    @State private var gitStore = WorktreeGitStore()
    /// Here so the hourly refresh and the project scope run whichever tab is up.
    @State private var ticketsStore = LinearTicketsStore()
    /// Destinations visited since the rail appeared. They stay mounted (hidden) so a
    /// switch back finds them as they were; unvisited ones cost nothing.
    @State private var mounted: Set<RightRailPanel> = []
    /// The rail's width, for the head row in its titlebar slice: a toolbar item does
    /// not stretch to fill it on its own.
    @State private var headWidth: CGFloat = 0

    init() {
        // Older layouts (the stacked accordion, the Diff panel) are rewritten once,
        // before the first read, so the shortcuts and this view agree from then on.
        RightRailPrefs.migrate(.standard)
    }

    private var prefs: RightRailPrefs.State {
        _ = (viewRaw, queueRaw, orderRaw)
        return RightRailPrefs.state(RightRailPrefs.Stored(.standard)).showing(queueRaw ?? "prs")
    }

    private func show(_ panel: RightRailPanel) {
        follow = false // picking a tab means you want the tab, not the selection
        RightRailPrefs.stored(prefs.showing(panel.rawValue)).write(to: .standard)
    }

    private var selectedMeta: SessionMeta? {
        guard let id = model.selection else { return nil }
        return model.sessions.first(where: { $0.id == id })
    }

    /// The selected session's project (its main checkout): what Tickets scope to.
    private var root: String? {
        selectedMeta.map { model.repoRoot(forSession: $0) }
    }

    private var gitRefreshKey: String {
        guard let ctx = model.worktreeContext else { return "" }
        return ctx.sessionId + "\u{0}" + ctx.checkout + "\u{0}"
            + (model.changeStatBySession[ctx.sessionId]?.signature ?? "")
    }

    private var stack: RightRailPrefs.Stack {
        _ = (visibleRaw, stackOrderRaw)
        return RightRailPrefs.stack()
    }

    private var visiblePanels: [RightRailPanel] {
        if stacked { return stack.shown.compactMap(RightRailPanel.init(rawValue:)).filter { $0 != .worktree } }
        return [RightRailPanel(rawValue: prefs.destination) ?? .worktree]
    }

    var body: some View {
        // Collapsed, the panel stays mounted (hidden, at its width) under the strip, so
        // filters, scroll positions and review drafts survive the fold (state G).
        ZStack(alignment: .topLeading) {
            panel
                .frame(width: panelCollapsed ? railWidth : nil)
                .opacity(panelCollapsed ? 0 : 1)
                .allowsHitTesting(!panelCollapsed)
                .accessibilityHidden(panelCollapsed)
            if panelCollapsed { collapsedStrip }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { headWidth = $0 }
        .toolbar {
            // One stable item whose content changes, like the session's (see SessionContainer).
            ToolbarItem {
                if !panelCollapsed { headRow.frame(width: max(0, headWidth - 16)) }
            }
            .titlebarGlassHidden()
        }
        .onChange(of: panelCollapsed) { _, collapsed in
            if collapsed, model.panelNavigation.target?.railPanel != nil { model.focusTerminal() }
        }
        // ⌘⇧C / ⌘⇧P / ⌘⇧L open their tab: a pending request for a rail panel expands.
        .onChange(of: model.panelFocusRequest?.serial, initial: true) {
            if let request = model.panelFocusRequest, request.target.railPanel != nil,
               model.consumedPanelFocusSerial != request.serial { panelCollapsed = false; follow = false }
        }
    }

    /// Tabs (or the stacked show/hide chips) and the follow / collapse / stack buttons:
    /// the rail's own slice of the titlebar now that the rail is the inspector.
    private var headRow: some View {
        let p = prefs
        return HStack(spacing: 0) {
            // Stacked, the show/hide chips take the label row's place: one row, not two.
            if stacked { stackSelector }
            else { panelSwitch(p); Spacer(minLength: 0) }
            headButton("scope", on: follow,
                       help: follow ? "Stop following the selected session" : "Follow the selected session") {
                follow.toggle()
            }
            headButton("sidebar.right", on: panelCollapsed,
                       help: panelCollapsed ? "Expand the panel (⌥⌘0)" : "Collapse the panel (⌥⌘0)") {
                panelCollapsed.toggle()
            }
            Button { stacked.toggle() } label: {
                Image(systemName: stacked ? "rectangle.split.1x2.fill" : "rectangle.split.1x2")
                    .foregroundStyle(stacked ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .clickCursor()
            .padding(8)
            .help(stacked ? "Use tabs" : "Stack panels together")
            .accessibilityLabel(stacked ? "Use tabs" : "Stack panels together")
        }
    }

    private var panel: some View {
        let p = prefs
        let visible = visiblePanels
        return VStack(spacing: 0) {
            if follow {
                followLine
                Divider()
            } else if !stacked, visible[0].isQueue {
                scopeLine(visible[0])
                Divider()
            }
            // Following covers the tabs without unmounting them, so turning it off
            // finds the tab, scope and scroll as they were.
            panelLayout(visible)
                .opacity(follow ? 0 : 1)
                .allowsHitTesting(!follow)
                .accessibilityHidden(follow)
                .overlay(alignment: .top) { if follow { followed } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.appSurface)
        .onChange(of: visible, initial: true) { old, new in
            mounted.formUnion(new)
            for panel in old where !new.contains(panel) {
                releaseKeyboard(leaving: panel, for: new.first ?? .worktree)
            }
        }
        // Branch state for the git actions: re-read when the checkout or its change
        // signature moves. The Worktree viewer reads the change itself.
        .task(id: gitRefreshKey) { await gitStore.refresh(root: model.worktreeContext?.checkout, model: model) }
        .task { await ticketsStore.run() }
        // Tickets are project-scoped: the count follows the selected project even
        // while another destination is up.
        .onChange(of: root, initial: true) { ticketsStore.setRoot(root) }
    }

    // MARK: Stacked layout

    private static let stackGap: CGFloat = 10

    private func panelLayout(_ visible: [RightRailPanel]) -> some View {
        GeometryReader { geometry in
            let frames = panelFrames(visible, height: geometry.size.height)
            ZStack(alignment: .topLeading) {
                ForEach(RightRailPanel.allCases.filter { $0 != .worktree }) { panel in
                    if visible.contains(panel) || mounted.contains(panel) {
                        VStack(spacing: 0) {
                            if stacked { stackHeader(panel) }
                            destination(panel)
                                .modifier(RailPanelNavigation(panel: panel))
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        }
                        .frame(width: geometry.size.width,
                               height: frames[panel]?.height ?? geometry.size.height,
                               alignment: .top)
                        .clipped()
                        .overlay {
                            if stacked {
                                Rectangle().strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
                                    .allowsHitTesting(false)
                            }
                        }
                        .offset(y: frames[panel]?.minY ?? 0)
                        .modifier(RailDestinationVisibility(active: visible.contains(panel)))
                    }
                }
                if stacked {
                    ForEach(Array(visible.dropLast())) { panel in
                        if let index = visible.firstIndex(of: panel),
                           let frame = frames[panel], let next = frames[visible[index + 1]] {
                            resizeHandle(panel, nextPanel: visible[index + 1], frame: frame, next: next)
                        }
                    }
                    if visible.isEmpty {
                        Text("Choose panels above to show them here.")
                            .font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
    }

    private func resizeHandle(_ panel: RightRailPanel, nextPanel: RightRailPanel,
                              frame: CGRect, next: CGRect) -> some View {
        let combinedHeight = frame.height + next.height
        let minimumHeight = min(60, combinedHeight / 3)
        return DragResizeHandle(axis: .horizontal,
            value: sizeBinding(panel, next: nextPanel,
                               firstHeight: frame.height, secondHeight: next.height),
            min: minimumHeight,
            max: combinedHeight - minimumHeight,
            invert: false)
            .overlay {
                Capsule().fill(Color.secondary.opacity(0.65))
                    .frame(width: 28, height: 3)
                    .allowsHitTesting(false)
            }
            .offset(y: frame.maxY + Self.stackGap / 2 - 7)
            .zIndex(2)
            .help("Drag to resize \(panel.title) and \(nextPanel.title)")
    }

    private var sizes: [String: Double] {
        guard let data = sizesRaw.data(using: .utf8),
              let values = try? JSONDecoder().decode([String: Double].self, from: data) else { return [:] }
        return values.filter { $0.value.isFinite && $0.value > 0 }
    }

    private func panelFrames(_ panels: [RightRailPanel], height: CGFloat) -> [RightRailPanel: CGRect] {
        let weights = panels.map { sizes[$0.rawValue] ?? 1 }
        let total = weights.reduce(0, +)
        let contentHeight = max(0, height - (stacked ? Self.stackGap * CGFloat(max(0, panels.count - 1)) : 0))
        var y: CGFloat = 0
        var frames: [RightRailPanel: CGRect] = [:]
        for (index, panel) in panels.enumerated() {
            let h = contentHeight * weights[index] / max(total, .leastNonzeroMagnitude)
            frames[panel] = CGRect(x: 0, y: y, width: 0, height: h)
            y += h + (stacked ? Self.stackGap : 0)
        }
        return frames
    }

    private func sizeBinding(_ panel: RightRailPanel, next: RightRailPanel,
                             firstHeight: Double, secondHeight: Double) -> Binding<Double> {
        Binding(get: { firstHeight }, set: { height in
            var values = sizes
            let combined = (values[panel.rawValue] ?? 1) + (values[next.rawValue] ?? 1)
            let fraction = height / max(firstHeight + secondHeight, 1)
            values[panel.rawValue] = combined * fraction
            values[next.rawValue] = combined * (1 - fraction)
            if let data = try? JSONEncoder().encode(values), let raw = String(data: data, encoding: .utf8) {
                sizesRaw = raw
            }
        })
    }

    private func toggle(_ panel: RightRailPanel) {
        RightRailPrefs.storeStack(stack.setting(panel.rawValue, shown: !stack.visible.contains(panel.rawValue)))
    }

    private func move(_ panel: RightRailPanel, before target: RightRailPanel) {
        RightRailPrefs.storeStack(stack.moving(panel.rawValue, before: target.rawValue))
    }

    private var stackSelector: some View {
        let c = counts
        return HStack(spacing: 2) {
            ForEach(stack.order.compactMap(RightRailPanel.init(rawValue:)).filter { $0 != .worktree }) { panel in
                let selected = stack.visible.contains(panel.rawValue)
                Button { toggle(panel) } label: {
                    ViewThatFits(in: .horizontal) {
                        selectorLabel(panel, c, selected: selected, titled: true)
                        selectorLabel(panel, c, selected: selected, titled: false)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 5)
                    .contentShape(Rectangle())
                    .background(RoundedRectangle(cornerRadius: 5)
                        .fill(selected ? Color.appSelection : Color.clear))
                }
                .buttonStyle(.plain)
                .clickCursor()
                .help("\(selected ? "Hide" : "Show") \(panel.title). Drag to reorder; right-click for more.")
                .accessibilityLabel(panel.title)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                .modifier(RailPanelReordering(panel: panel, order: stack.order, move: move))
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
    }

    private func stackHeader(_ panel: RightRailPanel) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
            Label(panel.title, systemImage: panel.icon)
            Spacer(minLength: 0)
            Button { toggle(panel) } label: { Image(systemName: "xmark").font(.system(size: 9)) }
                .buttonStyle(.plain).clickCursor().help("Hide \(panel.title)")
                .accessibilityLabel("Hide \(panel.title)")
        }
        .font(.system(size: 11, weight: .semibold))
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Color.appPanelElevated)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(0.16)).frame(height: 1)
                .allowsHitTesting(false)
        }
        .modifier(RailPanelReordering(panel: panel, order: stack.order, move: move))
    }

    // MARK: Panel head

    /// The switch's order, from the design: the three queues, then Worktree.
    private static let switchOrder: [RightRailPanel] = [.chains, .prs, .tickets, .designs, .worktree]

    private func panelSwitch(_ p: RightRailPrefs.State) -> some View {
        let c = counts
        return HStack(spacing: 2) {
            ForEach(Self.switchOrder) { panel in
                let selected = p.destination == panel.rawValue
                Button { show(panel) } label: {
                    ViewThatFits(in: .horizontal) {
                        selectorLabel(panel, c, selected: selected, titled: true)
                        selectorLabel(panel, c, selected: selected, titled: false)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(selected ? Color.appSelection : Color.clear))
                }
                .buttonStyle(.plain)
                .clickCursor()
                .help(panel == .worktree ? worktreeHelp : panel.title)
                .accessibilityLabel(panel.title)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 5)
    }

    private func headButton(_ icon: String, on: Bool, help: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .foregroundStyle(on ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .clickCursor()
        .padding(.horizontal, 5).padding(.vertical, 8)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }

    /// The checkout Worktree shows, named in the tab's tooltip so the scope is never
    /// a guess; the viewer's own header spells out branch and path.
    private var worktreeHelp: String {
        guard let ctx = model.worktreeContext else { return "The selected session's worktree" }
        let branch = model.folderGitState(ctx.checkout)?.branch
            ?? selectedMeta.flatMap { model.folderGitState($0.cwd)?.branch }
        return "Worktree: \(ctx.checkout)" + (branch.map { " on \($0)" } ?? "")
    }

    private var live: RightPanelLive {
        RightPanelLive(
            handoffs: model.chainHandoffs.handoffs,
            sessions: Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
            activity: model.activities,
            prChecks: model.tracked.mapValues(\.snapshot.checks))
    }

    /// The orange counts, from the right panel's attention model (juancode-gxoe.4).
    private var counts: RightPanelCounts {
        rightPanelCounts(model.chains, live: live, prs: model.viewerPrs,
                         decisions: model.viewerPrDecisionIDs)
    }

    /// What the strip's hover text reads, built once per render rather than per button.
    private struct StripSource {
        var counts: RightPanelCounts
        var chains: ChainsPanel
        var prs: PrPanelGroups
    }

    private var stripSource: StripSource {
        let chains = chainsPanel(model.chains, live: live)
        return StripSource(
            counts: rightPanelCounts(model.chains, live: live, prs: model.viewerPrs,
                                     decisions: model.viewerPrDecisionIDs, panel: chains),
            chains: chains,
            prs: prPanelGroups(model.viewerPrs, slice: .all, decisions: model.viewerPrDecisionIDs))
    }

    // MARK: Collapsed strip (state G)

    private var collapsedStrip: some View {
        let src = stripSource
        let c = src.counts
        return VStack(spacing: 6) {
            if follow, let chain = selectedMeta.flatMap({ model.chain(forSession: $0.id) }) {
                ChainStripButton(chain: chain) { panelCollapsed = false }
            }
            ForEach(Self.switchOrder.filter(\.isQueue)) { panel in
                let help = stripHelp(panel, src)
                Button {
                    show(panel)
                    panelCollapsed = false
                } label: {
                    Image(systemName: panel.icon)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                        .overlay(alignment: .topTrailing) { stripBadge(panel, c) }
                }
                .buttonStyle(.plain)
                .clickCursor()
                .help(help)
                .accessibilityLabel(help)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
        .frame(width: 36)
        .frame(maxHeight: .infinity)
        .background(Color.appSurface)
    }

    /// The tab's count; on PRs a red dot replaces it while a PR's CI fails.
    @ViewBuilder private func stripBadge(_ panel: RightRailPanel, _ c: RightPanelCounts) -> some View {
        if panel == .prs, c.ciFailing {
            Circle().fill(Color.red).frame(width: 7, height: 7).offset(x: 1, y: -1)
        } else {
            count(panel, c).scaleEffect(0.9).offset(x: 3, y: -4) // keeps the badge inside the 36 px strip
        }
    }

    /// The hover text: the tab and what needs you, then its top item.
    private func stripHelp(_ panel: RightRailPanel, _ src: StripSource) -> String {
        let c = src.counts
        switch panel {
        case .chains:
            let row = src.chains.needsYou.first
            let top = row.map { r in
                r.questions.first.map { "\($0.summary) · \(Self.age($0.createdAt))" }
                    ?? "\(r.chain.name): CI failing"
            }
            return ["Chains · \(c.chains) need\(c.chains == 1 ? "s" : "") you", top].compactMap { $0 }.joined(separator: "\n")
        case .prs:
            let g = src.prs
            let top = (g.decisionNeeded + g.reviewRequested + g.mineWaiting).first
            return ["PRs · \(c.prs) need\(c.prs == 1 ? "s" : "") you" + (c.ciFailing ? " · CI failing" : ""),
                    top.map { "#\($0.pr.number) \($0.pr.title)" }].compactMap { $0 }.joined(separator: "\n")
        case .tickets, .worktree, .designs:
            return panel.title
        }
    }

    /// "4 m", "2 h", "3 d" since an epoch-ms stamp.
    private static func age(_ ms: Int) -> String {
        let m = max(0, (Int(Date().timeIntervalSince1970 * 1000) - ms) / 60_000)
        return m < 60 ? "\(m) m" : m < 1440 ? "\(m / 60) h" : "\(m / 1440) d"
    }

    // MARK: Scope line

    private func scope(_ panel: RightRailPanel) -> RightRailPrefs.Scope {
        switch panel {
        case .chains: RightRailPrefs.Scope(raw: chainsScopeRaw)
        case .prs: RightRailPrefs.Scope(raw: prsScopeRaw)
        case .tickets: RightRailPrefs.Scope(raw: ticketsScopeRaw)
        case .worktree, .designs: .all
        }
    }

    /// Repo roots of the agent sessions in the sidebar.
    private var scopeProjects: [String] {
        Array(Set(model.sessions.filter { $0.kind == .agent && !$0.archived }
            .map { model.repoRoot(forSession: $0) })).sorted()
    }

    /// Epics that live chains drive (`Chain.epic`).
    private var scopeEpics: [String] {
        Array(Set(model.chains.activeRoots.compactMap(\.epic))).sorted()
    }

    private func scopeTitle(_ scope: RightRailPrefs.Scope) -> String {
        switch scope {
        case .all: "All projects"
        case .project(let path): URL(fileURLWithPath: path).lastPathComponent
        case .epic(let id): id
        }
    }

    private func scopeLine(_ panel: RightRailPanel) -> some View {
        let current = scope(panel)
        let set = { (s: RightRailPrefs.Scope) in RightRailPrefs.setScope(s, for: panel.rawValue) }
        return HStack(spacing: 0) {
            Menu {
                Button("All projects") { set(.all) }
                if !scopeProjects.isEmpty {
                    Section("Projects") {
                        ForEach(scopeProjects, id: \.self) { path in
                            Button(scopeTitle(.project(path))) { set(.project(path)) }.help(path)
                        }
                    }
                }
                if !scopeEpics.isEmpty {
                    Section("Epics") {
                        ForEach(scopeEpics, id: \.self) { id in Button(id) { set(.epic(id)) } }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(scopeTitle(current)).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .clickCursor()
            .help("Scope of \(panel.title)")
            .accessibilityLabel("\(panel.title) scope: \(scopeTitle(current))")
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
    }

    // MARK: Follow selection (state E)

    private var followLine: some View {
        HStack(spacing: 4) {
            Image(systemName: "scope").font(.system(size: 10))
            Text("Following: " + (selectedMeta.map { $0.title.isEmpty ? $0.id : $0.title } ?? "nothing selected"))
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11))
        .foregroundStyle(.tint)
        .padding(.horizontal, 10).padding(.vertical, 5)
    }

    @ViewBuilder private var followed: some View {
        if let meta = selectedMeta {
            FollowSelectionPanel(meta: meta).id(meta.id)
        } else {
            EmptyPanelState(icon: "scope", title: "Nothing selected",
                            text: "Select a session in the sidebar to see its chain, ticket and PR here.") {
                EmptyPanelLink(title: "Stop following") { follow = false }
            }
        }
    }

    private func selectorLabel(_ q: RightRailPanel, _ c: RightPanelCounts, selected: Bool, titled: Bool) -> some View {
        HStack(spacing: 3) {
            Image(systemName: q.icon).font(.system(size: 10))
                .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            if titled {
                Text(q.title)
                    .font(.system(size: 10, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .lineLimit(1).fixedSize()
            }
            count(q, c)
        }
        .fixedSize()
    }

    /// Orange counts for what needs you; Tickets never has one, by design.
    /// `c` is computed once per body: it scans every session and handoff.
    @ViewBuilder private func count(_ q: RightRailPanel, _ c: RightPanelCounts) -> some View {
        switch q {
        case .prs: if c.prs > 0 { actionable(c.prs) }
        case .chains: if c.chains > 0 { actionable(c.chains) }
        case .tickets, .worktree, .designs: EmptyView()
        }
    }

    private func actionable(_ n: Int) -> some View {
        Text("\(n)")
            .font(.system(size: 9, weight: .bold, design: .rounded))
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(Capsule().fill(Color.orange.opacity(0.22)))
            .foregroundStyle(.orange)
    }

    // MARK: Destinations

    @ViewBuilder private func destination(_ panel: RightRailPanel) -> some View {
        switch panel {
        case .worktree:
            VStack(spacing: 0) {
                if model.worktreeContext != nil {
                    WorktreeGitActions(store: gitStore)
                        .padding(.bottom, 2)
                }
                WorktreeRailPanel()
            }
        case .prs:
            PrsPanel(slice: Binding(get: { ViewerPrSlice(storedRaw: filterRaw) },
                                    set: { filterRaw = $0.rawValue }))
        case .chains:
            ChainsRailPanel()
        case .tickets:
            EpicTicketsPanel(linearStore: ticketsStore, root: root)
        case .designs:
            DesignsRailPanel(root: root)
        }
    }

    /// A destination going behind another must not keep the keyboard: hand it back
    /// to the terminal if the hidden one held it (a queue's row navigation, or a
    /// Worktree review draft). Skipped while a panel-focus request for the new
    /// destination is pending, so a shortcut that switches and focuses still lands.
    private func releaseKeyboard(leaving old: RightRailPanel, for new: RightRailPanel) {
        if let request = model.panelFocusRequest, request.target.railPanel == new,
           model.consumedPanelFocusSerial != request.serial { return }
        if let target = model.panelNavigation.target, target.railPanel == old {
            model.focusTerminal()
        } else if old == .worktree,
                  let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                  editor.isEditable, !editor.isFieldEditor {
            model.focusTerminal()
        }
    }
}

/// A typed prefix prevents text dragged from a terminal or ticket moving panels.
private struct RailPanelReordering: ViewModifier {
    let panel: RightRailPanel
    let order: [String]
    let move: (RightRailPanel, RightRailPanel) -> Void
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .draggable("juancode.rail." + panel.rawValue)
            .dropDestination(for: String.self) { items, _ in
                guard let raw = items.first, raw.hasPrefix("juancode.rail."),
                      let source = RightRailPanel(rawValue: String(raw.dropFirst("juancode.rail.".count))),
                      source != panel else { return false }
                move(source, panel)
                return true
            } isTargeted: { targeted = $0 }
            .overlay(alignment: .top) {
                if targeted { Rectangle().fill(Color.accentColor).frame(height: 2).allowsHitTesting(false) }
            }
            .contextMenu {
                if let index = order.firstIndex(of: panel.rawValue) {
                    Button("Move Up") {
                        if index > 0, let previous = RightRailPanel(rawValue: order[index - 1]) { move(panel, previous) }
                    }.disabled(index == 0)
                    Button("Move Down") {
                        if index + 1 < order.count, let next = RightRailPanel(rawValue: order[index + 1]) { move(next, panel) }
                    }.disabled(index == order.count - 1)
                }
            }
    }
}

/// A mounted destination that is not on screen: invisible, out of hit testing and
/// accessibility, and its controls disabled so they cannot take focus.
private struct RailDestinationVisibility: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        content
            .opacity(active ? 1 : 0)
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
            .disabled(!active)
            .zIndex(active ? 1 : 0)
    }
}

/// Commit, Push and Create PR for the selected session's own checkout, the git
/// writes the retired Diff panel offered. No file watcher: the Worktree viewer owns
/// reading the change, so this only reads the branch state when the checkout or
/// its change signature moves, and after its own writes. Writes go through the
/// selected session (the core's git frames are session-scoped) with `cwd` naming
/// that session's checkout.
@MainActor @Observable
final class WorktreeGitStore {
    struct Note: Equatable { var ok: Bool; var text: String }

    var gitState: GitState?
    var busy = false
    var note: Note?
    @ObservationIgnored private var root: String?

    func refresh(root: String?, model: AppModel) async {
        if root != self.root { note = nil; gitState = nil }
        self.root = root
        guard let root, model.core.unavailableReason(.changes) == nil else { return }
        let state = try? await model.core.gitState(cwd: root)
        // The selection may have moved on while git ran.
        guard root == self.root else { return }
        gitState = state
    }

    /// Stage everything in the checkout and commit it.
    func commit(message: String, model: AppModel) async -> Bool {
        guard let root, let sid = model.selection else { return false }
        busy = true
        defer { busy = false }
        do {
            let r = try await model.core.commitAll(sessionId: sid, cwd: root, message: message)
            note = Note(ok: true, text: "Committed \(r.sha) · \(r.subject)")
            await refresh(root: root, model: model)
            return true
        } catch {
            note = Note(ok: false, text: Self.message(error))
            return false
        }
    }

    func draftMessage(model: AppModel) async -> String? {
        guard let root, let sid = model.selection else { return nil }
        busy = true
        defer { busy = false }
        do {
            return try await model.core.draftCommitMessage(sessionId: sid, cwd: root)
        } catch {
            note = Note(ok: false, text: Self.message(error))
            return nil
        }
    }

    func push(model: AppModel) async {
        guard let root, let sid = model.selection else { return }
        busy = true
        defer { busy = false }
        do {
            let r = try await model.core.push(sessionId: sid, cwd: root)
            note = Note(ok: true, text: "Pushed \(r.branch).")
        } catch {
            note = Note(ok: false, text: Self.message(error))
        }
        await refresh(root: root, model: model)
    }

    /// Open a PR for the checkout's branch; gh pushes it first.
    func createPr(title: String, body: String, draft: Bool, model: AppModel) async -> PrCreateResult? {
        guard let root else { return nil }
        guard let reads = model.core.github else {
            note = Note(ok: false, text: model.core.unavailableReason(.github) ?? "This core cannot open pull requests.")
            return nil
        }
        busy = true
        defer { busy = false }
        do {
            let r = try await reads.createPr(cwd: root, title: title, body: body, draft: draft)
            note = Note(ok: true, text: r.created ? "Pull request created." : "A PR already exists for this branch.")
            model.refreshViewerPrs()
            await refresh(root: root, model: model)
            return r
        } catch {
            note = Note(ok: false, text: Self.message(error))
            return nil
        }
    }

    private static func message(_ error: Error) -> String {
        if let e = error as? GitHubError { return e.message }
        if let e = error as? ChangesError { return e.reason }
        return error.localizedDescription
    }
}

/// The Worktree section's git actions bar.
struct WorktreeGitActions: View {
    @Environment(AppModel.self) private var model
    let store: WorktreeGitStore

    @State private var showCommit = false
    @State private var showPr = false
    @State private var message = ""
    @State private var prTitle = ""
    @State private var prBody = ""
    @State private var prDraft = false
    @State private var prResult: PrCreateResult?

    private var state: GitState? { store.gitState }
    private var detached: Bool { state?.detached ?? false }
    private var hasRemote: Bool { state?.remote ?? false }
    /// A PR from the default branch has nothing to merge into; gh would refuse anyway.
    private var onTrunk: Bool { ["main", "master"].contains(state?.branch ?? "") }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button { showCommit.toggle(); showPr = false } label: {
                    Label("Commit", systemImage: "checkmark.circle")
                }
                .popover(isPresented: $showCommit, arrowEdge: .bottom) { commitForm }
                .help("Stage every change in this checkout and commit")

                if (state?.ahead ?? 0) > 0, hasRemote, !detached {
                    Button { Task { await store.push(model: model) } } label: {
                        Label("Push \(state?.ahead ?? 0)", systemImage: "arrow.up.circle")
                    }
                    .disabled(store.busy)
                }

                Button {
                    if prTitle.isEmpty, let b = state?.branch { prTitle = humanizeBranch(b) }
                    showPr.toggle(); showCommit = false
                } label: {
                    Label("Create PR", systemImage: "arrow.triangle.pull")
                }
                .disabled(!hasRemote || detached || onTrunk)
                .popover(isPresented: $showPr, arrowEdge: .bottom) { prForm }
                .help(onTrunk ? "On \(state?.branch ?? "main"): switch to a branch to open a PR"
                      : !hasRemote ? "No remote to open a PR against" : "Push this branch and open a PR")
                Spacer(minLength: 0)
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .font(.system(size: 11))
            .clickCursor()

            if let note = store.note {
                Text(note.text)
                    .font(.system(size: 10))
                    .foregroundStyle(note.ok ? .green : .red)
                    .lineLimit(2).help(note.text)
            }
        }
        .padding(.horizontal, 10).padding(.top, 4)
    }

    private var commitForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $message)
                .font(.system(size: 12))
                .frame(height: 90)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
            HStack {
                Button("✨ Generate") {
                    Task { if let m = await store.draftMessage(model: model) { message = m } }
                }
                .disabled(store.busy)
                .clickCursor()
                Spacer()
                Button("Commit all") {
                    Task {
                        if await store.commit(message: message.trimmingCharacters(in: .whitespacesAndNewlines),
                                              model: model) {
                            message = ""
                            showCommit = false
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(store.busy || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .clickCursor()
            }
            .controlSize(.small)
            Text("Stages every change (git add -A) then commits on \(state?.branch ?? "the current branch").")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .padding(12).frame(width: 320)
    }

    private var prForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let r = prResult {
                Text(r.created ? "Pull request opened." : "A PR already exists for this branch.")
                    .font(.system(size: 12))
                Link(r.url, destination: URL(string: r.url) ?? URL(string: "https://github.com")!)
                    .font(.system(size: 11)).lineLimit(1)
                Button("Done") { prResult = nil; showPr = false }.controlSize(.small).clickCursor()
            } else {
                TextField("PR title", text: $prTitle)
                    .textFieldStyle(.roundedBorder).font(.system(size: 12))
                TextEditor(text: $prBody)
                    .font(.system(size: 12))
                    .frame(height: 80)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
                HStack {
                    Toggle("Draft", isOn: $prDraft).toggleStyle(.checkbox).font(.system(size: 11))
                    Spacer()
                    Button("Create PR") {
                        Task {
                            prResult = await store.createPr(title: prTitle, body: prBody,
                                                            draft: prDraft, model: model)
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(store.busy || prTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                    .clickCursor()
                }
                .controlSize(.small)
                Text((state?.dirty ?? false)
                     ? "Uncommitted changes stay out of the PR: commit them first."
                     : "Pushes the branch first, then opens the PR.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .padding(12).frame(width: 320)
    }
}

private struct RailPanelNavigation: ViewModifier {
    let panel: RightRailPanel
    func body(content: Content) -> some View {
        if let target = panel.focusTarget { content.panelNavigation(target) }
        else { content }
    }
}
