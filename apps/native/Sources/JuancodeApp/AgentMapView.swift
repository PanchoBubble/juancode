import SwiftUI
import JuancodeCore
import JuancodeClient
import JuancodeWire

// AgentMapView hosts the Agents at work list, side panels, tucked-session handles, and
// toolbar/sidebar command routing.

/// A sidebar click the open map follows (juancode-l4im.12): a session row selects its pebble, a
/// chain card (by slug) focuses the chain.
enum AgentMapSidebarPick: Equatable {
    case session(String)
    case chain(String)
    /// A project header: focuses its territory (juancode-tsoj.5).
    case project(String)
}

/// The sidebar entry: opens the map over the detail area.
struct AgentMapSidebarRow: View {
    @Environment(AppModel.self) private var model
    @State private var hovering = false

    var body: some View {
        // Pebbles, not rows: an earlier session of a lineage docks on its successor's pebble.
        let rows = model.sessions.filter { $0.kind == .agent && !$0.archived }
        let ids = Set(rows.map(\.id))
        let count = rows.count - Set(rows.compactMap(\.successorOf)).intersection(ids).count
        Button { model.openAgentMap() } label: {
            HStack(spacing: SidebarStyle.rowSpacing) {
                Image(systemName: "circle.hexagongrid").font(.system(size: 11))
                    .foregroundStyle(SidebarStyle.textDim)
                    .frame(width: SidebarStyle.iconSize)
                Text("Agents at work").font(.system(size: 12, weight: model.showingAgentMap ? .semibold : .regular))
                    .foregroundStyle(SidebarStyle.textStrong)
                Spacer(minLength: 8)
                if count > 0 {
                    Text("\(count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(SidebarStyle.textFaint)
                }
            }
            .padding(.horizontal, SidebarStyle.rowPadX + 2)
            .frame(height: SidebarStyle.rowHeight)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(model.showingAgentMap ? SidebarStyle.selection : hovering ? SidebarStyle.headerOpen : .clear))
        }
        .buttonStyle(.plain)
        .clickCursor()
        .onHover { hovering = $0 }
        .help("Agents at work: every session on one map")
    }
}

// MARK: - Look

/// The map's fixed charcoal look; colour means state and nothing else.
enum AgentMapStyle {
    static let canvas = Color(red: 0.106, green: 0.106, blue: 0.110)
    static let chainGround = Color.white.opacity(0.045)
    static let groupGround = Color.white.opacity(0.035)
    static let groundEdge = Color.white.opacity(0.06)
    static let hollow = Color(red: 0.067, green: 0.067, blue: 0.071)
    static let cellEdge = Color.white.opacity(0.08)
    static let label = Color.white.opacity(0.92)
    static let labelDim = Color.white.opacity(0.5)
    static let ink = Color(red: 0.11, green: 0.10, blue: 0.09)
    static let badge = Color(red: 0.23, green: 0.23, blue: 0.24)
    /// v3 pebble inks (agents-at-work-v3-fable.fig): #F4F2EC provider mark, #ECE9E3 lead ring,
    /// #161617 core, #3A2719 needs-you umber core, #1B1B1C badge glyph and outline.
    static let providerInk = Color(red: 0.9569, green: 0.9490, blue: 0.9255)
    static let leadRing = Color(red: 0.9255, green: 0.9137, blue: 0.8902)
    static let core = Color(red: 22 / 255, green: 22 / 255, blue: 23 / 255)
    static let needsCore = Color(red: 0.2275, green: 0.1529, blue: 0.0980)
    static let badgeInk = Color(red: 27 / 255, green: 27 / 255, blue: 28 / 255)
    /// Context use from which the hairline turns warm (Neon: earlier than 90%).
    static let contextWarning = 0.85

    /// A project's quiet accent (juancode-l4im.60): the one place colour names something other
    /// than state, so it stays on ground edges, a project name and small dots, never a fill.
    static func project(_ project: String) -> Color {
        Color(hue: MapProjects.hue(project), saturation: 0.42, brightness: 0.86)
    }

    static func color(_ s: MapState) -> Color {
        switch s {
        case .working: Color(red: 0.9098, green: 0.7608, blue: 0.3294)  // #E8C254
        case .starting: WorkspaceTheme.inProgress
        case .needsYou: Color(red: 0.9412, green: 0.5882, blue: 0.3686)  // #F0965E
        case .stalled: Color(red: 0.65, green: 0.55, blue: 0.91)
        // Only blocking failures stay .failed on the map (juancode-jx9m.15): the attention colour, not red.
        case .failed: Color(red: 0.9412, green: 0.5882, blue: 0.3686)  // #F0965E
        case .done: Color(red: 0.48, green: 0.79, blue: 0.49)
        case .idle: Color(red: 0.55, green: 0.74, blue: 0.91)
        case .exited: Color(red: 0.60, green: 0.60, blue: 0.60)
        }
    }

    static func name(_ s: MapState) -> String {
        switch s {
        case .working: "Working"
        case .starting: "Starting"
        case .needsYou: "Needs you"
        case .stalled: "Stalled"
        case .failed: "Blocked"
        case .done: "Done"
        case .idle: "Idle"
        case .exited: "Exited"
        }
    }
}

// MARK: - Camera (shared with DesignsPanel docCanvas)

/// World → screen transform used by the Designs doc canvas, its zoom pill and its minimap.
struct AgentMapCamera: Equatable {
    var zoom: Double = 1
    /// Where the world origin sits on screen.
    var offset: CGPoint = .zero

    private static let phi = (1 + 5.0.squareRoot()) / 2
    /// Zoom steps by √φ: … 62 · 79 · 100 · 127 · 162 % …, down to about 6%; zooming in has no
    /// design cap (juancode-m3mt.2), only the numeric `ceiling`.
    static let steps: [Double] = (-12...4).map { pow(phi, Double($0) / 2) }
    static let floor = steps.first!
    /// shortcut: a numeric guard, not a design cap. Raise it if anyone hits it.
    static let ceiling = 1000.0
    /// Fit goes below `floor` if that is what frames the whole canvas.
    static let fitFloor = 0.01

    func toScreen(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * zoom + offset.x, y: p.y * zoom + offset.y) }
    func toWorld(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - offset.x) / zoom, y: (p.y - offset.y) / zoom) }

    /// The point under `anchor` stays under it. A camera Fit put below `floor` may stay there.
    mutating func setZoom(_ z: Double, around anchor: CGPoint) {
        let next = min(max(z, min(Self.floor, zoom)), Self.ceiling)
        let w = toWorld(anchor)
        zoom = next
        offset = CGPoint(x: anchor.x - w.x * next, y: anchor.y - w.y * next)
    }

    /// `zoom` fixes the zoom instead of solving for it, and only centres `bounds`.
    static func fit(_ bounds: CGRect, in size: CGSize, insets: EdgeInsets, zoom: Double? = nil) -> AgentMapCamera {
        let w = max(1, size.width - insets.leading - insets.trailing)
        let h = max(1, size.height - insets.top - insets.bottom)
        guard bounds.width > 0, bounds.height > 0 else {
            return AgentMapCamera(zoom: 1, offset: CGPoint(x: insets.leading + w / 2, y: insets.top + h / 2))
        }
        let z = zoom ?? min(max(min(w / bounds.width, h / bounds.height), fitFloor), 1)
        return AgentMapCamera(zoom: z, offset: CGPoint(x: insets.leading + w / 2 - bounds.midX * z,
                                                       y: insets.top + h / 2 - bounds.midY * z))
    }

    /// One √φ zoom step in or out around the view's centre; nil past `floor` or `ceiling`.
    func stepped(_ up: Bool, in size: CGSize) -> AgentMapCamera? {
        let z = up ? Self.steps.first { $0 > zoom * 1.001 } ?? zoom * Self.phi.squareRoot()
            : Self.steps.last { $0 < zoom / 1.001 }
        guard let z, z <= Self.ceiling else { return nil }
        var next = self
        next.setZoom(z, around: CGPoint(x: size.width / 2, y: size.height / 2))
        return next
    }

    /// The same zoom with `world` at the centre of a view of `size`.
    func centred(on world: CGPoint, in size: CGSize) -> AgentMapCamera {
        AgentMapCamera(zoom: zoom, offset: CGPoint(x: size.width / 2 - world.x * zoom, y: size.height / 2 - world.y * zoom))
    }
}

