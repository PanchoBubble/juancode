import SwiftUI
import AppKit
import UniformTypeIdentifiers
import JuancodeClient
import JuancodeCore
import JuancodeDesktop
import JuancodeServices

/// The window's root, and nothing else: the toolbar and the content it sits over.
///
/// This body reads NO observable state, and it must stay that way. A SwiftUI
/// `.popover` anchored to a toolbar item is torn down whenever the view that OWNS
/// the `.toolbar` modifier re-renders — measured, and specific to a window whose
/// content is a `NavigationSplitView`: churn inside a child view is harmless, one
/// re-render of the owner closes the popover mid-click. That is what made the
/// running-agents badge flash open and shut while agents were working. So the owner
/// holds no `@State`, no `@AppStorage` and no `model.` read; every one of those
/// lives in `WindowContent` below, and the toolbar items are each their own view.
struct RootView: View {
    var body: some View {
        WindowContent()
            .onAppear { LaunchClock.markFirstPaint() }
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    SessionHistoryButtons()
                }
                .titlebarGlassHidden()
            }
            // No window-wide band: one `.toolbarBackground` paints the whole titlebar
            // (a column's own is ignored), and the sidebar's band must be its surface.
            // Each column paints its own opaque band instead (`titlebarBand`), which
            // also keeps scrolled rows from drawing under the traffic lights.
            .toolbarBackground(.hidden, for: .windowToolbar)
    }
}

private struct SessionHistoryButtons: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if !model.showingAgentMap {
            HStack(spacing: 0) {
                SessionBackButton()
                SessionForwardButton()
            }
            .buttonStyle(TitlebarIconStyle())
        }
    }
}

/// Hosts the window-wide badges (running, attention, tools). It sits after the session
/// in the detail column, because toolbar items keep declaration order: declared here,
/// they land right of the session's own items instead of before them. It has no
/// arrival-driven state: navigation swaps the toolbar, while its child items own
/// their badges and popovers (see `RootView`).
private struct GlobalToolbarHost: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        // Clear takes no clicks, so the session under it is untouched.
        Color.clear
            .accessibilityHidden(true)
            .toolbar {
                if model.showingAgentMap {
                    ToolbarItem(placement: .primaryAction) { AgentMapToolbar() }
                    .titlebarGlassHidden()
                    ToolbarItem(placement: .primaryAction) { ToolsMenu() }
                    .titlebarGlassHidden()
                } else {
                    ToolbarItemGroup(placement: .primaryAction) {
                        // Three items, and each one owns a whole family: how much is
                        // running (with the list, a kill for each and the global pause),
                        // what wants your attention,
                        // and the utilities. The GitHub queue lives in the right rail.
                        // Everything else moved —
                        // Keep Awake / Recurring Tasks / Kill Port / MCP
                        // status / AI settings into Tools; Open in Editor into the
                        // session-row hover menu; Tracked Issues into the sidebar;
                        // Appearance into the ⌘, Settings window. The Assistant has its
                        // sidebar group and ⌃Space, so it does not need a slot here too.
                        ChainQuestionsBadge()
                        RunningSessionsBadge()
                        NotificationsBell()
                        ToolsMenu()
                        PanelNavigationDot()
                    }
                }
            }
    }
}

private struct WindowContent: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @Environment(Shortcuts.self) private var shortcuts
    /// Shown once at launch when the on-disk database failed to open and the app
    /// fell back to an in-memory store (juancode-4zk).
    @State private var showDbRecovery = false
    /// Whether the right rail is shown (`RightRailPrefs.railShownKey`).
    @AppStorage("oracle.sessionRail.shown") private var oracleRailShown = true
    /// The rail's width — drag its left edge to adjust; persisted.
    @AppStorage("oracle.sessionRail.width") private var oracleRailWidth: Double = 340
    @AppStorage(RightRailPrefs.panelCollapsedKey) private var railCollapsed = false
    @AppStorage("questions.dock.width") private var questionsDockWidth: Double = 420
    /// Height of the PR queue under the Oracles in the rail — drag the divider; persisted.

    var body: some View {
        @Bindable var model = model
        // Screen-size-proportional default sidebar width (~20% of the window,
        // capped). `ideal` only applies until the user drags the split divider —
        // macOS autosaves manual column widths, so "manual wins" holds natively.
        let sidebarIdeal = PanelAutoSize.width(window: model.windowWidth,
                                               fraction: 0.20, min: 280, max: 380)
        // Column visibility is bridged through AppModel so ⌃S can toggle the projects
        // sidebar; the native toolbar toggle writes back through the same binding.
        // The split view sits in an HStack with the docked questions on the right edge.
        return HStack(spacing: 0) {
        NavigationSplitView(columnVisibility: Binding(
            get: { model.projectsSidebarVisible ? .all : .detailOnly },
            set: { model.projectsSidebarVisible = $0 != .detailOnly }
        )) {
            SidebarColumn()
                .navigationSplitViewColumnWidth(min: 220, ideal: sidebarIdeal)
        } detail: {
            DetailView()
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { model.workspaceWidth = $0 }
                .titlebarBand(Color(nsColor: .appWindow))
                // Zero-size: a full-pane overlay sat over the terminal and ate file drops.
                .overlay(alignment: .topTrailing) { GlobalToolbarHost().frame(width: 0, height: 0) }
        }
        // The right rail is the split view's inspector, not a view beside it: only then
        // does the titlebar split at the rail's edge, so the session's toolbar items sit
        // above the session and the rail's own items above the rail (juancode-54qd).
        // The divider is native, like the sidebar's: the terminals hold their grid
        // through its live resize and reflow once when it ends.
        // Not over the map: its own PRs / Designs / Tickets / Assistant panels replace the
        // rail, which there was an empty column with a strip of icons (juancode-m3mt.1).
        .inspector(isPresented: Binding(
            get: { oracleRailShown && !model.showingAgentMap },
            set: { if !model.showingAgentMap { oracleRailShown = $0 } }
        )) {
            RightRailPanels()
                .titlebarBand(Color.appSurface)
                .inspectorColumnWidth(min: railCollapsed ? 36 : 170,
                                      ideal: railCollapsed ? 36 : oracleRailWidth,
                                      max: railCollapsed ? 36 : 480)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                    if !railCollapsed, width >= 170 { oracleRailWidth = width }
                }
        }
        // Publish the window content width; drives all auto panel defaults.
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { model.windowWidth = $0 }
        .preferredColorScheme(model.themePreference.colorScheme)
        .background(WindowBackground(color: .appWindow, hidesTitle: model.showingAgentMap) { model.hostWindow = $0 })
        // Window-scoped key monitor for vim sidebar nav + ⌃H/⌃L pane focus (juancode-vgm).
        .background(PaneNavInstaller(model: model, oracle: oracle, shortcuts: shortcuts).frame(width: 0, height: 0))
        // The file editor opens as a large, resizable floating window over the whole
        // window (not the narrow Changes side panel a sheet was confined near).
        .overlay { EditorHost() }
        .overlay(alignment: .top) { DevRelaunchBanner() }
        // The assistant's snapshot polling + gate-event stream (juancode-pi3d). Mounted here, not
        // in the sidebar group: RootView is the one view that is always mounted.
        .background(AssistantPolling().frame(width: 0, height: 0))
        .sheet(item: Binding(get: { oracle.assistant.approvalSheet }, set: { oracle.assistant.approvalSheet = $0 })) {
            ApprovalSheet(approval: $0)
        }
        .sheet(isPresented: $model.showingAttention) { AttentionInbox() }
        .sheet(isPresented: $model.showingWorktrees) {
            WorktreesSheet()
        }
        .sheet(isPresented: $model.showingTrackedIssues) {
            TrackedIssuesSheet()
        }
        .sheet(isPresented: $model.showingSessionHealth) {
            SessionHealthSheet()
        }
        .sheet(isPresented: $model.showingRecurringTasks) {
            RecurringTasksSheet()
        }
        .sheet(isPresented: $model.showingHeavyQueue) {
            HeavyQueuePanel()
        }
        .sheet(isPresented: $model.showingDispatchGraph) {
            DispatchGraphPanel()
        }
        .sheet(isPresented: $model.showingNewSession) {
            NewSessionSheet()
        }
        .sheet(item: $model.newSessionInChain) { NewSessionInChainSheet(target: $0) }
        .sheet(item: $model.mapComposer) { AgentMapWorkComposer(target: $0) }
        .sheet(isPresented: $model.showingPromptPalette) {
            PromptPaletteView()
        }
        .sheet(isPresented: $model.showingJumpPalette) {
            JumpPaletteView()
        }
        .sheet(isPresented: $model.showingQuickOpen) {
            QuickOpenView()
        }
        .sheet(isPresented: $model.showingSessionTemplates) {
            SessionTemplatesView()
        }
        .sheet(isPresented: $model.showingKillPort) {
            KillPortSheet()
        }
        .sheet(isPresented: $model.showingCompressVideo) {
            CompressVideoSheet()
        }
        .sheet(item: $model.startLoopSeed) { StartLoopSheet(seed: $0) }
        .sheet(isPresented: $model.showingStatus) {
            StatusPanel()
        }
        .sheet(isPresented: $model.showingSettingsAI) {
            SettingsAIView()
        }
        .sheet(isPresented: Binding(
            get: { model.chainDetail != nil }, set: { if !$0 { model.chainDetail = nil } }
        )) {
            if let slug = model.chainDetail { ChainDetailView(slug: slug) }
        }
        // On-disk DB failed to open at launch → running in-memory; surface recovery.
        .sheet(isPresented: $showDbRecovery) {
            DatabaseRecoveryView()
        }
        .task {
            while !Task.isCancelled {
                await model.tiltRuntime.refresh()
                await Nap.duration(.seconds(5)) // cancelled: the while check ends the loop
            }
        }
        .onAppear { if model.degradedReason != nil { showDbRecovery = true } }
        .alert("Error", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert("All worktree slots are taken", isPresented: Binding(
            get: { model.pendingReclaim != nil },
            set: { if !$0 { model.pendingReclaim = nil } }
        ), presenting: model.pendingReclaim) { pending in
            Button("Cancel", role: .cancel) { model.pendingReclaim = nil }
            Button("Delete and Reuse", role: .destructive) {
                model.pendingReclaim = nil
                Task { await pending.retry() }
            }
        } message: { pending in
            Text("The oldest slot, \((pending.confirm.slot as NSString).lastPathComponent), belongs to "
                + "\"\(pending.confirm.title)\", updated today at "
                + "\(pending.confirm.updatedAt.formatted(date: .omitted, time: .shortened)). "
                + "Reusing it deletes that session; its branch stays in git. "
                + "Turn this question off in Settings → Worktrees.")
        }
        // Questions docked full height on the right, beside the asking session (juancode-gy6c).
        if model.questionsWindow.isDocked {
            DragResizeHandle(axis: .vertical, value: $questionsDockWidth,
                             min: 340, max: 720, invert: true, previewOnly: true)
            ChainQuestionsView(docked: true)
                .frame(width: questionsDockWidth)
                .background(Color.appPanel)
        }
        }
        .overlay { EditorSpawnOverlay(center: model.editorSpawn) }
        .background(Color.appSurface.ignoresSafeArea())
    }
}

/// Sets the host `NSWindow`'s background to a solid color (and makes the title bar
/// transparent) so the whole window matches the black SwiftTerm views rather than
/// the default system-gray window background. Used as a hidden `.background(...)`.
private struct WindowBackground: NSViewRepresentable {
    let color: NSColor
    var hidesTitle = false
    /// Called with the resolved host window, so the model can grow it for the
    /// bottom terminal panel.
    var onResolve: ((NSWindow) -> Void)? = nil

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { [weak v] in apply(to: v?.window) }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in apply(to: nsView?.window) }
    }

    private func apply(to window: NSWindow?) {
        guard let window else { return }
        window.backgroundColor = color
        window.titleVisibility = hidesTitle ? .hidden : .visible
        window.titlebarAppearsTransparent = true
        pinMinimumSize(window)
        onResolve?(window)
    }

    /// SwiftUI's default window sizing lays the whole root out again at its minimum
    /// size after graph updates (~200 of 1,267 main-thread samples when busy). Turn it
    /// off and hold the minimum with constraints instead: with sizing off SwiftUI keeps
    /// resetting `contentMinSize` to zero, but it leaves constraints alone.
    private func pinMinimumSize(_ window: NSWindow) {
        guard let content = window.contentView, let host = content as? SizingOptionsHost,
              !host.sizingOptions.isEmpty else { return }
        host.sizingOptions = []
        (window.contentViewController as? SizingOptionsHost)?.sizingOptions = []
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(greaterThanOrEqualToConstant: 900),
            content.safeAreaLayoutGuide.heightAnchor.constraint(greaterThanOrEqualToConstant: 560),
        ])
    }
}

/// `NSHostingView`/`NSHostingController` are generic; this reaches `sizingOptions` on
/// the window's host without knowing its content type.
@MainActor private protocol SizingOptionsHost: AnyObject {
    var sizingOptions: NSHostingSizingOptions { get set }
}
extension NSHostingView: SizingOptionsHost {}
extension NSHostingController: SizingOptionsHost {}

/// An `NSScrollView` that keeps its scroll wheel events to itself: within bounds it
/// scrolls natively, but once pinned at the top/bottom it swallows the gesture instead
/// of forwarding it up the responder chain to an enclosing scroll view. Nesting a
/// plain SwiftUI `ScrollView` inside the sidebar `List` bubbled overscroll to the List,
/// which yanked the whole sidebar ("pushes content in a weird way"). It also sizes
/// itself: intrinsic height = content height, capped at `maxContentHeight`, so a short
/// folder stays short and a long one scrolls internally.
final class ContainingScrollView: NSScrollView {
    var maxContentHeight: CGFloat = 220 {
        didSet { if maxContentHeight != oldValue { invalidateIntrinsicContentSize() } }
    }

    override var intrinsicContentSize: NSSize {
        let contentHeight = documentView?.fittingSize.height ?? 0
        return NSSize(width: NSView.noIntrinsicMetric,
                      height: min(max(contentHeight, 0), maxContentHeight))
    }

    override func scrollWheel(with event: NSEvent) {
        guard let doc = documentView else { super.scrollWheel(with: event); return }
        let maxY = max(0, doc.frame.height - contentView.bounds.height)
        // Content fits — nothing to scroll here, so hand the gesture to the parent List.
        if maxY <= 0 { nextResponder?.scrollWheel(with: event); return }
        let y = contentView.bounds.origin.y
        let dy = event.scrollingDeltaY // > 0 scrolls toward the top (natural scrolling)
        let atTop = y <= 0.5, atBottom = y >= maxY - 0.5
        // Pinned at the edge the gesture pushes past: forward it up the responder chain so
        // the sidebar List keeps scrolling instead of getting stuck. Everything else
        // scrolls natively via super.
        if (atTop && dy > 0) || (atBottom && dy < 0) {
            nextResponder?.scrollWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }
}

/// SwiftUI wrapper around `ContainingScrollView`, hosting arbitrary SwiftUI content.
/// Height is driven by the content (capped at `maxHeight`), so `.frame` isn't needed.
struct ContainedScroll<Content: View>: NSViewRepresentable {
    var maxHeight: CGFloat
    @ViewBuilder var content: Content

    func makeNSView(context: Context) -> ContainingScrollView {
        let scroll = ContainingScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        // A new hosting root does not inherit the enclosing SwiftUI environment.
        // Busy indicators need its scene phase and accessibility preferences too.
        let hosting = NSHostingView(rootView: AnyView(content.environment(\.self, context.environment)))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = hosting
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
        ])
        context.coordinator.hosting = hosting
        scroll.maxContentHeight = maxHeight
        return scroll
    }

    func updateNSView(_ nsView: ContainingScrollView, context: Context) {
        context.coordinator.hosting?.rootView = AnyView(content.environment(\.self, context.environment))
        nsView.maxContentHeight = maxHeight
        nsView.invalidateIntrinsicContentSize()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var hosting: NSHostingView<AnyView>? }
}

/// Expanded folders use an AppKit scroll view with its own hosting root, so the
/// outer List's ScrollViewReader cannot reveal their rows. Scroll the actual row
/// anchor inside that native document when its browse cursor arrives.
private struct SidebarBrowseScrollAnchor: NSViewRepresentable {
    let focused: Bool
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        let arrived = focused && !view.focused
        view.focused = focused
        if arrived { view.reveal() }
    }
    final class Anchor: NSView {
        var focused = false
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if focused { reveal() }
        }
        func reveal() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.focused, let document = self.enclosingScrollView?.documentView else { return }
                document.scrollToVisible(self.convert(self.bounds, to: document))
            }
        }
    }
}

/// Hidden bridge that installs the window-scoped monitors that must sit ahead of the
/// terminal in the responder chain (only an NSEvent local monitor can): the keyboard
/// one for vim-style sidebar navigation and ⌃H/⌃L pane focus (juancode-vgm), and the
/// mouse and trackpad ones for back/forward navigation.
private struct PaneNavInstaller: NSViewRepresentable {
    let model: AppModel
    let oracle: OracleModel
    let shortcuts: Shortcuts

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        context.coordinator.monitors = [
            installPaneNavigation(model: model, oracle: oracle, shortcuts: shortcuts, host: v),
            installBackForwardMouse(model: model, oracle: oracle, host: v),
            installBackForwardSwipe(model: model, oracle: oracle, host: v),
            installHintKeyUpGuard(),
        ].compactMap { $0 }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        for m in coordinator.monitors { NSEvent.removeMonitor(m) }
        coordinator.monitors = []
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator { var monitors: [Any] = [] }
}

/// `projectCwd(for:)` (the worktree→repo folding used for sidebar grouping) now
/// lives in JuancodeCore so the store's retention cap can share it.

/// One pass over the session list: the folder groups to render, and how many
/// sessions each facet would match (the dropdown's counts, tallied before the
/// facet filter narrows anything so they don't collapse as you pick).
private struct SidebarContent {
    var groups: [FolderGroup]
    var facetCounts: [SessionFacet: Int]
    /// Pinned chains, lifted out of their projects into the Pinned section.
    var pinned: [PinnedChain] = []
    /// `SidebarView.structureKey(groups)`, computed with the groups.
    var structureKey = 0
}

/// A pinned chain in the sidebar's Pinned section (juancode-lrb3.4): moved there with
/// its rows, not repeated under its project, whose name it carries in grey.
private struct PinnedChain: Identifiable {
    var section: ChainSection
    /// The project it came from, for the label and the rows' fold and elbow state.
    var group: FolderGroup
    var id: String { section.id }
}

/// What the sidebar's body search re-runs on: the query, and whether it's on at all.
private struct BodySearchKey: Equatable {
    var query: String
    var on: Bool
}

/// Everything `makeGroups` reads when no facet is on (juancode-kelq.1). The sidebar's
/// body re-runs on any observed change, activity ticks included; when this key is
/// unchanged the grouped list cannot have moved, so the last one is reused. Busy/idle
/// is deliberately absent: only "waiting" changes a row (it holds a fold open).
/// Arrays, sets and dictionaries compare by storage identity first, so an unchanged
/// key costs a few pointer checks plus the live/waiting sets. Sessions enter it as
/// `sidebarGroupingFields` (juancode-ih49.2): a usage or title patch leaves it unchanged.
private struct SidebarGroupsKey: Equatable {
    var sessions: [SessionMeta]
    var externals: [SessionMeta]
    var live: Set<String>
    var waiting: Set<String>
    var selection: String?
    var showingAgentMap: Bool
    var pinned: Set<String>
    var hidden: Set<String>
    var projectOrder: [String]
    var pendingCwds: [String]
    var repoRoots: [String: String]
    var chains: ChainBook
    var pairs: SessionPairs
    var ghostty: Bool
    var unread: Set<String>
    var unseen: Set<String>
    var gitState: [String: GitState]
    var mergedVersion: Int
    var query: String
    var bodyHits: [String: String]
    var showArchived: Bool
    var openFolds: Set<String>
    var foldedChains: String
    var rowFloor: Int
    var older: [String: Int]
}

/// `makeGroups`' last result and per-cwd memos. A class held in `@State` so writing
/// it from `body` is not a state change.
private final class SidebarGroupsCache {
    var key: SidebarGroupsKey?
    var content = SidebarContent(groups: [], facetCounts: [:])
    /// The model's lists the grouping fields and `rowMetas` were last taken from.
    var rawSessions: [SessionMeta] = []
    var rawExternals: [SessionMeta] = []
    var rawTitled = false
    var groupingSessions: [SessionMeta] = []
    var groupingExternals: [SessionMeta] = []
    /// The current meta of every row by id: a reused `content` may hold an older copy
    /// from before a row-only patch, so rows draw from here.
    var rowMetas: [String: SessionMeta] = [:]
    /// Owned sessions by id, reused across activity ticks when computing chain progress.
    var sessionsById: [String: SessionMeta] = [:]
    var structureKey = 0
    var foldChoicesSource = ""
    var foldChoices: [String: ChainFold.Choice] = [:]
    /// `Config.isUnderWorkspaceRoot` per cwd; the root is fixed for the process.
    var inWorkspace: [String: Bool] = [:]
    /// `sidebarProjectKey` per cwd, valid for `projectKeyRoots`.
    var projectKeys: [String: String] = [:]
    var projectKeyRoots: [String: String] = [:]
}

/// A folder's sessions, mirroring the web `FolderGroup` (groupByFolder).
private struct FolderGroup: Identifiable {
    let cwd: String
    /// Last path segment of the cwd, shown as the header label.
    let name: String
    /// Loose rows listed under "SESSIONS · N": kept ones (live, waiting, pinned or
    /// selected), then the recent floor, after the chain fold.
    let sessions: [SessionMeta]
    /// Sessions folded behind "N more · idle and done" (juancode-i2hv.5).
    var idle: [SessionMeta] = []
    /// Folded and done: not live and its PR merged.
    var done: [SessionMeta] = []
    /// Every session here before any fold: what the header's counts and bulk actions
    /// read, so a folded row still counts (juancode-i2hv.13).
    var allSessions: [SessionMeta] = []
    /// Each dispatched session's guide level under its dispatcher, capped at
    /// `ChainFold.maxLevel`.
    var depth: [String: Int] = [:]
    /// Rows with sessions below them: their fold, bold and strip (`ChainFold.rows`).
    var folds: [String: ChainFold.Node<SessionMeta>] = [:]
    /// Rows nested deeper than the cap: the row each hangs under, for "↳ role".
    var cappedUnder: [String: SessionMeta] = [:]
    /// Chains with a member here, finished ones aside (`SidebarProjectLayout`), each a
    /// card with its members under it. Their members are not in `sessions`.
    var chainSections: [ChainSection] = []
    /// The N in "SESSIONS · N": every loose session here, listed or behind "N more".
    var sessionsCount = 0
    /// Sessions of this project past the load limit, behind "N older" (juancode-bknf).
    var olderCount = 0
    /// Something is open here (a live session or a pending create), or a filter is on;
    /// otherwise the project lists after the active ones as a dim idle row.
    var isOpen = true
    var id: String { cwd }
}

/// One line of a project's chain cards in draw order (`chainLines`): a chain header, a
/// member row or "N closed", with its own card's segment and, inside a parent's card
/// (juancode-l4im.53), the parent card's segment around it.
private struct ChainLine: Identifiable {
    enum Kind {
        case header(ChainFold.Node<SessionMeta>)
        case member(ChainFold.Row<SessionMeta>)
        case closed
    }
    let section: ChainSection
    let kind: Kind
    var part: ChainCardPart = .middle
    var outer: ChainCardPart?

    var id: String {
        switch kind {
        case .header: "chain:" + section.chain.slug
        case .member(let row): row.item.id
        case .closed: "closed:" + section.chain.slug
        }
    }

    /// The air under a line that ends a top-level card.
    var gap: CGFloat { (part == .bottom || part == .whole) && outer != .middle ? SidebarStyle.railGap : 0 }
}

/// One chain's row in a project and the kept sessions that hang under it.
private struct ChainSection: Identifiable {
    let chain: Chain
    /// The members that list under the chain row before any fold (`DispatchTree.nest`
    /// order): "N closed" ones left out unless that is open. `ChainFold` folds them.
    var listed: [(item: SessionMeta, depth: Int)]
    /// Members tucked behind "N closed" (shown again while that is open).
    var closed = 0
    var id: String { chain.slug }
}

/// A non-text sidebar filter, offered from the funnel dropdown next to the filter
/// field. The text field answers "which session was that"; these answer "what still
/// has a claim on me" — the question the sidebar's colours ask but can't be narrowed
/// to (juancode). Selected facets combine as OR: a row shows if it matches any one.
enum SessionFacet: String, CaseIterable, Identifiable {
    /// Finished a turn or asked a question while you were elsewhere — the same set
    /// the unread dot and the green done-check paint.
    case unread
    /// Sitting at a prompt right now, waiting for a reply.
    case waiting
    /// Its branch has an open pull request.
    case prOpen
    /// Still on watch duty: a tracked PR or a tracked Linear issue is bound to it.
    case tracking
    /// Its own worktree holds uncommitted changes. Main-checkout sessions are left
    /// out: they share one tree, so one dirty file would flag every one of them.
    case uncommitted
    /// Its checkout has commits that aren't on the remote yet.
    case unpushed

    var id: String { rawValue }

    var label: String {
        switch self {
        case .unread: return "Unread"
        case .waiting: return "Waiting on me"
        case .prOpen: return "Has open PR"
        case .tracking: return "Tracking"
        case .uncommitted: return "Uncommitted changes"
        case .unpushed: return "Unpushed commits"
        }
    }

    var systemImage: String {
        switch self {
        case .unread: return "circle.fill"
        case .waiting: return "questionmark.circle.fill"
        case .prOpen: return "arrow.triangle.pull"
        case .tracking: return "eye.fill"
        case .uncommitted: return "pencil.circle.fill"
        case .unpushed: return "arrow.up.circle.fill"
        }
    }

    var help: String {
        switch self {
        case .unread: return "Finished a turn or asked a question since you last looked"
        case .waiting: return "Sitting at a prompt, waiting for your reply"
        case .prOpen: return "The session's branch has an open pull request, or it tracks one"
        case .tracking: return "Still watching a tracked PR or Linear issue"
        case .uncommitted: return "Uncommitted changes in this session's own worktree"
        case .unpushed: return "Commits in this session's checkout that aren't pushed"
        }
    }
}

/// Quick access to the assistant inbox and unread session notifications.
private struct NotificationsBell: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @State private var showing = false

    private var unread: [SessionMeta] { model.unreadSessionMetas }
    private var questionCount: Int { model.assistantQuestions.count }
    private var updateCount: Int { model.unreadSessionUpdates.count }

    var body: some View {
        let hasAttention = !unread.isEmpty || questionCount > 0 || updateCount > 0
        Button { showing = true } label: {
            Label("Notifications", systemImage: hasAttention ? "bell.badge.fill" : "bell")
        }
        .hintTarget { showing = true }
        .help("Notifications and what needs you")
        .foregroundStyle(hasAttention ? Color.red : Color.primary)
        .clickCursor()
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("Notifications")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 12)
                    if !unread.isEmpty {
                        Button("Mark sessions read") {
                            model.markAllRead()
                            showing = false
                        }
                        .font(.system(size: 11, weight: .medium))
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                        .clickCursor()
                        .help("Clear unread session notifications")
                    }
                }
                .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 4)
                Button {
                    openAssistantInbox()
                } label: {
                    HStack {
                        Label("Open Assistant", systemImage: "sun.max")
                        Spacer(minLength: 4)
                        if questionCount > 0 {
                            Text(questionCount == 1 ? "1 question" : "\(questionCount) questions")
                                .foregroundStyle(.secondary)
                        }
                        if updateCount > 0 {
                            Text(updateCount == 1 ? "1 update" : "\(updateCount) updates")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickCursor()
                .padding(.horizontal, 10).padding(.vertical, 8)
                Divider()
                // A day of background sessions can list more rows than the screen is
                // tall; unscrolled, the popover grew past the screen and clipped this
                // header, taking "Clear all" with it.
                ViewThatFits(in: .vertical) {
                    rows
                    ScrollView { rows }
                }
                .frame(maxHeight: 440)
            }
            .frame(width: 280)
            .padding(.bottom, 4)
        }
    }

    private func openAssistantInbox() {
        showing = false
        model.openBrief()
    }

    private var rows: some View {
        let askingSessions = Set(model.assistantQuestions.compactMap { $0.source.sessionId })
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(oracle.assistant.briefReceipts) { receipt in
                Button { openAssistantInbox() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "sun.max.fill").font(.system(size: 11)).foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Morning brief").font(.system(size: 12, weight: .medium)).lineLimit(1)
                            if let date = oracle.assistant.briefDate {
                                Text(date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 12)
                    }
                    .contentShape(Rectangle())
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .clickCursor()
            }
            if unread.isEmpty {
                Text("No unread session notifications.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.bottom, 8)
            } else {
                ForEach(unread, id: \.id) { meta in
                    Button {
                        if askingSessions.contains(meta.id) {
                            openAssistantInbox()
                        } else {
                            model.selection = meta.id
                            showing = false
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: model.activity(meta.id) == .waitingInput
                                  ? "questionmark.circle.fill" : "checkmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(model.activity(meta.id) == .waitingInput ? .yellow : .green)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(meta.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                Text((meta.cwd as NSString).lastPathComponent)
                                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 12)
                        }
                        .contentShape(Rectangle())
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .clickCursor()
                }
            }
        }
        .padding(.top, 4)
    }
}

/// Beside Tools: a dot while an explicitly focused panel owns navigation.
/// Its own view so only it re-renders when the flag flips (see `RootView`).
private struct PanelNavigationDot: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Circle()
            .fill(model.panelNavigationActive ? Color.accentColor : Color.clear)
            .frame(width: 7, height: 7)
            .help(model.panelNavigationActive
                  ? "Panel navigation — arrows browse, Enter activates, Escape returns"
                  : "Focus a panel with Command-Shift-S/P/L/C/O")
            .animation(.easeOut(duration: 0.15), value: model.panelNavigationActive)
    }
}

/// Top-bar utilities popover.
private struct ToolsMenu: View {
    @Environment(AppModel.self) private var model
    @State private var showing = false

    var body: some View {
        Button {
            showing = true
        } label: {
            Label("Tools", systemImage: model.showingAgentMap ? "ellipsis" : "wrench.and.screwdriver")
        }
        .hintTarget { showing = true }
        .help("Tools — keep awake, recurring tasks, kill port, compress video, MCP status, settings")
        .clickCursor()
        // The Heavy Queue row's count is pushed by the core, so the menu holds a watch
        // for as long as it can draw one rather than asking for a snapshot on open.
        .onAppear { model.watchHeavyQueue(); model.loadAllBeads() }
        .onDisappear { model.releaseHeavyQueue() }
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                if model.showingAgentMap {
                    HStack {
                        Text("Session controls").font(.system(size: 12))
                        Spacer()
                        ChainQuestionsBadge()
                        RunningSessionsBadge()
                        NotificationsBell()
                    }
                    .padding(8)
                    Divider().padding(.vertical, 2)
                }
                // Keep Awake is a toggle, so it shows its live state rather than
                // dismissing — the rest open a sheet and close the popover.
                Button { model.keepAwake.toggle() } label: {
                    row(model.keepAwake ? "cup.and.saucer.fill" : "cup.and.saucer",
                        "Keep Awake",
                        tint: model.keepAwake ? Color.accentColor : nil,
                        trailing: model.keepAwake ? "On" : "Off")
                }
                .buttonStyle(.plain).clickCursor()
                .help("Block the Mac from idle-sleeping while sessions run (⌃⇧A)")
                Divider().padding(.vertical, 2)
                toolButton("repeat", "Recurring Tasks",
                           trailing: model.recurringTasks.isEmpty ? nil : "\(model.recurringTasks.count)") {
                    model.showingRecurringTasks = true
                }
                toolButton("checklist", "Beads",
                           trailing: model.openBeadsCount == 0 ? nil : "\(model.openBeadsCount)") {
                    model.openBeads()
                }
                toolButton("square.stack.3d.up", "Heavy Queue",
                           trailing: model.heavyQueue.isEmpty ? nil : "\(model.heavyQueue.total)") {
                    model.showingHeavyQueue = true
                }
                toolButton("folder", "Worktrees",
                           trailing: model.workAtRiskList.isEmpty ? nil : "\(model.workAtRiskList.count) at risk") {
                    model.showingWorktrees = true
                }
                toolButton("point.3.filled.connected.trianglepath.dotted", "Dispatch Chains") {
                    model.showingDispatchGraph = true
                }
                toolButton("powerplug", "Kill Port") { model.showingKillPort = true }
                toolButton("film", "Compress Video") { model.showingCompressVideo = true }
                    .help("Shrink a screen recording with ffmpeg so it fits in Slack")
                toolButton("shield.lefthalf.filled", "Auth & MCP status") { model.showingStatus = true }
                Divider().padding(.vertical, 2)
                // The gear had its own toolbar slot for one sheet; it is an ordinary
                // tool. ⌘, opens the real Settings window, which is a separate thing.
                toolButton("gearshape", "Settings") { model.showingSettingsAI = true }
                    .help("Ask AI to change your settings")
            }
            .padding(6)
            .frame(width: 240)
        }
    }

    /// A popover row that opens a sheet then dismisses the popover.
    @ViewBuilder
    private func toolButton(_ systemImage: String, _ title: String, tint: Color? = nil,
                            trailing: String? = nil, action: @escaping () -> Void) -> some View {
        Button {
            action()
            showing = false
        } label: {
            row(systemImage, title, tint: tint, trailing: trailing)
        }
        .buttonStyle(.plain)
        .clickCursor()
    }

    private func row(_ systemImage: String, _ title: String, tint: Color? = nil,
                     trailing: String? = nil) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage).font(.system(size: 12))
                .foregroundStyle(tint ?? .secondary)
                .frame(width: 18)
            Text(title).font(.system(size: 12))
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing).font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .padding(.horizontal, 8).padding(.vertical, 6)
    }
}

/// What the sidebar's toolbar buttons need from the sidebar, without the toolbar's
/// owner reading it: the owner of a `.toolbar` must not re-render (see `RootView`),
/// and `SidebarView` re-renders on every session update.
@Observable final class SidebarToolbarBridge {
    var anyExpanded = false
    var toggleAllRequests = 0
}

/// Owns the sidebar's `.toolbar` and reads no observable state, for the same reason
/// `RootView` reads none: while `SidebarView` itself owned it, every session update
/// re-rendered the owner and closed whatever toolbar popover was open.
private struct SidebarColumn: View {
    @Environment(AppModel.self) private var model
    @State private var bridge = SidebarToolbarBridge()

    var body: some View {
        // `.environment` goes after `.toolbar`: toolbar items are hosted outside the
        // view they hang off, so an environment applied below `.toolbar` never reaches them.
        SidebarView()
            .panelNavigation(.sessions)
            // One surface: the titlebar over the sidebar takes the sidebar's colour.
            .titlebarBand(SidebarStyle.surface)
            .overlay(alignment: .trailing) {
                SidebarStyle.columnDivider.frame(width: 1).ignoresSafeArea()
            }
            .toolbar(removing: .sidebarToggle)
            .toolbar {
                // Pushes the cluster to the sidebar's trailing edge (macOS 26+; before
                // that it sits by the traffic lights). Collapsed, the sidebar's items
                // stay in the titlebar, so the toggle still brings it back.
                if #available(macOS 26, *) { ToolbarSpacer(.flexible) }
                ToolbarItem {
                    // One cluster at the sidebar's trailing edge: … then the toggle.
                    HStack(spacing: 2) {
                        SidebarActionsMenu()
                        SidebarToggleButton()
                    }
                }
                .titlebarGlassHidden()
            }
            .navigationTitle(model.showingAgentMap ? "" : Config.windowTitle)
            .environment(bridge)
    }
}

private struct SessionBackButton: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @Environment(Shortcuts.self) private var shortcuts

    var body: some View {
        Button { performShortcut(.navigateBack, model: model, oracle: oracle) } label: {
            Label("Back", systemImage: "chevron.left")
        }
        .hintTarget { performShortcut(.navigateBack, model: model, oracle: oracle) }
        .disabled(!model.canGoBack && !model.showingFindBar && model.editing == nil)
        .help("Back (\(shortcuts.binding(for: .navigateBack).display))")
        .clickCursor()
    }
}

private struct SessionForwardButton: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @Environment(Shortcuts.self) private var shortcuts

    var body: some View {
        Button { performShortcut(.navigateForward, model: model, oracle: oracle) } label: {
            Label("Forward", systemImage: "chevron.right")
        }
        .hintTarget { performShortcut(.navigateForward, model: model, oracle: oracle) }
        .disabled(!model.canGoForward)
        .help("Forward (\(shortcuts.binding(for: .navigateForward).display))")
        .clickCursor()
    }
}

private struct SidebarActionsMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(SidebarToolbarBridge.self) private var bridge

    var body: some View {
        // Let the toolbar present a native menu: a separately hosted popover can
        // lose its presentation/focus while the split-view sidebar updates.
        Menu {
            Button("New Project / Session…", systemImage: "plus") {
                model.showingNewSession = true
            }
            Button(bridge.anyExpanded ? "Collapse All Projects" : "Expand All Projects",
                   systemImage: bridge.anyExpanded
                       ? "rectangle.compress.vertical" : "rectangle.expand.vertical") {
                bridge.toggleAllRequests += 1
            }
            Button("Search Sessions", systemImage: "magnifyingglass") {
                model.focusSessionSearch()
            }
        } label: {
            Label("Project actions", systemImage: "ellipsis")
        }
        .menuStyle(.button)
        .buttonStyle(TitlebarIconStyle())
        .menuIndicator(.hidden)
        .help("Project actions")
        .clickCursor()
    }
}

/// Shows and hides the projects sidebar, in place of the system toggle.
private struct SidebarToggleButton: View {
    @Environment(AppModel.self) private var model
    @Environment(Shortcuts.self) private var shortcuts

    var body: some View {
        Button { model.toggleProjectsSidebar() } label: {
            Label("Toggle Sidebar", systemImage: "sidebar.left")
        }
        .buttonStyle(TitlebarIconStyle())
        .help("Toggle Sidebar (\(shortcuts.binding(for: .toggleProjects).display))")
        .clickCursor()
    }
}

/// The titlebar's one icon-button look (sidebar-titlebar.fig "Titlebar · proposed"):
/// a 28pt borderless square whose hover fills a 7pt-radius square and brightens the glyph.
private struct TitlebarIconStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TitlebarIcon(label: configuration.label, pressed: configuration.isPressed)
    }
}

private struct TitlebarIcon<Content: View>: View {
    let label: Content
    let pressed: Bool
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let lit = enabled && (hovering || pressed)
        label
            .labelStyle(.iconOnly)
            .font(.system(size: 14))
            .foregroundStyle(lit ? SidebarStyle.titlebarGlyphHover : SidebarStyle.titlebarGlyph)
            .frame(width: 28, height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(lit ? SidebarStyle.titlebarHover : .clear))
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.35)
            .onHover { hovering = $0 }
    }
}

extension ToolbarContent {
    /// No Liquid Glass pill behind the item (macOS 26+); `TitlebarIconStyle` draws its own hover.
    @ToolbarContentBuilder func titlebarGlassHidden() -> some ToolbarContent {
        if #available(macOS 26, *) { sharedBackgroundVisibility(.hidden) } else { self }
    }
}

private extension View {
    /// Paints this column's slice of the titlebar: a zero-height view at its top whose
    /// background runs up through the top safe area, i.e. exactly the titlebar band.
    func titlebarBand(_ color: Color) -> some View {
        overlay(alignment: .top) {
            Color.clear.frame(height: 0).background(color.ignoresSafeArea(edges: .top))
        }
    }
}

struct SidebarView: View {
    @AppStorage("sidebar.history") private var showingHistory = false
    @AppStorage("agentMap.liveOnly") private var liveOnly = false
    @State private var wipReviewsExpanded = true
    @Environment(AppModel.self) private var model
    @Environment(SidebarToolbarBridge.self) private var toolbarBridge

    /// Free-text filter over folder names/paths + session titles.
    @State private var query = ""
    /// Also match the query against session bodies (the core's transcript FTS).
    @AppStorage("sidebar.filter.searchBodies") private var searchBodies = false
    /// Body-search hits for the current query: session id → snippet. Empty while the
    /// toggle is off or the query is under 2 chars.
    @State private var bodyHits: [String: String] = [:]
    /// A body search is in flight, for the spinner in the toggle.
    @State private var searchingBodies = false
    /// When off (default) archived sessions are hidden from the list.
    @State private var showArchived = false
    /// Whether the funnel dropdown is open. Also gates the facet tally: with it shut
    /// and nothing selected, the per-session predicates never run.
    @State private var showingFilters = false
    /// Non-text filters picked from the funnel dropdown (empty = show everything).
    /// Combine as OR, so "Waiting on me + Work at risk" is one list of everything
    /// with a claim on you rather than the empty intersection of the two.
    @State private var facets: Set<SessionFacet> = []
    /// Project folders the user has collapsed (by cwd); their session rows are hidden.
    /// Projects start collapsed (minimized by default) — see `seenFolders`.
    @State private var collapsedFolders: Set<String> = []
    /// Project cwds we've already applied the default-collapsed rule to. A folder is
    /// collapsed the first time it appears; afterwards the user's manual expand/collapse
    /// is left untouched even as the group list reshuffles.
    @State private var seenFolders: Set<String> = []
    /// Folders whose idle and done sessions the user opened with "Show" (by cwd).
    @State private var expandedFolders: Set<String> = []
    /// Chain fold choices, `ChainFold.encode`d (remembered across launches). Once a
    /// folded-only slug list, which `ChainFold.decode` still reads as folded.
    @AppStorage("sidebar.foldedChains") private var foldedChains = ""
    @State private var groupsCache = SidebarGroupsCache()
    /// Rows each open project shows at least (design B·2); 0 is the pre-floor list.
    @AppStorage(SidebarStyle.floorKey) private var rowFloor = SidebarStyle.defaultFloor
    /// Per folder, the "Filter N more…" text over its opened idle and done rows.
    @State private var foldQuery: [String: String] = [:]
    /// The done sessions "Close N done" is asking to delete.
    @State private var confirmingDoneClose: [SessionMeta] = []
    /// Level-2 chain rows the user opened past the two-level fold (juancode-i2hv.4).
    @State private var openFolds: Set<String> = []
    /// The folder header currently under a drag (by cwd), for the drop highlight.
    @State private var dropTarget: String?

    private let foldCap = SidebarStyle.foldCap
    @State private var managingSessionAlerts: SessionMeta?
    /// The session currently being renamed (drives the rename alert).
    @State private var renaming: SessionMeta?
    @State private var renameText = ""
    /// The session awaiting close confirmation (drives the close alert). Set from
    /// the row's hover ✕ and the context menu's Delete — an .alert, not a
    /// .confirmationDialog, because dialogs never present from a context-menu
    /// action on macOS (juancode-05u) while alerts do (see Rename above).
    @State private var confirmingClose: SessionMeta?
    /// Rows picked with ⇧-click: selected for a bulk action, NOT opened. Empty means
    /// the sidebar behaves as before (click opens). Pruned to the rows on screen, so a
    /// bulk close can never reach a session the user can't see.
    @State private var multiSelected: Set<String> = []
    @State private var confirmingBulkClose = false
    /// Whether the session list holds keyboard focus, for vim-style nav (juancode-vgm).
    @FocusState private var listFocused: Bool
    /// Search stays hidden until requested from the menu or with ⌘F.
    @State private var showingSearch = false
    @FocusState private var searchFocused: Bool

    /// How many archived sessions exist (for the toggle label / visibility).
    private var archivedCount: Int { model.sessions.filter(\.archived).count }

    /// Sessions that would show with no filter applied (same visibility rules as
    /// `groups`, minus the query) — the denominator for the "showing N of M" hint.
    private var unfilteredVisibleCount: Int {
        model.sidebarUniverse.filter {
            (showArchived || !$0.archived) && $0.cwd != OraclePaths.controlDir && isInWorkspace($0.cwd)
        }.count
    }

    /// Sessions currently shown after the filter is applied.
    private func filteredVisibleCount(_ groups: [FolderGroup]) -> Int {
        groups.reduce(0) { $0 + $1.allSessions.count }
    }