// MARK: - View

struct AgentMapView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// What the last body built, read by the parts' actions when they fire. Not observed:
    /// writing it redraws nothing (juancode-m3mt.17).
    private final class Latest {
        var containerWidth = 0.0
        var frame: Frame?
    }
    @State private var latest = Latest()
    // Selection and navigation (juancode-l4im.6). Backed by `AppModel.agentMapLastSession`
    // so Back/Forward history and leaving/returning to the map share the same selection.
    private var selected: String? {
        get { model.agentMapLastSession }
        nonmutating set { model.agentMapLastSession = newValue }
    }
    private var hovered: String? {
        get { model.agentMapHoveredSession }
        nonmutating set { model.hoverOnAgentMap(newValue) }
    }
    /// The focus lens (juancode-tsoj.5): a chain, origin or project; Esc undoes it.
    /// Kept on the model so the sidebar outlines the same scope.
    private var focusScope: MapFocusScope? {
        get { model.agentMapFocusScope }
        nonmutating set { model.agentMapFocusScope = newValue }
    }
    @FocusState private var focused: Bool
    @State private var panelWidth = AgentMapPanelWidth.work
    /// The open session panel's tab, for `sessionTabOf` only, so a resumed session gets its own back.
    @State private var sessionTab = AgentMapSessionPanel.Tab.terminal
    @State private var sessionTabOf: String?
    /// Sessions tucked to the map's edge by a canvas click (AgentMapTuckedHandle.swift).
    @State private var tucks = AgentMapTucks()
    /// The width the owner dragged the session panel to (Work at that size), 0 for none (juancode-l4im.37).
    @AppStorage("agentMap.sessionPanel.width") private var panelFreeWidth = 0.0
    /// The same for two panes side by side, which need more room than one.
    @AppStorage("agentMap.splitPanel.width") private var splitFreeWidth = 0.0
    /// Follow the repo of the session selected in the sidebar.
    // The right panel's open tab (juancode-l4im.41): it takes the session panel's place.
    @State private var panel: MapPanelTab?
    @AppStorage("workspace.outputs.allProjects") private var allOutputProjects = true
    @State private var compactInboxOpen = false
    /// The output inbox beside the list in a wide window; a narrow one overlays it.
    @AppStorage("agentMap.outputs.open") private var wideInboxOpen = false
    @FocusState private var inboxToggleFocused: Bool
    // The PRs panel (juancode-l4im.9).
    @AppStorage("agentMap.prsPanel.width") private var prsWidth = AgentMapPanelWidth.peekWidth
    @AppStorage("agentMap.designsPanel.width") private var designsWidth = 320.0
    @State private var prScope: MapPrScope?
    @State private var selectedPr: String?
    // The Assistant (juancode-l4im.11): also in the session panel's place, at its snap widths.
    /// The Assistant panel's dragged width; it opens at 521.
    @State private var assistantWidth = AgentMapPanelWidth.peekWidth
    // The design the Designs button reopens.
    @State private var lastDesign: ShownDesignFrame?
    // The Designs tab (juancode-l4im.42): its scope chip and the chat pin shared with the canvas.
    @State private var designsAll: Bool?
    @State private var designPin: String?
    // The Tickets tab (juancode-l4im.45): its scope and picked ticket.
    @State private var ticketScope: MapTicketScope?
    @State private var pickedTicket: String?
    @State private var ticketDetail: WorkspaceTicketKey?
    // Question drafts shared with the Assistant panel (reconciled by question ID).
    @State private var questionStore = AgentMapQuestionStore()
    // Last settled panel state + active settle window so an animated resize of an already-open
    // session panel holds PTY resize until the slide finishes.
    @State private var settledPanelMotion: AgentMapPanelMotion?
    @State private var panelResizeSettling = false
    /// Live pebbles' latest tools for tucked-session handles (AgentMapLiveActivity.swift).
    @State private var live = AgentMapLiveActions()
    @AppStorage("agentMap.liveOnly") private var liveOnly = false
    @AppStorage("session.bottomPanel.height") private var shellHeight = 240.0

    /// Height reserved for bottom map chrome (used by `AgentMapQuestionCard.offset`).
    nonisolated static let bottomChromeHeight: CGFloat = 146

    /// One render's worth of map: what every panel and command helper below reads.
    private struct Frame {
        var map: AgentMap
        /// The map as the sidebar's project filter and live-only toggle show it.
        var shown: AgentMap
        var nav: MapNavigation
        var shownById: [String: MapSession]
        /// Top-level project & origin groups for picker/panel counts.
        var groups: [MapProjects.Group] = []
        /// What the focus lens lights, juancode-tsoj.5.
        var lens: MapFocusResolution?
    }

    var body: some View {
        let _ = PerfMonitor.record(.mapBody)
        let store = model.mapStore
        let map = store.map
        let project = model.agentMapProject
        let groups = store.groups
        let filtered = MapProjects.showing(map, groups: groups, project: project)
        let shown = liveOnly ? AgentMapGeometry.active(filtered, keeping: model.unreadResultSessionIds.union(selected.map { [$0] } ?? [])) : filtered
        let nav = store.nav
        let selectedSession = selected.flatMap { model.panelSession($0) }
        let focusLens = focusScope.map { $0.resolve(in: shown, groups: groups) }
        let shownById = Dictionary(shown.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let f = Frame(map: map, shown: shown, nav: nav, shownById: shownById, groups: groups, lens: focusLens)
        GeometryReader { outer in
            // Desktop keeps the output inbox beside tools and the selected terminal.
            // Below the room for a terminal, PR panel and inbox (480 + 320 + 276),
            // tools and outputs overlay the same mounted terminal instead of resizing it.
            let design = model.designs.shown
            let tab = panel ?? (design != nil ? .designs : nil)
            let total = outer.size.width
            let compact = total < 1080
            let pebble = selectedSession
            let split = pebble.flatMap(splitPair)
            let inboxOpen = compact ? compactInboxOpen : wideInboxOpen
            let railWidth = compact || wideInboxOpen ? min(276.0, total) : 0
            let freeWidth = split == nil ? panelFreeWidth : splitFreeWidth
            let toolRoom = compact ? total : max(0, total - railWidth)
            let toolWidth: Double = switch tab {
            case .assistant: min(max(assistantWidth, min(AgentMapPanelWidth.peekWidth, toolRoom)), toolRoom)
            case .tickets: toolRoom
            case .designs: AgentMapPanelWidth.prsWidth(designsWidth, in: toolRoom, besideSession: true)
            case .prs: AgentMapPanelWidth.prsWidth(prsWidth, in: toolRoom, besideSession: !compact && pebble != nil)
            case nil: 0
            }
            let tw = compact ? 0 : railWidth + toolWidth
            let replacesCanvas = tab == .tickets || tab == .designs || tab == .assistant
            let coveringTerminal = (compact && (compactInboxOpen || tab != nil)) || replacesCanvas
            // Tools that replace the canvas retain the existing terminal underneath.
            let terminalInset = replacesCanvas && !compact ? railWidth : tw
            // What the session panel may take: the whole window, or what the side panel leaves.
            let room = total - terminalInset
            let sw = pebble == nil && model.savedOutput == nil ? 0
                : panelWidth.width(in: total, free: freeWidth, beside: terminalInset)
            let pw = tw + (replacesCanvas ? 0 : sw)
            let savedWidth = model.savedOutput != nil ? panelWidth.width(in: total, free: panelFreeWidth) : 0
            let stableMapWidth = toolRoom
            let mapSize = CGSize(width: max(0, total - pw), height: outer.size.height)
            let visibleMapWidth = max(0, total - max(pw, savedWidth))
            let mapTrailingInset = max(0, stableMapWidth - visibleMapWidth)
            let mapCovered = Self.isMapCovered(
                totalWidth: total, compact: compact, tab: tab, designShown: design != nil,
                compactInboxOpen: compactInboxOpen, replacesCanvas: replacesCanvas,
                railWidth: railWidth, toolWidth: toolWidth, sessionWidth: sw,
                panelWidthSum: pw, savedWidth: savedWidth, showingDiffReview: model.showingDiffReview
            )
            let tuckedCovered = Self.isTuckedHandleCovered(
                showingDiffReview: model.showingDiffReview,
                savedOutputOpen: model.savedOutput != nil,
                savedWidth: savedWidth,
                trailingOffset: tw
            )
            let _ = { latest.containerWidth = total; latest.frame = f }()
            let panelMotion = AgentMapPanelMotion(sessionOpen: pebble != nil, tab: tab, panelWidth: panelWidth,
                                                  tucked: tucks.ids,
                                                  compactInboxOpen: compact && compactInboxOpen,
                                                  savedOutputOpen: model.savedOutput != nil)
            let panelAnimation = AgentMapPanelMotion.animation(reduceMotion: reduceMotion)
            let panelResizing = !reduceMotion && panelMotion.sessionOpen
                && (panelResizeSettling || panelMotion.defersTerminalResize(from: settledPanelMotion, reduceMotion: reduceMotion))
            let panelHeight = max(0, outer.size.height - (compact ? 32 : 0))
            // With no session open, a project's shells sit under the list.
            let soloShell = pebble == nil && design == nil && model.bottomTerminalShown && visibleMapWidth > 1
                ? model.mapShellCwd : nil
            let soloShellHeight = soloShell == nil ? 0 : AgentMapShellArea.height(shellHeight, available: panelHeight)
            VStack(spacing: 0) {
                if compact {
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        Button {
                            compactInboxOpen.toggle()
                        } label: {
                            Label("Outputs \(model.savedResults.filter { $0.isUnreadResult }.count) · Needs you \(WorkspaceNeedsYou(model, project: allOutputProjects ? nil : project).count)",
                                  systemImage: "sidebar.right")
                        }
                        .buttonStyle(WorkspaceButtonStyle(role: compactInboxOpen ? .selected : .quiet))
                        .keyboardShortcut("i", modifiers: [.command, .option])
                        .focused($inboxToggleFocused)
                        .help("Toggle output inbox and pending decisions (⌥⌘I)")
                        .accessibilityIdentifier("workspace.outputInbox.toggle")
                    }
                    .padding(.horizontal, 8).frame(height: 32)
                    .background(WorkspaceTheme.panel)
                }
                ZStack(alignment: .topTrailing) {
                    if total > 0 {
                        ZStack(alignment: .topLeading) {
                            AgentMapDenseList(map: shown, groups: groups, selected: selected,
                                              panes: sw == 0 ? [] : split.map { [$0.pair.first, $0.pair.second] } ?? pebble.map { [$0.id] } ?? [],
                                              openSession: { if model.openMapSession($0, savedOutput: false) { showTerminalPanel($0) } },
                                              splitSession: splitSession,
                                              backgroundTap: mapBackgroundTap,
                                              action: { live.action($0, live: true) })
                                .padding(.trailing, mapTrailingInset)
                                .frame(width: stableMapWidth, height: max(0, panelHeight - soloShellHeight))
                                .clipped()
                                .disabled(mapCovered)
                                .focusable().focused($focused).focusEffectDisabled()
                                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .tab, .return]) { handleKey($0, f) }
                                .onAppear { focused = true }
                            // A design takes over the canvas (juancode-l4im.10); the map stays mounted beneath.
                            if let design {
                                DesignFrameViewer(shown: design, pin: $designPin, inspectorShown: false)
                                    .id(design.path)
                                    .frame(width: mapSize.width, height: panelHeight)
                                    .clipped()
                            }
                        }
                        .frame(width: outer.size.width, height: panelHeight, alignment: .topLeading)
                        .background { compactMapRequests(f) }
                        .allowsHitTesting(pw < total)
                        .accessibilityHidden(pw >= total)
                        .zIndex(0)
                    }
                    if let soloShell {
                        AgentMapShellArea(cwd: soloShell, available: panelHeight)
                            .frame(width: visibleMapWidth)
                            .frame(width: outer.size.width, height: panelHeight, alignment: .bottomLeading)
                            .onDisappear { if model.agentMapLastSession == nil { focused = true } }
                            .zIndex(0.5)
                    }
                    if let pebble, sw > 0 {
                        Group {
                            if let split {
                                AgentMapSplitPanes(pair: split.pair, first: split.first, second: split.second, active: pebble.id,
                                                   activate: { selected = $0 }, keep: keepPane, tuck: tuckSelected,
                                                   deferResize: panelResizing)
                                    .id("split:\(split.first.id):\(split.second.id)")
                            } else {
                                MapPartHost(key: SessionPanelKey.make(
                                    session: pebble, nav: nav, shownById: shownById, width: panelWidth,
                                    tab: sessionTabOf == pebble.id ? sessionTab : .terminal,
                                    deferResize: panelResizing
                                )) {
                                    sessionPanel(pebble, deferResize: panelResizing)
                                }
                                .equatable()
                            }
                        }
                        .frame(width: sw, height: panelHeight)
                        .modifier(SessionSplitDrop(target: pebble.id, enabled: !coveringTerminal))
                        .overlay(alignment: .leading) {
                            DragResizeHandle(axis: .vertical,
                                             value: Binding(get: { sw }, set: { w in
                                                 let landed = AgentMapPanelWidth.settle(w, in: room)
                                                 let free = landed.free ?? (landed.mode == .work ? 0 : freeWidth)
                                                 if split == nil { panelFreeWidth = free } else { splitFreeWidth = free }
                                                 panelWidth = landed.mode
                                             }),
                                             min: min(AgentMapPanelWidth.minFree, room), max: room, previewOnly: true)
                                .offset(x: -7)
                        }
                        .opacity(replacesCanvas ? 0 : 1)
                        .allowsHitTesting(!coveringTerminal)
                        .accessibilityHidden(coveringTerminal)
                        .offset(x: -terminalInset)
                        .transition(.move(edge: .trailing))
                        .zIndex(1)
                    }
                    if let tab {
                        MapPartHost(key: RightPanelKey.make(
                            tab: tab, map: map, nav: nav, selected: selected,
                            prScope: prScope, selectedPr: selectedPr,
                            designsAll: designsAll, designPin: designPin,
                            ticketScope: ticketScope, pickedTicket: pickedTicket,
                            projectFilter: project
                        )) {
                            rightPanel(tab)
                        }
                        .equatable()
                            .frame(width: toolWidth, height: panelHeight)
                            .clipped()
                            .overlay(alignment: .leading) {
                                if tab == .assistant {
                                    DragResizeHandle(axis: .vertical,
                                                     value: Binding(get: { toolWidth }, set: { assistantWidth = $0 }),
                                                     min: min(AgentMapPanelWidth.peekWidth, toolRoom), max: toolRoom, previewOnly: true)
                                        .offset(x: -7)
                                } else if tab == .designs {
                                    let bounds = AgentMapPanelWidth.prsWidthBounds(in: toolRoom, besideSession: true)
                                    DragResizeHandle(axis: .vertical,
                                                     value: Binding(get: { toolWidth }, set: { designsWidth = $0 }),
                                                     min: bounds.lowerBound, max: bounds.upperBound, previewOnly: true)
                                        .offset(x: -7)
                                } else if tab == .prs {
                                    let bounds = AgentMapPanelWidth.prsWidthBounds(in: toolRoom, besideSession: !compact && pebble != nil)
                                    DragResizeHandle(axis: .vertical,
                                                     value: Binding(get: { toolWidth }, set: { prsWidth = $0 }),
                                                     min: bounds.lowerBound, max: bounds.upperBound, previewOnly: true)
                                        .offset(x: -7)
                                }
                            }
                            .offset(x: compact ? 0 : -railWidth)
                            .opacity(compact && compactInboxOpen ? 0 : 1)
                            .allowsHitTesting(!compact || !compactInboxOpen)
                            .accessibilityHidden(compact && compactInboxOpen)
                            .transition(.move(edge: .trailing))
                            .zIndex(2)
                    }
                    // Keep the inbox mounted so drafts, pagination and pending read commits survive toggles.
                    if total > 0 {
                        WorkspaceOutputRail(openSession: { id in
                            compactInboxOpen = false
                            openTerminal(id)
                        })
                            .frame(width: min(276.0, total), height: panelHeight)
                            .offset(x: inboxOpen ? 0 : 276)
                            .allowsHitTesting(inboxOpen)
                            .accessibilityHidden(!inboxOpen)
                            .clipped()
                            .zIndex(2)
                    }
                    let tucked = tucks.ids.compactMap { shownById[$0] }
                    if !tucked.isEmpty, pebble == nil, pw < total {
                        // On the map's trailing edge, which is an open side panel's leading seam.
                        AgentMapTuckedHandle(sessions: tucked,
                                             pullWidth: panelWidth.width(in: room, free: panelFreeWidth),
                                             covered: tuckedCovered,
                                             tool: actionLabel, resume: { resume($0) }, dismiss: { tucks.close($0) },
                                             hover: { hovered = $0 })
                            .frame(maxHeight: .infinity, alignment: .center)
                            .offset(x: -tw)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                            .zIndex(2.5)
                    }
                    if let item = model.savedOutput {
                        SavedResultViewer(item: item)
                            .id(item.id)
                            .frame(width: savedWidth, height: panelHeight)
                            .transition(.move(edge: .trailing))
                            .zIndex(3)
                    }
                }
                .frame(width: outer.size.width, height: panelHeight, alignment: .topTrailing)
                .background(AgentMapStyle.canvas)
                .clipped()
                .onChange(of: compact ? nil : wideInboxOpen, initial: true) { _, open in
                    model.agentMapInboxOpen = open
                }
                .onChange(of: compactInboxOpen) { _, open in
                    inboxToggleFocused = open
                    if !open && tab == nil, !model.shellFocusPending { model.focusTerminal() }
                }
                .onChange(of: panel) { _, tab in
                    compactInboxOpen = false
                    if tab == .assistant {
                        model.savedOutputId = nil
                        // The covered PTY stays mounted, but must relinquish the keyboard.
                        if let window = model.hostWindow, window.firstResponder is JuancodeTerminalResponder {
                            window.makeFirstResponder(nil)
                        }
                    }
                }
                .animation(panelAnimation, value: panelMotion)
                .task(id: panelMotion) {
                    let shouldDefer = panelResizeSettling
                        || panelMotion.defersTerminalResize(from: settledPanelMotion, reduceMotion: reduceMotion)
                    if shouldDefer && panelMotion.sessionOpen && !reduceMotion {
                        panelResizeSettling = true
                        LayoutTransitionGate.shared.begin(for: .milliseconds(AgentMapPanelMotion.gateDurationMs))
                        await Nap.ms(AgentMapPanelMotion.settleDelayMs)
                        guard !Task.isCancelled else { return }
                    }
                    settledPanelMotion = panelMotion
                    panelResizeSettling = false
                }
                // Esc steps back through active drawers, branch/focus state, selection, then off the map.
                .onExitCommand {
                    if compactInboxOpen {
                        compactInboxOpen = false
                    } else if focusScope != nil {
                        focusScope = nil
                    } else if pickedTicket != nil {
                        pickedTicket = nil
                    } else if selectedPr != nil {
                        selectedPr = nil
                    } else if panel != nil {
                        closePanel()
                    } else if selected != nil {
                        tuckSelected()
                    } else {
                        model.showingAgentMap = false
                    }
                }
            }
        }
        .sheet(isPresented: Binding(get: { ticketDetail != nil }, set: { if !$0 { ticketDetail = nil } })) {
            if let ticketDetail { WorkspaceTicketDetail(key: ticketDetail) }
        }
        .onChange(of: selected == nil) { _, closed in if closed { panelWidth = .work } }
        // Archived or removed sessions leave the edge.
        .onChange(of: Set(nav.titles.keys)) { _, ids in tucks.reconcile(liveIds: ids) }
        // Follow the live seat when its occupant changes; explicit history opens stay put.
        .onChange(of: map) { old, next in
            if let successor = next.replacementSelection(for: selected, previous: old.sessions) {
                model.replaceAgentMapSession(with: successor)
            }
        }
        // The sidebar's Needs you row highlights with its pebble (juancode-l4im.15).
        .onChange(of: selected, initial: true) { _, id in
            // An open session is off the edge, however it was opened.
            if let id {
                tucks.close(id)
                focused = false
                model.suppressTerminalAutoFocus = false
            }
            model.agentMapSelection = selectedSession.map { Set([$0.id] + $0.predecessors) } ?? []
        }
        .onChange(of: model.agentMapNavigationToken) { _, _ in
            guard model.designs.shown == nil, !model.showingDiffReview else { return }
            compactInboxOpen = false
            if let id = selected {
                panel = nil
                sessionTabOf = id
                sessionTab = .terminal
                panelWidth = .work
            } else {
                focused = true
            }
        }
        // The sidebar outlines the chains the lens lights, not a hover preview.
        .onChange(of: focusLens?.chains, initial: true) { _, chains in
            model.agentMapFocusChains = chains ?? []
        }
        .onChange(of: panel ?? (model.designs.shown != nil ? .designs : nil), initial: true) { _, tab in
            model.agentMapActivePanel = tab
        }
        .onDisappear {
            model.agentMapSelection = []
            model.agentMapActivePanel = nil
            model.agentMapInboxOpen = nil
            model.agentMapHoveredSession = nil
        }
        // A hovered or selected session's tool comes from the pushed rows; one bounded read
        // only when nothing was pushed for it (or the core does not push).
        .task(id: actionKey) { await readAction(actionKey) }
        // The daemon's tool-row pushes, for as long as the map is up (juancode-m3mt.21).
        .task {
            live.reset()
            let (stream, feed) = AsyncStream.makeStream(of: (String, [MapCurrentAction.Record]).self)
            let stop = model.core.subscribeToolRecords { feed.yield(($0, $1)) }
            for await (id, rows) in stream { live.apply(id, rows) }
            stop()
        }
        .onChange(of: model.designs.shown == nil) { _, closed in if closed { focused = true } }
        .onChange(of: model.designs.shown) { _, d in if let d { lastDesign = d } }
        .background {
            // The narrow layout's own bar carries the shortcut there.
            Button("Toggle output inbox") { wideInboxOpen.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option]).disabled(latest.containerWidth < 1080)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        // Model reads that only panels and drafts need, in a part of their own: a new question,
        // a sidebar pick or a design project change never re-runs the map (juancode-m3mt.17).
        .background { MapPartHost(key: true) { watchers }.equatable() }
        .environment(\.colorScheme, .dark)
    }

    /// The selected session's pair, on the canvas or not.
    private func splitPair(_ session: MapSession) -> (pair: SessionPair, first: MapSession, second: MapSession)? {
        guard let pair = model.sessionPair(for: session.id),
              let first = model.panelSession(pair.first), let second = model.panelSession(pair.second),
              first.id == pair.first, second.id == pair.second else { return nil }
        return (pair, first, second)
    }

    /// A card's split button: beside the open session, or on its own when none is open.
    private func splitSession(_ id: String) {
        guard let open = selected.flatMap({ model.sessionOnAgentMap($0)?.id }), open != id else {
            if model.openMapSession(id, savedOutput: false) { showTerminalPanel(id) }
            return
        }
        LocalAnalytics.track("map.split")
        panel = nil
        model.savedOutputId = nil
        model.splitOnAgentMap(open, with: id)
    }

    private func keepPane(_ id: String) {
        LayoutTransitionGate.shared.begin()
        model.sessionPairs.remove(session: id)
        selected = id
    }

    /// Requests remain owned by the map shell, independent of which geometry it renders.
    private func compactMapRequests(_ f: Frame) -> some View {
        Color.clear
            .onChange(of: model.agentMapFocusRequest, initial: true) { _, id in
                guard let id else { return }
                model.agentMapFocusRequest = nil
                openTerminal(id)
            }
            .onChange(of: model.agentMapCommand, initial: true) { _, command in
                guard let command else { return }
                model.agentMapCommand = nil
                run(command, f)
            }
            .onChange(of: model.agentMapSidebarRequest, initial: true) { _, pick in
                guard let pick else { return }
                model.agentMapSidebarRequest = nil
                follow(pick, f)
            }
    }

    private var watchers: some View {
        Color.clear
            .onChange(of: AgentMapQuestion.openIds(handoffs: model.assistantQuestions, proseQuestions: model.proseQuestions),
                      initial: true) { _, ids in
                questionStore.reconcile(openIds: ids)
            }
            // A PR review opened from the PRs panel covers the map; closing it hands the keyboard back.
            .onChange(of: model.showingDiffReview) { _, on in if !on, model.diffReviewSessionId == nil, !model.shellFocusPending { focused = true } }
            // The chain view covers the map: its terminal gives up the keyboard, and
            // takes it back when the chain view uncovers it.
            .onChange(of: model.chainCoversMap, initial: true) { was, covered in
                if covered {
                    focused = false
                    if let window = model.hostWindow, window.firstResponder is JuancodeTerminalResponder {
                        window.makeFirstResponder(nil)
                    }
                } else if was, !model.shellFocusPending {
                    if selected != nil { model.focusTerminal() } else { focused = true }
                }
            }
            // Keep design listings and SSE events active while the map is open so new/updated
            // .fig docs light up the top-bar Designs badge without opening Designs first.
            .task(id: model.designProjects) { await model.designs.poll(projects: model.designProjects) }
    }

    /// Scoped values for whichever right-panel tab is open: excludes session activity/status
    /// from the rest of the map so unrelated activity ticks never invalidate `MapPartHost`.
    enum RightPanelKey: Equatable, Sendable {
        struct PrWatcher: Equatable, Sendable {
            var prKey: String
            var watcherId: String
            var title: String?
            var chains: [String]
        }
        struct DesignSession: Equatable, Sendable {
            var title: String
            var chain: String?
        }
        struct TicketSession: Equatable, Sendable {
            var id: String
            var predecessors: [String]
        }

        case prs(watchers: [PrWatcher], selectedChain: String?, scope: MapPrScope?, selectedPr: String?)
        case assistantBrief
        case designs(onMap: [String: DesignSession], all: Bool?, pin: String?)
        case tickets(selected: String?, scope: MapTicketScope?, picked: String?, projectFilter: String?, sessions: [TicketSession])

        static func make(
            tab: MapPanelTab, map: AgentMap, nav: MapNavigation, selected: String?,
            prScope: MapPrScope?, selectedPr: String?,
            designsAll: Bool?, designPin: String?,
            ticketScope: MapTicketScope?, pickedTicket: String?,
            projectFilter: String?
        ) -> Self {
            switch tab {
            case .prs:
                let watchers = AgentMapView.prWatchers(in: map)
                    .sorted { $0.key < $1.key }
                    .map { PrWatcher(prKey: $0.key, watcherId: $0.value,
                                     title: nav.titles[$0.value], chains: nav.chains[$0.value] ?? []) }
                let selectedChain = selected.flatMap { nav.chains[$0]?.first }
                return .prs(watchers: watchers, selectedChain: selectedChain, scope: prScope, selectedPr: selectedPr)
            case .assistant: return .assistantBrief
            case .designs:
                var onMap: [String: DesignSession] = [:]
                for s in map.sessions {
                    let entry = DesignSession(title: s.title, chain: nav.chains[s.id]?.last)
                    onMap[s.id] = entry
                    for id in s.predecessors { onMap[id] = entry }
                }
                return .designs(onMap: onMap, all: designsAll, pin: designPin)
            case .tickets:
                let sessions = map.sessions.map { TicketSession(id: $0.id, predecessors: $0.predecessors) }
                return .tickets(selected: selected, scope: ticketScope, picked: pickedTicket,
                                projectFilter: projectFilter, sessions: sessions)
            }
        }
    }

    /// Scoped values for the open session panel: carries only the selected session's own fields
    /// and its sibling/dispatcher summary, never child subtrees or unrelated sessions.
    struct SessionPanelKey: Equatable, Sendable {
        var sessionId: String
        var title: String
        var role: String?
        var provider: ProviderId
        var status: MapStatus
        var predecessors: [String]
        var crumb: [String]
        var dispatcher: String?
        var dispatcherTitle: String?
        var unchained: Bool
        var siblingIds: [String]
        var width: AgentMapPanelWidth
        var tab: AgentMapSessionPanel.Tab
        var deferResize: Bool

        static func make(
            session: MapSession, nav: MapNavigation, shownById: [String: MapSession],
            width: AgentMapPanelWidth, tab: AgentMapSessionPanel.Tab, deferResize: Bool
        ) -> Self {
            let parent = nav.dispatcher(of: session.id)
            let siblingIds = (nav.children[parent ?? ""] ?? [session.id]).filter { shownById[$0] != nil }
            return Self(
                sessionId: session.id,
                title: session.title,
                role: session.role,
                provider: session.provider,
                status: session.status,
                predecessors: session.predecessors,
                crumb: nav.crumb(session.id),
                dispatcher: parent,
                dispatcherTitle: parent.flatMap { nav.titles[$0] },
                unchained: parent == nil && nav.chains[session.id] == nil,
                siblingIds: siblingIds,
                width: width,
                tab: tab,
                deferResize: deferResize
            )
        }
    }

    /// True when an opaque panel or viewer completely covers the map canvas so the
    /// running-agent animation layer should pause/unmount.
    nonisolated static func isMapCovered(
        totalWidth: Double,
        compact: Bool,
        tab: MapPanelTab?,
        designShown: Bool,
        compactInboxOpen: Bool,
        replacesCanvas: Bool,
        railWidth: Double,
        toolWidth: Double,
        sessionWidth: Double,
        panelWidthSum: Double,
        savedWidth: Double,
        showingDiffReview: Bool
    ) -> Bool {
        guard totalWidth > 0 else { return true }
        if designShown || showingDiffReview { return true }
        let overlayWidth = compact
            ? max(compactInboxOpen ? railWidth : (tab != nil ? toolWidth : 0),
                  replacesCanvas ? 0 : sessionWidth,
                  savedWidth)
            : max(panelWidthSum, savedWidth)
        return overlayWidth >= totalWidth
    }

    /// True when an overlay at higher z-index completely obscures the tucked-session handle.
    nonisolated static func isTuckedHandleCovered(
        showingDiffReview: Bool,
        savedOutputOpen: Bool,
        savedWidth: Double,
        trailingOffset: Double
    ) -> Bool {
        showingDiffReview || (savedOutputOpen && savedWidth >= trailingOffset + 72)
    }

    /// PR watch key → watcher session id, derived directly from the map's links.
    nonisolated static func prWatchers(in map: AgentMap) -> [String: String] {
        Dictionary(map.links.compactMap { l -> (String, String)? in
            guard case let .prWatch(key, _) = l.kind else { return nil }
            return (key, l.from)
        }, uniquingKeysWith: { a, _ in a })
    }

    /// The queue the rail's PRs panel shows, each row placed on the map through its watch link.
    private func prRows(map: AgentMap, nav: MapNavigation) -> [MapPrRow] {
        let watchers = Self.prWatchers(in: map)
        let decisions = model.viewerPrDecisionIDs
        func place(_ r: ViewerPr, cwd: String?, tracked t: TrackedPr?, needsYou: Bool) -> MapPrRow {
            let w = t.flatMap { watchers[$0.id] }
            return MapPrRow(row: r, cwd: cwd, tracked: t, watcher: w,
                            watcherTitle: w.flatMap { nav.titles[$0] }
                                ?? t.flatMap { t in model.sessions.first { $0.id == t.sessionId }?.title },
                            chains: w.flatMap { nav.chains[$0] } ?? [], needsYou: needsYou)
        }
        var rows = model.viewerPrs.rows.map { r in
            let cwd = model.folder(forRepo: r.repo)
            return place(r, cwd: cwd, tracked: cwd.flatMap { model.trackedPr(cwd: $0, number: r.pr.number) },
                         needsYou: decisions.contains(r.id))
        }
        // Watched PRs outside the viewer queue (someone else's PR an agent watches) get a row too (juancode-l4im.22).
        var seen = Set(rows.map { $0.id.lowercased() })
        for t in model.trackedList {
            let r = t.asViewerPr
            guard seen.insert(r.id.lowercased()).inserted else { continue }
            rows.append(place(r, cwd: t.cwd, tracked: t,
                              needsYou: t.state == .needsDecision || model.activity(t.sessionId) == .waitingInput))
        }
        return rows
    }

    /// The open tab of the right panel (juancode-l4im.41).
    @ViewBuilder private func rightPanel(_ tab: MapPanelTab) -> some View {
        let _ = PerfMonitor.record(.mapRightPanel)
        let f = current
        switch tab {
        case .prs: prsPanel(prRows(map: f.map, nav: f.nav), nav: f.nav)
        case .assistant:
            WorkspaceAssistantDestination(showsInbox: false, close: closePanel)
        case .designs: designsPanel(f)
        case .tickets:
            if let host = model.coreSelection.remoteHost {
                // Beads are read from this Mac's disk; on a remote host they would be the wrong Mac's.
                VStack(spacing: 0) {
                    tabs(.tickets)
                    RemoteHostNote(feature: "Tickets", host: host)
                }.background(WorkspaceTheme.panel)
            } else { ticketsPanel(f) }
        }
    }

    /// The frame the last body built. The parts' actions read it when they fire: an equal key
    /// keeps their old closures (juancode-m3mt.17).
    private var current: Frame { latest.frame! }

    private func tabs(_ active: MapPanelTab) -> AgentMapPanelTabs {
        AgentMapPanelTabs(active: active, prs: model.viewerPrs.rows.count, unseenDesigns: model.designs.unseenCount, pick: { t in
            if panel != t { LocalAnalytics.track("map.panel.\(t)") }
            panel = t
            // Designs reopens the last design over the map; the other tabs sit beside an open one.
            if t == .designs, model.designs.shown == nil, let lastDesign { model.designs.shown = lastDesign }
        }, close: closePanel)
    }

    /// Closing the panel closes an open design with it: back to the map as it was left.
    private func closePanel() {
        if panel == .prs { selectedPr = nil } // one click closes the PR pick with its panel
        panel = nil
        model.designs.shown = nil
        focused = true
    }

    /// The Designs tab (juancode-l4im.42): Show on map leaves the design and travels to the editor.
    private func designsPanel(_ f: Frame) -> some View {
        var onMap: [String: (title: String, chain: String?)] = [:]
        for s in f.map.sessions {
            for id in [s.id] + s.predecessors { onMap[id] = (s.title, f.nav.chains[s.id]?.last) }
        }
        return AgentMapDesignsPanel(
            tabs: tabs(.designs), onMap: onMap, allProjects: $designsAll, pin: $designPin,
            showOnMap: { id in
                let f = current
                let pebble = f.map.sessions.first { $0.id == id || $0.predecessors.contains(id) }?.id ?? id
                closePanel()
                travel(pebble, f)
            })
    }

    /// The Tickets tab (juancode-l4im.45): the selection's chain epic, else the filtered project
    /// or the map's projects.
    private func ticketsPanel(_ f: Frame) -> some View {
        let epic = selected.flatMap { model.chain(of: .session, ref: $0)?.epic }
        var counts: [String: Int] = [:]
        let metas = Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for s in f.map.sessions {
            if let meta = metas[s.id] { counts[model.repoRoot(forSession: meta), default: 0] += 1 }
        }
        // The sidebar's project filter (juancode-l4im.27) narrows it to that project.
        let projects = model.agentMapProject.map { [$0] } ?? counts.keys.sorted { (counts[$0]!, $1) > (counts[$1]!, $0) }
        return AgentMapTicketsPanel(
            tabs: tabs(.tickets), map: f.map, epic: epic, projects: projects,
            scope: Binding(get: { ticketScope ?? selectedEpicScope }, set: { ticketScope = $0 }), picked: $pickedTicket,
            pick: { ids in
                let f = current
                if let first = ids.first(where: { f.shownById[$0] != nil }) { travel(first, f) }
            })
    }

    /// Scope the selected chain by its orchestrator's original project, never by a bare ID.
    private var selectedEpicScope: MapTicketScope {
        MapTicketScope.selection(chain: selected.flatMap { model.chain(of: .session, ref: $0) }, sessions: model.sessions)
    }

    /// The PRs panel (juancode-l4im.9): Review opens the existing diff review over the map,
    /// which stays mounted underneath, so closing it lands here with the PR still selected.
    private func prsPanel(_ rows: [MapPrRow], nav: MapNavigation) -> some View {
        let chain = selected.flatMap { nav.chains[$0]?.first }
        let fallback: MapPrScope = chain.map { .chain($0) } ?? .onMap
        return AgentMapPrsPanel(
            rows: rows, chain: chain,
            scope: Binding(get: {
                // A chain scope outlives its selection only while that chain is still the selected one.
                if case let .chain(c) = prScope, c != chain { return fallback }
                return prScope ?? fallback
            }, set: { prScope = $0 }),
            selectedPr: $selectedPr,
            fetchedAt: model.viewerPrsFetchedAt,
            review: { r in
                selectedPr = r.id
                if let cwd = r.cwd {
                    // The watcher is the recipient; the review's agent picker can still change it.
                    if let t = r.tracked {
                        model.diffReview.chooseAgent(t.sessionId, for: DiffReviewModel.prReviewId(cwd: cwd, number: r.pr.number))
                    }
                    model.openPrDiffReview(r.pr, cwd: cwd)
                } else if let address = PrAddress(parsing: r.pr.url) {
                    Task { _ = await model.reviewPr(at: address) }
                }
            },
            openTerminal: { r in
                selectedPr = r.id
                if let w = r.watcher, current.shownById[w] != nil {
                    openTerminal(w)
                } else if let t = r.tracked {
                    model.openTrackingSession(t)
                }
            },
            showOnMap: { r in
                selectedPr = r.id
                let f = current
                guard let w = r.watcher, f.shownById[w] != nil else { return }
                selected = w
                focused = true
            },
            track: { text in
                guard let address = PrAddress(parsing: text) else {
                    return "Paste a GitHub PR URL: https://github.com/owner/repo/pull/123"
                }
                return await model.trackPr(at: address)
            },
            tabs: tabs(.prs))
            // Floored to one search a minute inside `refreshViewerPrs`.
            .onAppear { model.refreshViewerPrs() }
    }

    /// The selected session in the side panel (juancode-l4im.7).
    private func sessionPanel(_ s: MapSession, deferResize: Bool) -> some View {
        PerfMonitor.record(.mapSessionPanel)
        let f = current, nav = f.nav
        let parent = nav.dispatcher(of: s.id)
        let siblings = (nav.children[parent ?? ""] ?? [s.id]).compactMap { f.shownById[$0] }
        return AgentMapSessionPanel(
            session: s, crumb: nav.crumb(s.id), dispatcher: parent, unchained: parent == nil && nav.chains[s.id] == nil,
            siblings: siblings,
            siblingsTitle: "\(parent.flatMap { nav.titles[$0] } ?? "Unchained") · \(siblings.count)",
            width: $panelWidth,
            tab: Binding(get: { sessionTabOf == s.id ? sessionTab : .terminal },
                         set: { sessionTab = $0; sessionTabOf = s.id }),
            select: {
                model.noteLivePaneVisible($0)
                selected = $0
            },
            backToMap: {
                focused = true
            },
            tuck: tuckSelected,
            close: { selected = nil },
            deferResize: deferResize)
            .id(s.id)
    }

    /// Select a requested session (the list scrolls to and rings `selected`).
    private func travel(_ id: String, _ f: Frame) {
        if model.openClosedResult(sessionId: id) { return }
        model.savedOutputId = nil
        guard f.shownById[id] != nil else { return }
        model.beginNavigationChange()
        defer { model.endNavigationChange() }
        if panel == .designs { panel = nil }
        if panel == .assistant { panel = nil } // the session replaces the Assistant (juancode-m3mt.8)
        if panelWidth == .focus { panelWidth = .work }
        selected = id
        focused = true
    }

    /// The session panel at work width on `id`'s terminal, in place of the PRs panel.
    private func openTerminal(_ id: String) {
        if model.openMapSession(id) { showTerminalPanel(id) }
    }

    /// Browsing can show a stopped session without reviving it.
    private func showTerminalPanel(_ id: String) {
        model.beginNavigationChange()
        defer { model.endNavigationChange() }
        compactInboxOpen = false
        model.savedOutputId = nil
        panel = nil
        sessionTabOf = id
        sessionTab = .terminal
        model.noteLivePaneVisible(id)
        if selected == id { model.refocusMapSession(id) }
        selected = id
        panelWidth = .work
    }

    /// A click on empty map or list space puts the Assistant and saved output away; the
    /// session panel stays (⌘W tucks it, juancode-wlzn).
    private func mapBackgroundTap() {
        model.savedOutputId = nil
        if panel == .assistant { closePanel() }
    }

    /// Slides the open session panel to the map's edge, remembering its tab and width.
    /// Only the panel goes: the session, its pty and its terminal surface keep running.
    private func tuckSelected() {
        guard let s = selected else { return }
        tucks.tuck(s, panel: AgentMapTuckedPanel(tab: sessionTabOf == s ? sessionTab : .terminal, width: panelWidth))
        selected = nil
        focused = true
    }

    /// Reopens a tucked session as it was left; an open session panel takes its place on the edge.
    private func resume(_ id: String) {
        guard let remembered = tucks.resume(id) else { return }
        model.beginNavigationChange()
        defer { model.endNavigationChange() }
        if selected != nil, selected != id { tuckSelected() }
        // The Assistant and Designs take the session panel's place; make room for it.
        if panel == .assistant || panel == .designs || (panel == nil && model.designs.shown != nil) { closePanel() }
        model.noteLivePaneVisible(id)
        selected = id
        panelWidth = remembered.width
        sessionTab = remembered.tab
        sessionTabOf = id
        hovered = nil
    }

    /// A sidebar click: routes selection or focus scope to the list.
    private func follow(_ pick: AgentMapSidebarPick, _ f: Frame) {
        switch pick {
        case let .session(id):
            // The lens stays while the session is inside it, so opening its panel keeps it.
            if f.lens?.sessions.contains(id) != true { focusScope = nil }
            // No shown-map check: `pickOnAgentMap` resolved `id` on the unfiltered map, and the
            // panel opens a session the project, origin or live-only filter hides (juancode-wqwy).
            if panelWidth == .focus { panelWidth = .work }
            // The session panel with its terminal, over any open tab or design (owner, 2026-12-13).
            model.beginNavigationChange()
            defer { model.endNavigationChange() }
            panel = nil
            openTerminal(id)
        case let .chain(slug):
            let ids = MapNavigation.members(ofChain: slug, in: f.map)
            guard ids.contains(where: { f.shownById[$0] != nil }) else { return }
            focusScope = MapFocusScope.next(focusScope, click: .chains([slug]), shift: NSEvent.modifierFlags.contains(.shift))
        case let .project(root):
            focusScope = MapFocusScope.next(focusScope, click: .project(root))
        }
        focused = true
    }

    /// A Find hit: a session is travelled to and selected, a chain focused like a sidebar
    /// chain card, a PR selected in the PRs panel, or a session kept off the field opened directly.
    private func find(_ hit: MapFind.Hit, _ f: Frame) {
        switch hit {
        case let .session(id, _): travel(id, f)
        case let .chain(slug, _):
            let ids = MapNavigation.members(ofChain: slug, in: f.map)
            if ids.contains(where: { f.shownById[$0] != nil }) {
                follow(.chain(slug), f)
            } else {
                model.openChain(slug: slug)
            }
        case let .pr(id, _, _):
            panel = .prs
            selectedPr = id
            focused = true
        case let .offMap(id, _):
            model.beginNavigationChange()
            defer { model.endNavigationChange() }
            panel = nil
            selected = id
            focused = true
        }
    }

    /// The list's arrow keys walk the dispatch tree, Tab the next request, Return opens.
    private func handleKey(_ press: KeyPress, _ f: Frame) -> KeyPress.Result {
        let map = f.shown, nav = MapNavigation(map)
        let next: String?
        switch press.key {
        case .leftArrow: next = selected.flatMap { nav.sibling(of: $0, step: -1) }
        case .upArrow: next = selected.flatMap { nav.dispatcher(of: $0) }
        case .rightArrow: next = selected.flatMap { nav.sibling(of: $0, step: 1) } ?? map.sessions.first?.id
        case .downArrow: next = selected.flatMap { nav.children[$0]?.first } ?? map.sessions.first?.id
        case .tab: next = MapAttention.tab(from: selected, in: MapAttention.tabOrder(map), back: press.modifiers.contains(.shift))
        case .return:
            guard let id = selected ?? map.sessions.first?.id else { return .ignored }
            openTerminal(id)
            return .handled
        default: return .ignored
        }
        guard let next else { return .ignored }
        showTerminalPanel(next)
        return .handled
    }

    /// A top-bar action, from its button, the View menu or a routed shortcut.
    private func run(_ command: AgentMapCommand, _ f: Frame) {
        switch command {
        case .compose: LocalAnalytics.track("map.command.compose")
        case .needsYou: LocalAnalytics.track("map.command.needsYou")
        case .brief: LocalAnalytics.track("map.command.brief")
        default: break
        }
        switch command {
        case .find: model.showingJumpPalette = true
        case let .go(hit): find(hit, f)
        case .needsYou:
            if latest.containerWidth < 1080 {
                compactInboxOpen = true
                return
            }
            // Each press travels to the next request, in the rail's order.
            let asks = MapAttention.requests(f.map).map(\.id).filter { f.shownById[$0] != nil }
            guard !asks.isEmpty else { return }
            travel(selected.flatMap(asks.firstIndex(of:)).map { asks[($0 + 1) % asks.count] } ?? asks[0], f)
        case .inbox: wideInboxOpen.toggle()
        case .prs: toggle(.prs)
        case .assistant:
            if panel == .assistant { closePanel() } else { showAssistant() }
        case .brief, .showAssistant: showAssistant()
        case let .compose(addTask): compose(addTask: addTask)
        case .tickets: toggle(.tickets)
        case let .ticket(key): ticketDetail = key
        case let .terminal(sessionId):
            model.openOnAgentMap(sessionId)
        case .showShell:
            // PRs sit beside the shells in a wide window; everything else covers them.
            compactInboxOpen = false
            model.savedOutputId = nil
            model.designs.shown = nil
            if panel != .prs || latest.containerWidth < 1080 { panel = nil }
            focused = false
        case .designs:
            // Open: back to the map. Else the Designs tab, with the last design reopened over the
            // map (juancode-l4im.24 draws it as one canvas); with none yet, the tab lists docs to pick.
            if (panel ?? (model.designs.shown != nil ? .designs : nil)) == .designs {
                closePanel()
            } else {
                panel = .designs
                if model.designs.shown == nil, let lastDesign { model.designs.shown = lastDesign }
            }
        }
    }

    private func showAssistant() {
        if panel != .assistant { LocalAnalytics.track("map.panel.assistant") }
        panel = .assistant
    }

    /// The work composer aimed at what the map shows: Flow A for the focused chain on ⌘⇧N,
    /// Flow B beside a selected chained pebble, else Flow C in the focused or filtered project.
    private func compose(addTask: Bool, territory: String? = nil) {
        let chainOfSelected = selected.flatMap { model.chain(of: .session, ref: $0)?.slug }
        var focusedChain: String?, focusedProject: String?
        switch focusScope {
        case let .chains(c) where c.count == 1: focusedChain = c.first
        case let .project(p): focusedProject = p
        default: break
        }
        if addTask, let slug = focusedChain ?? chainOfSelected {
            model.openMapComposer(.addTask(chain: slug, selected: chainOfSelected == slug ? selected : nil))
        } else if territory == nil, let s = selected, chainOfSelected != nil {
            model.openMapComposer(.startInChain(session: s, sibling: NSEvent.modifierFlags.contains(.option)))
        } else {
            model.openMapComposer(.new(project: model.composerProject(
                preferring: [territory ?? focusedProject, model.agentMapProject])))
        }
    }

    /// A top-bar tab: opens it in the right panel, or closes the panel when it is the open one.
    private func toggle(_ t: MapPanelTab) {
        if (panel ?? (model.designs.shown != nil ? .designs : nil)) == t { closePanel() } else {
            LocalAnalytics.track("map.panel.\(t)")
            panel = t
        }
    }

    /// The session the current action is read for, and whether it is live: a state change rereads.
    private var actionKey: String? {
        guard let id = hovered ?? selected else { return nil }
        let live = model.activities[id] == .busy
        return "\(id)\n\(live)"
    }

    private func readAction(_ key: String?) async {
        guard let id = key?.split(separator: "\n").first.map(String.init),
              !pushesToolRecords || live.records[id] == nil,
              let rows = try? await model.core.recentToolRecords(sessionId: id), !Task.isCancelled else { return }
        live.apply(id, rows)
    }

    /// Whether the daemon pushes tool rows; an older one, which outlives the app, is polled.
    private var pushesToolRecords: Bool { model.core.info.has("toolRecords") }

    /// The latest tool for `id`, once a push or a read has given its rows.
    private func actionLabel(_ id: String) -> String? {
        live.action(id, live: model.activities[id] == .busy)?.label()
    }
}