    /// The funnel next to the filter field: click for the facet list, with a live
    /// count beside each one and a dot when any are on.
    @ViewBuilder
    private func facetMenu(counts: [SessionFacet: Int], active: Bool) -> some View {
        Button {
            showingFilters = true
            // Opening the list is the ask for the PR count, not just ticking it.
            loadPrContextForFacet()
        } label: {
            Image(systemName: active ? "line.3.horizontal.decrease.circle.fill"
                                     : "line.3.horizontal.decrease.circle")
                .font(.system(size: 12))
                .foregroundStyle(active ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .clickCursor()
        .help(facets.isEmpty ? "Filter by state — unread, waiting, PR, tracking, uncommitted, unpushed"
                             : "Filtering: \(activeFacetLabel)")
        .popover(isPresented: $showingFilters, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Show only")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
                ForEach(SessionFacet.allCases) { facet in
                    Toggle(isOn: facetBinding(facet)) {
                        HStack(spacing: 8) {
                            Image(systemName: facet.systemImage)
                                .font(.system(size: 10))
                                .foregroundStyle(facetTint(facet))
                                .frame(width: 14)
                            Text(facet.label).font(.system(size: 12))
                            Spacer(minLength: 12)
                            Text("\(counts[facet] ?? 0)")
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .toggleStyle(.checkbox)
                    .help(facet.help)
                    .padding(.horizontal, 12).padding(.vertical, 3)
                }
                Divider().padding(.vertical, 6)
                HStack {
                    Toggle(isOn: $showArchived) {
                        Text("Include archived (\(archivedCount))").font(.system(size: 11))
                    }
                    .toggleStyle(.checkbox)
                    Spacer(minLength: 12)
                    if !facets.isEmpty {
                        Button("Reset") { facets = [] }
                            .font(.system(size: 11, weight: .medium))
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.accentColor)
                            .clickCursor()
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 10)
            }
            .frame(width: 250)
        }
    }

    /// Toggling a facet on/off.
    private func facetBinding(_ facet: SessionFacet) -> Binding<Bool> {
        Binding(
            get: { facets.contains(facet) },
            set: { on in
                if on {
                    facets.insert(facet)
                } else {
                    facets.remove(facet)
                }
            }
        )
    }

    /// The colour each facet wears elsewhere in the sidebar, so the dropdown reads as
    /// the same vocabulary as the rows it filters.
    private func facetTint(_ facet: SessionFacet) -> Color {
        switch facet {
        case .unread: return .red
        case .waiting: return .yellow
        case .prOpen: return .purple
        case .tracking: return .blue
        case .uncommitted: return .orange
        case .unpushed: return .teal
        }
    }

    /// Human-readable list of what's currently filtered, for the hint line + tooltip.
    private var activeFacetLabel: String {
        SessionFacet.allCases.filter { facets.contains($0) }
            .map(\.label).joined(separator: " / ")
    }

    /// The "Body" switch in the filter field: also match text inside sessions.
    private var bodyToggle: some View {
        Button { searchBodies.toggle() } label: {
            HStack(spacing: 3) {
                if searchingBodies {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "text.magnifyingglass")
                }
                Text("Body")
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(searchBodies ? Color.white : Color.secondary)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(searchBodies ? Color.accentColor : Color.clear))
            .overlay(Capsule().strokeBorder(searchBodies ? Color.clear : Color.secondary.opacity(0.4)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .clickCursor()
        .help(searchBodies
              ? "On: also matching text inside sessions (2+ characters, top 50 hits). Click to match titles and paths only."
              : "Off: matching titles and paths only. Click to also search text inside sessions.")
    }

    /// A text or facet filter is narrowing the list.
    private var filterActive: Bool {
        !query.trimmingCharacters(in: .whitespaces).isEmpty || !facets.isEmpty
    }

    /// While filtering, every folder shows all its matches: a hit hidden in a
    /// collapsed folder or past the preview cap reads as no hit at all.
    private func isCollapsed(_ cwd: String) -> Bool {
        !showingHistory && !filterActive && collapsedFolders.contains(cwd)
    }

    /// ⌘⇧N asked for a project's popover: make sure its header can mount, then scroll to it.
    private func revealNewSessionPopoverHeader(_ proxy: ScrollViewProxy, _ groups: [FolderGroup]) {
        guard let project = model.newSessionPopover.pending?.project else { return }
        showingHistory = false
        if filterActive && !groups.contains(where: { $0.cwd == project }) { clearFilters() }
        // Deferred a tick so a cleared filter has re-laid the list out first.
        Task { @MainActor in proxy.scrollTo("folder:" + project, anchor: .center) }
    }

    /// Back to an unfiltered sidebar: text and facets both.
    private func clearFilters() {
        query = ""
        facets = []
    }

    /// Sessions filtered by `query` (case-insensitive over title + cwd) and the
    /// archived toggle, then grouped by folder and sorted stably by cwd — mirrors
    /// the web sidebar.
    ///
    /// A method (not a computed property) so `body` computes it exactly once into a
    /// local and threads that value through every consumer, instead of re-deriving
    /// the whole filter/group/sort on each of the ~6 references per body eval
    /// (juancode-5qw.8).
    ///
    /// With no facet on, the result is cached on `SidebarGroupsKey` (juancode-kelq.1):
    /// the body re-runs on every activity tick, and rebuilding over thousands of
    /// sessions each time was what made scrolling and session starts stall.
    private func makeGroups(tallyFacets: Bool) -> SidebarContent {
        syncSessionInputs()
        // Facets read PR, tracking and at-risk state the key does not cover.
        guard !tallyFacets, facets.isEmpty, !showingHistory, !liveOnly,
              model.agentMapProject == nil, model.agentMapOrigin == nil
        else { return buildGroups(tallyFacets: tallyFacets) }
        let key = groupsKey()
        if groupsCache.key != key {
            groupsCache.content = buildGroups(tallyFacets: false)
            groupsCache.key = key
        }
        return groupsCache.content
    }

    private func groupsKey() -> SidebarGroupsKey {
        let live = model.liveSessionIds()
        return SidebarGroupsKey(
            sessions: groupsCache.groupingSessions, externals: groupsCache.groupingExternals, live: live,
            waiting: live.filter { model.activity($0) == .waitingInput },
            selection: model.selection, showingAgentMap: model.showingAgentMap,
            pinned: model.pinnedSessions, hidden: model.hiddenProjects,
            projectOrder: model.projectOrder, pendingCwds: model.pendingCreates.map(\.cwd),
            repoRoots: model.worktreeRepoRoots, chains: model.chains, pairs: model.sessionPairs,
            ghostty: TerminalBackend.shared.useGhostty, unread: model.unreadSessions.union(model.unreadResultSessionIds),
            unseen: model.unseenCompletions, gitState: model.gitStateByCwd,
            mergedVersion: model.mergedBranchesVersion, query: query, bodyHits: bodyHits,
            showArchived: showArchived, openFolds: openFolds, foldedChains: foldedChains,
            rowFloor: rowFloor, older: model.olderSessionCounts)
    }

    /// Re-derive the grouping fields and row metas when the model's session lists change;
    /// identical storage makes the check a pointer compare.
    private func syncSessionInputs() {
        let c = groupsCache
        let titled = !query.trimmingCharacters(in: .whitespaces).isEmpty
        let sessionsChanged = c.rawSessions != model.resultSessions
        let externalsChanged = c.rawExternals != model.externalSessions
        guard sessionsChanged || externalsChanged || c.rawTitled != titled else { return }
        if !externalsChanged, c.rawTitled == titled, patchChangedRows(titled: titled) { return }
        if sessionsChanged {
            c.sessionsById = Dictionary(model.resultSessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        }
        c.rawSessions = model.resultSessions
        c.rawExternals = model.externalSessions
        c.rawTitled = titled
        c.groupingSessions = model.resultSessions.map { sidebarGroupingFields($0, matchingTitle: titled) }
        c.groupingExternals = model.externalSessions.map { sidebarGroupingFields($0, matchingTitle: titled) }
        c.rowMetas = Dictionary(model.sidebarUniverse.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// A meta patch (usage, title, status) keeps the list's ids and order, so update just
    /// the changed rows in place rather than re-deriving every session's grouping fields,
    /// `rowMetas` and `sessionsById` (juancode-m3mt.41). False when the shape changed.
    private func patchChangedRows(titled: Bool) -> Bool {
        let c = groupsCache
        let sessions = model.resultSessions
        guard sessions.count == c.rawSessions.count else { return false }
        var changed: [Int] = []
        for i in sessions.indices where sessions[i] != c.rawSessions[i] {
            guard sessions[i].id == c.rawSessions[i].id else { return false }
            changed.append(i)
        }
        for i in changed {
            let meta = sessions[i]
            c.sessionsById[meta.id] = meta
            c.rowMetas[meta.id] = meta
            // Untouched when only row data moved, so the key's array keeps its storage.
            let fields = sidebarGroupingFields(meta, matchingTitle: titled)
            if fields != c.groupingSessions[i] { c.groupingSessions[i] = fields }
        }
        c.rawSessions = sessions
        return true
    }

    /// `meta` as the model holds it now (see `SidebarGroupsCache.rowMetas`).
    private func currentMeta(_ meta: SessionMeta) -> SessionMeta {
        groupsCache.rowMetas[meta.id] ?? meta
    }

    /// `Config.isUnderWorkspaceRoot`, memoized per cwd.
    private func isInWorkspace(_ cwd: String) -> Bool {
        if let hit = groupsCache.inWorkspace[cwd] { return hit }
        let under = Config.isUnderWorkspaceRoot(cwd)
        groupsCache.inWorkspace[cwd] = under
        return under
    }

    /// `sidebarProjectKey`, memoized per cwd until the worktree map changes.
    private func cachedProjectKey(_ cwd: String) -> String {
        if groupsCache.projectKeyRoots != model.worktreeRepoRoots {
            groupsCache.projectKeyRoots = model.worktreeRepoRoots
            groupsCache.projectKeys = [:]
        }
        if let hit = groupsCache.projectKeys[cwd] { return hit }
        let key = sidebarProjectKey(cwd)
        groupsCache.projectKeys[cwd] = key
        return key
    }

    private func buildGroups(tallyFacets: Bool) -> SidebarContent {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        // Own sessions + discovered terminal sessions, grouped by project together.
        // Hide the pinned Oracle agent session — it's reachable from the Oracle dock,
        // not the per-project sidebar (juancode-wjg). Archived rows go first: they are
        // most of the store, and the checks below cost more than a flag.
        // Only show folders that live under the workspace root (~/workdir); sessions
        // discovered elsewhere on disk are noise. Worktrees of in-workspace repos sit
        // in sibling `<repo>-worktrees/…` dirs, still under the root, so they survive.
        let map = model.agentMap
        let states = liveOnly ? Dictionary(map.sessions.map { ($0.id, $0.status.state) },
                                           uniquingKeysWith: { a, _ in a }) : [:]
        let originSessions = model.agentMapOrigin == nil ? [] : model.sidebarUniverse
        let origins = AssistantLineage(sessions: originSessions, chats: Set(originSessions.filter {
            MapProjects.isControlPath($0.cwd, controlDir: OraclePaths.controlDir)
        }.map(\.id)))
        let originGroups = model.agentMapOrigin == nil ? [] : model.mapStore.groups
        let visible = model.sidebarUniverse.filter { meta in
            guard model.agentMapProject == nil || cachedProjectKey(meta.cwd) == model.agentMapProject else { return false }
            if liveOnly && !SidebarHistory.isActive(states[meta.id])
                && !model.unreadResultSessionIds.contains(meta.id) { return false }
            if let origin = model.agentMapOrigin {
                let chat = originGroups.first { $0.sessions.contains(meta.id) }?.origin?.id
                    ?? origins.origin[meta.id]
                switch origin {
                case .assistant(let id): if chat != id { return false }
                case .byHand: if chat != nil { return false }
                }
            }
            return (showArchived || !meta.archived || (showingHistory && model.savedResults.contains { $0.sessionId == meta.id }))
                && meta.cwd != OraclePaths.controlDir
                && isInWorkspace(meta.cwd) && !model.isProjectHidden(cachedProjectKey(meta.cwd))
        }
        let matchingQuery = q.isEmpty
            ? visible
            : visible.filter {
                $0.title.lowercased().contains(q) || $0.cwd.lowercased().contains(q)
                    || bodyHits[$0.id] != nil
            }
        // Facet tallies come off the same pass that applies them, so the dropdown's
        // counts cost one walk of the list rather than one per facet per body eval.
        // With the dropdown shut and nothing selected there is nothing to tally, and
        // this loop degenerates to a copy — the sidebar re-renders on every activity
        // tick, so five per-session predicates must not be the resting cost.
        let tally = tallyFacets
        var counts: [SessionFacet: Int] = [:]
        var filtered: [SessionMeta] = []
        filtered.reserveCapacity(matchingQuery.count)
        for meta in matchingQuery {
            guard tally || !facets.isEmpty else { filtered.append(meta); continue }
            var kept = facets.isEmpty
            for facet in SessionFacet.allCases {
                // Only the selected facets need evaluating when the list isn't open.
                guard tally || facets.contains(facet) else { continue }
                guard matches(facet, meta) else { continue }
                counts[facet, default: 0] += 1
                if facets.contains(facet) { kept = true }
            }
            if kept { filtered.append(meta) }
        }
        // Group by the owning repo so linked worktrees nest under their project
        // instead of floating as their own folder. Prefer git's authoritative
        // worktree→repo map (`worktreeRepoRoots`); fall back to the path heuristic
        // (`<repo>-worktrees/…`) until that async scan lands.
        let historyDays = showingHistory ? SidebarHistory.days(visible, chain: { model.chain(forSession: $0.id)?.slug }) : [:]
        var byCwd = Dictionary(grouping: filtered, by: {
            showingHistory ? String(historyDays[$0.id]!) : cachedProjectKey($0.cwd)
        })
        // A first session in a folder the sidebar has no section for yet still needs
        // somewhere for its placeholder row to sit.
        for p in model.pendingCreates where !showingHistory && model.agentMapOrigin == nil
            && (model.agentMapProject == nil || cachedProjectKey(p.cwd) == model.agentMapProject) {
            let key = cachedProjectKey(p.cwd)
            if byCwd[key] == nil { byCwd[key] = [] }
        }
        // A session started in a subfolder of a project the sidebar already lists
        // (`juancode/apps/native`) joins that project instead of listing as its own
        // "native" (juancode-42ku).
        for key in byCwd.keys where !showingHistory {
            guard let owner = byCwd.keys.filter({ key.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count })
            else { continue }
            byCwd[owner, default: []] += byCwd.removeValue(forKey: key) ?? []
        }
        // Projects the user removed from the sidebar drop out here — the folder and
        // its rows, not the sessions themselves (restorable from the footer below).
        // Built once per pass, on the first chain that asks.
        var exited: Set<String>?
        var groups = byCwd.filter { !model.isProjectHidden($0.key) }.map { cwd, sessions -> FolderGroup in
            let sorted = sessions.sorted {
                showingHistory ? ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id)
                    : sessionPinnedPrecedes($0, $1, pinned: model.pinnedSessions)
            }
            let parentOf = { (m: SessionMeta) in m.kind == .agent ? m.parentSessionId : nil }
            let isDone = { (m: SessionMeta) in !model.isLive(m.id) && model.prMerged(forSession: m) }
            // Chains first, then loose sessions; "N more" pages loose ones only
            // (juancode-v68m). A finished chain gets no card: its sessions are loose.
            let body = SidebarProjectLayout.body(
                sorted, id: \.id, parent: parentOf,
                chain: { model.chain(forSession: $0.id)?.slug },
                chainEnded: { slug in
                    if showingHistory { return false }
                    guard let chain = model.chains[slug] else { return true }
                    if exited == nil {
                        exited = Set(model.sessions.lazy.filter { $0.status == .exited }.map(\.id))
                    }
                    return !chain.isActive || chainProgressComplete(chain, exited: exited!.contains)
                },
                live: { model.isLive($0.id) },
                // A filter hit never folds away.
                keep: { showingHistory || filterActive || keepsRow($0) },
                done: isDone,
                floor: filterActive ? 0 : rowFloor, recency: \.updatedAt)
            let chainSections = body.chains.compactMap { c -> ChainSection? in
                guard let chain = model.chains[c.slug] else { return nil }
                // Closed rows (not live, nothing live below) tuck behind "N closed".
                let split = DispatchTree.splitClosed(c.members, keep: { showingHistory || filterActive || keepsChainRow($0) })
                let listed = openFolds.contains("closed:" + c.slug) ? c.members : split.shown
                return ChainSection(chain: chain, listed: listed, closed: split.closed.count)
            }
            // Loose nested rows fold like a chain's members; a filter hit never hides in one.
            let shownRows = foldChains(body.loose)
            let idleRows = foldChains(body.more.filter { !isDone($0.item) })
            let doneRows = foldChains(body.more.filter { isDone($0.item) })
            let nested = shownRows + idleRows + doneRows
            return FolderGroup(
                cwd: cwd,
                name: showingHistory ? SidebarHistory.label(Int(cwd)!)
                    : (cwd as NSString).lastPathComponent.isEmpty ? cwd : (cwd as NSString).lastPathComponent,
                sessions: shownRows.map(\.item),
                idle: idleRows.map(\.item),
                done: doneRows.map(\.item),
                allSessions: sessions,
                depth: Dictionary(nested.filter { $0.level > 0 }.map { ($0.item.id, $0.level) },
                                  uniquingKeysWith: { a, _ in a }),
                folds: Dictionary(nested.filter { $0.node.fold != nil }.map { ($0.item.id, $0.node) },
                                  uniquingKeysWith: { a, _ in a }),
                cappedUnder: Dictionary(nested.compactMap { r in r.cappedUnder.map { (r.item.id, $0) } },
                                        uniquingKeysWith: { a, _ in a }),
                chainSections: chainSections,
                sessionsCount: body.sessionsCount,
                olderCount: showingHistory ? 0 : Set(sessions.map { projectCwd(for: $0.cwd) })
                    .reduce(0) { $0 + (model.olderSessionCounts[$1] ?? 0) },
                isOpen: showingHistory || filterActive || sessions.contains { model.isLive($0.id) }
                    || model.pendingCreates.contains { cachedProjectKey($0.cwd) == cwd })
        }
        .sorted { a, b in
            if showingHistory { return Int(a.cwd)! > Int(b.cwd)! }
            // Custom drag order first (folders the user has positioned); anything
            // not yet placed falls back to alphabetical, after the ordered ones.
            let ia = model.projectOrder.firstIndex(of: a.cwd)
            let ib = model.projectOrder.firstIndex(of: b.cwd)
            switch (ia, ib) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.cwd.localizedCompare(b.cwd) == .orderedAscending
            }
        }
        // Pinned chains leave their project for the Pinned section; one whose rows
        // span projects gathers them under the first project's label.
        var pinned: [PinnedChain] = []
        for i in groups.indices {
            for section in groups[i].chainSections where !showingHistory && section.chain.pinnedAt != nil {
                if let at = pinned.firstIndex(where: { $0.id == section.id }) {
                    pinned[at].section = ChainSection(chain: section.chain,
                                                      listed: pinned[at].section.listed + section.listed,
                                                      closed: pinned[at].section.closed + section.closed)
                    pinned[at].group.depth.merge(groups[i].depth) { a, _ in a }
                    pinned[at].group.folds.merge(groups[i].folds) { a, _ in a }
                    pinned[at].group.cappedUnder.merge(groups[i].cappedUnder) { a, _ in a }
                } else {
                    pinned.append(PinnedChain(section: section, group: groups[i]))
                }
            }
            if !showingHistory { groups[i].chainSections.removeAll { $0.chain.pinnedAt != nil } }
        }
        pinned.sort { ($0.section.chain.pinnedAt!, $0.id) < ($1.section.chain.pinnedAt!, $1.id) }
        return SidebarContent(groups: groups, facetCounts: counts, pinned: pinned,
                              structureKey: structureKey(groups))
    }

    /// A row that never folds away as idle or done: live (so working or waiting),
    /// pinned, selected, or half of a split.
    private func keepsRow(_ meta: SessionMeta) -> Bool {
        model.isLive(meta.id) || model.isPinned(meta.id) || meta.id == model.selection
            || model.sessionPair(for: meta.id) != nil || model.unreadResultSessionIds.contains(meta.id)
    }

    /// A chain member that stays listed: kept, or done with output not yet read.
    private func keepsChainRow(_ meta: SessionMeta) -> Bool {
        keepsRow(meta) || model.unreadSessions.contains(meta.id) || model.unseenCompletions.contains(meta.id)
    }

    /// `ChainFold.decode(foldedChains)`, decoded once per stored string rather than per fold.
    private func foldChoices() -> [String: ChainFold.Choice] {
        let c = groupsCache
        if c.foldChoicesSource != foldedChains {
            c.foldChoicesSource = foldedChains
            c.foldChoices = ChainFold.decode(foldedChains)
        }
        return c.foldChoices
    }

    // The terminal behind the map must not lock its ancestors open.
    private func holdsFoldOpen(_ meta: SessionMeta) -> Bool {
        filterActive || (!model.showingAgentMap && meta.id == model.selection)
    }

    /// Loose nested sessions fold like a chain's members (juancode-cd1v.7): open while
    /// something below waits, else folded, the user's choice overriding; the selection
    /// or a filter holds a fold open. Not on exits: closing a session from the sidebar
    /// exits it non-zero too, which once locked every fold with a closed child open.
    private func foldChains(_ nested: [(item: SessionMeta, depth: Int)]) -> [ChainFold.Row<SessionMeta>] {
        ChainFold.rows(nested, base: 0, id: \.id, choices: foldChoices(),
                       running: { model.isLive($0.id) },
                       waiting: { model.isLive($0.id) && model.activity($0.id) == .waitingInput },
                       selected: holdsFoldOpen)
    }

    /// Does one session carry this facet? Everything here reads state the model
    /// already holds, except `prOpen`, whose PR list is fetched lazily — see
    /// `loadPrContextForFacet`.
    private func matches(_ facet: SessionFacet, _ meta: SessionMeta) -> Bool {
        switch facet {
        case .unread:
            return model.unreadSessions.contains(meta.id)
                || model.unseenCompletions.contains(meta.id)
        case .waiting:
            return model.activity(meta.id) == .waitingInput
        case .prOpen:
            // A tracked PR stops being tracked once it merges or closes, so tracking
            // one is itself an open PR, even when it isn't on the session's branch.
            return model.trackedPr(forSession: meta.id) != nil
                || model.openPr(forSession: meta) != nil
        case .tracking:
            return model.trackedPr(forSession: meta.id) != nil
                || model.trackedIssue(forSession: meta.id) != nil
        case .uncommitted:
            guard meta.worktreePath != nil,
                  let risk = model.workAtRisk(forSession: meta) else { return false }
            return risk.dirtyFiles > 0
        case .unpushed:
            return (model.workAtRisk(forSession: meta)?.ahead ?? 0) > 0
        }
    }

    /// PR state is deliberately not loaded for every row on startup (three `gh` round
    /// trips per project was the sidebar's biggest boot cost). Opening the filter
    /// dropdown is an explicit ask for the "Has open PR" count, so that's when we go
    /// get it — once per project root, coalesced downstream.
    private func loadPrContextForFacet() {
        // Every session the sidebar could show, not just the ones the other facets
        // leave standing — the facets are OR'd, so switching this one on widens the
        // list and the widened rows are exactly the ones whose PR state is missing.
        let candidates = model.sessions
            .filter { $0.cwd != OraclePaths.controlDir && Config.isUnderWorkspaceRoot($0.cwd) }
            .filter { showArchived || !$0.archived }
        var roots: Set<String> = []
        for meta in candidates where roots.insert(model.repoRoot(forSession: meta)).inserted {
            model.loadPrs(model.repoRoot(forSession: meta))
        }
        for meta in candidates { model.loadSessionPrContext(meta) }
    }

    /// Fingerprint of the sidebar's *structure*: which sessions sit in which folder and
    /// whether each one is live. Drives the row-slide animation.
    ///
    /// Deliberately order-insensitive — see the `.animation` call site. A hash rather
    /// than the nested `[[String]]` it replaced, which allocated an array per folder on
    /// every body evaluation just to be compared and thrown away. A hash collision would
    /// cost one skipped slide, which is invisible.
    private func structureKey(_ groups: [FolderGroup]) -> Int {
        // XOR, not sequential `Hasher.combine`: combining ids in iteration order makes
        // the digest order-SENSITIVE, so a reorder changes it and animates — the exact
        // thing this is supposed to ignore. XOR is commutative, so the key depends on
        // WHICH (folder, session, liveness) triples exist, not the order they appear in.
        // Session ids are unique, so nothing cancels itself out.
        var acc = 0
        for g in groups {
            if g.allSessions.isEmpty {
                var h = Hasher()
                h.combine(g.cwd)
                acc ^= h.finalize()
                continue
            }
            for s in g.allSessions {
                var h = Hasher()
                h.combine(g.cwd) // so moving a session between folders still animates
                h.combine(s.id)
                h.combine(model.isLive(s.id))
                acc ^= h.finalize()
            }
        }
        return acc
    }

    /// Start live projects open and idle projects folded; keep subsequent manual choices.
    ///
    /// The mutation is deferred one main-actor turn: both callers fire while the
    /// sidebar List's backing NSTableView is mid-update (`onAppear` runs during the
    /// table's initial row pass, `onChange` inside the same view-update transaction),
    /// and collapsing restructures the list — mutating synchronously there makes the
    /// table apply row removals reentrantly ("reentrant operation in its NSTableView
    /// delegate").
    private func collapseNewFolders(_ groups: [FolderGroup]) {
        guard !showingHistory else { return }
        let new = groups.filter { !seenFolders.contains($0.cwd) }
        guard !new.isEmpty else { return }
        Task { @MainActor in
            seenFolders.formUnion(new.map(\.cwd))
            collapsedFolders.formUnion(new.filter { !$0.isOpen }.map(\.cwd))
            revealSelection()
        }
    }

    /// Expand the selection's folder and scroll to it; also run for `sidebarRevealToken`.
    private func revealAndScroll(_ proxy: ScrollViewProxy) {
        guard let sel = model.selection else { return }
        // Deferred: a click-driven change arrives via the table's own
        // selection-did-change delegate, and scrolling the same table
        // while that callback is on the stack is a reentrant operation.
        Task { @MainActor in
            revealSelection()
            withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(sel, anchor: .center) }
        }
    }

    /// Expand the project holding the selected session (the selection never folds as
    /// idle or done), so the session you are in is always on screen —
    /// at launch, and when the selection jumps from the palette or a notification.
    /// Deferred by the callers for the same NSTableView reentrancy reason as above.
    private func revealSelection() {
        guard let sel = model.selection else { return }
        let groups = makeGroups(tallyFacets: false).groups
        guard let group = groups.first(where: { $0.allSessions.contains { $0.id == sel } })
        else { return }
        collapsedFolders.remove(group.cwd)
    }

    /// Reorder projects by drag-and-drop: drop `dragged`'s header onto `target`'s to
    /// place it just before `target`. Persists the full current order so subsequent
    /// drags are stable.
    private func reorderProjects(moving dragged: String, onto target: String) {
        guard dragged != target else { return }
        var order = makeGroups(tallyFacets: false).groups.map(\.cwd)
        guard let from = order.firstIndex(of: dragged) else { return }
        order.remove(at: from)
        guard let to = order.firstIndex(of: target) else { return }
        order.insert(dragged, at: to)
        // Spring so the sections slide into their new positions instead of
        // snapping — `groups` re-sorts deterministically off `projectOrder` and
        // `FolderGroup.id == cwd` is stable, so SwiftUI interpolates the move.
        withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
            model.projectOrder = order
        }
    }

    /// The opened idle and done rows that pass the folder's "Filter N more…" text.
    private func openedFolded(_ group: FolderGroup) -> (idle: [SessionMeta], done: [SessionMeta]) {
        let q = (foldQuery[group.cwd] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return (group.idle, group.done) }
        let hit = { (m: SessionMeta) in m.title.lowercased().contains(q) || m.cwd.lowercased().contains(q) }
        return (group.idle.filter(hit), group.done.filter(hit))
    }

    /// A folder's session rows as they sit on screen: the kept rows, then the idle and
    /// done ones once "Show" opened them.
    private func listedSessions(_ group: FolderGroup) -> [SessionMeta] {
        let chained = chainLines(group.chainSections).compactMap { line -> SessionMeta? in
            if case .member(let row) = line.kind { return row.item } else { return nil }
        }
        guard expandedFolders.contains(group.cwd) else { return chained + group.sessions }
        let opened = openedFolded(group)
        return chained + group.sessions + opened.idle + opened.done
    }

    /// A chain's rows under option 3 (`ChainFold`): folded once nothing in it waits,
    /// the user's fold/open choice per row overriding that; the selection, or any
    /// filter, holds every fold open.
    private func chainFold(_ section: ChainSection)
        -> (chain: ChainFold.Node<SessionMeta>, rows: [ChainFold.Row<SessionMeta>]) {
        ChainFold.fold(chainKey: ChainFold.chainKey(section.chain.slug), section.listed, id: \.id,
                       choices: foldChoices(),
                       running: { model.isLive($0.id) },
                       waiting: { model.isLive($0.id) && model.activity($0.id) == .waitingInput },
                       selected: holdsFoldOpen,
                       chainOpens: .live)
    }

    /// The card's name: a project- or hash-named chain shows its first member's title.
    private func chainName(_ section: ChainSection, project: String) -> String {
        ChainFold.displayName(section.chain.name, project: project,
                              firstMemberTitle: section.listed.first?.item.title)
    }

    /// The sessions a chain lists on screen: its unfolded rows.
    private func chainRowItems(_ section: ChainSection) -> [SessionMeta] {
        chainFold(section).rows.map(\.item)
    }

    /// Flips one chain fold (the chain row or a member) and remembers it; a held-open
    /// fold does not move. Choices for chains and sessions that are gone drop out.
    private func toggleChainFold(_ key: String, _ fold: DispatchTree.Fold?) {
        guard let fold, fold != .forced else { return }
        var choices = ChainFold.decode(foldedChains)
        if case .folded = fold { choices[key] = .opened } else { choices[key] = .folded }
        let sessions = Set(model.sessions.map(\.id))
        choices = choices.filter { key, _ in
            key.hasPrefix("chain:") ? model.chains[String(key.dropFirst(6))] != nil : sessions.contains(key)
        }
        withAnimation(.easeOut(duration: 0.18)) { foldedChains = ChainFold.encode(choices) }
    }

    private func toggleChainFold(_ section: ChainSection) {
        toggleChainFold(ChainFold.chainKey(section.chain.slug), chainFold(section).chain.fold)
    }

    /// Selectable session IDs in on-screen order (folders flattened, collapsed folders
    /// and clipped previews respected, externals excluded) — what j/k steps through.
    /// Published into `model.navOrder` so the keyboard monitor can move the selection.
    private func visibleOrderedIDs(from groups: [FolderGroup], pinned: [PinnedChain]) -> [String] {
        var ids = pinned.flatMap { chainRowItems($0.section) }
            .filter { !model.isExternal($0.id) }.map(\.id)
        for group in groups where !isCollapsed(group.cwd) {
            for meta in listedSessions(group) where !model.isExternal(meta.id) { ids.append(meta.id) }
        }
        return ids
    }

    private func navigationRows(_ groups: [FolderGroup], pinned: [PinnedChain]) -> [PanelNavigationRow] {
        var rows: [PanelNavigationRow] = []
        for p in pinned {
            rows.append(PanelNavigationRow(id: "chain:" + p.id, open: { toggleChainFold(p.section) }))
            for meta in chainRowItems(p.section) where !model.isExternal(meta.id) {
                rows.append(sessionNavigationRow(meta))
            }
        }
        for group in shownProjects(groups) {
            let folderID = "folder:" + group.cwd
            if !showingHistory {
                rows.append(PanelNavigationRow(id: folderID, actions: [
                    PanelRowAction(id: "new", label: "New Session (n)", perform: {
                        model.createInFolder(provider: group.allSessions.first?.provider ?? .codex, cwd: group.cwd)
                    }),
                    PanelRowAction(id: "editor", label: "Open Editor (⌘⇧E)", perform: {
                        if let meta = group.allSessions.first(where: { !model.isExternal($0.id) }) {
                            model.openEditorSession(meta.id, file: ".", root: group.cwd)
                        }
                    })
                ],
                    isInitial: isCollapsed(group.cwd) && group.allSessions.contains { $0.id == model.selection },
                    open: { toggleFolder(group.cwd) }))
            }
            guard !isCollapsed(group.cwd) else { continue }
            // On-screen order: each chain and its members, loose rows, "N more", opened rows.
            for line in chainLines(group.chainSections) {
                switch line.kind {
                case .header:
                    rows.append(PanelNavigationRow(id: line.id, open: { toggleChainFold(line.section) }))
                case .member(let row) where !model.isExternal(row.item.id):
                    rows.append(sessionNavigationRow(row.item))
                default: break
                }
            }
            for meta in group.sessions where !model.isExternal(meta.id) {
                rows.append(sessionNavigationRow(meta))
            }
            if !group.idle.isEmpty || !group.done.isEmpty {
                rows.append(PanelNavigationRow(id: "fold:" + group.cwd, open: {
                    if expandedFolders.contains(group.cwd) { expandedFolders.remove(group.cwd) }
                    else { expandedFolders.insert(group.cwd) }
                }))
                if expandedFolders.contains(group.cwd) {
                    let opened = openedFolded(group)
                    for meta in opened.idle + opened.done where !model.isExternal(meta.id) {
                        rows.append(sessionNavigationRow(meta))
                    }
                }
            }
        }
        return rows
    }

    private func sessionNavigationRow(_ meta: SessionMeta) -> PanelNavigationRow {
        var actions = [
            PanelRowAction(id: "editor", label: "Open Editor (⌘⇧E)",
                           perform: { model.openEditorSession(meta.id) }),
            PanelRowAction(id: "pin", label: model.isPinned(meta.id) ? "Unpin" : "Pin",
                           perform: { model.togglePinned(meta.id) }),
            PanelRowAction(id: "rename", label: "Rename", perform: { beginRename(meta) })
        ]
        if model.isLive(meta.id) {
            actions.append(PanelRowAction(id: "close", label: "Close Agent (c)", perform: { model.killSession(meta.id) }))
        }
        actions.append(PanelRowAction(id: "delete", label: "Delete (d)", perform: { confirmingClose = meta }))
        return PanelNavigationRow(id: meta.id, actions: actions, isInitial: model.selection == meta.id,
                                  open: { model.selectSidebarSession(meta.id); model.focusTerminal() })
    }

    private func toggleFolder(_ cwd: String) {
        withAnimation(.easeOut(duration: 0.18)) {
            if collapsedFolders.contains(cwd) { collapsedFolders.remove(cwd) }
            else { collapsedFolders.insert(cwd) }
        }
    }

    /// Progress for every visible chain row, computed once per sidebar body pass from a
    /// single `RightPanelLive` instead of rebuilding live state per `SidebarChainRow`.
    static func chainProgresses(
        for chains: [Chain],
        makeLive: () -> RightPanelLive
    ) -> [String: ChainProgress] {
        guard !chains.isEmpty else { return [:] }
        var live = makeLive()
        // Narrow to open questions once, not once per chain (matches `chainsPanel`).
        live.handoffs = live.handoffs.filter { $0.isOpen && $0.isQuestion }
        var out: [String: ChainProgress] = [:]
        out.reserveCapacity(chains.count)
        for chain in chains where out[chain.slug] == nil {
            out[chain.slug] = chainPanelRow(chain, live: live).progress
        }
        return out
    }

    var body: some View {
        @Bindable var model = model
        // Derive the grouped/sorted list once per body eval and thread it through
        // every consumer below, instead of re-running the filter/group/sort on each
        // reference (juancode-5qw.8).
        let content = makeGroups(tallyFacets: showingFilters)
        let groups = content.groups
        let projects = shownProjects(groups)
        let visibleIDs = visibleOrderedIDs(from: groups, pinned: content.pinned)
        let visibleChains = content.pinned.map(\.section.chain)
            + projects.lazy.filter { !isCollapsed($0.cwd) }.flatMap { $0.chainSections.map(\.chain) }
        let chainProgress = Self.chainProgresses(for: visibleChains) {
            RightPanelLive(handoffs: model.chainHandoffs.openQuestions,
                           sessions: groupsCache.sessionsById,
                           activity: model.activities)
        }
        return VStack(spacing: 0) {
            AssistantGroup()
                .padding(.horizontal, SidebarStyle.margin).padding(.vertical, 6)
            Picker("Sidebar", selection: $showingHistory) {
                Text("Projects").tag(false)
                Text("History").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            .padding(.horizontal, SidebarStyle.margin).padding(.bottom, 8)
            HStack {
                Text("\(filteredVisibleCount(groups)) \(liveOnly ? "active" : "open")")
                    .font(.system(size: 11)).foregroundStyle(SidebarStyle.textFaint)
                Spacer(minLength: 4)
                Picker("Sessions", selection: $liveOnly) {
                    Text("All").tag(false)
                    Text("Active").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .padding(.horizontal, SidebarStyle.margin).padding(.bottom, 6)
            let filtering = !query.trimmingCharacters(in: .whitespaces).isEmpty || !facets.isEmpty
            if showingSearch {
                HStack(spacing: 6) {
                    facetMenu(counts: content.facetCounts, active: filtering)
                    TextField(searchBodies ? "Filter sessions + bodies…" : "Filter sessions…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .focused($searchFocused)
                        .onAppear { searchFocused = true }
                        // Esc clears the filter and closes search.
                        .onKeyPress(.escape) {
                            clearFilters()
                            showingSearch = false
                            model.focusTerminal()
                            return .handled
                        }
                    bodyToggle
                    Button {
                        clearFilters()
                        showingSearch = false
                        model.focusTerminal()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .clickCursor()
                    .help("Close search (Esc)")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(filtering ? Color.accentColor.opacity(0.12) : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(filtering ? Color.accentColor : Color.secondary.opacity(0.25),
                                  lineWidth: filtering ? 1.5 : 1))
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            if !model.diffReview.wipIds.isEmpty {
                DisclosureGroup("WIP reviews (\(model.diffReview.wipIds.count))", isExpanded: $wipReviewsExpanded) {
                    ForEach(model.diffReview.wipIds, id: \.self) { id in
                        Button { model.reopenDiffReview(id) } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "square.and.pencil")
                                Text(model.diffReview.prTarget(id).map { "PR #\($0.pr.number) · \($0.pr.title)" }
                                     ?? model.sessions.first(where: { $0.id == id })?.title ?? "Session review")
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                                Text("\(model.diffReview.comments(id).count)").foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, 4)
                        .clickCursor()
                    }
                }
                .font(.system(size: 11))
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
            if let error = model.diffReview.persistenceError {
                Text(error).font(.system(size: 10)).foregroundStyle(.red)
                    .padding(.horizontal, 12)
            }
            if filtering {
                HStack(spacing: 6) {
                    Text("Showing \(filteredVisibleCount(groups)) of \(unfilteredVisibleCount)"
                         + (facets.isEmpty ? "" : " · " + activeFacetLabel))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("Clear") { clearFilters() }
                        .font(.system(size: 10, weight: .medium))
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                        .clickCursor()
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
            }
            if !multiSelected.isEmpty { bulkActionBar }
            ScrollViewReader { proxy in
            // Custom selection binding rather than a plain `$model.selection`: while
            // a panel or chain view is up we report no selection, so clicking ANY session
            // row — including the one already selected — is a change the List reports,
            // letting us dismiss the overlay and land on that session. A per-row tap
            // gesture can't do this: attaching one to a native List row swallows the
            // click and breaks selection entirely on macOS. We never write nil back, so
            // the real selection (and its keep-alive pane) survives.
            List(selection: Binding(
                // Also nil while a multi-selection is up, so a ⇧-click on the row that is
                // already selected still reaches the setter.
                get: { model.showingGitHub || model.showingBeads || model.showingBrief || model.showingAgentMap || model.showingDiffReview || model.chainView != nil || !multiSelected.isEmpty ? nil : model.selection },
                set: { newValue in
                    guard let newValue else { return }
                    // ⇧-click selects the row for a bulk action instead of opening it.
                    if NSEvent.modifierFlags.contains(.shift) { toggleMultiSelected(newValue); return }
                    multiSelected = []
                    if model.showingGitHub { model.showingGitHub = false }
                    // With the map open a click selects the pebble; double-click opens the session
                    // (juancode-l4im.12). A key-driven selection has no click count.
                    let doubled = NSApp.currentEvent.map { $0.type == .leftMouseDown && $0.clickCount >= 2 } ?? false
                    if !doubled, model.pickOnAgentMap(.session(newValue)) { return }
                    model.selectSidebarSession(newValue)
                }
            )) {
                pinnedSection(content.pinned, chainProgress: chainProgress)
                if !showingHistory && !groups.isEmpty {
                    Text("PROJECTS")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(1)
                        .foregroundStyle(SidebarStyle.textFaint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, SidebarStyle.margin)
                        .padding(.top, 8).padding(.bottom, 4)
                        .modifier(SidebarListRow())
                        .selectionDisabled()
                        .background(NativeListSelectionSuppressor())
                }
                // Flat rows, not a Section per project: the sidebar style puts a gap
                // above every section header.
                // A hairline divides open projects; idle ones list as plain dim rows.
                ForEach(projects) { group in
                    if showingHistory {
                        Text(group.name.uppercased())
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(SidebarStyle.textFaint)
                            .padding(.horizontal, SidebarStyle.margin).padding(.vertical, 6)
                            .modifier(SidebarListRow()).selectionDisabled()
                        sessionList(group, railTop: false, chainProgress: chainProgress)
                    } else {
                        projectRows(group, divided: group.isOpen && group.cwd != projects.first?.cwd,
                                    chainProgress: chainProgress)
                    }
                }
                if groups.isEmpty {
                    Text(query.isEmpty ? "No sessions yet." : "No matching sessions.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                if showingHistory && !model.olderSessionCounts.isEmpty {
                    Button("Load older history…") { model.showOlderSessions(cwds: model.olderSessionCounts.keys) }
                        .modifier(SidebarListRow()).selectionDisabled()
                }
                if !showingHistory { trackedIssuesSection }
            }
            .panelNavigationRows(navigationRows(groups, pinned: content.pinned))
            .panelNavigationScroll(.sessions, proxy: proxy)
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .modifier(FloatingScrollIndicator())
            // Animate structural changes while creation order stays fixed.
            .animation(.easeInOut(duration: 0.28), value: content.structureKey)
            .focused($listFocused)
            // ⌃H asks the list to take focus; j/k then move the selection (juancode-vgm).
            .onChange(of: model.sidebarFocusToken) { _, _ in listFocused = true }
            // Keep the keyboard monitor's nav order in sync with what's actually shown.
            .onChange(of: visibleIDs) { _, ids in
                model.navOrder = ids
                if !multiSelected.isEmpty { multiSelected.formIntersection(ids) }
            }
            .onKeyPress(.escape) {
                guard !multiSelected.isEmpty else { return .ignored }
                multiSelected = []
                return .handled
            }
            // Return opens the session whose pebble a click just selected on the map (juancode-l4im.12).
            .onKeyPress(.return) {
                guard model.showingAgentMap, let id = model.agentMapSidebarSession else { return .ignored }
                model.selectSidebarSession(id)
                return .handled
            }
            // Start active folders open, then preserve the user's manual toggles.
            .onChange(of: groups.map(\.cwd)) { _, _ in collapseNewFolders(groups) }
            .onAppear { collapseNewFolders(groups); revealNewSessionPopoverHeader(proxy, groups) }
            // ⌘⇧N: bring the project's header into the lazy list (clearing a filter that
            // hides it) so it mounts and claims the ask.
            .onChange(of: model.newSessionPopover.pending) { _, _ in revealNewSessionPopoverHeader(proxy, groups) }
            // Keep the moved selection on-screen (g/G can jump far).
            .onChange(of: model.selection) { _, _ in revealAndScroll(proxy) }
            .onChange(of: model.sidebarRevealToken) { _, _ in revealAndScroll(proxy) }
            }
            UnreadResultsFooter()
            Divider()
            MyTasksPanel()
                .padding(.horizontal, SidebarStyle.margin).padding(.vertical, 6)
            // Claude plan usage — weekly + 5-hour, as `/usage` shows them.
            ClaudePlanUsageFooter()
            // Removed projects live here, not lost: one menu to bring any of them
            // back. Without this the ellipsis "Remove project" would be one-way.
            if !model.hiddenProjects.isEmpty {
                Divider()
                Menu {
                    ForEach(model.hiddenProjects.sorted(), id: \.self) { cwd in
                        Button((cwd as NSString).lastPathComponent.isEmpty ? cwd
                               : (cwd as NSString).lastPathComponent) {
                            model.unhideProject(cwd)
                        }
                    }
                    Divider()
                    Button("Restore all") {
                        for cwd in model.hiddenProjects { model.unhideProject(cwd) }
                    }
                } label: {
                    Text("Removed projects (\(model.hiddenProjects.count))")
                        .font(.system(size: 11))
                }
                .menuStyle(.borderlessButton)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .help("Bring a project you removed back into the sidebar")
            }
            // "Show archived" lives in the filter menu ("Include archived").
        }
        // One even surface under the whole sidebar (design fill #141416).
        .background(SidebarStyle.surface)
        .onAppear { model.loadExternalSessions(); model.navOrder = visibleIDs }
        .task(id: BodySearchKey(query: query, on: searchBodies)) {
            let q = query.trimmingCharacters(in: .whitespaces)
            guard searchBodies, q.count >= 2 else {
                bodyHits = [:]; searchingBodies = false; return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            searchingBodies = true
            let hits = await model.searchSessionBodies(q)
            guard !Task.isCancelled else { return }
            searchingBodies = false
            bodyHits = Dictionary(hits.map { ($0.meta.id, $0.snippet) },
                                  uniquingKeysWith: { first, _ in first })
        }
        .onChange(of: model.sessionSearchFocusToken) { _, _ in
            showingSearch = true
            searchFocused = true
        }
        .onChange(of: groups.contains { !collapsedFolders.contains($0.cwd) }, initial: true) { _, any in
            toolbarBridge.anyExpanded = any
        }
        .onChange(of: toolbarBridge.toggleAllRequests) { _, _ in
            let anyExpanded = groups.contains { !collapsedFolders.contains($0.cwd) }
            withAnimation(.easeOut(duration: 0.18)) {
                collapsedFolders = anyExpanded ? Set(groups.map(\.cwd)) : []
            }
        }
        .sheet(isPresented: Binding(
            get: { managingSessionAlerts != nil },
            set: { if !$0 { managingSessionAlerts = nil } }
        )) {
            if let meta = managingSessionAlerts { SessionAlertsView(session: meta) }
        }
        .alert("Rename session", isPresented: Binding(
            get: { renaming != nil },
            set: { if !$0 { renaming = nil } }
        )) {
            TextField("Title", text: $renameText)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Rename") {
                if let target = renaming { model.rename(target.id, to: renameText) }
                renaming = nil
            }
        }
        .alert("Delete \"\(confirmingClose?.title ?? "session")\"?", isPresented: Binding(
            get: { confirmingClose != nil },
            set: { if !$0 { confirmingClose = nil } }
        ), presenting: confirmingClose) { meta in
            Button("Cancel", role: .cancel) { confirmingClose = nil }
            // Every delete path (⋯, right-click, 'd', ⌘⌫) lands here, so this is the gate.
            if model.deleteBlockReason(forSession: meta) == nil {
                Button("Delete Session", role: .destructive) {
                    model.delete(meta.id)
                    confirmingClose = nil
                }
            }
        } message: { meta in
            Text(model.deleteBlockReason(forSession: meta) ?? model.closeWarning(meta))
        }
        .alert("Delete \(multiSelected.count) sessions?", isPresented: $confirmingBulkClose) {
            Button("Cancel", role: .cancel) {}
            Button("Delete \(multiSelected.count) Sessions", role: .destructive) {
                let ids = Array(multiSelected)
                multiSelected = []
                model.closeSessions(ids)
            }
        } message: {
            Text(bulkCloseWarning)
        }
        .alert("Delete \(confirmingDoneClose.count) done sessions?", isPresented: Binding(
            get: { !confirmingDoneClose.isEmpty },
            set: { if !$0 { confirmingDoneClose = [] } }
        )) {
            Button("Cancel", role: .cancel) { confirmingDoneClose = [] }
            Button("Delete \(confirmingDoneClose.count) Sessions", role: .destructive) {
                let ids = confirmingDoneClose.map(\.id)
                confirmingDoneClose = []
                model.closeSessions(ids)
            }
        } message: {
            let worktrees = confirmingDoneClose.filter { $0.worktreePath != nil }.count
            Text("Their PRs are merged. This will delete the sessions and their scrollback"
                 + (worktrees > 0 ? " and remove \(worktrees) worktree\(worktrees == 1 ? "" : "s")." : "."))
        }
        .perfTrackBody()
    }

    /// The project a cwd groups under: git's worktree→repo map, else the
    /// `<repo>-worktrees/<name>` heuristic, tried on the cwd and then each parent, so
    /// a session in a worktree's subfolder (`slot-02/apps/native`) joins its repo.
    private func sidebarProjectKey(_ cwd: String) -> String {
        var path = cwd
        while path.count > 1 {
            if let root = model.worktreeRepoRoots[path] { return root }
            let folded = projectCwd(for: path)
            if folded != path { return folded }
            path = (path as NSString).deletingLastPathComponent
        }
        return model.worktreeRepoRoots[cwd] ?? cwd
    }

    private func pendingCreates(in group: FolderGroup) -> [AppModel.PendingCreate] {
        model.pendingCreates.filter {
            sidebarProjectKey($0.cwd) == group.cwd
        }
    }

    /// A project's header, its pending creates and (open) its rows.
    @ViewBuilder
    private func projectRows(_ group: FolderGroup, divided: Bool,
                             chainProgress: [String: ChainProgress]) -> some View {
        // The hairline between one project and the next.
        if divided {
            ProjectDivider()
                .padding(.horizontal, SidebarStyle.margin).padding(.vertical, 3)
                .modifier(SidebarListRow())
                .selectionDisabled()
        }
        FolderHeader(group: group, collapsed: isCollapsed(group.cwd),
                     counts: SidebarProjectLayout.counts(group.allSessions, live: { model.isLive($0.id) },
                                                         busy: { model.activity($0.id) == .busy })) {
            toggleFolder(group.cwd)
        }
        .id("folder:" + group.cwd)
        .panelRowFocus(.sessions, id: "folder:" + group.cwd)
        // Drag a header onto another to reorder projects (persisted).
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.accentColor)
                .frame(height: 2)
                .opacity(dropTarget == group.cwd ? 1 : 0)
        }
        .draggable(group.cwd) {
            Text(group.name)
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.appSurface.opacity(0.8))
        }
        .dropDestination(for: String.self) { items, _ in
            dropTarget = nil
            guard let dragged = items.first else { return false }
            reorderProjects(moving: dragged, onto: group.cwd)
            return true
        } isTargeted: { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                dropTarget = hovering ? group.cwd : (dropTarget == group.cwd ? nil : dropTarget)
            }
        }
        // Let the project bar span the full sidebar width (no default
        // row inset), so its fill reaches both edges.
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .selectionDisabled()
        .background(NativeListSelectionSuppressor())
        let pending = pendingCreates(in: group)
        ForEach(pending) { p in
            PendingSessionRow(pending: p)
                .modifier(SidebarRowChrome(selected: nil))
                .bodyRail(top: p.id == pending.first?.id)
                .modifier(SidebarListRow())
                .tag(p.id)
        }
        if !isCollapsed(group.cwd) {
            sessionList(group, railTop: pending.isEmpty, chainProgress: chainProgress)
        }
    }

    /// On screen order: projects with something open, then the idle ones as dim rows
    /// in the same list (juancode-v68m).
    private func shownProjects(_ groups: [FolderGroup]) -> [FolderGroup] {
        let split = SidebarProjectLayout.partitionIdle(groups, isOpen: \.isOpen)
        return split.active + split.idle
    }

    /// Pinned chains above the projects (juancode-lrb3.4), each with its rows; drag a
    /// chain row onto another to reorder.
    @ViewBuilder
    private func pinnedSection(_ pinned: [PinnedChain],
                               chainProgress: [String: ChainProgress]) -> some View {
        if !pinned.isEmpty {
            Text("PINNED")
                .font(.system(size: 10, weight: .semibold))
                .tracking(1)
                .foregroundStyle(SidebarStyle.textFaint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, SidebarStyle.margin)
                .padding(.top, 8).padding(.bottom, 4)
                .modifier(SidebarListRow())
                .selectionDisabled()
                .background(NativeListSelectionSuppressor())
            ForEach(pinned) { p in
                let fold = chainFold(p.section)
                let dragID = "chain:" + p.id
                SidebarChainRow(chain: p.section.chain, node: fold.chain,
                                progress: chainProgress[p.section.chain.slug],
                                toggle: { toggleChainFold(p.section) }, project: p.group.name,
                                displayName: chainName(p.section, project: p.group.name),
                                cardPart: fold.rows.isEmpty ? .whole : .top)
                    .padding(.bottom, fold.rows.isEmpty ? SidebarStyle.railGap : 0)
                    .overlay(alignment: .top) {
                        Rectangle().fill(Color.accentColor).frame(height: 2)
                            .opacity(dropTarget == dragID ? 1 : 0)
                    }
                    .draggable(dragID) {
                        Text(p.section.chain.name)
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Color.appSurface.opacity(0.8))
                    }
                    .dropDestination(for: String.self) { items, _ in
                        dropTarget = nil
                        guard let dragged = items.first, dragged.hasPrefix("chain:") else { return false }
                        Task { await model.movePinnedChain(String(dragged.dropFirst(6)), onto: p.id) }
                        return true
                    } isTargeted: { hovering in
                        dropTarget = hovering ? dragID : (dropTarget == dragID ? nil : dropTarget)
                    }
                    .id(dragID).panelRowFocus(.sessions, id: dragID)
                    .modifier(SidebarListRow())
                    .selectionDisabled()
                chainMembers(fold.rows, of: p.section, in: p.group)
            }
        }
    }

    /// A folder's session rows (juancode-i2hv.5, design A/D/F): live, waiting, pinned
    /// and selected rows stay; idle and done fold into one "N more" line, which opens
    /// them under IDLE and DONE headers, in a box that caps at `foldCap` rows, scrolls,
    /// and gets a filter field and "Close N done" past it.
    @ViewBuilder
    private func sessionList(_ group: FolderGroup, railTop: Bool,
                             chainProgress: [String: ChainProgress]) -> some View {
        // Chains first, no header (juancode-v68m); a chain is always a group, even with
        // one listed member (juancode-iuvf).
        let lines = chainLines(group.chainSections)
        ForEach(lines) { line in
            let section = line.section
            switch line.kind {
            case .header(let node):
                SidebarChainRow(chain: section.chain, node: node,
                                progress: chainProgress[section.chain.slug],
                                toggle: { toggleChainFold(section) },
                                displayName: chainName(section, project: group.name),
                                cardPart: line.part, outer: line.outer)
                    .padding(.bottom, line.gap)
                    .id(line.id).panelRowFocus(.sessions, id: line.id)
                    .bodyRail(top: railTop && line.id == lines.first?.id)
                    .modifier(SidebarListRow())
                    .selectionDisabled()
            case .member(let row):
                chainMember(row, of: section, in: group, railed: true, part: line.part, outer: line.outer)
            case .closed:
                closedToggle(section, railed: true, part: line.part, outer: line.outer)
            }
        }
        if group.sessionsCount > 0 {
            SessionsLabel(count: group.sessionsCount, history: showingHistory)
                .padding(.horizontal, SidebarStyle.margin + SidebarStyle.rowPadX)
                .padding(.top, 4).padding(.bottom, 2)
                .bodyRail(top: railTop && group.chainSections.isEmpty)
                .modifier(SidebarListRow())
                .selectionDisabled()
        }
        let guides = elbowGuides(group.sessions, in: group)
        ForEach(group.sessions, id: \.id) { meta in
            nativeRow(meta, in: group, guides: guides[meta.id] ?? [], railed: true)
        }
        // Sessions past the load limit (juancode-bknf) count here too, and opening the
        // fold loads them: one "N more", not a second "N older" row under it.
        let folded = group.idle.count + group.done.count + group.olderCount
        if folded > 0 {
            let opened = expandedFolders.contains(group.cwd)
            VStack(spacing: 0) {
                // One toggle in one place, open or not, so its hint letter and click
                // target never move (juancode-q876 design 1·D).
                let toggle = {
                    withAnimation(.easeOut(duration: 0.18)) {
                        if opened {
                            expandedFolders.remove(group.cwd)
                            foldQuery[group.cwd] = nil
                        } else {
                            expandedFolders.insert(group.cwd)
                            model.showOlderSessions(cwds: group.allSessions.map(\.cwd))
                        }
                    }
                }
                if opened {
                    SidebarFoldToggle(count: folded, opened: true, toggle: toggle)
                    foldedBox(group)
                } else {
                    MoreRow(count: folded, action: toggle).hintTarget(toggle)
                }
            }
            .padding(.horizontal, opened ? 0 : SidebarStyle.margin)
            .bodyRail()
            .id("fold:" + group.cwd).panelRowFocus(.sessions, id: "fold:" + group.cwd)
            .modifier(SidebarListRow())
            .selectionDisabled()
            // What splits the fold into IDLE and DONE: the project's merged branches
            // and each folded session's branch.
            .onAppear {
                if !showingHistory { model.loadMergedContext(root: group.cwd, sessions: group.idle + group.done) }
            }
        }
    }

    /// An open chain's member rows inside its card (juancode-v68m): role chip and
    /// title, a dim ↳ for a member another member dispatched; then "N closed", its
    /// finished sessions tucked away until opened. Empty when the chain is folded.
    @ViewBuilder
    private func chainMembers(_ rows: [ChainFold.Row<SessionMeta>], of section: ChainSection,
                              in group: FolderGroup) -> some View {
        if !rows.isEmpty {
            let lastID = section.closed > 0 ? nil : rows.last?.item.id
            ForEach(rows, id: \.item.id) { row in
                chainMember(row, of: section, in: group, part: row.item.id == lastID ? .bottom : .middle)
            }
            closedToggle(section, railed: false, part: .bottom)
        }
    }

    private func chainMember(_ row: ChainFold.Row<SessionMeta>, of section: ChainSection, in group: FolderGroup,
                             railed: Bool = false, part: ChainCardPart, outer: ChainCardPart? = nil) -> some View {
        let label = ChainFold.label(currentMeta(row.item).title, role: role(row.item, in: section.chain),
                                    depth: row.depth, chainName: section.chain.name)
        return nativeRow(row.item, in: group, guides: [], fold: .some(row.node),
                         onToggleFold: { toggleChainFold(row.item.id, row.node.fold) }, railed: railed,
                         title: label.title,
                         member: ChainMemberLook(chip: label.chip, depth: row.depth, part: part, outer: outer))
    }

    /// A project's chain cards line by line (juancode-l4im.53, frame 'Chains in sidebar'): a
    /// nested chain's card sits inside its parent's, after the member that dispatched it
    /// (`SidebarProjectLayout.nestChains`, from the map's `chainHosts`).
    /// shortcut: a chain nested in a nested chain draws one level in, after its parent's card;
    /// draw cards inside each other if chains nested three deep become common.
    private func chainLines(_ sections: [ChainSection]) -> [ChainLine] {
        let folds = Dictionary(sections.map { ($0.id, chainFold($0)) }, uniquingKeysWith: { a, _ in a })
        let bySlug = Dictionary(sections.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let nest = SidebarProjectLayout.nestChains(
            sections.map(\.id), hosts: model.agentMap.chainHosts,
            open: { folds[$0]?.rows.isEmpty == false },
            members: { folds[$0]?.rows.map { (id: $0.item.id, depth: $0.depth) } ?? [] })
        // A chain's own card: header, member rows, "N closed" while it has rows.
        func own(_ s: ChainSection) -> [ChainLine] {
            let fold = folds[s.id]!
            var lines = [ChainLine(section: s, kind: .header(fold.chain))]
            lines += fold.rows.map { ChainLine(section: s, kind: .member($0)) }
            if !fold.rows.isEmpty, s.closed > 0 { lines.append(ChainLine(section: s, kind: .closed)) }
            return lines
        }
        var out: [ChainLine] = []
        for top in nest.tops.compactMap({ bySlug[$0] }) {
            let nested = nest.inside[top.id] ?? []
            func cards(after: String?) -> [ChainLine] {
                nested.filter { $0.after == after }.compactMap { bySlug[$0.slug] }.flatMap { s -> [ChainLine] in
                    let lines = own(s)
                    return lines.indices.map { i in
                        var l = lines[i]
                        l.part = lines.count == 1 ? .whole : i == 0 ? .top : i == lines.count - 1 ? .bottom : .middle
                        l.outer = .middle
                        return l
                    }
                }
            }
            var card: [ChainLine] = []
            for line in own(top) {
                card.append(line)
                if case .member(let row) = line.kind { card += cards(after: row.item.id) }
            }
            card += cards(after: nil)
            // The top card's own lines: rounded at its ends; a nested card closes it when last.
            for i in card.indices where card[i].outer == nil { card[i].part = .middle }
            card[0].part = card.count == 1 ? .whole : .top
            if card.count > 1 {
                if card[card.count - 1].outer == nil { card[card.count - 1].part = .bottom }
                else { card[card.count - 1].outer = .bottom }
            }
            out += card
        }
        return out
    }

    /// A session's stored dispatch role in `chain` (or its own chain when nil).
    private func role(_ meta: SessionMeta, in chain: Chain? = nil) -> String? {
        (chain ?? model.chain(forSession: meta.id))?.members
            .first { $0.kind == .session && $0.ref == meta.id }?.role
    }

    /// A loose row nested past the cap: "↳ role" of the row it hangs under.
    private func looseTitle(_ meta: SessionMeta, in group: FolderGroup) -> String? {
        guard let parent = group.cappedUnder[meta.id], let r = role(parent) else { return nil }
        return ChainFold.title(meta.title, role: nil, chainName: "", cappedUnder: r)
    }

    @ViewBuilder
    private func closedToggle(_ section: ChainSection, railed: Bool, part: ChainCardPart,
                              outer: ChainCardPart? = nil) -> some View {
        if section.closed > 0 {
            let key = "closed:" + section.chain.slug
            let opened = openFolds.contains(key)
            SidebarFoldToggle(count: section.closed, opened: opened, label: "closed",
                              indent: SidebarStyle.memberPadLeading) {
                withAnimation(.easeOut(duration: 0.18)) {
                    if opened { openFolds.remove(key) } else { openFolds.insert(key) }
                }
            }
            .chainCard(part)
            .nestedCard(outer)
            .padding(.horizontal, SidebarStyle.margin)
            .padding(.bottom, (part == .bottom || part == .whole) && outer != .middle ? SidebarStyle.railGap : 0)
            .id("closed:" + section.chain.slug)
            .bodyRail(on: railed)
            .modifier(SidebarListRow())
            .selectionDisabled()
        }
    }

    /// The opened idle and done rows. Taps set selection by hand (List selection does
    /// not reach a nested ScrollView); the shared drag modifier still applies.
    @ViewBuilder
    private func foldedBox(_ group: FolderGroup) -> some View {
        let cwd = group.cwd
        let total = group.idle.count + group.done.count
        let capped = total > foldCap
        let opened = openedFolded(group)
        // Only what a delete cannot lose: a merged session with nothing uncommitted or unpushed.
        let closable = group.done.filter { !model.isExternal($0.id) && model.workAtRisk(forSession: $0) == nil }
        VStack(spacing: 0) {
            if capped {
                TextField("Filter \(total) more…", text: Binding(
                    get: { foldQuery[cwd] ?? "" }, set: { foldQuery[cwd] = $0 }))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    .padding(.horizontal, SidebarStyle.margin)
                    .padding(.vertical, 4)
            }
            // Each section scrolls on its own past `sectionCap` rows, its header and the
            // "+ N older · scroll" hint staying put (design B·2).
            if !opened.idle.isEmpty {
                foldHeader("IDLE · \(group.idle.count)")
                foldSection(opened.idle, in: group, capped: capped, noun: "older")
            }
            if !opened.done.isEmpty {
                foldHeader("DONE · \(group.done.count)") {
                    Button("Archive all") {
                        withAnimation(.easeOut(duration: 0.18)) {
                            for meta in group.done { model.setArchived(meta.id, true) }
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .pointerCursor()
                    .help("Archive the \(group.done.count) sessions whose PR merged")
                }
                foldSection(opened.done, in: group, capped: capped, noun: "more")
            }
            if capped, !closable.isEmpty {
                Button("Close \(closable.count) done") { confirmingDoneClose = closable }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .pointerCursor()
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .frame(height: SidebarStyle.rowHeight)
                    .padding(.trailing, SidebarStyle.margin + SidebarStyle.rowPadX)
                    .help("Delete the done sessions with nothing uncommitted or unpushed")
            }
        }
    }

    /// Guide columns for one listed run of rows, by id, from their levels
    /// (`ChainFold.guides`): recomputed over what is listed, so a filtered box still ends
    /// each line at its last shown sibling.
    private func elbowGuides(_ rows: [SessionMeta], in group: FolderGroup) -> [String: [Bool]] {
        Dictionary(zip(rows.map(\.id), ChainFold.guides(rows.map { group.depth[$0.id] ?? 0 })),
                   uniquingKeysWith: { a, _ in a })
    }

    /// One opened section's rows; in a capped box, past `sectionCap` they scroll and a
    /// "+ N older · scroll" hint sits under them.
    @ViewBuilder
    private func foldSection(_ rows: [SessionMeta], in group: FolderGroup, capped: Bool, noun: String) -> some View {
        let cap = SidebarStyle.foldSectionCap
        let scrolls = capped && rows.count > cap
        let guides = elbowGuides(rows, in: group)
        ContainedScroll(maxHeight: scrolls ? CGFloat(cap) * (SidebarStyle.rowHeight + SidebarStyle.rowGap) : .greatestFiniteMagnitude) {
            VStack(spacing: 0) {
                ForEach(rows, id: \.id) { meta in
                    scrollRow(meta, in: group, guides: guides[meta.id] ?? [])
                }
            }
        }
        if scrolls {
            Text("+ \(rows.count - cap) \(noun) · scroll")
                .font(.system(size: 11))
                .foregroundStyle(SidebarStyle.textFaint)
                .frame(maxWidth: .infinity)
                .frame(height: SidebarStyle.rowHeight)
        }
    }

    /// "IDLE · N" / "DONE · N": a small caps group label, with an optional action.
    private func foldHeader(_ title: String,
                            @ViewBuilder action: () -> some View = { EmptyView() }) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(SidebarStyle.textFaint)
            Spacer()
            action().font(.system(size: 11))
        }
        .padding(.leading, SidebarStyle.margin + SidebarStyle.rowPadX)
        .padding(.trailing, SidebarStyle.margin + SidebarStyle.rowPadX)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }

    /// A row rendered as a native List cell (selection + keyboard nav via `.tag`).
    @ViewBuilder
    private func nativeRow(_ meta: SessionMeta, in group: FolderGroup, guides: [Bool],
                           fold: ChainFold.Node<SessionMeta>?? = nil, onToggleFold: (() -> Void)? = nil,
                           railed: Bool = false, title: String? = nil,
                           member: ChainMemberLook? = nil) -> some View {
        let meta = currentMeta(meta)
        let external = model.isExternal(meta.id)
        sessionRow(meta, external: external, guides: guides,
                   fold: fold ?? group.folds[meta.id], onToggleFold: onToggleFold,
                   title: title ?? looseTitle(meta, in: group), member: member)
            .modifier(SessionSidebarDrag(meta: meta, enabled: !external && meta.kind != .editor, model: model))
            .modifier(SidebarRowChrome(selected: external ? nil : isRowSelected(meta.id), card: member?.part,
                                       outer: member?.outer))
            .bodyRail(on: railed)
            .modifier(SidebarListRow())
            .pointerCursor(enabled: !external)
            .id(meta.id).panelRowFocus(.sessions, id: meta.id)
            .tag(meta.id)
            .selectionDisabled(external)
            // Also for a tracked-PR row in the main checkout: its capsule now carries
            // the PR's diff size, which lives on the cached PR list.
            .onAppear {
                if meta.worktreePath != nil || model.trackedPr(forSession: meta.id) != nil {
                    model.loadSessionPrContext(meta)
                }
            }
            .contextMenu { rowContextMenu(meta) }
    }

    /// A row inside the scroll box: manual tap-to-select + highlight (the List's own
    /// selection machinery doesn't reach views nested in a ScrollView).
    @ViewBuilder
    private func scrollRow(_ meta: SessionMeta, in group: FolderGroup, guides: [Bool]) -> some View {
        let meta = currentMeta(meta)
        let external = model.isExternal(meta.id)
        sessionRow(meta, external: external, guides: guides,
                   fold: group.folds[meta.id], title: looseTitle(meta, in: group))
            .modifier(SessionSidebarDrag(meta: meta, enabled: !external && meta.kind != .editor, model: model))
            .modifier(SidebarRowChrome(selected: external ? nil : isRowSelected(meta.id)))
            .pointerCursor(enabled: !external)
            .id(meta.id).panelRowFocus(.sessions, id: meta.id)
            .background {
                SidebarBrowseScrollAnchor(focused: model.panelNavigation.isFocused(.sessions, row: meta.id))
                    .allowsHitTesting(false)
            }
            .onTapGesture {
                if !external {
                    if NSEvent.modifierFlags.contains(.shift) { toggleMultiSelected(meta.id); return }
                    multiSelected = []
                    // With the map open a click selects the pebble and shows its terminal there (juancode-l4im.12).
                    if model.pickOnAgentMap(.session(meta.id)) { return }
                    model.selectSidebarSession(meta.id)
                    if model.showingGitHub { model.showingGitHub = false }
                }
            }
            // Also for a tracked-PR row in the main checkout: its capsule now carries
            // the PR's diff size, which lives on the cached PR list.
            .onAppear {
                if meta.worktreePath != nil || model.trackedPr(forSession: meta.id) != nil {
                    model.loadSessionPrContext(meta)
                }
            }
            .contextMenu { rowContextMenu(meta) }
    }

    /// Tracked Linear issues, surfaced in the sidebar (juancode-yluq) — moved off the
    /// top-bar toolbar. Each row jumps to the issue's tracking session; the "+" in the
    /// header opens the full tracking sheet (add / manage). Hidden when nothing tracked.
    @ViewBuilder
    private var trackedIssuesSection: some View {
        let issues = model.trackedIssuesList
        if !issues.isEmpty {
            Section {
                ForEach(issues) { issue in
                    Button {
                        model.selection = issue.sessionId
                        if model.showingGitHub { model.showingGitHub = false }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "ticket")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                            Text(issue.identifier)
                                .font(.system(size: 10).monospaced()).foregroundStyle(.secondary)
                            Text(issue.title).font(.system(size: 11)).lineLimit(1)
                            Spacer(minLength: 4)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .clickCursor()
                    .help(issue.title)
                    .contextMenu {
                        Button("Open in Linear") {
                            if let u = URL(string: issue.url) { NSWorkspace.shared.open(u) }
                        }
                        Button("Untrack \(issue.identifier)") { model.untrackIssue(issue.id) }
                    }
                }
            } header: {
                HStack(spacing: 4) {
                    Text("Tracked issues").font(.system(size: 11, weight: .semibold))
                    Spacer()
                    Button { model.showingTrackedIssues = true } label: {
                        Image(systemName: "plus").font(.system(size: 10))
                    }
                    .buttonStyle(.borderless)
                    .clickCursor()
                    .help("Track a Linear issue / manage tracked issues")
                }
            }
        }
    }

    /// One session's row, as its own view so the per-session state it paints is
    /// observed there instead of here (see `SessionRowHost`).
    private func sessionRow(_ meta: SessionMeta, external: Bool, guides: [Bool] = [],
                            fold: ChainFold.Node<SessionMeta>? = nil, onToggleFold: (() -> Void)? = nil,
                            title: String? = nil, member: ChainMemberLook? = nil) -> some View {
        // Always grey (design 3): colour in the sidebar belongs to sessions.
        let guide = Color.secondary.opacity(0.35)
        return HStack(alignment: .top, spacing: SidebarStyle.rowSpacing) {
            // A dispatched child: one 14 pt elbow column per level under its
            // dispatcher (design G option 3). It takes the
            // row's leading padding, as in the design.
            if !guides.isEmpty {
                ChainElbows(continues: guides, color: guide)
                    .padding(.leading, -SidebarStyle.rowPadX)
            }
            VStack(alignment: .leading, spacing: 0) {
                if let pair = model.sessionPair(for: meta.id),
                   let partner = model.sessions.first(where: { $0.id == pair.partner(of: meta.id) }) {
                    Label("Split · " + partner.title, systemImage: pair.axis == .sideBySide ? "rectangle.split.2x1" : "rectangle.split.1x2")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                }
                SessionRowHost(meta: meta, external: external,
                               selected: isRowSelected(meta.id),
                               titleHighlight: titleHighlight,
                               bodySnippet: bodyHits[meta.id].flatMap { $0.isEmpty ? nil : $0 },
                               fold: fold,
                               title: title, member: member,
                               onToggleFold: onToggleFold ?? { toggleChainFold(meta.id, fold?.fold) },
                               hoverMenu: { AnyView(rowHoverMenu(meta)) })
                    .equatable()
            }
        }
        .overlay(alignment: .leading) {
            if model.sessionPair(for: meta.id) != nil {
                Rectangle().fill(Color.accentColor).frame(width: 2)
            }
        }
    }

    /// The query to mark in row titles, nil when there isn't one.
    private var titleHighlight: String? {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? nil : q
    }

    /// ⇧-click: add the row to the bulk selection, or take it out again.
    private func toggleMultiSelected(_ id: String) {
        guard !model.isExternal(id) else { return }
        if multiSelected.contains(id) { multiSelected.remove(id) } else { multiSelected.insert(id) }
    }

    /// Whether a row paints as selected: the bulk selection while one exists, else the
    /// session open on the Agents at work map while the map is up, else the opened session.
    static func isRowSelected(_ id: String, multiSelected: Set<String>, showingAgentMap: Bool,
                              selection: String?, agentMapSelection: Set<String>,
                              agentMapTerminalHost: String?) -> Bool {
        if !multiSelected.isEmpty { return multiSelected.contains(id) }
        if showingAgentMap { return agentMapSelection.contains(id) || agentMapTerminalHost == id }
        return selection == id
    }

    private func isRowSelected(_ id: String) -> Bool {
        Self.isRowSelected(id, multiSelected: multiSelected, showingAgentMap: model.showingAgentMap,
                           selection: model.selection, agentMapSelection: model.agentMapSelection,
                           agentMapTerminalHost: model.agentMapTerminalHost)
    }

    private var bulkActionBar: some View {
        HStack(spacing: 8) {
            Text("\(multiSelected.count) selected")
                .font(.system(size: 11, weight: .semibold))
            Spacer()
            Button("Clear") { multiSelected = [] }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .clickCursor()
            Button(role: .destructive) { confirmingBulkClose = true } label: {
                Label("Delete", systemImage: "trash")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.red)
            .clickCursor()
            .help("Delete the selected sessions (⇧-click rows to select; Esc clears)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.12))
    }

    /// What deleting the whole selection discards, spelled out in the confirm alert.
    private var bulkCloseWarning: String {
        let picked = model.sessions.filter { multiSelected.contains($0.id) }
        let running = picked.filter { model.isLive($0.id) }.count
        let worktrees = picked.filter { $0.worktreePath != nil }.count
        var parts: [String] = []
        if running > 0 { parts.append("terminate \(running) running agent\(running == 1 ? "" : "s")") }
        parts.append("delete the sessions and their scrollback")
        if worktrees > 0 { parts.append("remove \(worktrees) worktree\(worktrees == 1 ? "" : "s")") }
        return "This will " + parts.joined(separator: ", ") + "."
    }

    @ViewBuilder
    private func rowContextMenu(_ meta: SessionMeta) -> some View {
        if multiSelected.count > 1, multiSelected.contains(meta.id) {
            Button("Delete \(multiSelected.count) Selected Sessions…", role: .destructive) {
                confirmingBulkClose = true
            }
            Divider()
        }
        if model.sessionPair(for: meta.id) != nil {
            Button("Ungroup Split") { model.closeSessionSplit(keeping: meta.id) }
        }
        if model.isExternal(meta.id) {
            Button("Resume in juancode") { model.importExternalSession(meta.id) }
        } else {
            Button("Rename…") { beginRename(meta) }
            if meta.kind == .agent {
                Button("Session Alerts…") { managingSessionAlerts = meta }
                Button(model.isKeptAlive(meta.id) ? "Allow Auto-Sleep" : "Keep Alive") {
                    model.toggleKeepAlive(meta.id)
                }
            }
            if meta.kind != .editor {
                Button("Open in Editor") { model.openEditorSession(meta.id) }
            }
            Button(model.isPinned(meta.id) ? "Unpin" : "Pin") {
                model.togglePinned(meta.id)
            }
            if let chain = model.chain(forSession: meta.id) {
                Button("Open Chain \u{201C}\(chain.name)\u{201D}") {
                    model.openChain(slug: chain.slug)
                }
            }
            if meta.archived {
                Button("Unarchive") { model.setArchived(meta.id, false) }
            } else {
                Button("Archive") { model.setArchived(meta.id, true) }
            }
            // Free the ~300MB its CLI tree holds without waiting out the idle
            // window; the row stays and resumes on demand.
            if model.isLive(meta.id) {
                Button("Sleep") { model.sleepSession(meta.id) }
                Button("Sleep Idle in This Project") {
                    model.sleepIdleSessions(inProject: meta.cwd)
                }
                // Ask for a short note, start a fresh session in the same checkout
                // seeded with it, and sleep this one — the cheap way past a context
                // that is re-read in full every turn (juancode-u5q).
                if meta.kind == .agent {
                    let handingOff = model.handoffsInFlight.contains(meta.id)
                    Button(handingOff ? "Handing Off…" : "Hand Off to Fresh Session") {
                        model.handOffSession(meta.id)
                    }
                    .disabled(handingOff)
                    .help("Queue a request for a short handoff note, start a fresh session "
                        + "here with it as the first prompt, and put this one to sleep")
                }
            }
            // The log is shared JSONL — grep the session id to follow one row's
            // spawn/seed/activity/exit trail.
            Button("Open Activity Log") { model.revealActivityLog() }
            // The session's branch has an open PR (loaded via loadSessionPrContext
            // on row appear for worktree rows) — jump to it in-app or on github.com.
            if let pr = model.openPr(forSession: meta) {
                Divider()
                Button("Open PR #\(pr.number) in juancode") { model.openGitHubForSession(meta) }
                Button("Open PR #\(pr.number) on GitHub") {
                    if let u = URL(string: pr.url) { NSWorkspace.shared.open(u) }
                }
                Button("Review PR #\(pr.number) Diff") {
                    model.openPrDiffReview(pr, cwd: model.repoRoot(forSession: meta))
                }
                // Track it right here instead of handing it to a freshly spawned
                // agent on its own worktree: this session already wrote the branch,
                // so it keeps the context and takes the watch contract.
                let root = model.repoRoot(forSession: meta)
                if model.trackedPr(cwd: root, number: pr.number) == nil {
                    Button("Track PR #\(pr.number) in This Session") {
                        model.trackPrInSession(pr, cwd: root, sessionId: meta.id)
                    }
                    .disabled(!model.supports(.trackedPrs))
                    .help(model.unavailable(.trackedPrs)
                        ?? "Watch this PR from this session — auto-fix review comments & CI, escalate decisions")
                }
            }
            if let tracked = model.trackedPr(forSession: meta.id) {
                Divider()
                Button("Untrack PR #\(tracked.number)") { model.untrackPr(tracked.id) }
            }
            if let trackedIssue = model.trackedIssue(forSession: meta.id) {
                Divider()
                Button("Untrack issue \(trackedIssue.identifier)") { model.untrackIssue(trackedIssue.id) }
            }
            Divider()
            // Force-terminate a still-running agent without deleting the session,
            // so a stuck/frozen one can be stopped and then inspected (juancode-101).
            // Killed straight from the menu like Delete below: routing it through a
            // @State + .confirmationDialog never presented from a context menu on
            // macOS, so the item read as a no-op (juancode-05u). Kill is
            // non-destructive (session, scrollback and worktree are all kept).
            if model.isLive(meta.id) {
                Button("Kill Agent", role: .destructive) { model.killSession(meta.id) }
            }
            // Routed through the confirm alert —
            // closing discards scrollback and any worktree, so no one-click delete.
            Button("Delete", role: .destructive) { confirmingClose = meta }
        }
    }

    /// The hover ⋯ menu (design F): the short list. The right-click menu keeps everything.
    /// "Fork with other provider…" is left out: `handOffSession` always reuses the
    /// session's own provider (see the follow-up ticket).
    @ViewBuilder
    private func rowHoverMenu(_ meta: SessionMeta) -> some View {
        Button("Rename…") { beginRename(meta) }
        let chains = model.chains.active
        Menu("Add to chain…") {
            ForEach(chains) { chain in
                Button(chain.name) {
                    Task { await model.setChain(chain.slug, for: .session, ref: meta.id) }
                }
            }
        }
        .menuStyle(.borderlessButton)
        .disabled(chains.isEmpty)
        .padding(.horizontal, 10).padding(.vertical, 5)
        Button(model.isPinned(meta.id) ? "Unpin" : "Pin to top") { model.togglePinned(meta.id) }
        if let cmd = model.runCommand(forSession: meta) {
            Button("Run `\(cmd)`") { model.runInSession(meta) }
        }
        if model.isLive(meta.id) {
            Button("Kill Agent", role: .destructive) { model.killSession(meta.id) }
        }
        Divider()
        Button("Close (keep history)  ⌘W") { model.closeKeepingHistory(meta.id) }
        let blocked = model.deleteBlockReason(forSession: meta)
        Button("Delete session + worktree  ⌘⌫", role: .destructive) { confirmingClose = meta }
            .disabled(blocked != nil)
        if let blocked {
            Text(blocked).font(.system(size: 10)).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.bottom, 4)
        }
    }

    private func beginRename(_ meta: SessionMeta) {
        renameText = meta.title
        renaming = meta
    }
}

/// One session row, split out so its per-session state is observed here rather than
/// in `SidebarView.body`.
///
/// Every read below used to happen inside the sidebar's own body, which made the whole
/// sidebar — filter, grouping, sort, every folder header — depend on all of it: one
/// agent flipping busy re-derived the lot while the keystroke that caused the echo
/// waited to paint. Now an activity tick invalidates only the rows, and the activity
/// arrives through a per-session box (`AppModel.activityBox`) so it's only the row whose
/// agent actually moved. The grouping pass upstream never sees it (juancode-2n0).
/// Padding and selection shared by every sidebar session row, in the List and in a
/// folder's scroll box alike, so expanding a folder moves nothing. No dividers and no
/// status rail: rows are separated by spacing only, selection is a subtle fill
/// (design A, juancode-42ku).
private struct SidebarRowChrome: ViewModifier {
    /// Nil for a row that can't be selected: no hover or selection fill.
    let selected: Bool?
    /// A chain member: its segment of the card; the row pads itself (`chainMemberRow`).
    var card: ChainCardPart? = nil
    /// A nested chain's row: the parent card's segment around it.
    var outer: ChainCardPart? = nil
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, card == nil ? SidebarStyle.rowPadX : 0)
            // A card segment fills the List's row (taller than the line) so the tint runs unbroken.
            .frame(maxWidth: .infinity, minHeight: card == nil ? SidebarStyle.rowHeight : SidebarStyle.memberRowHeight,
                   maxHeight: card == nil ? nil : .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: SidebarStyle.cornerRadius, style: .continuous)
                    .fill(selected == true ? SidebarStyle.selection
                          : selected != nil && hovering ? SidebarStyle.hover : Color.clear)
                    .allowsHitTesting(false))
            .onHover { hovering = $0 }
            .modifier(OptionalChainCard(part: card))
            .nestedCard(outer)
            .padding(.horizontal, SidebarStyle.margin)
            // The card runs unbroken through its rows, and a parent's through its nested cards.
            .padding(.vertical, card == nil ? SidebarStyle.rowGap / 2 : 0)
            .padding(.bottom, card == .bottom && outer != .middle ? SidebarStyle.railGap : 0)
    }
}

private struct OptionalChainCard: ViewModifier {
    let part: ChainCardPart?
    func body(content: Content) -> some View {
        if let part { content.chainCard(part) } else { content }
    }
}

/// A project body row behind its rail (juancode-v68m): `ProjectRail` for a row that
/// already pads itself by `SidebarStyle.margin`, so the rail lines up under the header.
private struct BodyRail: ViewModifier {
    var top = false

    func body(content: Content) -> some View {
        content
            .padding(.leading, SidebarStyle.railIndent + 1 + SidebarStyle.railContentInset)
            .padding(.top, top ? SidebarStyle.railTopPad : 0)
            .background(alignment: .leading) {
                Rectangle().fill(SidebarStyle.rail).frame(width: 1)
                    .padding(.leading, SidebarStyle.margin + SidebarStyle.railIndent)
            }
    }
}

private extension View {
    @ViewBuilder
    func bodyRail(top: Bool = false, on: Bool = true) -> some View {
        if on { modifier(BodyRail(top: top)) } else { self }
    }
}

/// Puts a row edge to edge in the sidebar List, which pads every row by
/// `listInset` per side even with zero row insets (measured), and hides the native
/// separator.
private struct SidebarListRow: ViewModifier {
    static let listInset: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, -Self.listInset)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
    }
}

struct SessionRowHost: View, Equatable {
    @Environment(AppModel.self) private var model
    let meta: SessionMeta
    /// A discovered terminal session not yet imported. Resolved by the caller, which
    /// needs it for the List's `.tag`/selection anyway, off a set that only changes
    /// when discovery re-runs.
    let external: Bool
    /// Whether this row is the current selection — also the caller's, for the same
    /// reason (it drives the row's own background chrome).
    let selected: Bool
    /// The filter text, marked wherever it appears in the title.
    let titleHighlight: String?
    /// Where a body search matched this session, `[term]`-marked.
    let bodySnippet: String?
    /// The sessions below this row: fold, bold and strip, and the click that flips it.
    var fold: ChainFold.Node<SessionMeta>? = nil
    /// Shown in place of the session's title (a chain member's "role · title").
    var title: String? = nil
    var member: ChainMemberLook? = nil
    var onToggleFold: () -> Void = {}
    /// The hover ellipsis menu's content (the short F list, not the context menu's).
    let hoverMenu: () -> AnyView

    /// The row's inputs without its two closures (juancode-bknf). A fresh closure is
    /// never equal, so comparing them redrew every row on any sidebar pass; both are
    /// rebuilt from `meta` and `fold`, which are compared, and read model state when
    /// called. Model state the body paints is observed by the row itself.
    nonisolated static func == (a: SessionRowHost, b: SessionRowHost) -> Bool {
        a.meta == b.meta && a.external == b.external && a.selected == b.selected
            && a.titleHighlight == b.titleHighlight && a.bodySnippet == b.bodySnippet
            && a.fold == b.fold && a.title == b.title && a.member == b.member
    }

    var body: some View {
        if let bodySnippet {
            VStack(alignment: .leading, spacing: 1) {
                row
                HStack(spacing: 4) {
                    Text("body")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.orange)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange.opacity(0.15)))
                    snippetText(bodySnippet)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.leading, SidebarStyle.iconSize + SidebarStyle.rowSpacing)
                .help("Matched inside the session: \(bodySnippet)")
            }
        } else {
            row
        }
    }

    /// The snippet with its `[term]`-marked matches emphasised.
    private func snippetText(_ snippet: String) -> Text {
        parseSearchSnippet(snippet).reduce(Text("")) { acc, run in
            acc + (run.highlighted ? Text(run.text).bold().foregroundColor(.orange) : Text(run.text))
        }
    }

    private var row: some View {
        SessionRow(meta: meta,
                   titleHighlight: titleHighlight,
                   activity: model.activityBox(meta.id)?.activity,
                   live: model.isLive(meta.id), external: external,
                   tracked: external ? nil : model.trackedPr(forSession: meta.id),
                   // Only for worktree rows: a main-checkout session has no branch of
                   // its own, so every row in that folder would show the same PR.
                   branchPr: external || meta.worktreePath == nil
                       ? nil : model.openPr(forSession: meta),
                   trackedIssue: external ? nil : model.trackedIssue(forSession: meta.id),
                   chain: external ? nil : model.chain(forSession: meta.id),
                   fold: fold, displayTitle: title, member: member, onToggleFold: onToggleFold,
                   unread: model.unreadSessions.contains(meta.id) || model.unreadResultSessionIds.contains(meta.id),
                   unseenDone: model.unseenCompletions.contains(meta.id),
                   atRisk: external ? nil : model.workAtRisk(forSession: meta),
                   worktreeBranch: meta.worktreePath != nil ? model.folderGitState(meta.cwd)?.branch : nil,
                   changeBadge: external ? nil : model.changeBadge(meta.id),
                   onResume: external ? { model.importExternalSession(meta.id) } : nil,
                   menuContent: external ? nil : hoverMenu,
                   pinned: !external && model.isPinned(meta.id),
                   merged: !external && !model.isLive(meta.id) && model.prMerged(forSession: meta),
                   onClose: external ? nil : { model.closeKeepingHistory(meta.id) },
                   selected: selected,
                   activating: model.isActivating(meta.id))
            // Wheel click stops the agent; its session remains available to resume.
            .onMiddleClick(enabled: !external && model.isLive(meta.id)) {
                model.killSession(meta.id)
            }
            // The same activation as Enter on the row in panel navigation; an
            // external row's only action is its Resume button's.
            .hintTarget {
                if external {
                    model.importExternalSession(meta.id)
                } else {
                    model.selectSidebarSession(meta.id)
                    model.focusTerminal()
                }
            }
    }
}

/// Collapsible section header for a folder: name (full path as tooltip), a
/// running-session badge, and a per-folder "+" agent menu that spawns a new
/// session in this folder. Mirrors the web sidebar's folder `<summary>`.
private struct FolderHeader: View {
    @Environment(AppModel.self) private var model
    let group: FolderGroup
    let collapsed: Bool
    /// Open sessions and those working right now (`SidebarProjectLayout.counts`).
    let counts: (open: Int, working: Int)
    let toggle: () -> Void
    @State private var showingAgentPicker = false

    /// Take ⌘⇧N's pending ask if it is for this project. Also run on appear: the
    /// header may only mount once the sidebar scrolls to it.
    private func claimNewSessionPopover() {
        guard model.newSessionPopover.claim(for: group.cwd) else { return }
        model.loadFolderGitState(group.cwd)
        showingAgentPicker = true
    }
    @State private var showingRunEditor = false
    @State private var headerHovering = false

    /// Folder tooltip: full path, plus the per-project spend rollup when known so
    /// the cost stays discoverable without crowding the header (juancode-341).
    private var folderHelp: String {
        guard let cost = folderCost else { return group.cwd }
        return "\(group.cwd)\n\(cost) estimated across this project"
    }

    /// On the default branch the header shows no branch at all (design A).
    private var branchIsDefault: Bool {
        guard let git = model.folderGitState(group.cwd) else { return true }
        return git.defaultBranch != nil && git.branch == git.defaultBranch
    }

    /// Sessions here carrying a colour the "Mark Read" item would clear: an unread
    /// dot, an unseen done check, or a work-at-risk notice.
    private var clearableCount: Int {
        model.unreadOrNoticed(sessionIds: group.allSessions.map(\.id))
    }

    /// Own sessions we can close in bulk. Discovered/external sessions aren't ours
    /// to delete (their row only offers "Resume"), so they're excluded.
    private var closableSessions: [SessionMeta] {
        group.allSessions.filter { !model.isExternal($0.id) }
    }