/// Zoom out, the level, zoom in, Fit: steps by √φ. Used by the designs canvas (`DesignsPanel`).
struct AgentMapZoomPill: View {
    let camera: AgentMapCamera
    let size: CGSize
    let set: (AgentMapCamera) -> Void
    var fitHelp = "Show every session"
    let fit: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button { step(false) } label: { Image(systemName: "minus") }.help("Zoom out").accessibilityLabel("Zoom out")
            Text("\(Int((camera.zoom * 100).rounded()))%").font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(AgentMapStyle.label).frame(minWidth: 40)
            Button { step(true) } label: { Image(systemName: "plus") }.help("Zoom in").accessibilityLabel("Zoom in")
            Divider().frame(height: 14)
            Button("Fit", action: fit).help(fitHelp)
        }
        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(AgentMapStyle.labelDim)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.08)))
    }

    private func step(_ up: Bool) {
        camera.stepped(up, in: size).map(set)
    }
}

/// A canvas in miniature with the viewport outlined; click or drag to move there.
/// `draw` paints the marks under the world → minimap transform (`DesignsPanel` passes its frames).
struct AgentMapMinimap: View {
    let bounds: CGRect
    let camera: AgentMapCamera
    let viewSize: CGSize
    let moveTo: (CGPoint) -> Void
    let draw: (inout GraphicsContext, CGAffineTransform) -> Void