    private var closeAllLabel: String {
        "Close all \(closableSessions.count) session\(closableSessions.count == 1 ? "" : "s")"
    }

    /// Per-project spend rollup (juancode-qoc): summed estimated cost across this
    /// folder's sessions, as a short "$0.42" — nil when no session reports a cost.
    private var folderCost: String? {
        SessionUsageFormat.cost(group.allSessions.aggregateUsage()?.costUsd)
    }

    /// Whether this folder has a bd tracker, so the header offers its board.
    private var hasBeads: Bool { model.beads(group.cwd)?.available == true }

    /// The "+" is drawn only while wanted (hover, keyboard focus, hint mode, or its
    /// popover open); run, beads and the rest live in the context menu (design: hover
    /// shows only "+").
    private var showsActions: Bool {
        HintController.shared.isActive || headerHovering || showingAgentPicker
            || model.panelNavigation.isFocused(.sessions, row: "folder:" + group.cwd)
    }

    /// Fold or open as ever; with the map open a click focuses (or unfocuses) this project's
    /// work there instead, opening the header but never folding it away.
    private func click() {
        if model.pickOnAgentMap(.project(group.cwd)) {
            if collapsed { toggle() }
            return
        }
        toggle()
    }

    private func openNewSession() {
        // Re-ask for the folder's git state as the popover opens: its "New worktree"
        // switch is drawn from it, and the answer this header got on appear may be
        // missing (the core was busy, or still starting). Coalesced in the model.
        model.loadFolderGitState(group.cwd)
        // Next tick: from the context menu, a popover opened while the menu closes is lost.
        DispatchQueue.main.async { showingAgentPicker = true }
    }

    /// The project's run command in the main checkout; unset, it opens the editor
    /// instead, so the menu item is how you discover the feature.
    private func runOrEdit() {
        if model.runCommands(forProject: group.cwd).main != nil {
            model.runProject(group.cwd)
        } else {
            DispatchQueue.main.async { showingRunEditor = true }
        }
    }

    var body: some View {
        // One compact line (design A/B): folder, name, the running-session count, a
        // non-default main-checkout branch, and "+" on hover. No band, no divider: an
        // open project gets a soft fill.
        ProjectHeaderBar(name: group.name, nameHelp: folderHelp,
                         branch: branchIsDefault ? nil : model.folderGitState(group.cwd)?.branch,
                         collapsed: collapsed, showsPlus: showsActions,
                         plusHelp: "New session in \(group.cwd)",
                         toggle: click, onPlus: openNewSession,
                         openCount: counts.open, workingCount: counts.working,
                         // Nothing open: the dim idle row until the user opens it.
                         idle: collapsed && !group.isOpen) {
            TiltRuntimeBadge(monitor: model.tiltRuntime, path: group.cwd, project: true)
        }
        // The run-command editor; the agent picker below has the line itself.
        .background {
            Color.clear.popover(isPresented: $showingRunEditor, arrowEdge: .bottom) {
                RunCommandEditor(project: group.cwd) { showingRunEditor = false }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: SidebarStyle.cornerRadius, style: .continuous)
                .fill(collapsed && headerHovering ? SidebarStyle.hover : .clear))
        // The map's focus lens on this project (juancode-tsoj.5): a crisp warm-neutral outline.
        .overlay {
            if model.showingAgentMap, model.agentMapFocusScope == .project(group.cwd) {
                RoundedRectangle(cornerRadius: SidebarStyle.cornerRadius, style: .continuous)
                    .strokeBorder(AgentMapStyle.leadRing.opacity(0.85), lineWidth: 1)
            }
        }
        // Anchored on the header line, not the hover-only "+", so ⌘⇧N can open it
        // while the "+" is hidden.
        .popover(isPresented: $showingAgentPicker, arrowEdge: .bottom) {
            NewSessionPopover(project: group.cwd, projectName: group.name) { showingAgentPicker = false }
        }
        .onChange(of: model.newSessionPopover.pending) { _, _ in claimNewSessionPopover() }
        .onAppear { claimNewSessionPopover() }
        .onHover { headerHovering = $0 }
        .animation(.easeOut(duration: 0.10), value: headerHovering)
        .padding(.horizontal, SidebarStyle.margin)
        .padding(.vertical, SidebarStyle.rowGap / 2)
        // `.listRowInsets(EdgeInsets())` (at the call site) removes the row's own
        // insets, but the sidebar list style still pads row content 16pt per side.
        .padding(.horizontal, -SidebarListRow.listInset)
        .contextMenu {
            Button("New Session…", action: openNewSession)
            Button(model.runCommands(forProject: group.cwd).main.map { "Run `\($0)`" } ?? "Set Run Command…",
                   action: runOrEdit)
            if model.runCommands(forProject: group.cwd).main != nil {
                Button("Edit Run Commands…") { DispatchQueue.main.async { showingRunEditor = true } }
            }
            Button(hasBeads ? "Beads Board" : "Beads Board (no tracker yet)") {
                model.openBeads(project: group.cwd)
            }
            Divider()
            // A day of background sessions leaves this project painted in unread
            // dots, done checks and at-risk notices — one click puts it back to
            // neutral so the next colour means something (juancode).
            if clearableCount > 0 {
                Button("Mark Read (\(clearableCount))") {
                    model.markRead(sessionIds: group.allSessions.map(\.id))
                }
            }
            if !closableSessions.isEmpty {
                Button(closeAllLabel, role: .destructive) {
                    model.closeSessions(closableSessions.map(\.id))
                }
            }
            Button("Remove project") { model.hideProject(group.cwd) }
        }
        .accessibilityAction(named: "New session", openNewSession)
        .accessibilityAction(named: "Run", runOrEdit)
        .accessibilityAction(named: "Beads board") { model.openBeads(project: group.cwd) }
        .onAppear { model.loadBeads(group.cwd); model.loadFolderGitState(group.cwd) }
    }

}

/// Edits a project's two run commands: one for the main checkout (the project's
/// ▶, and sessions on it) and one for worktrees (their sessions' ▶), which falls
/// back to the main one when left blank. Saving both blank clears them.
private struct RunCommandEditor: View {
    @Environment(AppModel.self) private var model
    let project: String
    let done: () -> Void
    @State private var main = ""
    @State private var worktree = ""
    /// The field a placeholder click inserts into: the one last focused.
    @FocusState private var focused: Field?
    @State private var target: Field = .main

    private enum Field { case main, worktree }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Run commands").font(.headline)
            Text("Typed into a new terminal tab in the checkout it runs in. The project's ▶ uses the main checkout; a session's ▶ (on hover) uses its own.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            field("Main checkout", text: $main, prompt: "make dev", as: .main)
            field("Worktrees", text: $worktree,
                  prompt: main.isEmpty ? "make dev" : "same as main checkout", as: .worktree)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(RunCommand.placeholders, id: \.token) { p in
                    HStack(spacing: 6) {
                        Button(p.token) { insert(p.token) }
                            .buttonStyle(.link)
                            .font(.system(size: 11, design: .monospaced))
                            .help("Insert \(p.token)")
                        Text(p.help).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                if !model.runCommands(forProject: project).isEmpty {
                    Button("Clear", role: .destructive) { main = ""; worktree = ""; save() }
                }
                Spacer()
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 360)
        .onAppear {
            let saved = model.runCommands(forProject: project)
            main = saved.main ?? ""
            worktree = saved.worktree ?? ""
        }
        .onChange(of: focused) { _, f in if let f { target = f } }
    }

    private func field(_ label: String, text: Binding<String>, prompt: String, as f: Field) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption.weight(.semibold))
            TextField(prompt, text: text)
                .font(.system(.body, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .focused($focused, equals: f)
                .onSubmit(save)
        }
    }

    private func insert(_ token: String) {
        switch target {
        case .main: main += token
        case .worktree: worktree += token
        }
    }

    private func save() {
        model.setRunCommands(.init(main: main, worktree: worktree), forProject: project)
        done()
    }
}

/// Build the single-line seed prompt auto-submitted to a PR-context session.
/// Mirrors the web `prPrompt`.
func prPrompt(_ pr: PullRequest) -> String {
    "Please help me work on pull request #\(pr.number) \"\(pr.title)\" (branch \(pr.branch)): \(pr.url) — start by reviewing the PR and its diff."
}

/// A small pill showing what a tracked PR is currently doing.
struct TrackBadge: View {
    let state: TrackState
    /// The tracking session sits at a prompt. CI can be green with the agent stuck on a
    /// question only the user can answer, so this outranks watching/fixing.
    var waiting = false
    /// Just a tinted eye, for rows with no room for the word.
    var compact = false
    /// Glyph size of the compact eye.
    var compactSize: CGFloat = 9
    var body: some View {
        if compact {
            Image(systemName: "eye.fill")
                .font(.system(size: compactSize))
                .foregroundStyle(compactColor)
                .help(help)
        } else {
            pill
        }
    }

    var compactColor: Color { state == .watching && !waiting ? .teal : color }
    private var pill: some View {
        Text(label)
            .font(.system(size: 9, weight: .medium))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(color.opacity(0.2))
            .foregroundStyle(color)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .help(help)
    }
    private var label: String {
        if waiting && state != .needsDecision { return "needs you" }
        switch state {
        case .watching: return "watching"
        case .fixing: return "fixing"
        case .needsDecision: return "needs you"
        }
    }
    private var color: Color {
        if waiting { return .orange }
        switch state {
        case .watching: return .secondary
        case .fixing: return .blue
        case .needsDecision: return .orange
        }
    }
    private var help: String {
        let base: String
        switch state {
        case _ where waiting && state != .needsDecision:
            base = "Tracking — the agent is waiting for your reply"
        case .watching: base = "Tracking — CI green, watching for new activity"
        case .fixing: base = "Tracking — CI is running/failing; the agent is on it"
        case .needsDecision: base = "Tracking — a change needs your decision"
        }
        return compact ? base + ". Click to open its session." : base
    }
}

/// How a chain member row draws (juancode-v68m): its role chip (none when nested),
/// how deep under a root member it sits, and its segment of the chain card.
struct ChainMemberLook: Equatable {
    var chip: String?
    var depth: Int
    var part: ChainCardPart
    /// In a nested chain: the parent card's segment around this row (juancode-l4im.53).
    var outer: ChainCardPart? = nil
}

/// One sidebar session, one line, fixed height (juancode-i2hv.3): provider icon ·
/// title · worktree folder · ±uncommitted · ↑unpushed · status dot ·
/// context %. It never expands; PR, issue and change details live in the title's
/// tooltip and the detail view.
struct SessionRow: View {
    @Environment(AppModel.self) private var model
    let meta: SessionMeta
    /// The handoff line the usage tooltip is read against (juancode-u5q).
    @AppStorage(contextHandoffTokensKey) private var handoffTokens = ContextPressure.defaultHandoffTokens
    /// Filter text to mark in the title (case-insensitive), nil for none.
    var titleHighlight: String? = nil
    let activity: SessionActivity?
    let live: Bool
    /// A discovered terminal session not yet imported — shown with an explicit
    /// Resume button (so it isn't triggered by hover/selection).
    var external: Bool = false
    /// The PR this session is tracking, if any — named in the tooltip.
    var tracked: TrackedPr? = nil
    /// The open PR on this session's branch when it isn't tracked — named in the tooltip.
    var branchPr: PullRequest? = nil
    /// The Linear issue this session is tracking, if any — named in the tooltip.
    var trackedIssue: TrackedIssue? = nil
    /// The chain this session is in, if any.
    var chain: Chain? = nil
    /// A dispatcher's sessions below it (juancode-cd1v.7): chevron after the title,
    /// and folded, their glyph strip and count, bold over a waiting one.
    var fold: ChainFold.Node<SessionMeta>? = nil
    /// Shown in place of `meta.title` (a chain member's "role · title").
    var displayTitle: String? = nil
    /// Drawn as a chain member inside its card (juancode-v68m).
    var member: ChainMemberLook? = nil
    var onToggleFold: () -> Void = {}
    /// Pending turn-end notification for this session — bolds the title until viewed.
    var unread: Bool = false
    /// The agent finished a turn while this session wasn't selected — also bolds it.
    var unseenDone: Bool = false
    /// Uncommitted/unpushed work in this session's folder — the ±N / ↑N counts,
    /// drawn on worktree rows only (the project header covers the main checkout).
    var atRisk: WorkAtRisk? = nil
    /// Branch this session's worktree is on, for the folder icon's tooltip.
    var worktreeBranch: String? = nil
    /// Unreviewed working-tree changes since the last look — named in the tooltip.
    var changeBadge: ChangeStat? = nil
    /// Resume action for an external row; the row is otherwise non-interactive.
    var onResume: (() -> Void)? = nil
    /// The row's action menu (same content as its context menu), revealed on hover.
    var menuContent: (() -> AnyView)? = nil
    /// The user pinned this session — shows a pin ornament at rest.
    var pinned: Bool = false
    /// Stopped and its PR merged: the merged-PR icon beside the age (design B·2).
    var merged: Bool = false
    /// Close the session keeping its history — the hover chip's ×. Nil for external rows.
    var onClose: (() -> Void)? = nil
    /// Whether this row is the current selection — shows the external resume button.
    var selected: Bool = false
    /// The session's exited pane is being resumed right now — a spinner in the dot's slot.
    var activating: Bool = false

    @State private var hovering = false
    @State private var showingActionsMenu = false

    /// The row's fixed height (design: 26 pt).
    static let height: CGFloat = SidebarStyle.rowHeight

    /// The title with every case-insensitive occurrence of `titleHighlight` marked.
    private var highlightedTitle: Text {
        let title = displayTitle ?? meta.title
        guard let needle = titleHighlight, !needle.isEmpty else { return Text(title) }
        var out = Text("")
        var rest = title.startIndex
        while let hit = title.range(of: needle, options: .caseInsensitive, range: rest..<title.endIndex) {
            out = out + Text(title[rest..<hit.lowerBound])
                + Text(title[hit]).bold().foregroundColor(.orange)
            rest = hit.upperBound
        }
        return out + Text(title[rest...])
    }

    var body: some View {
        if let member {
            grid.chainMemberRow(nested: member.depth > 0)
                // Members nested past one level step in further.
                .padding(.leading, CGFloat(max(member.depth - 1, 0)) * SidebarStyle.levelIndent)
        } else {
            grid.frame(height: Self.height)
        }
    }

    private var grid: some View {
        // One grid for every row (design A): icon · title · git, then the
        // status dot and context % in fixed columns at the trailing edge, so they line
        // up on every row whether or not the row has them.
        HStack(spacing: member == nil ? SidebarStyle.rowSpacing : 6) {
            if member?.depth ?? 0 > 0 { NestedElbow() }
            // Keep the entire disclosure target inside the row, separate from the session glyph.
            foldChevron
            if model.unreadResultSessionIds.contains(meta.id) { UnreadResultDot() }
            Group {
                if meta.kind == .agent {
                    SessionGlyph(provider: meta.provider, live: live, activity: activity, activating: activating,
                                 size: member == nil ? 14 : 10,
                                 help: SessionStatusAppearance.help(live: live, activity: activity, unread: unread,
                                                                    unseenDone: unseenDone, activating: activating))
                } else {
                    Color.clear.frame(width: SidebarStyle.iconSize, height: SidebarStyle.iconSize)
                }
            }
            if let chip = member?.chip { RoleChip(role: chip) }
            highlightedTitle
                .font(.system(size: member == nil ? 12 : 11,
                              weight: selected || unread || unseenDone || waiting || fold?.bold == true ? .semibold : .regular))
                // A stopped row reads faded (design B·2): grey title beside its stopped glyph.
                .foregroundStyle(selected ? SidebarStyle.textStrong : stopped ? SidebarStyle.textFaint
                                 : member != nil ? SidebarStyle.chainTitleQuiet : SidebarStyle.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(titleHelp)
                .frame(maxWidth: .infinity, alignment: .leading)
            if model.savedResults.contains(where: { $0.sessionId == meta.id }) && !live {
                Label(model.unreadResultSessionIds.contains(meta.id) ? "Done" : "Read", systemImage: "checkmark").font(.system(size: 10)).foregroundStyle(.green)
            }
            // Sized before the title, so the git counts keep their width.
            middle.layoutPriority(1)
            if stopped {
                // Where a running row shows its mark, a stopped one shows its age (design B·2).
                HStack(spacing: 4) {
                    if merged {
                        Image(systemName: "arrow.triangle.merge")
                            .font(.system(size: 9)).foregroundStyle(Color.purple.opacity(0.8))
                            .help("PR merged")
                    }
                    Text(SessionDateFormat.age(msSinceEpoch: meta.updatedAt))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(SidebarStyle.textFaint)
                        .help("Last used " + SessionDateFormat.compact(msSinceEpoch: meta.updatedAt))
                }
                .fixedSize()
                .frame(minWidth: SidebarStyle.contextWidth, alignment: .trailing)
                .opacity(showsHoverActions ? 0 : 1)
            } else if member != nil {
                // A ring, not "85%", in a chain card (design "Projects · proposed").
                Group {
                    if let pct = meta.usage?.contextPercent, pct >= 60 { ContextRing(pct: pct, live: live) }
                }
                .frame(width: 10)
                .opacity(showsHoverActions ? 0 : 1)
                .help(usageHelp)
            } else {
            // Only from 60% at rest (design A): below that it needs no action.
            Text(meta.usage?.contextPercent.flatMap { $0 >= 60 ? "\($0)%" : nil } ?? "")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(SidebarStyle.contextColor(meta.usage?.contextPercent ?? 0, live: live))
                .lineLimit(1)
                .frame(width: SidebarStyle.contextWidth, alignment: .trailing)
                // Under the hover chip it peeked out past the pill's edge.
                .opacity(showsHoverActions ? 0 : 1)
                .help(usageHelp)
            }
        }
        // Floated, not laid out: see `hoverActions`.
        .overlay(alignment: .trailing) { hoverActions }
        .background(RoundedRectangle(cornerRadius: 4)
            .fill(model.showingAgentMap && model.agentMapHoveredSession == meta.id ? SidebarStyle.hover : .clear))
        .onHover {
            hovering = $0
            if $0 { model.hoverOnAgentMap(meta.id) }
            else { model.hoverOnAgentMap(nil, leaving: meta.id) }
        }
        .onDisappear { model.hoverOnAgentMap(nil, leaving: meta.id) }
    }

    /// A dispatcher's chevron, left of its glyph (juancode-dq1p): folds or opens the
    /// sessions below it. The selection or a filter below holds it open (dimmed).
    @ViewBuilder
    private var foldChevron: some View {
        if let state = fold?.fold {
            let (open, help): (Bool, String) = switch state {
            case .folded(let n): (false, "Show \(n) nested session\(n == 1 ? "" : "s")")
            case .open(let n): (true, "Fold \(n) nested session\(n == 1 ? "" : "s")")
            case .forced: (true, "Held open: a session below is selected")
            }
            Button(action: onToggleFold) {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(hovering ? SidebarStyle.text : SidebarStyle.textFaint)
                    .frame(width: 16, height: Self.height)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(help)
            .opacity(state == .forced ? 0.4 : 1)
            .help(help)
            .clickCursor()
        }
    }

    /// Folded, a dispatcher shows an 11 pt glyph per running session below it and how
    /// many it hides (design 3c).
    @ViewBuilder
    private var foldControl: some View {
        if let node = fold, let state = node.fold {
            HStack(spacing: 4) {
                if case .folded(let n) = state {
                    FoldStrip(strip: node.strip)
                    Text("\(n)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(SidebarStyle.textDim)
                        .help("\(n) nested session\(n == 1 ? "" : "s") folded")
                }
            }
            .fixedSize()
        }
    }

    /// Between the title and the status columns: worktree folder and git counts
    /// (gap 4), the fold control, the pin and an external row's Resume.
    @ViewBuilder
    private var middle: some View {
        HStack(spacing: SidebarStyle.rowSpacing) {
            // Worktree folder and git counts only on hover (design A): useful on the
            // row you are looking at, noise on every other.
            if isWorktree, hovering {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(.system(size: 10)).foregroundStyle(SidebarStyle.textDim)
                        .help("Worktree: " + (worktreeBranch ?? (meta.cwd as NSString).lastPathComponent))
                    if !external, let atRisk {
                        if atRisk.dirtyFiles > 0 {
                            Text("±\(atRisk.dirtyFiles)")
                                .foregroundStyle(SidebarStyle.uncommitted)
                                .help("\(atRisk.dirtyFiles) uncommitted file\(atRisk.dirtyFiles == 1 ? "" : "s")")
                        }
                        if atRisk.ahead > 0 {
                            Text("↑\(atRisk.ahead)")
                                .foregroundStyle(SidebarStyle.textDim)
                                .help("\(atRisk.ahead) unpushed commit\(atRisk.ahead == 1 ? "" : "s")")
                        }
                    }
                }
                .font(.system(size: 10, weight: .bold).monospacedDigit())
                .fixedSize()
            }
            foldControl
            // Always shown (design B·2): the one icon you chose; it sits before the mark.
            if pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9)).foregroundStyle(SidebarStyle.textDim)
                    .help("Pinned session")
            }
            if external, let onResume, hovering || selected {
                Button(action: onResume) {
                    Image(systemName: "play.circle").font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .help("From your terminal — resume in juancode")
                .clickCursor()
            }
        }
    }

    /// Hover-revealed row actions for own sessions — the shared `RowHoverActions` chip
    /// (× and the ellipsis menu, whose Delete confirms first), floated over the
    /// row's trailing edge.
    private var showsHoverActions: Bool {
        !external && (menuContent != nil || onClose != nil)
            && (HintController.shared.isActive || hovering || showingActionsMenu
                || model.panelNavigation.isFocused(.sessions, row: meta.id))
    }

    @ViewBuilder
    private var hoverActions: some View {
        if showsHoverActions {
            RowHoverActions(menuContent: menuContent,
                            menuHelp: "Session actions",
                            showingMenu: $showingActionsMenu,
                            onClose: onClose)
        }
    }

    private var isWorktree: Bool { meta.worktreePath != nil }

    /// Not running: the row fades and shows its age instead of a mark.
    private var stopped: Bool { !live && !external && meta.kind == .agent }

    /// Waiting on you: bold title, so the blue glyph is not the only cue.
    private var waiting: Bool { live && activity == .waitingInput }

    /// What the old second line and badge line said, for the title's tooltip.
    private var titleHelp: String {
        var lines = [meta.title]
        var meta2: [String] = []
        if isWorktree { meta2.append(worktreeBranch ?? (meta.cwd as NSString).lastPathComponent) }
        meta2.append(SessionDateFormat.compact(msSinceEpoch: meta.createdAt))
        if let u = meta.usage, u.totalTokens > 0 {
            meta2.append("\(SessionUsageFormat.tokens(u.totalTokens)) tok")
            if let c = SessionUsageFormat.cost(u.costUsd) { meta2.append(c) }
        }
        lines.append(meta2.joined(separator: " · "))
        if let t = tracked {
            lines.append("Tracking PR #\(t.number) — \(t.state.rawValue)")
        } else if let pr = branchPr {
            lines.append("PR #\(pr.number) \"\(pr.title)\" on this branch")
        }
        if let ti = trackedIssue { lines.append("Tracking \(ti.identifier) — \(ti.state.rawValue)") }
        if let c = changeBadge?.counts {
            lines.append("Changed since you last looked: \(c.files) files +\(c.additions) −\(c.deletions) (⌥⌘C)")
        }
        if let chain { lines.append("Chain: \(chain.name)") }
        return lines.joined(separator: "\n")
    }

    /// Detailed usage breakdown for the context % tooltip.
    private var usageHelp: String {
        guard let u = meta.usage, u.totalTokens > 0 else { return "No usage reported yet" }
        var lines = [
            "\(SessionUsageFormat.tokens(u.totalTokens)) tokens total",
            "in \(SessionUsageFormat.tokens(u.inputTokens)) · out \(SessionUsageFormat.tokens(u.outputTokens))",
            "cache read \(SessionUsageFormat.tokens(u.cacheReadTokens)) · write \(SessionUsageFormat.tokens(u.cacheWriteTokens))",
        ]
        if let c = SessionUsageFormat.cost(u.costUsd) { lines.append("est. cost \(c)") }
        if let pct = u.contextPercent, let ctx = u.contextTokens, let win = u.contextWindow {
            lines.append("context \(pct)% — "
                + "\(SessionUsageFormat.tokens(ctx)) of \(SessionUsageFormat.tokens(win))")
        }
        if let hint = SessionHandoff.hint(u, handoffTokens: handoffTokens) { lines.append(hint) }
        return lines.joined(separator: "\n")
    }
}

/// The agent-state vocabulary (juancode-t9p), one glyph per state so a session
/// list answers "who's working / who needs me / who finished" at a glance:
/// working = yellow spinner, waiting = amber question mark, done-unseen =
/// green check (only until the session is viewed), live-but-idle = blue dot,
/// exited = quiet grey dot. Used by the ⌘K jump palette (juancode-dr0); session
/// rows instead tint their leading status rail with the same colors (the provider icon
/// keeps its own per-agent hue).
struct SessionStateGlyph: View {
    let live: Bool
    let activity: SessionActivity?
    let unseenDone: Bool
    var unread: Bool = false
    /// The session is being resumed right now — show a spinner in the glyph slot.
    var activating: Bool = false
    private enum Glyph { case working, waiting, doneUnseen, dot }

    private var glyph: Glyph {
        guard live else { return .dot }
        switch activity {
        case .busy: return .working
        case .waitingInput: return .waiting
        default: return unseenDone ? .doneUnseen : .dot
        }
    }

    /// All variants sit in a fixed-width slot so row titles stay aligned
    /// regardless of which is shown.
    var body: some View {
        Group {
            if activating {
                // Resume in flight — a spinner reads as "opening…" until the pty is back.
                ProgressView()
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                    .scaleEffect(0.55)
                    .help("Resuming session…")
            } else {
            switch glyph {
            case .working:
                WorkingSpinner().help("Agent is working")
            case .waiting:
                Image(systemName: "questionmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.yellow)
                    .help("Waiting for your reply")
            case .doneUnseen:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.green)
                    .help("Finished since you last looked — click to view")
            case .dot:
                Circle().fill(sessionDotColor(live: live, activity: activity))
                    .frame(width: 8, height: 8)
            }
            }
        }
        .frame(width: 12, alignment: .center)
        .overlay(alignment: .topTrailing) {
            // The green check already says "unseen", so skip the red dot there.
            if unread, glyph != .doneUnseen {
                Circle()
                    .fill(Color.red)
                    .frame(width: 6, height: 6)
                    .overlay(Circle().stroke(Color(NSColor.windowBackgroundColor), lineWidth: 1))
                    .offset(x: 1, y: -1)
                    .help("Unread — agent finished or needs your reply")
            }
        }
    }
}

/// Status-dot color for a session (sidebar redesign, juancode-i2hv.3): working =
/// yellow (drawn as `WorkingSpinner` where there is room), waiting for you = blue, live-but-idle = grey, exited = dimmer grey. Shared
/// by the sidebar `SessionRow`, its status rail and the chain graph so they agree.
func sessionDotColor(live: Bool, activity: SessionActivity?) -> Color {
    guard live else { return SidebarStyle.idleDot }
    switch activity {
    case .busy: return SidebarStyle.working
    case .waitingInput: return SidebarStyle.waiting
    case .idle, .none: return SidebarStyle.textFaint
    }
}

struct DetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle

    /// The open chain and its showing member, while a chain view is open.
    private var openChain: (chain: Chain, member: ChainMember?)? {
        guard let open = model.chainView, let chain = model.chains[open.slug] else { return nil }
        return (chain, open.selected.flatMap { chain.member($0) })
    }

    /// A chain tab that is not a live session pane, drawn as a card over the content.
    private func chainCard(_ member: ChainMember?) -> ChainMember? {
        guard let member else { return nil }
        if member.kind != .session { return member }
        if model.isOracleSession(member.ref) { return member }
        return model.sessions.contains { $0.id == member.ref } ? nil : member
    }

    var body: some View {
        let chain = openChain
        // The chain strip sits above the content rather than in the
        // ZStack, and the ZStack keeps its place in this VStack whether or not a chain
        // is open, so opening one never remounts the session container below.
        VStack(spacing: 0) {
            if let chain {
                ChainTabStrip(chain: chain.chain, selected: chain.member?.memberRef)
                Divider()
            }
            if let chain, chain.member == nil {
                ChainOverviewView(chain: chain.chain)
            } else {
                content(chainCard: chainCard(chain?.member))
            }
        }
        .overlay(alignment: .trailing) {
            if !model.showingAgentMap, let item = model.savedOutput {
                SavedResultViewer(item: item).id(item.id)
            }
        }
    }