    init(bounds: CGRect, camera: AgentMapCamera, viewSize: CGSize, moveTo: @escaping (CGPoint) -> Void,
         draw: @escaping (inout GraphicsContext, CGAffineTransform) -> Void) {
        (self.bounds, self.camera, self.viewSize, self.moveTo, self.draw) = (bounds, camera, viewSize, moveTo, draw)
    }

    private static let size = CGSize(width: 168, height: 104)

    /// World → minimap: the bounds fitted with a small margin.
    private var fit: (scale: Double, x: Double, y: Double) {
        let b = bounds, m = 6.0
        let k = min((Self.size.width - 2 * m) / max(b.width, 1), (Self.size.height - 2 * m) / max(b.height, 1))
        return (k, Self.size.width / 2 - b.midX * k, Self.size.height / 2 - b.midY * k)
    }

    var body: some View {
        let f = fit
        Canvas { ctx, _ in
            let t = CGAffineTransform(a: f.scale, b: 0, c: 0, d: f.scale, tx: f.x, ty: f.y)
            draw(&ctx, t)
            let a = camera.toWorld(.zero), b = camera.toWorld(CGPoint(x: viewSize.width, y: viewSize.height))
            let rect = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).applying(t)
                .intersection(CGRect(origin: .zero, size: Self.size).insetBy(dx: 1, dy: 1))
            if !rect.isNull { ctx.stroke(Path(rect), with: .color(.white.opacity(0.85)), lineWidth: 1) }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.1)))
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { v in
            moveTo(CGPoint(x: (v.location.x - f.x) / f.scale, y: (v.location.y - f.y) / f.scale))
        })
        .accessibilityLabel("Minimap")
    }
}

/// What the View menu and routed shortcuts ask of the map's top bar (juancode-l4im.26).
enum AgentMapCommand: Equatable {
    case find, needsYou, inbox, prs, designs, tickets, assistant, brief
    case ticket(WorkspaceTicketKey)
    /// A ⌘K palette pick, travelled to on the map (juancode-l4im.63).
    case go(MapFind.Hit)
    case showAssistant
    /// ⌘N / the top bar's + New open the work composer; ⌘⇧N (`addTask`) adds a task to the
    /// focused chain (juancode-tsoj.6).
    case compose(addTask: Bool)
    /// A session's terminal at work width (juancode-l4im.43: the PR review's 'From Agents at work' card).
    case terminal(String)
    /// Uncover the shell area `AppModel.showMapShell` just opened.
    case showShell
}