    private func content(chainCard: ChainMember?) -> some View {
        // The GitHub view overlays the session content in a ZStack rather than
        // replacing it: the container underneath must stay MOUNTED so the
        // keep-alive terminal panes survive (juancode-073, juancode-2t6).
        ZStack {
            let pending = model.selection.flatMap { model.pendingCreate($0) }
            let shownId = pending.map { $0.backdrop } ?? model.selection
            if let id = shownId, let meta = model.sessions.first(where: { $0.id == id }) {
                // Deliberately NOT keyed by id: the container must survive session
                // switches so the keep-alive terminal panes inside it stay mounted
                // (juancode-073). Per-session subviews that assume a fresh identity
                // (Changes/Issues panels) are keyed individually inside. A pending
                // create keeps it mounted under the placeholder for the same reason:
                // remounting rebuilt every pooled pane, and their focus-on-appear
                // raced the new session's.
                SessionContainer(meta: meta, chromeShown: pending == nil && chainCard == nil
                                 && !(model.isOracleSession(id) && !oracle.showTerminal)
                                 && !model.showingGitHub && !model.showingBeads && !model.showingBrief && !model.showingAgentMap
                                 && model.designs.shown == nil && !model.showingDiffReview)
                    .opacity(pending == nil ? 1 : 0)
                    .allowsHitTesting(pending == nil)
            } else if pending == nil {
                ContentUnavailableView(
                    "No session selected",
                    systemImage: "terminal",
                    description: Text("Pick a session, or create one with +.")
                )
            }
            if let pending {
                PendingSessionCard(pending: pending)
            }
            // An assistant chat reads as messages over its session pane (juancode-i2hv.9);
            // the pane stays mounted beneath as the raw terminal, for prompts and repaints.
            if pending == nil, let id = shownId, model.isOracleSession(id) {
                if oracle.showTerminal {
                    Button { oracle.showTerminal = false } label: {
                        Label("Chat", systemImage: "bubble.left.and.text.bubble.right")
                    }
                    .controlSize(.small)
                    .help("Show this assistant chat as messages")
                    .clickCursor()
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                } else {
                    AssistantChatView(sessionId: id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if let chainCard {
                ChainMemberCard(member: chainCard)
                    .id(chainCard.memberRef)
            }
            if model.showingGitHub {
                GitHubView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if model.showingBeads {
                BeadsView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if model.showingBrief {
                BriefChatView(assistant: oracle.assistant)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if model.showingAgentMap {
                AgentMapView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            // Over the map, the map draws it under its own top bar (juancode-l4im.46).
            if let shown = model.designs.shown, !model.showingAgentMap {
                DesignFrameViewer(shown: shown)
                    .id("\(shown.path)|\(shown.screen.id)")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            // The diff review (juancode-a5j) reviews whichever session is showing and
            // sends to it — or a PR opened from the GitHub view; keyed by target so a
            // switch starts its view state afresh.
            if model.showingDiffReview, let id = model.diffReviewPrId {
                DiffReviewPanel(sessionId: id)
                    .id(id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.showingDiffReview, let id = shownId, pending == nil {
                DiffReviewPanel(sessionId: id)
                    .id(id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// Colour for a usage badge by how full the session's context window is
/// (juancode-lncw). Secondary until the warn line so the ordinary case stays quiet;
/// the tint IS the warning, there is no extra chrome.
func pressureTint(_ pressure: ContextPressure) -> Color {
    switch pressure {
    case .ok: return .secondary
    case .handoff: return .purple
    case .warn: return .orange
    case .critical: return .red
    }
}

struct SessionContainer: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    let meta: SessionMeta
    /// False while another view (GitHub, Beads, a design, a pending create…) covers the
    /// session: its titlebar controls and subtitle step aside with it.
    var chromeShown = true
    /// The handoff line the usage badge is tinted against (juancode-u5q).
    @AppStorage(contextHandoffTokensKey) private var handoffTokens = ContextPressure.defaultHandoffTokens
    /// Whether the floating Worktree panel is shown, while the right rail does not host
    /// it (`AppModel.worktreeInRail`). Toggled from the header CTA, ⌘C and Files.
    @AppStorage(SessionSidePanel.shownKey) private var panelShown: Bool = true
    /// Width of the right-side panel, persisted once the user drags its edge. Nil =
    /// never resized → the screen-size-proportional default applies (juancode-it1).
    @AppStorage("session.sidePanel.width") private var storedPanelWidth: Double?
    /// The half a session dragged over the pane would land in, while one is.
    @State private var dropZone: SessionDropZone?
    /// Persisted height of the bottom terminal panel in the split.
    @AppStorage("session.bottomPanel.height") private var bottomHeight: Double = 240

    /// Effective panel width: the user's persisted width if they ever dragged the
    /// edge, else ~32% of the window (capped — the cap bounds the auto default
    /// only; a manual drag can go wider).
    private var panelWidth: Double {
        storedPanelWidth ?? PanelAutoSize.width(window: model.windowWidth,
                                                fraction: 0.32, min: 420, max: 640)
    }

    /// What this pane is running (provider, and the model the CLI reports right now, which
    /// a `/model` switch moves) and the session's actual cwd (the worktree path, for a
    /// worktree session): the window subtitle under the session's title.
    private var sessionSubtitle: String {
        let path = (meta.cwd as NSString).abbreviatingWithTildeInPath
        let model = (meta.usage?.model ?? meta.pinnedModel).map(SessionUsageFormat.modelLabel)
        return [Self.providerName(meta.provider), model, path].compactMap { $0 }.joined(separator: " · ")
    }

    private static func providerName(_ id: ProviderId) -> String {
        switch id {
        case .opencode: return "OpenCode"
        default: return id.rawValue.capitalized
        }
    }

    /// Started time, tokens, cost and a context ring, one quiet group (session-header.fig).
    @ViewBuilder
    private var usageGroup: some View {
        HStack(spacing: 6) {
            Text(SessionDateFormat.compact(msSinceEpoch: meta.createdAt))
                .help("Session started")
            if let u = meta.usage, u.totalTokens > 0 {
                Text("· \(SessionUsageFormat.tokens(u.totalTokens))")
                if let cost = SessionUsageFormat.cost(u.costUsd) { Text("· \(cost)") }
                if let pct = u.contextPercent {
                    let pressure = u.contextPressure(handoffTokens: handoffTokens)
                    // A short filled bar, as in session-header.fig: green while there is room.
                    let tint = pressure == .ok ? Color.green : pressureTint(pressure)
                    HStack(spacing: 6) {
                        Capsule().fill(Color.primary.opacity(0.15))
                            .overlay(alignment: .leading) {
                                Capsule().fill(tint).frame(width: 28 * CGFloat(min(max(pct, 0), 100)) / 100)
                            }
                            .frame(width: 28, height: 4)
                        Text("\(pct)%")
                            .foregroundStyle(pressureTint(pressure))
                    }
                    .padding(.leading, 4)
                }
            }
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        // A toolbar item truncates rather than grows: "5…" instead of "54%".
        .fixedSize()
        .help("Token usage" + (meta.usage?.costUsd != nil ? " · estimated cost" : "")
            + (SessionHandoff.hint(meta.usage, handoffTokens: handoffTokens).map { "\n" + $0 } ?? ""))
    }

    /// The session's tabs (once it has an editor) and its controls, in the window
    /// titlebar rather than a row of their own. The tabs sit here rather than above the
    /// pane so opening one never reflows the agent's grid.
    private var sessionToolbar: some View {
        HStack(spacing: 8) {
            if let pair {
                SessionPairStrip(pair: pair, active: meta.id,
                                 title: { id in model.sessions.first(where: { $0.id == id })?.title ?? id },
                                 onSelect: { model.activatePairedPane($0); model.focusTerminal() },
                                 onFlip: { model.flipSessionSplit(meta.id) },
                                 onSwap: { model.swapSessionSplit(meta.id) },
                                 onClose: { model.closeSessionSplit(keeping: meta.id) })
                    .frame(minWidth: 160, idealWidth: 360, maxWidth: 420)
            } else if model.editorTabs.tabs(for: meta.id).count > 1 {
                SessionTabStrip(agent: meta.provider.rawValue.capitalized,
                                tabs: model.editorTabs.tabs(for: meta.id),
                                active: model.editorTabs.activeTab(for: meta.id),
                                onSelect: { model.showSessionTab($0, for: meta.id) },
                                onCloseEditor: { model.closeSessionEditor(meta.id) },
                                onCloseTerminal: { model.closeSessionTerminal($0, for: meta.id) },
                                onSplit: { model.splitSessionTab($0, for: meta.id, axis: $1) })
                    .frame(minWidth: 160, idealWidth: 360, maxWidth: 420)
            }
            usageGroup
            HandoffTitlebarButton(meta: meta)
            changeReviewBanner
            // When this session's branch has an open PR, offer a one-click jump
            // into the in-app PR view (scoped + deep-linked to that PR).
            if let pr = model.openPr(forSession: meta) {
                Button {
                    model.openGitHubForSession(meta)
                } label: {
                    Label("#\(pr.number)", systemImage: "arrow.triangle.pull")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .help("Open PR #\(pr.number) \"\(pr.title)\" for this branch in juancode")
                .hintTarget { model.openGitHubForSession(meta) }
                .clickCursor()
            }
            Divider().frame(height: 16)
            // View toggles, then actions.
            HStack(spacing: 2) {
                // The editor (⌘2 / ⌘⇧E) and the bottom terminal (⌃T) keep their shortcuts;
                // their buttons left the titlebar at the owner's ask.
                if meta.kind != .editor { splitButton }
                if !AppModel.worktreeInRail {
                    Button {
                        // The panel floats over the terminal (see the overlay below), so
                        // toggling it never relayouts the terminal — no transition gate.
                        // Animated: it slides in from the right edge instead of popping.
                        withAnimation(.easeOut(duration: 0.18)) { panelShown.toggle() }
                    } label: {
                        Image(systemName: panelShown ? "sidebar.right" : "sidebar.squares.right")
                    }
                    .help(panelShown ? "Hide the Worktree panel" : "Show the Worktree panel (files and changes)")
                    .hintTarget { withAnimation(.easeOut(duration: 0.18)) { panelShown.toggle() } }
                    .clickCursor()
                }
            }
            .buttonStyle(TitlebarIconStyle())
            Divider().frame(height: 16)
            HStack(spacing: 2) {
                Menu {
                    Button("New Terminal Tab") { model.openSessionTerminal(meta.id) }
                    Button("New Terminal Side by Side") { model.openSessionTerminal(meta.id, split: .sideBySide) }
                    Button("New Terminal Stacked") { model.openSessionTerminal(meta.id, split: .stacked) }
                } label: {
                    Image(systemName: "plus.rectangle")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .help("Add a terminal tab or split in this session")
                .clickCursor()
                Button {
                    model.deepRefreshSelectedTerminal()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Repaint clean — restart the CLI and resume this conversation so the pane redraws from the transcript (fixes garbled renders; drops an in-flight reply)")
                .hintTarget { model.deepRefreshSelectedTerminal() }
                .clickCursor()
            }
            .buttonStyle(TitlebarIconStyle())
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
            let frames = splitFrames(geo.size)
            let pairFrames = pairFrames(geo.size)
            let agentRect = pairFrames.map { pair?.first == meta.id ? $0.first : $0.second } ?? tabFrame(.agent, frames: frames)
            let partnerRect = pairFrames.map { pair?.first == meta.id ? $0.second : $0.first }
            ZStack(alignment: .topLeading) {
                // A split only narrows (or shortens) the agent and, side by side, slides
                // it right of the editor, so its view identity, and with it the live
                // surface, never changes when a split opens or closes: one reflow, not a
                // remount. A session pair (juancode-8rk) does the same, and its partner
                // is drawn from the same pool, offset into its own half.
                terminal(partner: partnerRect.map { $0.offsetBy(dx: -agentRect.minX, dy: -agentRect.minY) },
                         size: agentRect.size)
                    .frame(width: agentRect.width, height: agentRect.height)
                    // Focus rim flash on teleport landings (juancode-vz1): belongs to
                    // the visible pane container, not the pooled panes inside `terminal`.
                    .overlay { FocusRimFlash(token: model.focusRimFlashToken) }
                    .overlay(alignment: .topLeading) { sessionRestoredBadge }
                    .overlay(alignment: .topTrailing) { HandoffStatusCard(meta: meta) }
                    // "Starting agent…" over a live-but-unpainted pane, faded out on
                    // its first pty byte (juancode-p6tw).
                    .overlay { paneBootingHint }
                    // Which of a pair holds the keyboard.
                    .overlay {
                        if pair != nil {
                            RoundedRectangle(cornerRadius: 4)
                                .strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 1.5)
                                .allowsHitTesting(false)
                        }
                    }
                    // In-pane find bar (⌘F, juancode-972) — overlays the visible
                    // session's pane; never reflows the pty grid.
                    .overlay(alignment: .top) {
                        if model.showingFindBar {
                            TerminalFindBar(sessionId: meta.id)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    // Translate the whole session UP by the panel height rather than
                    // resizing the window or squeezing the grid. An `.offset` moves the
                    // layer with a pure transform — no frame change, so no SIGWINCH and
                    // no pty reflow; the newest rows (the prompt) end up right above the
                    // panel and the oldest scroll off the top, exactly like scrolling.
                    // Closing slides it back into place (juancode).
                    // Stacked, the agent already sits above the panel (translating the
                    // top pane would push it out of sight), so only the other layouts move.
                    .offset(y: model.bottomTerminalShown && (pair?.axis ?? splitAxis) != .stacked ? -CGFloat(bottomHeight) : 0)
                    .opacity(agentShown ? 1 : 0)
                    .allowsHitTesting(agentShown)
                    .padding(.leading, agentRect.minX)
                    .padding(.top, agentRect.minY)

                // In-place editor tabs, above the agent pane and its overlays, or beside
                // it in a split. Unlike the agent this one is resized (not translated) by
                // the bottom panel: the editor redraws on SIGWINCH, and translating it
                // would hide its top rows with no scrollback to reach them.
                editorPanes
                    .frame(width: tabFrame(.editor, frames: frames).width, height: tabFrame(.editor, frames: frames).height)
                    .padding(.leading, tabFrame(.editor, frames: frames).minX)
                    .padding(.top, tabFrame(.editor, frames: frames).minY)

                sessionShellPanes(frames: frames)

                // Where a file opened from the Diff rail flies to. A stand-in rather than
                // the panes themselves, which are empty until the first editor opens.
                Color.clear
                    .frame(width: frames.editor.width, height: frames.editor.height)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
                        if model.selection == meta.id { model.editorSpawn.target = rect }
                    }
                    .padding(.leading, frames.editor.minX)
                    .padding(.top, frames.editor.minY)
                    .allowsHitTesting(false)

                if let axis = splitAxis {
                    splitDivider(axis: axis, frames: frames, size: geo.size)
                }
                if let pair, let pairFrames {
                    pairDivider(pair: pair, frames: pairFrames, size: geo.size)
                }
                // Where a session dragged in from the sidebar would land.
                if let zone = dropZone {
                    let r = zone.rect(in: geo.size).insetBy(dx: 4, dy: 4)
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.accentColor.opacity(0.16))
                        .overlay(RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 2))
                        .frame(width: max(0, r.width), height: max(0, r.height))
                        .padding(.leading, r.minX)
                        .padding(.top, r.minY)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }

                // Keep-alive bottom panel, pinned to the bottom edge and slid in from
                // below via a transform. Once this folder has shells the panel stays
                // MOUNTED across toggles at a CONSTANT height — the toggle only moves it,
                // so the shell never reflows either (the height-animating collapse this
                // replaced was the toggle jank, juancode-it1). The `hidden` flag still
                // pauses the shell's rendering while it's off-screen. Never mounts for
                // folders that never opened a terminal.
                if model.bottomTerminalShown || !model.terminalPanel(meta.cwd).isEmpty {
                    VStack(spacing: 0) {
                        // Drag the top edge to resize the panel; previewOnly commits once
                        // on release so the shell reflows in a single clean jump. Just
                        // rewrites `bottomHeight` now — no window resize.
                        DragResizeHandle(axis: .horizontal, value: $bottomHeight,
                                         min: 120, max: 720, previewOnly: true)
                        BottomTerminalPanel(cwd: meta.cwd, hidden: !model.bottomTerminalShown)
                    }
                    .frame(height: CGFloat(bottomHeight))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .offset(y: model.bottomTerminalShown ? 0 : CGFloat(bottomHeight))
                    .allowsHitTesting(model.bottomTerminalShown)
                }
            }
            // Drag a sidebar session onto the pane to show it beside this one
            // (juancode-8rk). A terminal only takes file drags, so a session row's
            // text payload falls through to here.
            .onDrop(of: [.text], delegate: SessionSplitDropDelegate(
                size: geo.size, enabled: TerminalBackend.shared.useGhostty,
                isSession: { id in id != meta.id && model.sessions.contains(where: { $0.id == id }) },
                zone: $dropZone,
                onDrop: { id, zone in model.splitSession(meta.id, with: id, zone: zone) }))
            }
            .clipped()
            // Breathing room so the terminal isn't glued to the window edges. Constant
            // on both sides: nothing about the side panel's visibility may change the
            // terminal's layout (see the overlay note below).
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The Worktree panel floats OVER the terminal instead of splitting
            // the space with it. Squeezing the terminal ~400pt narrower rewraps the
            // whole scrollback and forces the CLI's TUI to redraw across a huge width
            // jump — no SIGWINCH choreography made that clean (juancode-1th.2,
            // juancode-qxb). Overlaying keeps the pty grid untouched, so toggling or
            // drag-resizing the panel can never disturb the terminal render.
            .overlay(alignment: .trailing) {
                if panelShown && !AppModel.worktreeInRail {
                    HStack(spacing: 0) {
                        // Live resize is fine here: the drag moves only the floating
                        // panel's edge, never the terminal grid. Writing through the
                        // binding persists the width — manual wins over the auto default.
                        DragResizeHandle(axis: .vertical,
                                         value: Binding(get: { panelWidth },
                                                        set: { storedPanelWidth = $0 }),
                                         min: 280, max: .infinity)
                        sidePanel
                            .frame(width: CGFloat(panelWidth))
                    }
                    .background(Color.appPanel)
                    .shadow(color: .black.opacity(0.45), radius: 14, x: -6, y: 0)
                    // Slide in/out over the terminal — safe to animate because the
                    // panel is an overlay: the pty grid never reflows.
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
        .navigationTitle(model.showingAgentMap ? "" : meta.title)
        .navigationSubtitle(chromeShown ? sessionSubtitle : "")
        .toolbar {
            // One stable item whose content changes, never items coming and going per
            // render, so the titlebar's other popovers are not torn down mid-click.
            ToolbarItem(placement: .primaryAction) {
                if chromeShown { sessionToolbar }
            }
            .titlebarGlassHidden()
        }
        .perfTrackBody()
        // Opening an exited session auto-revives it — no manual "Reactivate" click.
        // Fires once per id change (the container itself is no longer keyed);
        // `openPersistedPane` no-ops if already live, reactivates otherwise, and
        // announces a "restored from disk" banner (juancode-mya) on a session's first
        // revival this run. The pane-pool note backstops the synchronous one in the
        // `selection` setter for opens that reach here by another route.
        .task(id: meta.id) {
            await model.openPersistedPane(meta.id)
            model.noteLivePaneVisible(meta.id)
            // So the header can tell whether this branch has an open PR.
            model.loadSessionPrContext(meta)
        }
        // The live Session OBJECT behind the selected id can change while we're
        // showing it — a reactivation or a permissions flip mints a new one. The
        // pool keys panes by object identity, so re-note to mount the new pty's
        // pane (the stale entry is pruned by `AppModel.refresh`).
        .onChange(of: model.liveSession(meta.id).map(ObjectIdentifier.init)) { _, _ in
            model.noteLivePaneVisible(meta.id)
        }
        // A pair's other half is opened like the selection is: revived if it exited,
        // and kept in the pane pool (`noteLivePaneVisible` notes both).
        .task(id: pair?.partner(of: meta.id)) {
            guard let partner = pair?.partner(of: meta.id) else { return }
            await model.openPersistedPane(partner)
            model.noteLivePaneVisible(meta.id)
        }
        .onChange(of: pair.flatMap { $0.partner(of: meta.id) }.flatMap { model.liveSession($0) }.map(ObjectIdentifier.init)) { _, _ in
            model.noteLivePaneVisible(meta.id)
        }
        // Covered (the map, GitHub, a design…), its terminals still sit in AppKit's drag
        // routing: a file dropped on the cover must not type into them (juancode-l4im.49).
        .environment(\.terminalDropsAllowed, chromeShown)
    }

    /// The right-side panel: the Worktree viewer over the selected session's checkout,
    /// until the right rail hosts it. Issues live in Beads (⌘⇧B) and the rail's
    /// Tickets. Keyed inside by session and checkout, so the always-mounted container
    /// never carries one session's viewer state into another.
    private var sidePanel: some View {
        WorktreeRailPanel()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// "Restored from disk" banner (juancode-mya): shown top-leading over a pane a
    /// cold launch replayed from persisted scrollback, so a frozen-looking wall of
    /// old output is self-explaining. Keyed by session id so switching panes shows
    /// the new one's banner (or none).
    @ViewBuilder
    private var sessionRestoredBadge: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let phase = model.restoredBannerPhase(meta.id) {
                SessionRestoredOverlay(phase: phase) { model.dismissRestoredBanner(meta.id) }
                    .id(meta.id)
            }
            // Stacked under the banner rather than replacing it: the banner explains the
            // replayed wall of output and auto-dismisses, while this offer waits for a
            // click (juancode restore).
            if model.offersContinue(meta.id) {
                SessionContinueOverlay(onContinue: { model.continueRestoredSession(meta.id) },
                                       onDismiss: { model.dismissContinueOffer(meta.id) })
                    .id(meta.id)
            }
        }
        .padding(10)
    }

    /// Review nudge in the top bar once the agent settles a turn with unreviewed
    /// changes; clears when its Changes panel is opened (see `AppModel.changeBadge`).
    @ViewBuilder
    private var changeReviewBanner: some View {
        if let stat = model.changeBadge(meta.id) {
            ChangeReviewBanner(counts: stat.counts) { model.openChanges(for: meta.id) }
                .hintTarget { model.openChanges(for: meta.id) }
        }
    }

    /// How far the open shell panel translates the pane above the visible area. The
    /// pane's NSView rejects clicks in that band, which AppKit would otherwise route
    /// to the terminal instead of the header buttons it now covers (`TerminalHitClip`).
    private var terminalTopHitInset: CGFloat {
        model.bottomTerminalShown ? CGFloat(bottomHeight) : 0
    }

    /// `partner` is the other half of a session pair, relative to this session's
    /// pane, whose `size` every other pooled pane keeps.
    @ViewBuilder
    private func terminal(partner: CGRect?, size: CGSize) -> some View {
        // Keep-alive pane pool (juancode-073): every recently-viewed live session
        // keeps its Ghostty surface MOUNTED here, hidden panes with rendering
        // suspended and pty sizing frozen (`GhosttyLive.hidden`). Switching
        // sessions just flips which pane is visible — no teardown, so returning
        // never replays raw scrollback (the replay-garble bug class). Pool
        // membership/eviction lives in `AppModel.livePanes`; each pane's identity
        // is its Session object + the refresh token it mounted with, so the
        // Refresh CTA (token bump on the visible entry) and a permissions flip
        // (new Session object) still fully recreate that one pane.
        if TerminalBackend.shared.useGhostty {
            let current = model.liveSession(meta.id)
            let partnerId = partner == nil ? nil : pair?.partner(of: meta.id)
            let partnerSession = partnerId.flatMap { model.liveSession($0) }
            ZStack(alignment: .topLeading) {
                ForEach(model.livePanes.entries) { entry in
                    // The pair's other session is on screen too, in its own half, but
                    // passive: focus requests go to the selected one only, and a click
                    // into it makes it the selection.
                    let isPartner = partnerSession != nil && entry.session === partnerSession
                    // The map's session panel or a popped-out window hosting this session hides it
                    // here (juancode-l4im.7, juancode-l4im.25).
                    let visible = ((entry.session === current && agentShown) || isPartner)
                        && model.sessionPopOuts.owner(of: entry.sessionId, mapPanelHost: model.agentMapTerminalHost) == .pool
                    let rect = isPartner ? (partner ?? .zero) : CGRect(origin: .zero, size: size)
                    // `entry.live` re-types the pooled handle (see `LivePanePool.Entry.live`).
                    if let session = entry.live {
                        GhosttyLive(session: session,
                                    remembersSize: pair == nil,
                                    focusToken: model.terminalFocusToken,
                                    resyncToken: model.terminalResyncToken,
                                    autoFocusOnAppear: !model.suppressTerminalAutoFocus && !chatCoversPane,
                                    hidden: !visible,
                                    topHitInset: terminalTopHitInset,
                                    passive: isPartner,
                                    onFocused: {
                                        if isPartner { model.activatePairedPane(entry.sessionId) }
                                        else if visible { model.editorTabs.select(.agent, for: meta.id) }
                                    },
                                    onOpenRef: { model.openTerminalRef($0) })
                            .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY)
                            .opacity(visible ? 1 : 0)
                            .allowsHitTesting(visible)
                    }
                }
                if current == nil { nonLivePane(meta).frame(width: size.width, height: size.height) }
                if current != nil, agentShown, model.sessionPopOuts.poppedOut.contains(meta.id) {
                    PoppedOutPlaceholder(sessionId: meta.id).frame(width: size.width, height: size.height)
                }
                if let partnerId, partnerSession == nil, let partner,
                   let partnerMeta = model.sessions.first(where: { $0.id == partnerId }) {
                    nonLivePane(partnerMeta)
                        .frame(width: partner.width, height: partner.height)
                        .contentShape(Rectangle())
                        .onTapGesture { model.activatePairedPane(partnerId) }
                        .offset(x: partner.minX, y: partner.minY)
                }
            }
        } else if let session = model.liveSession(meta.id) {
            // SwiftTerm fallback (JUANCODE_SWIFTTERM=1): no keep-alive pool —
            // the old behavior, one live pane keyed by Session object identity
            // (permissions flip) + refresh token (Refresh CTA), teardown+replay
            // on every switch.
            SwiftTermLive(session: session,
                          focusToken: model.terminalFocusToken,
                          resyncToken: model.terminalResyncToken,
                          autoFocusOnAppear: agentShown && !model.suppressTerminalAutoFocus && !chatCoversPane,
                          topHitInset: terminalTopHitInset,
                          onOpenPath: { path, line in model.openEditorSession(meta.id, file: path, line: line) },
                          onOpenRef: { model.openTerminalRef($0) },
                          onFocused: { if agentShown { model.editorTabs.select(.agent, for: meta.id) } })
                .id(TerminalIdentity(session: session, refresh: model.terminalRefreshToken))
                .opacity(agentShown ? 1 : 0)
                .allowsHitTesting(agentShown)
        } else {
            nonLivePane(meta)
        }
    }

    /// The session pair this pane shows, if any (juancode-8rk). A pair shows two
    /// agents, so while there is one the editor's tab and split stand aside.
    private var pair: SessionPair? { model.sessionPair(for: meta.id) }
    private var agentShown: Bool { pair != nil || model.editorTabs.isShown(.agent, for: meta.id) }
    /// An assistant chat draws its messages over this pane and keeps the keyboard in its
    /// composer, so the pane mounting or revealing underneath must not take it.
    private var chatCoversPane: Bool { model.isOracleSession(meta.id) && !oracle.showTerminal }
    private var editorShown: Bool { pair == nil && model.editorTabs.isShown(.editor, for: meta.id) }
    private var splitAxis: SessionSplitAxis? { pair == nil ? model.editorTabs.splitAxis(for: meta.id) : nil }

    private func pairFrames(_ size: CGSize) -> SessionPairFrames? {
        pair.map {
            SessionPairFrames.layout(size: size, axis: $0.axis, fraction: $0.fraction,
                                     bottomInset: model.bottomTerminalShown ? CGFloat(bottomHeight) : 0)
        }
    }

    /// The bar between a pair's panes; commits once on release, like `splitDivider`.
    private func pairDivider(pair: SessionPair, frames: SessionPairFrames, size: CGSize) -> some View {
        let axis = pair.axis
        let inset = model.bottomTerminalShown ? CGFloat(bottomHeight) : 0
        let span = axis == .sideBySide ? size.width : size.height - inset
        let usable = Double(max(0, span - SessionSplitFrames.gap))
        let extent = Binding<Double>(
            get: { Double(axis == .sideBySide ? frames.first.width : frames.first.height) },
            set: { value in
                LayoutTransitionGate.shared.begin()
                model.setSessionPairFraction(SessionPairFrames.fraction(forFirstExtent: value, axis: axis,
                                                                        size: size, bottomInset: inset),
                                             for: meta.id)
            })
        let range = SessionPaneLayout.fractionRange
        let handle = DragResizeHandle(axis: axis == .sideBySide ? .vertical : .horizontal,
                                      value: extent,
                                      min: usable * range.lowerBound, max: usable * range.upperBound,
                                      invert: false, previewOnly: true)
        let hit: CGFloat = 14
        return Group {
            if axis == .sideBySide {
                handle
                    .frame(height: frames.divider.height)
                    .padding(.leading, frames.divider.midX - hit / 2)
            } else {
                handle
                    .frame(width: frames.divider.width)
                    .padding(.top, frames.divider.midY - hit / 2)
            }
        }
    }

    private func tabFrame(_ tab: SessionPaneTab, frames: SessionSplitFrames) -> CGRect {
        guard let splitAxis else { return tab == .agent ? frames.agent : frames.editor }
        let isPrimary = model.editorTabs.primaryTab(for: meta.id) == tab
        var rect = isPrimary ? frames.agent : frames.editor
        if splitAxis == .sideBySide && model.bottomTerminalShown {
            // Only the agent translates above the bottom panel; shell/editor panes resize.
            if isPrimary && tab != .agent { rect.size.height = frames.editor.height }
            if !isPrimary && tab == .agent { rect.size.height = frames.agent.height }
        }
        return rect
    }

    private func sessionShellPanes(frames: SessionSplitFrames) -> some View {
        ForEach(model.sessionTerminalPanes, id: \.pty.id) { pane in
            let tab = SessionPaneTab.terminal(pane.pty.id)
            let visible = pair == nil && pane.sessionId == meta.id && model.editorTabs.isShown(tab, for: meta.id)
            let rect = tabFrame(tab, frames: frames)
            Group {
                if TerminalBackend.shared.useGhostty {
                    GhosttyEphemeral(pty: pane.pty, hidden: !visible,
                                     focusToken: model.sessionTerminalFocusTokens[pane.pty.id] ?? 0,
                                     isEditor: false,
                                     onFocused: { if visible { model.editorTabs.select(tab, for: meta.id) } }, onExit: {})
                } else {
                    SwiftTermEphemeral(pty: pane.pty, hidden: !visible,
                                       focusToken: model.sessionTerminalFocusTokens[pane.pty.id] ?? 0,
                                       isEditor: false,
                                       onFocused: { if visible { model.editorTabs.select(tab, for: meta.id) } }, onExit: {})
                }
            }
            .background(Color.black)
            .frame(width: rect.width, height: rect.height)
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .padding(.leading, rect.minX)
            .padding(.top, rect.minY)
        }
    }

    private func splitFrames(_ size: CGSize) -> SessionSplitFrames {
        SessionSplitFrames.layout(size: size, axis: splitAxis,
                                  fraction: model.paneLayout(for: meta.id).fraction,
                                  bottomInset: model.bottomTerminalShown ? CGFloat(bottomHeight) : 0)
    }

    /// The bar between a split's panes. previewOnly: a drag moves only a guide line,
    /// and the release commits once, so each pane gets one settled resize through
    /// its grid authority rather than a SIGWINCH per drag tick while the agent streams.
    private func splitDivider(axis: SessionSplitAxis, frames: SessionSplitFrames, size: CGSize) -> some View {
        let inset = model.bottomTerminalShown ? CGFloat(bottomHeight) : 0
        let span = axis == .sideBySide ? size.width : size.height - inset
        let usable = Double(max(0, span - SessionSplitFrames.gap))
        let extent = Binding<Double>(
            get: { Double(axis == .sideBySide ? frames.agent.width : frames.agent.height) },
            set: { value in
                model.setSplitFraction(SessionSplitFrames.fraction(forAgentExtent: value, axis: axis,
                                                                   size: size, bottomInset: inset),
                                       for: meta.id)
            })
        let range = SessionPaneLayout.fractionRange
        let handle = DragResizeHandle(axis: axis == .sideBySide ? .vertical : .horizontal,
                                      value: extent,
                                      min: usable * range.lowerBound, max: usable * range.upperBound,
                                      // Side by side the agent is right of the bar, so
                                      // dragging right shrinks it.
                                      invert: axis == .sideBySide, previewOnly: true)
        let hit: CGFloat = 14
        return Group {
            if axis == .sideBySide {
                handle
                    .frame(height: frames.divider.height)
                    .padding(.leading, frames.divider.midX - hit / 2)
            } else {
                handle
                    .frame(width: frames.divider.width)
                    .padding(.top, frames.divider.midY - hit / 2)
            }
        }
    }

    /// Show the agent and its editor at once, or back to tabs. Right-click picks
    /// the axis, or which pane to keep.
    private var splitButton: some View {
        let axis = splitAxis
        let remembered = model.paneLayout(for: meta.id).axis
        return Button {
            model.toggleSplitEditor(meta.id)
        } label: {
            Image(systemName: (axis ?? remembered) == .stacked ? "rectangle.split.1x2" : "rectangle.split.2x1")
                .foregroundStyle(axis != nil ? Color.accentColor : Color.primary)
        }
        .help(axis != nil
              ? "Back to tabs, keeping the focused pane (⌘\\). Right-click for more."
              : "Split the selected tab beside the agent (⌘\\). Right-click to stack instead.")
        .hintTarget { model.toggleSplitEditor(meta.id) }
        .clickCursor()
        .contextMenu {
            Button("Side by Side") { model.splitEditor(meta.id, axis: .sideBySide) }
            Button("Stacked") { model.splitEditor(meta.id, axis: .stacked) }
            if axis != nil {
                Divider()
                Button("Keep Only the Agent") { model.closeSplit(for: meta.id, keeping: .agent) }
                Button("Keep Only the Selected Tab") { model.closeSplit(for: meta.id, keeping: model.editorTabs.activeTab(for: meta.id)) }
            }
        }
    }

    /// Every open in-place editor, mounted for as long as it lives — a hidden one
    /// keeps its surface (rendering suspended, sizing frozen) so switching sessions
    /// or tabs never remounts it blank. Only this session's, with its tab in front
    /// or split beside the agent, is visible.
    @ViewBuilder
    private var editorPanes: some View {
        let panes = model.sessionEditorPanes
        if !panes.isEmpty {
            ZStack {
                ForEach(panes, id: \.entry.id) { pane in
                    let visible = pane.entry.sessionId == meta.id && editorShown
                    Group {
                        if TerminalBackend.shared.useGhostty {
                            GhosttyEphemeral(pty: pane.pty, hidden: !visible,
                                             focusToken: model.editorFocusToken,
                                             onFocused: { if visible { model.editorTabs.select(.editor, for: meta.id) } }, onExit: {})
                        } else {
                            SwiftTermEphemeral(pty: pane.pty, hidden: !visible,
                                               focusToken: model.editorFocusToken,
                                               onFocused: { if visible { model.editorTabs.select(.editor, for: meta.id) } }, onExit: {})
                        }
                    }
                    .background(Color.black)
                    .opacity(visible ? 1 : 0)
                    .allowsHitTesting(visible)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// What a pane with no live pty shows (`SessionPaneState`, juancode-p6tw). A raw
    /// scrollback replay repaints a dead CLI's TUI escapes into a freshly-sized
    /// terminal — garbage — so it's the last resort, reached only once a resume has
    /// been tried and failed. While one is in flight (which opening an exited session
    /// always starts) the loading card holds the pane instead; a kill this run gets the
    /// stopped card (juancode-x46x).
    @ViewBuilder
    private func nonLivePane(_ meta: SessionMeta) -> some View {
        switch model.panePhase(meta.id) {
        case .resuming: SessionLoadingCard(meta: meta)
        case .stopped: SessionStoppedCard(meta: meta)
        case .live, .booting, .replay: SwiftTermReplay(scrollback: model.scrollback(meta.id))
        }
    }

    /// Floating "starting up" hint over a live pane that hasn't painted yet: a fresh
    /// CLI spawn is an empty black rectangle for a second or two before its TUI draws.
    /// Never hit-tests, so the pty keeps focus and typing goes through. The fade is
    /// scoped to this overlay — nothing in the terminal's own layout may animate.
    private var paneBootingHint: some View {
        let phase = model.panePhase(meta.id)
        return Group {
            if phase == .booting {
                SessionBootingHint(meta: meta)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: phase)
    }
}

/// Agent, editor, and shell tabs within a session. Closing a companion stops its pty.
private struct SessionTabStrip: View {
    let agent: String
    let tabs: [SessionPaneTab]
    let active: SessionPaneTab
    let onSelect: (SessionPaneTab) -> Void
    let onCloseEditor: () -> Void
    let onCloseTerminal: (String) -> Void
    let onSplit: (SessionPaneTab, SessionSplitAxis) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                tab(.agent, title: agent, systemImage: "sparkles", shortcut: "⌘1")
                if tabs.contains(.editor) {
                    tab(.editor, title: "nvim", systemImage: "chevron.left.forwardslash.chevron.right",
                        shortcut: "⌘2", closable: true)
                }
                ForEach(Array(tabs.enumerated()), id: \.offset) { index, item in
                    if case .terminal(let id) = item {
                        tab(item, title: "Terminal \(index - (tabs.contains(.editor) ? 1 : 0))",
                            systemImage: "terminal", shortcut: "⌃Tab", closable: true)
                            .contextMenu {
                                Button("Split Side by Side with Selected Tab") { onSplit(.terminal(id), .sideBySide) }
                                    .disabled(active == item)
                                Button("Split Stacked with Selected Tab") { onSplit(.terminal(id), .stacked) }
                                    .disabled(active == item)
                            }
                    }
                }
            }
            .padding(2)
            .background(Color.appHairline(0.06), in: RoundedRectangle(cornerRadius: 7))
        }
        .frame(maxWidth: 420)
        .frame(height: 26)
    }

    private func tab(_ which: SessionPaneTab, title: String, systemImage: String,
                     shortcut: String, closable: Bool = false) -> some View {
        let selected = active == which
        return HStack(spacing: 6) {
            Button { onSelect(which) } label: {
                Label(title, systemImage: systemImage)
                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
            }
            .buttonStyle(.plain)
            .help("Show the \(title) tab (\(shortcut), ⌃Tab to flip)")
            .clickCursor()
            if closable {
                Button {
                    if case .terminal(let id) = which { onCloseTerminal(id) } else { onCloseEditor() }
                } label: {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(which == .editor ? "Close the editor (discards an unsaved buffer)" : "Close terminal and stop its shell")
                .clickCursor()
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(selected ? Color.appHairline(0.14) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .foregroundStyle(selected ? .primary : .secondary)
    }
}

/// A session pair's header (juancode-8rk): the two sessions in pane order, the
/// selected one emphasised, plus flip / swap and a close that keeps the selected one.
private struct SessionPairStrip: View {
    let pair: SessionPair
    let active: String
    let title: (String) -> String
    let onSelect: (String) -> Void
    let onFlip: () -> Void
    let onSwap: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            member(pair.first)
            Button(action: onSwap) {
                Image(systemName: pair.axis == .sideBySide ? "arrow.left.arrow.right" : "arrow.up.arrow.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Swap the two panes")
            .clickCursor()
            member(pair.second)
            Divider().frame(height: 12).padding(.horizontal, 4)
            Button(action: onFlip) {
                Image(systemName: pair.axis == .sideBySide ? "rectangle.split.1x2" : "rectangle.split.2x1")
                    .font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(pair.axis == .sideBySide ? "Stack the two sessions" : "Put the two sessions side by side")
            .clickCursor()
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .help("Back to one pane, keeping \"\(title(active))\"")
            .clickCursor()
        }
        .padding(2)
        .background(Color.appHairline(0.06), in: RoundedRectangle(cornerRadius: 7))
    }

    private func member(_ id: String) -> some View {
        let selected = id == active
        return Button { onSelect(id) } label: {
            Text(title(id))
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 180)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(selected ? Color.appHairline(0.14) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .foregroundStyle(selected ? .primary : .secondary)
        .help(selected ? "Has the keyboard" : "Give \"\(title(id))\" the keyboard")
        .clickCursor()
    }
}

/// Drops a sidebar session row on the open pane to show the two together
/// (juancode-8rk). The zone follows the pointer; the payload, the dragged row's
/// session id, is read once on enter so a project header or text from another app
/// never offers a split, and again on drop.
private struct SessionSplitDropDelegate: DropDelegate {
    let size: CGSize
    let enabled: Bool
    let isSession: @MainActor (String) -> Bool
    @Binding var zone: SessionDropZone?
    let onDrop: @MainActor (String, SessionDropZone) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        enabled && info.hasItemsConforming(to: [.text])
    }

    func dropEntered(info: DropInfo) {
        guard validateDrop(info: info) else { return }
        withAnimation(.easeOut(duration: 0.12)) { zone = SessionDropZone.at(info.location, in: size) }
        // Withdraw the offer once the payload turns out not to be another session. A
        // payload that can't be read until the drop keeps it; the drop re-checks.
        load(info) { id in
            if let id, !isSession(id) { zone = nil }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info), zone != nil else { return DropProposal(operation: .forbidden) }
        let next = SessionDropZone.at(info.location, in: size)
        if next != zone { withAnimation(.easeOut(duration: 0.12)) { zone = next } }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        withAnimation(.easeOut(duration: 0.12)) { zone = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let landed = zone else { return false }
        zone = nil
        load(info) { id in
            guard let id, isSession(id) else { return }
            onDrop(id, landed)
        }
        return true
    }

    private func load(_ info: DropInfo, _ then: @escaping @MainActor (String?) -> Void) {
        guard let provider = info.itemProviders(for: [.text]).first else {
            then(nil)
            return
        }
        _ = provider.loadTransferable(type: String.self) { result in
            let id = try? result.get()
            Task { @MainActor in then(id) }
        }
    }
}

/// The pane for a session whose pty is being brought back (juancode-p6tw): opening an
/// exited session auto-resumes it, and until the fresh pty attaches there is nothing
/// honest to draw — the recorded scrollback is a dead CLI's TUI escapes, which repaint
/// as garbage in a differently-sized terminal. So hold the pane with a spinner instead.
/// Replaced by the live pane the moment the resume lands.
private struct SessionLoadingCard: View {
    let meta: SessionMeta

    var body: some View {
        ZStack {
            Color.black
            VStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text("Resuming session…")
                    .font(.title3)
                Text("\(Providers.spec(for: meta.provider).label) · \(folderName)")
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                Text("Restarting the CLI and replaying this conversation from its transcript.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            .padding(24)
        }
    }

    private var folderName: String {
        URL(fileURLWithPath: meta.effectiveCwd).lastPathComponent
    }
}

/// Sidebar placeholder for a session whose create is still in flight.
private struct PendingSessionRow: View {
    let pending: AppModel.PendingCreate

    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text("New \(Providers.spec(for: pending.provider).label) session")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
        }
        .padding(.vertical, 2)
    }
}

/// The pane for a session whose create hasn't returned: says what is being started
/// so the click visibly landed, until the real session's pane replaces it.
private struct PendingSessionCard: View {
    let pending: AppModel.PendingCreate

    var body: some View {
        ZStack {
            Color.black
            VStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text("Starting \(Providers.spec(for: pending.provider).label)…")
                    .font(.title3)
                Text(URL(fileURLWithPath: pending.cwd).lastPathComponent)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                Text(pending.isolateWorktree
                     ? "Cutting a worktree and launching the CLI."
                     : "Launching the CLI.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(24)
        }
    }
}

/// Floating hint over a live pane whose CLI hasn't drawn its first frame yet — the
/// second or two a fresh `claude`/`codex` spawn spends as an empty black rectangle
/// (juancode-p6tw). A capsule rather than a full-pane cover, so the TUI shows through
/// the instant it paints.
private struct SessionBootingHint: View {
    let meta: SessionMeta

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Starting \(Providers.spec(for: meta.provider).label)…")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.thinMaterial, in: Capsule())
    }
}

/// The pane for a session whose agent was just killed: a black surface stating so,
/// with a one-click resume. Replaces the raw scrollback replay, which repaints a
/// killed CLI's escape sequences into a mismatched grid (juancode-x46x).
private struct SessionStoppedCard: View {
    @Environment(AppModel.self) private var model
    let meta: SessionMeta

    var body: some View {
        ZStack {
            Color.black
            VStack(spacing: 14) {
                Image(systemName: "stop.circle")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.secondary)
                Text("Agent stopped")
                    .font(.title3)
                Text("This session's agent was terminated. Its changes, worktree, and transcript are untouched.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                Button {
                    Task { await model.openPersistedPane(meta.id) }
                } label: {
                    Label("Resume session", systemImage: "play.fill")
                }
                .disabled(model.isActivating(meta.id))
                .clickCursor()
                .help("Restart the CLI and resume this conversation")
            }
            .padding(24)
        }
    }
}

/// An accent rim that flashes on a teleport landing (juancode-vz1). Each `token`
/// bump snaps the rim to full opacity with animations disabled, then fades it out
/// over ~1.5s — the SwiftUI equivalent of orca's remove-class + forced-reflow +
/// re-add, so a bump mid-fade restarts cleanly from full instead of continuing the
/// in-flight fade. Purely decorative: never hit-tests, so clicks fall through to
/// the terminal beneath.
private struct FocusRimFlash: View {
    let token: Int
    @State private var opacity: Double = 0

    var body: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(Color.accentColor, lineWidth: 2.5)
            .shadow(color: Color.accentColor.opacity(0.6), radius: 6)
            .opacity(opacity)
            .allowsHitTesting(false)
            .onChange(of: token) { _, _ in
                var snap = Transaction()
                snap.disablesAnimations = true
                withTransaction(snap) { opacity = 1 }
                withAnimation(.easeOut(duration: 1.5)) { opacity = 0 }
            }
    }
}

struct NewSessionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var provider: ProviderId = .claude
    @State private var cwd: String = Config.defaultCwd
    // New sessions default to accept-all (skip permission prompts); toggle off per session.
    @State private var skipPermissions = true
    // Seeded from the folder's resolved worktree default (its own "+" switch, else
    // the app-wide one in Settings → Sessions) and re-seeded as the folder changes,
    // until the user answers here — after which this sheet's answer stands.
    @State private var isolateWorktree = false
    @State private var worktreeEdited = false
    // Opening prompt, auto-submitted once the CLI is ready (Session.autoSubmit).
    @State private var prompt = ""
    // Fan-out: how many parallel agents (each its own worktree) to spawn with the
    // same prompt. Only meaningful when `isolateWorktree` is on; >1 requires it.
    @State private var agentCount = 1
    @State private var orchestrator = true
    @State private var creating = false
    @State private var showingDirPicker = false
    @State private var agentModel: String?
    @State private var attachments: [URL] = []

    init() {}

    /// Open the full form pre-filled with the quick form's choices ("More options…").
    init(draft: NewSessionDraft) {
        _orchestrator = State(initialValue: draft.orchestrator)
        _provider = State(initialValue: draft.provider)
        _cwd = State(initialValue: draft.cwd)
        _agentModel = State(initialValue: draft.model)
        _prompt = State(initialValue: draft.prompt)
        _attachments = State(initialValue: draft.attachments)
        _isolateWorktree = State(initialValue: draft.worktree)
        _worktreeEdited = State(initialValue: true)
        _skipPermissions = State(initialValue: draft.skipPermissions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Session").font(.title2).bold()
            VStack(alignment: .leading, spacing: 4) {
                Text("Opening prompt").font(.system(size: 13, weight: .semibold))
                TextEditor(text: $prompt)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(height: 64)
                    .padding(4)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.3)))
                if !attachments.isEmpty { AttachmentChips(urls: $attachments) }
                Text("Submitted once the CLI is ready. Leave blank to start idle.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Form {
                Picker("Agent", selection: $provider) {
                    ForEach(ProviderId.pickable, id: \.self) { p in
                        Text(Providers.spec(for: p).label).tag(p)
                    }
                }
                if !AgentModelPicker.models(for: provider).isEmpty {
                    AgentModelPicker(provider: provider, selection: $agentModel).id(provider)
                }
                HStack {
                    TextField("Working directory", text: $cwd)
                    Button("Choose…") { showingDirPicker = true }
                        .clickCursor()
                }
                Toggle("Orchestrator (/o)", isOn: $orchestrator)
                Toggle("Accept all (skip permission prompts)", isOn: $skipPermissions)
                // Disabled for a folder git has answered "not a repo" for: there is
                // nothing to cut a worktree from, and a seeded-on default would fail
                // the spawn rather than start a session.
                Toggle("Isolate in a fresh git worktree", isOn: Binding(
                    get: { isolateWorktree && folderIsGit },
                    set: { isolateWorktree = $0; worktreeEdited = true }))
                    .disabled(!folderIsGit)
                // Fan-out only appears once worktree isolation is on — >1 agent on a
                // shared checkout would collide. Toggling worktree off resets to 1.
                if isolateWorktree, folderIsGit {
                    Stepper(value: $agentCount, in: 1...FanOut.maxAgents) {
                        Text(agentCount == 1
                             ? "Run 1 agent"
                             : "Fan out to \(agentCount) agents (compare results)")
                    }
                }
            }
            .onChange(of: isolateWorktree) { _, on in if !on { agentCount = 1 } }
            .onChange(of: provider) { _, _ in agentModel = nil }
            continueExisting
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).clickCursor()
                Button(startLabel) { start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(creating || cwd.trimmingCharacters(in: .whitespaces).isEmpty)
                    .clickCursor()
            }
        }
        .padding(20)
        .frame(width: 480)
        // SwiftUI's native folder picker — unlike NSOpenPanel.runModal(), it does
        // not spin a nested modal run loop inside the sheet (which deadlocks).
        .fileImporter(isPresented: $showingDirPicker, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                let needsScope = url.startAccessingSecurityScopedResource()
                cwd = url.path
                if needsScope { url.stopAccessingSecurityScopedResource() }
            }
        }
        // Surface resumable CLI conversations for whichever folder is selected,
        // refreshed as the directory changes (juancode-g4c).
        .onAppear {
            model.loadResumableSessions(for: cwd)
            model.loadFolderGitState(cwd)
            if !worktreeEdited { isolateWorktree = model.worktreeDefault(forProject: cwd) }
        }
        .onChange(of: cwd) { _, new in
            model.loadResumableSessions(for: new)
            model.loadFolderGitState(new)
            if !worktreeEdited { isolateWorktree = model.worktreeDefault(forProject: new) }
        }
    }

    /// A `claude --resume`-style list of CLI conversations already started in the
    /// selected folder (in a terminal, or a prior juancode session). Selecting one
    /// adopts + resumes it in juancode rather than starting fresh. Hidden entirely
    /// when the folder has none. (juancode-g4c)
    @ViewBuilder
    private var continueExisting: some View {
        if model.resumableLoading || !model.resumableSessions.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Continue existing").font(.system(size: 13, weight: .semibold))
                    if model.resumableLoading { ProgressView().controlSize(.small) }
                    Spacer()
                }
                if model.resumableSessions.isEmpty, model.resumableLoading {
                    Text("Looking for resumable conversations…")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                } else {
                    Text("Resume a conversation already started in this folder.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(model.resumableSessions) { s in resumableRow(s) }
                        }
                    }
                    .frame(maxHeight: 160)
                }
            }
        }
    }

    @ViewBuilder
    private func resumableRow(_ s: ResumableSession) -> some View {
        Button { adoptResumable(s) } label: {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(s.title).lineLimit(1).font(.system(size: 13))
                    Text("\(Providers.spec(for: s.provider).label) · started \(relativeTime(s.startMs))")
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Image(systemName: "play.circle").font(.system(size: 14)).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4).padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickCursor()
    }

    private func adoptResumable(_ s: ResumableSession) {
        if model.adoptResumable(s, cwd: cwd) != nil { dismiss() }
    }

    /// Whether the selected folder can be worktree-isolated: true until git has
    /// said otherwise, so the control doesn't flicker in while the state loads.
    private var folderIsGit: Bool { model.folderGitState(cwd)?.git != false }

    private var startLabel: String {
        if creating { return "Starting…" }
        return (isolateWorktree && folderIsGit && agentCount > 1) ? "Start \(agentCount) agents" : "Start"
    }

    private func start() {
        guard !creating else { return }
        creating = true
        let initialInput = NewSessionDraft.initialInput(prompt: prompt, attachments: attachments)
        Task {
            let started: Bool
            let isolate = isolateWorktree && folderIsGit
            if isolate, agentCount > 1 {
                let sessions = await model.createFanOut(
                    provider: provider, cwd: cwd, skipPermissions: skipPermissions,
                    count: agentCount, initialInput: initialInput, model: agentModel, titlePrompt: prompt, orchestrator: orchestrator)
                started = !sessions.isEmpty
            } else {
                let session = await model.create(
                    provider: provider, cwd: cwd, skipPermissions: skipPermissions,
                    isolateWorktree: isolate, initialInput: initialInput, select: true, model: agentModel, orchestrator: orchestrator)
                started = session != nil
            }
            creating = false
            if started { dismiss() }
        }
    }
}

/// The "N more · idle and done" disclosure row (juancode-q876 design 1): a chevron in
/// the provider-icon column, the count at the title inset. Hover gives the project
/// header's fill, a filled chevron tile and a pointer; hint mode gives it a letter.
/// Opened, the same row reads "Show less", so neither its letter nor its target moves.
private struct SidebarFoldToggle: View {
    let count: Int
    let opened: Bool
    /// What the count is of: "more" (idle and done) or a chain's "closed".
    var label = "more"
    /// Leading-aligned at this x instead of centred: a chain's "N closed" sits inside its group.
    var indent: CGFloat? = nil
    let toggle: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: toggle) {
            // 11 pt grey centred text, no fill, bar or hairline (design A/B); opened it
            // reads "Hide" on the same line, so the click target never moves.
            (Text("\(count) \(label) · ") + Text(opened ? "Hide" : "Show"))
                .font(.system(size: 11))
                .foregroundStyle(hovering ? SidebarStyle.text : SidebarStyle.textFaint)
                .lineLimit(1)
                .padding(.leading, indent ?? 0)
                .frame(maxWidth: .infinity, alignment: indent == nil ? .center : .leading)
                .frame(height: SidebarStyle.rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hintTarget(toggle)
        .onHover { hovering = $0 }
        .pointerCursor()
        .help(opened ? "Hide these \(count) sessions"
              : label == "older" ? "Load this project's \(count) older sessions"
              : "Show \(count) \(label == "more" ? "idle and done" : label) sessions")
        .accessibilityLabel(opened ? "Hide \(count) \(label)" : "Show \(count) \(label)")
    }
}
