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
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    SessionBackButton()
                    SessionForwardButton()
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    // Three items, and each one owns a whole family: how much is
                    // running (with the list, a kill for each and the global pause),
                    // what wants your attention,
                    // and the utilities. The GitHub queue lives under the Oracles in
                    // the right rail. Everything else moved —
                    // Keep Awake / Recurring Tasks / Kill Port / MCP
                    // status / AI settings into Tools; Open in Editor into the
                    // session-row hover menu; Tracked Issues into the sidebar;
                    // Appearance into the ⌘, Settings window. The Oracle has the
                    // right-edge rail and ⌃Space, so it does not need a slot here too.
                    ChainQuestionsBadge()
                    RunningSessionsBadge()
                    NotificationsBell()
                    TodayToolbarButton()
                    ToolsMenu()
                    PanelNavigationDot()
                }
            }
            // The sidebar list scrolls beneath the unified titlebar. Keep an opaque
            // background so its rows cannot draw under the traffic lights and actions.
            .toolbarBackground(Color(nsColor: .appWindow), for: .windowToolbar)
            .toolbarBackground(.visible, for: .windowToolbar)
    }
}

private struct WindowContent: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @Environment(Shortcuts.self) private var shortcuts
    /// Shown once at launch when the on-disk database failed to open and the app
    /// fell back to an in-memory store (juancode-4zk).
    @State private var showDbRecovery = false
    /// Whether the always-visible Oracle session rail on the right edge is shown.
    /// Shared with the dock header's toggle via the same @AppStorage key.
    @AppStorage("oracle.sessionRail.shown") private var oracleRailShown = true
    /// The rail's width — drag its left edge to adjust; persisted.
    @AppStorage("oracle.sessionRail.width") private var oracleRailWidth: Double = 220
    /// Height of the PR queue under the Oracles in the rail — drag the divider; persisted.

    var body: some View {
        @Bindable var model = model
        @Bindable var oracle = oracle
        // Screen-size-proportional default sidebar width (~20% of the window,
        // capped). `ideal` only applies until the user drags the split divider —
        // macOS autosaves manual column widths, so "manual wins" holds natively.
        let sidebarIdeal = PanelAutoSize.width(window: model.windowWidth,
                                               fraction: 0.20, min: 280, max: 380)
        // Column visibility is bridged through AppModel so ⌃S can toggle the projects
        // sidebar; the native toolbar toggle writes back through the same binding.
        // The split view sits in an HStack with the always-visible Oracle session
        // rail on the right edge; the Oracle chat drawer (an overlay on the split
        // view only) slides in flush against the rail's left edge.
        return HStack(spacing: 0) {
        NavigationSplitView(columnVisibility: Binding(
            get: { model.projectsSidebarVisible ? .all : .detailOnly },
            set: { model.projectsSidebarVisible = $0 != .detailOnly }
        )) {
            SidebarColumn()
                .navigationSplitViewColumnWidth(min: 220, ideal: sidebarIdeal)
        } detail: {
            DetailView()
        }
        // Publish the window content width; drives all auto panel defaults.
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { model.windowWidth = $0 }
        .preferredColorScheme(model.themePreference.colorScheme)
        .background(WindowBackground(color: .appWindow) { model.hostWindow = $0 })
        // Window-scoped key monitor for vim sidebar nav + ⌃H/⌃L pane focus (juancode-vgm).
        .background(PaneNavInstaller(model: model, oracle: oracle, shortcuts: shortcuts).frame(width: 0, height: 0))
        // The file editor opens as a large, resizable floating window over the whole
        // window (not the narrow Changes side panel a sheet was confined near).
        .overlay { EditorHost() }
        // The Oracle helper opens as a docked overlay over the whole window, from the
        // toolbar or ⌃Space (juancode-wjg / juancode-6sw). Mounted LAST so it layers
        // above the editor: opening Oracle over an open editor draws on top of it, and
        // collapsing Oracle reveals the editor underneath. Both are `.overlay`s, so
        // neither reflows the split view beneath — no layout shift on open/close.
        .overlay { OracleDock() }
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
        .sheet(isPresented: $oracle.showingNewOracle) {
            ProviderChooserView(
                title: "New chat",
                caption: "Sessions it starts use the same CLI",
                initial: oracle.oracleProvider,
                onStart: { p in
                    oracle.reveal()
                    oracle.newOracle(provider: p)
                }
            )
        }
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
                do { try await Task.sleep(for: .seconds(5)) } catch { break }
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
        if oracleRailShown {
            // Preview-only drag (like the Oracle drawer's edge): the split view to the
            // left hosts live terminals, and reflowing them at every intermediate width
            // garbles the CLIs' TUIs — commit once on release for a single clean reflow.
            DragResizeHandle(axis: .vertical, value: $oracleRailWidth,
                             min: 170, max: 480, invert: true, previewOnly: true)
            RightRailPanels()
            .frame(width: oracleRailWidth)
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
        window.titlebarAppearsTransparent = true
        onResolve?(window)
    }
}

/// An `NSScrollView` that keeps its scroll wheel events to itself: within bounds it
/// scrolls natively, but once pinned at the top/bottom it swallows the gesture instead
/// of forwarding it up the responder chain to an enclosing scroll view. Nesting a
/// plain SwiftUI `ScrollView` inside the sidebar `List` bubbled overscroll to the List,
/// which yanked the whole sidebar ("pushes content in a weird way"). It also sizes
/// itself: intrinsic height = content height, capped at `maxContentHeight`, so a short
/// folder stays short and a long one scrolls internally.
private final class ContainingScrollView: NSScrollView {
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
private struct ContainedScroll<Content: View>: NSViewRepresentable {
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
}

/// What the sidebar's body search re-runs on: the query, and whether it's on at all.
private struct BodySearchKey: Equatable {
    var query: String
    var on: Bool
}

/// A folder's sessions, mirroring the web `FolderGroup` (groupByFolder).
private struct FolderGroup: Identifiable {
    let cwd: String
    /// Last path segment of the cwd, shown as the header label.
    let name: String
    let sessions: [SessionMeta]
    let running: Int
    /// How deep each dispatched session nests under its dispatcher in this folder.
    var depth: [String: Int] = [:]
    var id: String { cwd }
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
                        Label("Open Today", systemImage: "sun.max")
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
        model.openToday()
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
            Label("Tools", systemImage: "wrench.and.screwdriver")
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
    @State private var bridge = SidebarToolbarBridge()

    var body: some View {
        // `.environment` goes after `.toolbar`: toolbar items are hosted outside the
        // view they hang off, so an environment applied below `.toolbar` never reaches them.
        SidebarView()
            .panelNavigation(.sessions)
            .toolbar {
                ToolbarItem { SidebarActionsMenu() }
            }
            .navigationTitle(Config.windowTitle)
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
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help("Project actions")
        .clickCursor()
    }
}

struct SidebarView: View {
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
    /// Folders expanded past the preview cap into a fixed-height, internally
    /// scrollable box (by cwd). Otherwise only the first `folderPreviewCount` show.
    @State private var expandedFolders: Set<String> = []
    /// The folder header currently under a drag (by cwd), for the drop highlight.
    @State private var dropTarget: String?

    /// How many session rows a folder shows before offering "Load more".
    private let folderPreviewCount = 5
    /// Height the user dragged an expanded folder's session box to; nil until they do.
    @AppStorage("session.folderScroll.userHeight") private var folderScrollUserHeight: Double?
    /// The sidebar's measured height, for the box's window-relative cap.
    @State private var sidebarHeight: Double = 0
    /// Tallest an expanded folder's session box may get: 80% of the sidebar, never
    /// below 500. The box shrinks to fit fewer rows.
    private var folderScrollCap: Double { Swift.max(500, sidebarHeight * 0.8) }
    private var folderScrollMaxHeight: Double {
        Swift.min(folderScrollUserHeight ?? folderScrollCap, folderScrollCap)
    }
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
        let nonOracle = model.sidebarUniverse.filter { $0.cwd != OraclePaths.controlDir }
        let inWorkspace = nonOracle.filter { Config.isUnderWorkspaceRoot($0.cwd) }
        return (showArchived ? inWorkspace : inWorkspace.filter { !$0.archived }).count
    }

    /// Sessions currently shown after the filter is applied.
    private func filteredVisibleCount(_ groups: [FolderGroup]) -> Int {
        groups.reduce(0) { $0 + $1.sessions.count }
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
        !filterActive && collapsedFolders.contains(cwd)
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
    private func makeGroups(tallyFacets: Bool) -> SidebarContent {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        // Own sessions + discovered terminal sessions, grouped by project together.
        // Hide the pinned Oracle agent session — it's reachable from the Oracle dock,
        // not the per-project sidebar (juancode-wjg).
        let nonOracle = model.sidebarUniverse.filter { $0.cwd != OraclePaths.controlDir }
        // Only show folders that live under the workspace root (~/workdir); sessions
        // discovered elsewhere on disk are noise. Worktrees of in-workspace repos sit
        // in sibling `<repo>-worktrees/…` dirs, still under the root, so they survive.
        let inWorkspace = nonOracle.filter { Config.isUnderWorkspaceRoot($0.cwd) }
        let visible = showArchived ? inWorkspace : inWorkspace.filter { !$0.archived }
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
        var byCwd = Dictionary(grouping: filtered, by: {
            model.worktreeRepoRoots[$0.cwd] ?? projectCwd(for: $0.cwd)
        })
        // A first session in a folder the sidebar has no section for yet still needs
        // somewhere for its placeholder row to sit.
        for p in model.pendingCreates {
            let key = model.worktreeRepoRoots[p.cwd] ?? projectCwd(for: p.cwd)
            if byCwd[key] == nil { byCwd[key] = [] }
        }
        // Projects the user removed from the sidebar drop out here — the folder and
        // its rows, not the sessions themselves (restorable from the footer below).
        let groups = byCwd.filter { !model.isProjectHidden($0.key) }.map { cwd, sessions -> FolderGroup in
            let sorted = sessions.sorted { sessionPinnedPrecedes($0, $1, pinned: model.pinnedSessions) }
            // Nested dispatches sit right under their dispatcher (juancode-cmew).
            let nested = DispatchTree.nest(sorted, id: \.id,
                                           parent: { $0.kind == .agent ? $0.parentSessionId : nil })
            let ordered = nested.map(\.item)
            return FolderGroup(
                cwd: cwd,
                name: (cwd as NSString).lastPathComponent.isEmpty ? cwd : (cwd as NSString).lastPathComponent,
                sessions: ordered,
                running: ordered.filter { model.isLive($0.id) }.count,
                depth: Dictionary(nested.filter { $0.depth > 0 }.map { ($0.item.id, $0.depth) },
                                  uniquingKeysWith: { a, _ in a }))
        }
        .sorted { a, b in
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
        return SidebarContent(groups: groups, facetCounts: counts)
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
            if g.sessions.isEmpty {
                var h = Hasher()
                h.combine(g.cwd)
                acc ^= h.finalize()
                continue
            }
            for s in g.sessions {
                var h = Hasher()
                h.combine(g.cwd) // so moving a session between folders still animates
                h.combine(s.id)
                h.combine(model.isLive(s.id))
                acc ^= h.finalize()
            }
        }
        return acc
    }

    /// Collapse any folder we haven't seen before, so projects are minimized by
    /// default. Already-seen folders keep whatever expand/collapse state the user set.
    ///
    /// The mutation is deferred one main-actor turn: both callers fire while the
    /// sidebar List's backing NSTableView is mid-update (`onAppear` runs during the
    /// table's initial row pass, `onChange` inside the same view-update transaction),
    /// and collapsing restructures the list — mutating synchronously there makes the
    /// table apply row removals reentrantly ("reentrant operation in its NSTableView
    /// delegate").
    private func collapseNewFolders(_ cwds: [String]) {
        let new = cwds.filter { !seenFolders.contains($0) }
        guard !new.isEmpty else { return }
        Task { @MainActor in
            seenFolders.formUnion(new)
            collapsedFolders.formUnion(new)
            revealSelection()
        }
    }

    /// Expand the project holding the selected session (and open its clipped preview
    /// if the row is past the cap), so the session you are in is always on screen —
    /// at launch, and when the selection jumps from the palette or a notification.
    /// Deferred by the callers for the same NSTableView reentrancy reason as above.
    private func revealSelection() {
        guard let sel = model.selection else { return }
        let groups = makeGroups(tallyFacets: false).groups
        guard let group = groups.first(where: { $0.sessions.contains { $0.id == sel } })
        else { return }
        collapsedFolders.remove(group.cwd)
        if !previewSessions(group).contains(where: { $0.id == sel }) {
            expandedFolders.insert(group.cwd)
        }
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

    /// Fold closed sessions beyond the preview; always keep live sessions visible.
    private func previewSessions(_ group: FolderGroup) -> [SessionMeta] {
        let s = group.sessions
        guard !filterActive, s.count > folderPreviewCount else { return s }
        return s.enumerated()
            .filter {
                foldedPreviewKeeps(index: $0.offset, limit: folderPreviewCount,
                                   live: model.isLive($0.element.id) || model.isPinned($0.element.id)
                                       || model.sessionPair(for: $0.element.id) != nil)
            }
            .map(\.element)
    }

    /// Selectable session IDs in on-screen order (folders flattened, collapsed folders
    /// and clipped previews respected, externals excluded) — what j/k steps through.
    /// Published into `model.navOrder` so the keyboard monitor can move the selection.
    private func visibleOrderedIDs(from groups: [FolderGroup]) -> [String] {
        var ids: [String] = []
        for group in groups where !isCollapsed(group.cwd) {
            let shown = expandedFolders.contains(group.cwd)
                ? group.sessions : previewSessions(group)
            for meta in shown where !model.isExternal(meta.id) { ids.append(meta.id) }
        }
        return ids
    }

    private func navigationRows(_ groups: [FolderGroup]) -> [PanelNavigationRow] {
        var rows: [PanelNavigationRow] = []
        for group in groups {
            let folderID = "folder:" + group.cwd
            rows.append(PanelNavigationRow(id: folderID, actions: [
                PanelRowAction(id: "new", label: "New Session (n)", perform: {
                    model.createInFolder(provider: group.sessions.first?.provider ?? .codex, cwd: group.cwd)
                }),
                PanelRowAction(id: "editor", label: "Open Editor (⌘⇧E)", perform: {
                    if let meta = group.sessions.first(where: { !model.isExternal($0.id) }) {
                        model.openEditorSession(meta.id, file: ".", root: group.cwd)
                    }
                })
            ],
                isInitial: isCollapsed(group.cwd) && group.sessions.contains { $0.id == model.selection },
                open: { toggleFolder(group.cwd) }))
            guard !isCollapsed(group.cwd) else { continue }
            let shown = expandedFolders.contains(group.cwd) ? group.sessions : previewSessions(group)
            for meta in shown where !model.isExternal(meta.id) {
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
                rows.append(PanelNavigationRow(id: meta.id, actions: actions, isInitial: model.selection == meta.id,
                                               open: { model.selectSidebarSession(meta.id); model.focusTerminal() }))
            }
            if previewSessions(group).count < group.sessions.count {
                rows.append(PanelNavigationRow(id: "fold:" + group.cwd, open: {
                    if expandedFolders.contains(group.cwd) { expandedFolders.remove(group.cwd) }
                    else { expandedFolders.insert(group.cwd) }
                }))
            }
        }
        return rows
    }

    private func toggleFolder(_ cwd: String) {
        withAnimation(.easeOut(duration: 0.18)) {
            if collapsedFolders.contains(cwd) { collapsedFolders.remove(cwd) }
            else { collapsedFolders.insert(cwd) }
        }
    }

    var body: some View {
        @Bindable var model = model
        // Derive the grouped/sorted list once per body eval and thread it through
        // every consumer below, instead of re-running the filter/group/sort on each
        // reference (juancode-5qw.8).
        let content = makeGroups(tallyFacets: showingFilters)
        let groups = content.groups
        let visibleIDs = visibleOrderedIDs(from: groups)
        return VStack(spacing: 0) {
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
                get: { model.showingGitHub || model.showingBeads || model.showingToday || model.showingDiffReview || model.chainView != nil || !multiSelected.isEmpty ? nil : model.selection },
                set: { newValue in
                    guard let newValue else { return }
                    // ⇧-click selects the row for a bulk action instead of opening it.
                    if NSEvent.modifierFlags.contains(.shift) { toggleMultiSelected(newValue); return }
                    multiSelected = []
                    if model.showingGitHub { model.showingGitHub = false }
                    model.selectSidebarSession(newValue)
                }
            )) {
                // Flat rows, not a Section per project: the sidebar style puts a gap
                // above every section header.
                ForEach(groups) { group in
                        FolderHeader(group: group, collapsed: isCollapsed(group.cwd)) {
                            toggleFolder(group.cwd)
                        }
                        .id("folder:" + group.cwd)
                        .panelRowFocus(.sessions, id: "folder:" + group.cwd)
                        // Hairline between projects, so adjacent headers don't run together.
                        .overlay(alignment: .top) {
                            if group.cwd != groups.first?.cwd {
                                Rectangle().fill(Color.appHairline(0.12)).frame(height: 1)
                            }
                        }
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
                        ForEach(Array(pendingCreates(in: group).enumerated()), id: \.element.id) { index, p in
                            PendingSessionRow(pending: p)
                                .modifier(SidebarRowChrome(divider: index > 0, selected: nil))
                                .modifier(SidebarListRow())
                                .tag(p.id)
                        }
                        if !isCollapsed(group.cwd) {
                            sessionList(group, dividerFirst: !pendingCreates(in: group).isEmpty)
                        }
                }
                if groups.isEmpty {
                    Text(query.isEmpty ? "No sessions yet." : "No matching sessions.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                trackedIssuesSection
            }
            .panelNavigationRows(navigationRows(groups))
            .panelNavigationScroll(.sessions, proxy: proxy)
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .modifier(FloatingScrollIndicator())
            // Animate structural changes while creation order stays fixed.
            .animation(.easeInOut(duration: 0.28), value: structureKey(groups))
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
            // Minimize projects by default: collapse each folder the first time it
            // appears, then leave the user's manual toggles alone (juancode).
            .onChange(of: groups.map(\.cwd)) { _, cwds in collapseNewFolders(cwds) }
            .onAppear { collapseNewFolders(groups.map(\.cwd)) }
            // Keep the moved selection on-screen (g/G can jump far).
            .onChange(of: model.selection) { _, sel in
                guard let sel else { return }
                // Deferred: a click-driven change arrives via the table's own
                // selection-did-change delegate, and scrolling the same table
                // while that callback is on the stack is a reentrant operation.
                Task { @MainActor in
                    revealSelection()
                    withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(sel, anchor: .center) }
                }
            }
            }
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
        .background(Color.appSurface)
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
            Button("Delete Session", role: .destructive) {
                model.delete(meta.id)
                confirmingClose = nil
            }
        } message: { meta in
            Text(closeWarning(meta))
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
        .onGeometryChange(for: Double.self) { $0.size.height.rounded() } action: { sidebarHeight = $0 }
        .perfTrackBody()
    }

    private func pendingCreates(in group: FolderGroup) -> [AppModel.PendingCreate] {
        model.pendingCreates.filter {
            (model.worktreeRepoRoots[$0.cwd] ?? projectCwd(for: $0.cwd)) == group.cwd
        }
    }

    /// A folder's session rows: all of them if ≤ the preview cap; otherwise a preview
    /// with a "Load more" affordance, and once expanded a fixed-height box that scrolls
    /// internally so the sidebar doesn't grow. The preview always carries every active
    /// (live) session, wherever it sorts — see `previewSessions`.
    @ViewBuilder
    private func sessionList(_ group: FolderGroup, dividerFirst: Bool) -> some View {
        let sessions = group.sessions
        let shown = previewSessions(group)
        if shown.count == sessions.count {
            ForEach(Array(sessions.enumerated()), id: \.element.id) { index, meta in
                nativeRow(meta, in: group, divider: dividerFirst || index > 0)
            }
        } else if expandedFolders.contains(group.cwd) {
            scrollBox(group, dividerFirst: dividerFirst)
        } else {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, meta in
                nativeRow(meta, in: group, divider: dividerFirst || index > 0)
            }
            foldButton("Load more (\(sessions.count - shown.count))", systemImage: "chevron.down.circle") {
                _ = expandedFolders.insert(group.cwd)
            }
            .id("fold:" + group.cwd).panelRowFocus(.sessions, id: "fold:" + group.cwd)
            .modifier(SidebarListRow())
            .selectionDisabled()
        }
    }

    /// "Load more" / "Show less": centered, and the same height in both places so
    /// swapping one for the other doesn't move what's around it.
    private func foldButton(_ title: String, systemImage: String,
                            action: @escaping () -> Void) -> some View {
        Button { withAnimation(.easeOut(duration: 0.18)) { action() } } label: {
            Label(title, systemImage: systemImage)
                .font(.system(size: 12))
                .frame(maxWidth: .infinity)
                .padding(.vertical, SidebarRowChrome.vertical)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .pointerCursor()
    }

    /// All of a folder's sessions inside a height-capped, internally scrolling box.
    /// Taps set selection by hand; the shared drag modifier handles splits and
    /// session drops for splitting, just like ordinary rows.
    @ViewBuilder
    private func scrollBox(_ group: FolderGroup, dividerFirst: Bool) -> some View {
        let sessions = group.sessions
        let cwd = group.cwd
        VStack(spacing: 0) {
            ContainedScroll(maxHeight: CGFloat(folderScrollMaxHeight)) {
                VStack(spacing: 0) {
                    ForEach(Array(sessions.enumerated()), id: \.element.id) { index, meta in
                        scrollRow(meta, in: group, divider: dividerFirst || index > 0)
                    }
                }
            }
            // Drag the divider down to grow the box / up to shrink it (persisted).
            DragResizeHandle(axis: .horizontal,
                             value: Binding(get: { folderScrollMaxHeight },
                                            set: { folderScrollUserHeight = $0 }),
                             min: 120, max: folderScrollCap, invert: false)
            foldButton("Show less", systemImage: "chevron.up.circle") {
                _ = expandedFolders.remove(cwd)
            }
            .id("fold:" + cwd).panelRowFocus(.sessions, id: "fold:" + cwd)
        }
        .modifier(SidebarListRow())
        .selectionDisabled()
    }

    /// A row rendered as a native List cell (selection + keyboard nav via `.tag`).
    @ViewBuilder
    private func nativeRow(_ meta: SessionMeta, in group: FolderGroup, divider: Bool) -> some View {
        let external = model.isExternal(meta.id)
        sessionRow(meta, external: external, depth: group.depth[meta.id] ?? 0)
            .modifier(SessionSidebarDrag(meta: meta, enabled: !external && meta.kind != .editor, model: model))
            .modifier(SidebarRowChrome(divider: divider,
                                       selected: external ? nil : isRowSelected(meta.id),
                                       session: meta))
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
    private func scrollRow(_ meta: SessionMeta, in group: FolderGroup, divider: Bool) -> some View {
        let external = model.isExternal(meta.id)
        sessionRow(meta, external: external, depth: group.depth[meta.id] ?? 0)
            .modifier(SessionSidebarDrag(meta: meta, enabled: !external && meta.kind != .editor, model: model))
            .modifier(SidebarRowChrome(divider: divider,
                                       selected: external ? nil : isRowSelected(meta.id),
                                       session: meta))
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
    private func sessionRow(_ meta: SessionMeta, external: Bool, depth: Int = 0) -> some View {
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
                           menu: { AnyView(rowContextMenu(meta)) })
        }
        // A dispatched child: indented under its dispatcher, with a guide line.
        .padding(.leading, CGFloat(min(depth, 4)) * 12)
        .overlay(alignment: .leading) {
            if depth > 0 {
                Rectangle().fill(Color.secondary.opacity(0.35)).frame(width: 1)
                    .padding(.leading, CGFloat(min(depth, 4)) * 12 - 6)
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

    /// Whether a row paints as selected: the bulk selection while one exists, else
    /// the opened session.
    private func isRowSelected(_ id: String) -> Bool {
        multiSelected.isEmpty ? model.selection == id : multiSelected.contains(id)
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

    /// What closing this session actually discards, spelled out in the confirm alert.
    private func closeWarning(_ meta: SessionMeta) -> String {
        var parts: [String] = []
        if model.isLive(meta.id) { parts.append("terminate its running agent") }
        parts.append("delete the session and its scrollback")
        if meta.worktreePath != nil { parts.append("remove its worktree") }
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
/// Padding, divider and selection shared by every sidebar session row, in the List
/// and in a folder's scroll box alike, so expanding a folder moves nothing.
private struct SidebarRowChrome: ViewModifier {
    static let leading: CGFloat = 6
    static let trailing: CGFloat = 16
    static let vertical: CGFloat = 6

    @Environment(AppModel.self) private var model

    let divider: Bool
    /// Nil for a row that can't be selected: no hover or selection fill.
    let selected: Bool?
    var session: SessionMeta? = nil

    func body(content: Content) -> some View {
        let row = content
            .padding(.leading, Self.leading)
            .padding(.trailing, Self.trailing)
            .padding(.vertical, Self.vertical)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        Group {
            if let selected { row.modifier(SelectableRowBackground(selected: selected)) } else { row }
        }
        .overlay(alignment: .leading) {
            if let session {
                let live = model.isLive(session.id)
                let activity = model.activityBox(session.id)?.activity
                let unread = model.unreadSessions.contains(session.id)
                let unseenDone = model.unseenCompletions.contains(session.id)
                let activating = model.isActivating(session.id)
                AgentWorkRail(
                    working: session.kind == .agent && live && activity == .busy && !activating,
                    tint: SessionStatusAppearance.color(live: live, activity: activity, unread: unread,
                                                 unseenDone: unseenDone, activating: activating))
                    .frame(width: 3)
                    .help(SessionStatusAppearance.help(live: live, activity: activity, unread: unread,
                                                unseenDone: unseenDone, activating: activating))
                    .accessibilityLabel(SessionStatusAppearance.help(live: live, activity: activity, unread: unread,
                                                              unseenDone: unseenDone, activating: activating))
            }
        }
        .overlay(alignment: .top) {
            if divider {
                Rectangle().fill(Color.appDivider).frame(height: 1)
                    .padding(.leading, Self.leading)
                    .padding(.trailing, Self.trailing)
            }
        }
    }
}

/// Puts a row edge to edge in the sidebar List, which pads every row by
/// `listInset` per side even with zero row insets (measured), and hides the native
/// separator: `SidebarRowChrome` draws its own.
private struct SidebarListRow: ViewModifier {
    static let listInset: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, -Self.listInset)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
    }
}

private struct SessionRowHost: View {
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
    /// The hover ellipsis menu's content (the context menu's items).
    let menu: () -> AnyView

    /// What this row's hover ▶ would run, nil when the project has nothing set for
    /// this session's checkout.
    private var runCommand: String? { model.runCommand(forSession: meta) }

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
                .padding(.leading, 22)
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
                   programStatus: model.core.programStatus(meta.id),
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
                   unread: model.unreadSessions.contains(meta.id),
                   unseenDone: model.unseenCompletions.contains(meta.id),
                   atRisk: !external && model.workAtRisk(forSession: meta) != nil,
                   worktreeBranch: meta.worktreePath != nil ? model.folderGitState(meta.cwd)?.branch : nil,
                   changeBadge: external ? nil : model.changeBadge(meta.id),
                   prStat: external ? nil : model.prDiffCounts(forSession: meta),
                   onOpenChanges: external ? nil : { model.openChanges(for: meta.id) },
                   onResume: external ? { model.importExternalSession(meta.id) } : nil,
                   onOpenTrackedPr: external ? nil : { model.openGitHubForTrackedPr($0) },
                   onOpenBranchPr: external ? nil : { model.openGitHubForSession(meta) },
                   menuContent: external ? nil : menu,
                   pinned: !external && model.isPinned(meta.id),
                   onTogglePin: external ? nil : { model.togglePinned(meta.id) },
                   onRun: external || runCommand == nil ? nil : { model.runInSession(meta) },
                   runHelp: runCommand.map {
                       "Run `\($0)` in \(URL(fileURLWithPath: meta.cwd).lastPathComponent)"
                   } ?? "",
                   onKill: external || !model.isLive(meta.id) ? nil : { model.killSession(meta.id) },
                   tiltRuntime: external ? nil : model.tiltRuntime,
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
    let toggle: () -> Void
    @State private var showingAgentPicker = false
    @State private var showingProjectMenu = false
    @State private var showingRunEditor = false
    @State private var plusHovering = false
    @State private var runHovering = false
    @State private var beadsHovering = false
    @State private var menuHovering = false
    @State private var headerHovering = false

    /// Folder tooltip: full path, plus the per-project spend rollup when known so
    /// the cost stays discoverable without crowding the header (juancode-341).
    private var folderHelp: String {
        guard let cost = folderCost else { return group.cwd }
        return "\(group.cwd)\n\(cost) estimated across this project"
    }

    /// Sessions in this project with a pending turn-end notification.
    private var unreadCount: Int {
        group.sessions.filter { model.unreadSessions.contains($0.id) }.count
    }

    /// Sessions here carrying a colour the "Mark Read" item would clear: an unread
    /// dot, an unseen done check, or a work-at-risk notice.
    private var clearableCount: Int {
        model.unreadOrNoticed(sessionIds: group.sessions.map(\.id))
    }

    /// Own sessions we can close in bulk. Discovered/external sessions aren't ours
    /// to delete (their row only offers "Resume"), so they're excluded.
    private var closableSessions: [SessionMeta] {
        group.sessions.filter { !model.isExternal($0.id) }
    }

    private var closeAllLabel: String {
        "Close all \(closableSessions.count) session\(closableSessions.count == 1 ? "" : "s")"
    }

    /// Per-project spend rollup (juancode-qoc): summed estimated cost across this
    /// folder's sessions, as a short "$0.42" — nil when no session reports a cost.
    private var folderCost: String? {
        SessionUsageFormat.cost(group.sessions.aggregateUsage()?.costUsd)
    }

    /// Whether this folder has a bd tracker, so the header offers its board.
    private var hasBeads: Bool { model.beads(group.cwd)?.available == true }

    /// Header buttons are drawn only while wanted; see the line-1 overlay.
    private var showsActions: Bool {
        HintController.shared.isActive || headerHovering || showingAgentPicker || showingProjectMenu
            || showingRunEditor
            || model.panelNavigation.isFocused(.sessions, row: "folder:" + group.cwd)
    }

    /// Whether the metadata line has any signal. Keeps an idle folder a single line.
    private var showsMeta: Bool {
        group.running > 0 || unreadCount > 0
    }

    var body: some View {
        // Two-line layout (juancode-…): name gets its own line so it no longer
        // truncates behind the badge cluster; all counts drop to a second line.
        VStack(alignment: .leading, spacing: 5) {
            // Line 1: collapse toggle (chevron + name, full-width clickable) + the
            // per-folder "+" agent menu.
            HStack(spacing: 6) {
                Button(action: toggle) {
                    HStack(spacing: 10) {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10, alignment: .leading)
                        Text(group.name)
                            .font(.system(size: 15, weight: .semibold))
                            // Explicit primary: section-header text otherwise renders
                            // in the dimmed secondary gray, which read as disabled.
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .help(folderHelp)
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .hintTarget(toggle)
                // Hover lights the whole bar (below), not a rounded chip on the name.
                .pointerCursor()
                TiltRuntimeBadge(monitor: model.tiltRuntime, path: group.cwd, project: true)
            }
            // The buttons float over the name's trailing end on hover (and keyboard
            // focus, or while one of their popovers is open) so at rest the name gets
            // the full width — the session rows' hover chip, same reasoning.
            .overlay(alignment: .trailing) {
                if showsActions {
                    HStack(spacing: 6) {
                        // A popover (not a native Menu) so each agent option is a real SwiftUI
                        // button: it gets the pointing-hand cursor + hover highlight, and clicks
                        // register reliably (native menu rows did neither).
                        Button {
                            // Re-ask for the folder's git state as the popover opens: the
                            // "New worktree" switch below is drawn from it, and the answer
                            // this header got on appear may be missing (the core was busy,
                            // or still starting). Coalesced and rate-limited in the model.
                            model.loadFolderGitState(group.cwd)
                            showingAgentPicker = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 12, weight: .medium))
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(Color.appHairline(plusHovering ? 0.14 : 0)))
                        }
                        .buttonStyle(.plain)
                        .help("New session in \(group.cwd)")
                        .hintTarget {
                            model.loadFolderGitState(group.cwd)
                            showingAgentPicker = true
                        }
                        .clickCursor()
                        .onHover { plusHovering = $0 }
                        .popover(isPresented: $showingAgentPicker, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 2) {
                                // Shown unless git has answered "not a repo": while the state is
                                // still loading, hiding the worktree half would look like the
                                // folder has no worktree choice at all.
                                if model.folderGitState(group.cwd)?.git != false {
                                    // Per-project worktree default. The rows below each say where
                                    // they start, so this only decides what ⌘N does. Persisted per
                                    // project, falling back to Settings → Sessions.
                                    Toggle(isOn: Binding(
                                        get: { model.worktreeDefault(forProject: group.cwd) },
                                        set: { model.setWorktreeDefault($0, forProject: group.cwd) }
                                    )) {
                                        Text("⌘N on new worktree")
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .toggleStyle(.switch)
                                    .controlSize(.mini)
                                    .help("⌘N from a session here starts on a fresh git worktree")
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    Divider().padding(.vertical, 2)
                                    splitAgentRows
                                } else {
                                    agentRows(worktree: false)
                                }
                            }
                            .frame(width: Self.pickerWidth)
                            .padding(4)
                            .fixesPopoverFirstClick()
                        }
                        // The project's run command, in the main checkout. Unset, it opens the
                        // editor instead, so the button is how you discover the feature.
                        Button {
                            if model.runCommands(forProject: group.cwd).main != nil {
                                model.runProject(group.cwd)
                            } else {
                                showingRunEditor = true
                            }
                        } label: {
                            Image(systemName: "play.fill")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(model.runCommands(forProject: group.cwd).main == nil
                                                 ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(Color.appHairline(runHovering ? 0.14 : 0)))
                        }
                        .buttonStyle(.plain)
                        .help(model.runCommands(forProject: group.cwd).main.map {
                            "Run `\($0)` in \(group.name) (edit it in the … menu)"
                        } ?? "Set a run command for \(group.name)")
                        .hintTarget {
                            if model.runCommands(forProject: group.cwd).main != nil {
                                model.runProject(group.cwd)
                            } else {
                                showingRunEditor = true
                            }
                        }
                        .clickCursor()
                        .onHover { runHovering = $0 }
                        .popover(isPresented: $showingRunEditor, arrowEdge: .bottom) {
                            RunCommandEditor(project: group.cwd) { showingRunEditor = false }
                        }
                        // The project's Beads board; PRs live in the global GitHub view.
                        // Always among the hover buttons, so every header offers the same set.
                        Button { model.openBeads(project: group.cwd) } label: {
                            Image(systemName: "checklist")
                                .font(.system(size: 12, weight: .medium))
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(Color.appHairline(beadsHovering ? 0.14 : 0)))
                        }
                        .buttonStyle(.plain)
                        .help(hasBeads ? "Beads board for \(group.name)"
                                       : "Beads board (no tracker in \(group.name) yet)")
                        .hintTarget { model.openBeads(project: group.cwd) }
                        .clickCursor()
                        .onHover { beadsHovering = $0 }
                        // Per-project overflow menu. A popover of plain buttons for the same
                        // reason the agent picker is one: native Menu rows get neither the
                        // pointing-hand cursor nor a reliable first click here.
                        Button { showingProjectMenu = true } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 12, weight: .medium))
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(Color.appHairline(menuHovering ? 0.14 : 0)))
                        }
                        .buttonStyle(.plain)
                        .help("More actions for \(group.name)")
                        .hintTarget { showingProjectMenu = true }
                        .clickCursor()
                        .onHover { menuHovering = $0 }
                        .popover(isPresented: $showingProjectMenu, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 2) {
                                Button {
                                    showingProjectMenu = false
                                    // One popover at a time: open the editor once this one is gone.
                                    DispatchQueue.main.async { showingRunEditor = true }
                                } label: {
                                    Text(model.runCommands(forProject: group.cwd).isEmpty
                                         ? "Set run commands…" : "Edit run commands…")
                                        .foregroundStyle(.primary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("The command the ▶ buttons run, on the project and on each session")
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .clickCursor()
                                if !closableSessions.isEmpty {
                                    Button {
                                        model.closeSessions(closableSessions.map(\.id))
                                        showingProjectMenu = false
                                    } label: {
                                        Text(closeAllLabel)
                                            .foregroundStyle(.red)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .help("Close every session juancode owns in this project")
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .clickCursor()
                                }
                                Button {
                                    model.hideProject(group.cwd)
                                    showingProjectMenu = false
                                } label: {
                                    Text("Remove project")
                                        .foregroundStyle(.primary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("Hide this project from the sidebar — its sessions keep running")
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .clickCursor()
                            }
                            .frame(minWidth: 200)
                            .padding(4)
                            .fixesPopoverFirstClick()
                        }
                    }
                    .padding(.leading, 6)
                    .background(headerHovering ? Color.appHairline(0.08) : .clear)
                    .background(Color.appBand)
                }
            }
            // Line 2: quiet metadata cluster — a single 10pt style, semantic color only
            // where it's a signal. Only rendered when something is present.
            if showsMeta {
                HStack(spacing: 8) {
                    // Current branch on the main checkout — the project-level "where am
                    // I" signal. Leads the line; hidden on a detached HEAD / non-git dir.
                    if let branch = model.folderGitState(group.cwd)?.branch {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.triangle.branch").font(.system(size: 9))
                            Text(branch)
                                .font(.system(size: 10, weight: .medium).monospaced())
                                .lineLimit(1)
                        }
                        .foregroundStyle(.secondary)
                        .help("Current branch on the main checkout")
                    }
                    // Running: a green dot + count. No "running" copy — in context the
                    // green dot is the signal.
                    if group.running > 0 {
                        HStack(spacing: 3) {
                            Circle().fill(Color.green).frame(width: 6, height: 6)
                            Text("\(group.running)")
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.green)
                        }
                        .help("\(group.running) running session(s)")
                    }
                    // Unread roll-up: a red dot + count when any session in this project
                    // has a pending turn-end notification, so a collapsed folder still
                    // signals "something here wants you".
                    if unreadCount > 0 {
                        HStack(spacing: 3) {
                            Circle().fill(Color.red).frame(width: 6, height: 6)
                            Text("\(unreadCount)")
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.red)
                        }
                        .help("\(unreadCount) session(s) here with unread activity")
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        // Full-width project bar: a band a step off the surface, edge to edge.
        // Trailing is wider so the badge cluster clears the overlay scrollbar.
        .padding(.leading, SidebarRowChrome.leading)
        .padding(.trailing, SidebarRowChrome.trailing + 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(headerHovering ? Color.appHairline(0.08) : Color.appBand)
        .onHover { headerHovering = $0 }
        .animation(.easeOut(duration: 0.10), value: headerHovering)
        // `.listRowInsets(EdgeInsets())` (at the call site) removes the row's own
        // insets, but the sidebar list style still pads row content 16pt per side
        // for its rounded-selection look. Negative padding outside the fill
        // stretches it to the true sidebar edges.
        .padding(.horizontal, -SidebarListRow.listInset)
        .contextMenu {
            // A day of background sessions leaves this project painted in unread
            // dots, done checks and at-risk notices — one click puts it back to
            // neutral so the next colour means something (juancode).
            if clearableCount > 0 {
                Button("Mark Read (\(clearableCount))") {
                    model.markRead(sessionIds: group.sessions.map(\.id))
                }
            }
            if !closableSessions.isEmpty {
                Button(closeAllLabel, role: .destructive) {
                    model.closeSessions(closableSessions.map(\.id))
                }
            }
            Button("Remove project") { model.hideProject(group.cwd) }
        }
        .accessibilityAction(named: "New session") {
            model.loadFolderGitState(group.cwd)
            showingAgentPicker = true
        }
        .accessibilityAction(named: "Run") {
            if model.runCommands(forProject: group.cwd).main != nil { model.runProject(group.cwd) }
            else { showingRunEditor = true }
        }
        .accessibilityAction(named: "Beads board") { model.openBeads(project: group.cwd) }
        .accessibilityAction(named: "More actions") { showingProjectMenu = true }
        .onAppear { model.loadBeads(group.cwd); model.loadFolderGitState(group.cwd) }
    }

    private static let pickerWidth: CGFloat = 240
    /// The current-branch end of a split row: a fifth of the popover.
    private static let currentBranchWidth: CGFloat = pickerWidth * 0.2

    /// One row per agent: the row starts it on a new worktree, its right fifth on
    /// the folder's current branch.
    @ViewBuilder
    private var splitAgentRows: some View {
        let branch = model.folderGitState(group.cwd)?.branch
        ForEach(ProviderId.allCases, id: \.self) { p in
            SplitAgentRow(
                provider: p,
                label: Providers.spec(for: p).label,
                currentHelp: "\(Providers.spec(for: p).label) on "
                    + (branch.map { "the current branch (\($0))" } ?? "the current branch"),
                currentWidth: Self.currentBranchWidth,
                onWorktree: { startAgent(p, worktree: true) },
                onCurrent: { startAgent(p, worktree: false) })
        }
    }

    private func startAgent(_ p: ProviderId, worktree: Bool) {
        model.createInFolder(provider: p, cwd: group.cwd, isolateWorktree: worktree)
        showingAgentPicker = false
    }

    private func agentRows(worktree: Bool) -> some View {
        ForEach(ProviderId.allCases, id: \.self) { p in
            Button {
                startAgent(p, worktree: worktree)
            } label: {
                HStack(spacing: 8) {
                    ProviderIcon(provider: p, size: 13, tint: .primary)
                    Text(Providers.spec(for: p).label)
                }
                    // Explicit primary: a plain button's label paints in the
                    // inactive-control gray whenever the popover panel isn't key,
                    // which read as "these options are disabled".
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .clickCursor()
        }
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

/// An agent row in the "+" picker split in two: most of it starts the agent on a
/// new worktree, the trailing segment on the folder's current branch. Each half
/// highlights on its own hover so it's clear which one a click lands on.
private struct SplitAgentRow: View {
    let provider: ProviderId
    let label: String
    let currentHelp: String
    let currentWidth: CGFloat
    let onWorktree: () -> Void
    let onCurrent: () -> Void
    @State private var hoveringWorktree = false
    @State private var hoveringCurrent = false

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onWorktree) {
                HStack(spacing: 8) {
                    ProviderIcon(provider: provider, size: 13, tint: .primary)
                    Text(label)
                }
                    // Explicit primary: a plain button's label paints in the
                    // inactive-control gray whenever the popover panel isn't key.
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                    .background(hoverFill(hoveringWorktree))
            }
            .buttonStyle(.plain)
            .help("\(label) on a new worktree")
            .clickCursor()
            .onHover { hoveringWorktree = $0 }
            Rectangle().fill(Color.appHairline(0.14)).frame(width: 1).padding(.vertical, 4)
            Button(action: onCurrent) {
                Image(systemName: "smallcircle.filled.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .background(hoverFill(hoveringCurrent))
            }
            .buttonStyle(.plain)
            .frame(width: currentWidth - 1)
            .help(currentHelp)
            .clickCursor()
            .onHover { hoveringCurrent = $0 }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func hoverFill(_ on: Bool) -> some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(Color.appHairline(on ? 0.14 : 0))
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

struct SessionRow: View {
    @Environment(AppModel.self) private var model
    let meta: SessionMeta
    /// The handoff line the usage tooltip is read against (juancode-u5q).
    @AppStorage(contextHandoffTokensKey) private var handoffTokens = ContextPressure.defaultHandoffTokens
    var programStatus: ProgramStatusFeed? = nil
    /// Filter text to mark in the title (case-insensitive), nil for none.
    var titleHighlight: String? = nil
    let activity: SessionActivity?
    let live: Bool
    /// A discovered terminal session not yet imported — shown with a marker and an
    /// explicit Resume button (so it isn't triggered by hover/selection).
    var external: Bool = false
    /// The PR this session is tracking, if any — drives the PR label (juancode-kxy).
    var tracked: TrackedPr? = nil
    /// The open PR on this session's branch when it isn't tracked — the same label,
    /// drawn as a quiet outline so tracking still reads as the stronger signal. A
    /// session that opened a PR is otherwise indistinguishable from one that didn't
    /// until you open it.
    var branchPr: PullRequest? = nil
    /// The Linear issue this session is tracking, if any — drives the issue label (juancode-7sa).
    var trackedIssue: TrackedIssue? = nil
    /// The chain this session is in, if any — drives the chain badge.
    var chain: Chain? = nil
    /// Pending turn-end notification for this session — shows an unread dot until viewed.
    var unread: Bool = false
    /// The agent finished a turn while this session wasn't selected (juancode-t9p) —
    /// shows the green "done since you last looked" check until viewed.
    var unseenDone: Bool = false
    /// This session's folder holds uncommitted/unpushed work (juancode-rxu) — shows
    /// a small warning capsule on the trailing edge.
    var atRisk: Bool = false
    /// Branch this session's worktree is on, when it runs in a juancode-owned git
    /// worktree (`meta.worktreePath != nil`). Drives the branch label + glyph in the
    /// subtitle so worktree rows read distinctly from main-checkout rows. Nil for
    /// non-worktree sessions or until the branch is loaded.
    var worktreeBranch: String? = nil
    /// The agent settled a turn with a dirty tree and the diff changed since it was
    /// last viewed — a compact "N files · +X −Y" review badge. Nil when clean /
    /// already reviewed.
    var changeBadge: ChangeStat? = nil
    /// Size of the diff on this session's PR (tracked or the branch's own), when gh
    /// has reported it — the same files/+/− badge the working tree gets, so a row
    /// says how big the shipped change is, not just that one exists.
    var prStat: DiffCounts? = nil
    /// Opens this session's Changes panel on the working tree (the badge's click target).
    var onOpenChanges: (() -> Void)? = nil
    /// Resume action for an external row; the row is otherwise non-interactive.
    var onResume: (() -> Void)? = nil
    /// Open the tracked PR in-app (the GitHub view scoped to it) — the capsule's
    /// click target. Nil leaves the capsule inert.
    var onOpenTrackedPr: ((TrackedPr) -> Void)? = nil
    /// Open the branch's untracked PR in-app — the outline capsule's click target.
    var onOpenBranchPr: (() -> Void)? = nil
    /// The row's action menu (same content as its context menu) — revealed on hover
    /// as an ellipsis on the trailing edge, replacing the old pencil (Open in Editor
    /// lives inside it, still on ⌘⇧E too). Nil for external rows.
    var menuContent: (() -> AnyView)? = nil
    /// The user pinned this session — shows a pin ornament
    /// at rest and a filled pin in the hover chip.
    var pinned: Bool = false
    /// Pin/unpin this session — the hover chip's pin. Nil for external rows.
    var onTogglePin: (() -> Void)? = nil
    /// Run the project's run command in this session's checkout — the hover chip's
    /// ▶. Nil when there is no command for it, or for external rows.
    var onRun: (() -> Void)? = nil
    var runHelp: String = ""
    /// Kill the running agent, keeping the session — the hover chip's knife-ish button.
    /// Nil when the session isn't live, and for external rows.
    var onKill: (() -> Void)? = nil
    var tiltRuntime: TiltRuntimeMonitor? = nil
    /// Whether this row is the current selection — drives showing the external
    /// resume affordance alongside hover.
    var selected: Bool = false
    /// The session's exited pane is being resumed right now (juancode click-to-open
    /// feedback) — swaps the status glyph for a spinner until the pty is back.
    var activating: Bool = false

    @State private var hovering = false
    @State private var showingActionsMenu = false

    /// The title renders at 13pt. A firstTextBaseline HStack pins non-text ornaments
    /// to the title's baseline, which sits below the text's optical center — so a bare
    /// dot reads as too low. Shifting each ornament up by half the title's cap height
    /// re-centers it on the title line.
    private nonisolated static let titleCenterShift = NSFont.systemFont(ofSize: 13).capHeight / 2

    /// The title with every case-insensitive occurrence of `titleHighlight` marked.
    private var highlightedTitle: Text {
        guard let needle = titleHighlight, !needle.isEmpty else { return Text(meta.title) }
        let title = meta.title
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
        // firstTextBaseline so the provider icon and any trailing ornament sit on the
        // title line — a two-line row (title + usage subtitle) reads as one unit.
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if meta.kind == .agent {
                ProviderIcon(provider: meta.provider, tint: meta.provider.brandColor,
                             working: live && activity == .busy && !activating)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.titleCenterShift }
            } else {
                Color.clear
                    .frame(width: 12, height: 12)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.titleCenterShift }
            }
            VStack(alignment: .leading, spacing: 2) {
                highlightedTitle.lineLimit(1)
                    .font(.system(size: 13, weight: unread ? .semibold : .regular))
                if !expanded {
                    compactLine
                }
                if expanded, let programStatus {
                    ProgramStatusBadge(feed: programStatus, source: meta.id)
                }
                if expanded, isWorktree || !subtitle.isEmpty {
                    HStack(spacing: 3) {
                        // A branch glyph marks a worktree session — the fastest way to
                        // tell it apart from a main-checkout row.
                        if isWorktree {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 9)).foregroundStyle(.secondary)
                        }
                        Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                        // Its own text so a narrow sidebar truncates the subtitle, not the
                        // context reading; tinted only past the pressure line.
                        if let ctx = SessionUsageFormat.context(meta.usage?.contextPercent) {
                            Text(ctx).font(.system(size: 12).monospacedDigit())
                                .foregroundStyle(pressureTint(
                                    meta.usage?.contextPressure(handoffTokens: handoffTokens) ?? .ok))
                                .fixedSize()
                        }
                    }
                    .help(usageHelp)
                }
                // Badge line, under the subtitle: the tracking capsule sits next to the
                // change badge on the leading edge, so the trailing edge stays free for
                // the hover pill (which used to land on top of the PR capsule).
                if expanded, showPr || showIssue || changeBadge != nil || chain != nil || stackRunning
                    || dispatcher != nil {
                    HStack(spacing: 5) {
                        if stackRunning, let tiltRuntime {
                            TiltRuntimeBadge(monitor: tiltRuntime, path: meta.cwd)
                        }
                        if let dispatcher {
                            Button { openDispatcher(dispatcher.id) } label: {
                                Label(dispatcher.name, systemImage: "arrow.turn.down.right")
                                    .font(.system(size: 9)).lineLimit(1)
                            }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .help("Dispatched by \(dispatcher.name) — click to open it")
                        }
                        if let chain {
                            ChainBadge(chain: chain, member: ChainMemberRef(kind: .session, ref: meta.id))
                        }
                        if showPr, let t = tracked {
                            prCapsule(t)
                        } else if showPr, let pr = branchPr {
                            branchPrCapsule(pr)
                        } else if showIssue, let ti = trackedIssue {
                            issueCapsule(ti)
                        }
                        if let changeBadge, let onOpenChanges {
                            changeBadgeCapsule(changeBadge, onOpen: onOpenChanges)
                        }
                    }
                }
            }
            Spacer(minLength: 6)
            trailingOrnament
        }
        .padding(.leading, 4)
        .padding(.vertical, 3)
        // Floated, not laid out: see `hoverActions`.
        .overlay(alignment: .trailing) { hoverActions }
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.10), value: expanded)
    }

    /// The full row (branch, date, usage, every badge) while this is the active
    /// session or the vim-motion cursor is on it. The mouse pointer never expands it;
    /// at rest the row is two lines — title and `compactLine`.
    /// The session that dispatched this one (`parentSessionId` on an agent), while it
    /// is still known.
    private var dispatcher: (id: String, name: String)? {
        guard meta.kind == .agent, let pid = meta.parentSessionId else { return nil }
        if model.isOracleSession(pid) { return (pid, "Assistant") }
        guard let parent = model.sessions.first(where: { $0.id == pid }) else { return nil }
        return (pid, parent.title.isEmpty ? String(pid.prefix(8)) : parent.title)
    }

    private func openDispatcher(_ id: String) {
        if model.isOracleSession(id) { model.revealSession(id) } else { model.selectSidebarSession(id) }
    }

    private var expanded: Bool {
        selected || model.panelNavigation.isFocused(.sessions, row: meta.id)
    }

    /// The at-rest second line: only glyphs and numbers, each one a signal.
    /// worktree glyph · chain glyph (in the chain's color) · PR · context % · diff.
    @ViewBuilder
    private var compactLine: some View {
        let counts = changeBadge?.counts ?? prStat
        let pct = meta.usage?.contextPercent
        let pressure = meta.usage?.contextPressure(handoffTokens: handoffTokens) ?? .ok
        if isWorktree || chain != nil || showPr || showIssue || pct != nil || counts != nil
            || dispatcher != nil {
            HStack(spacing: 6) {
                if let dispatcher {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: 8)).foregroundStyle(.secondary)
                        .help("Dispatched by \(dispatcher.name)")
                }
                if isWorktree {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 9)).foregroundStyle(.secondary)
                        .help(worktreeBranch ?? (meta.cwd as NSString).lastPathComponent)
                }
                if let chain {
                    ChainBadge(chain: chain, member: ChainMemberRef(kind: .session, ref: meta.id),
                               compact: true)
                }
                if showPr, let number = tracked?.number ?? branchPr?.number {
                    HStack(spacing: 2) {
                        Image(systemName: "arrow.triangle.pull").font(.system(size: 8))
                        Text("#\(number)").font(.system(size: 9, weight: .semibold).monospacedDigit())
                    }
                    .foregroundStyle(tracked.map { trackColor($0.state) } ?? .secondary)
                } else if showIssue, let ti = trackedIssue {
                    Image(systemName: "ticket").font(.system(size: 8))
                        .foregroundStyle(issueTrackColor(ti.state))
                }
                if let pct {
                    Text("\(pct)%")
                        .font(.system(size: 9, weight: .medium).monospacedDigit())
                        .foregroundStyle(pressure == .ok ? Color.secondary
                            : pressure == .critical ? Color.red : Color.orange)
                        .help(usageHelp)
                }
                if let counts {
                    DiffStatLabel(counts: counts, size: 9)
                }
                if stackRunning {
                    Image(systemName: "shippingbox.fill").font(.system(size: 8))
                        .foregroundStyle(.green)
                }
            }
            .lineLimit(1)
        }
    }

    /// A Tilt stack is running from this row's checkout.
    private var stackRunning: Bool { tiltRuntime.map { !$0.inCheckout(meta.cwd).isEmpty } ?? false }

    /// The at-risk warning plus (for external rows) a hover-revealed resume button.
    /// Usage moved into the subtitle and the tracking capsule moved to the leading
    /// badge line, so the trailing edge stays quiet (juancode-341).
    @ViewBuilder
    private var trailingOrnament: some View {
        // Pinned rows say so at rest — the hover chip's pin is hidden the other 99%
        // of the time, and a row sitting on top for no visible reason reads as a bug.
        // Hidden while hovering: the chip covers this spot and carries the state there.
        if pinned, !hovering {
            Image(systemName: "pin.fill")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .help("Pinned session")
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.titleCenterShift }
        }
        // At-risk warning only on worktree rows: an isolated worktree's uncommitted
        // work can be orphaned/forgotten, so it's worth flagging. Main-checkout
        // sessions all share one checkout — the dirty state is just the current
        // branch's normal work, and the folder header already rolls that up.
        if atRisk, !external, isWorktree {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 9))
                .foregroundStyle(.orange)
                .help("Uncommitted or unpushed work in this worktree")
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.titleCenterShift }
        }
        if external, let onResume, hovering || selected {
            Button(action: onResume) {
                Image(systemName: "play.circle").font(.system(size: 13))
            }
            .buttonStyle(.borderless)
            .help("From your terminal — resume in juancode")
            .clickCursor()
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.titleCenterShift }
        }
    }

    /// Hover-revealed row actions for own sessions — the shared `RowHoverActions` chip
    /// (▶, pin and the ellipsis menu, whose Delete confirms first), floated over the
    /// row's trailing edge.
    @ViewBuilder
    private var hoverActions: some View {
        if !external,
           HintController.shared.isActive || hovering || showingActionsMenu
               || model.panelNavigation.isFocused(.sessions, row: meta.id),
           menuContent != nil || onTogglePin != nil
               || onRun != nil || onKill != nil {
            RowHoverActions(menuContent: menuContent,
                            menuHelp: "Session actions",
                            showingMenu: $showingActionsMenu,
                            onRun: onRun,
                            runHelp: runHelp,
                            onTogglePin: onTogglePin,
                            pinned: pinned,
                            onKill: onKill)
        }
    }

    /// The "N files · +X −Y" review badge shown in the subtitle line once the agent
    /// settles a turn with unreviewed changes. A button, so the click routes through
    /// `openChanges` — which lands on this session and opens its Changes panel — rather
    /// than the List's own row selection.
    private func changeBadgeCapsule(_ stat: ChangeStat, onOpen: @escaping () -> Void) -> some View {
        Button(action: onOpen) {
            HStack(spacing: 4) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 8)).foregroundStyle(Color.accentColor)
                DiffStatLabel(counts: stat.counts)
            }
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Color.accentColor.opacity(0.18))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .clickCursor()
        .help("Changed since you last looked — click to review (⌥⌘C)")
    }

    private func prCapsule(_ t: TrackedPr) -> some View {
        var help = "Tracking PR #\(t.number) — \(t.state.rawValue)\nClick to open the PR in juancode"
        // When an issue is also tracked but folded away, keep its id discoverable.
        if let ti = trackedIssue, !showIssue {
            help += "\nAlso tracking \(ti.identifier) — \(ti.state.rawValue)"
        }
        // A button so the click opens the PR in-app (not the row selection).
        return Button {
            onOpenTrackedPr?(t)
        } label: {
            HStack(spacing: 4) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.pull").font(.system(size: 8))
                    Text("#\(t.number)").font(.system(size: 9, weight: .semibold).monospacedDigit())
                }
                .foregroundStyle(trackColor(t.state))
                if let prStat { DiffStatLabel(counts: prStat, size: 9) }
            }
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(trackColor(t.state).opacity(0.2))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .clickCursor()
        .help(help)
    }

    /// The branch's open PR when it isn't tracked: same glyph and number as the
    /// tracked capsule, but outlined and secondary — present enough to spot the
    /// session that shipped something, quiet enough that a tracked PR still wins.
    private func branchPrCapsule(_ pr: PullRequest) -> some View {
        Button {
            onOpenBranchPr?()
        } label: {
            HStack(spacing: 4) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.pull").font(.system(size: 8))
                    Text("#\(pr.number)").font(.system(size: 9, weight: .semibold).monospacedDigit())
                }
                .foregroundStyle(.secondary)
                if let counts = prStat ?? pr.diffCounts { DiffStatLabel(counts: counts, size: 9) }
            }
            .padding(.horizontal, 5).padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.4), lineWidth: 0.5))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .clickCursor()
        .help("Open PR #\(pr.number) \"\(pr.title)\" on this branch — click to open it in juancode")
    }

    private func issueCapsule(_ ti: TrackedIssue) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "ticket").font(.system(size: 8))
            Text(ti.identifier).font(.system(size: 9, weight: .semibold).monospaced())
        }
        .padding(.horizontal, 5).padding(.vertical, 1)
        .background(issueTrackColor(ti.state).opacity(0.2))
        .foregroundStyle(issueTrackColor(ti.state))
        .clipShape(Capsule())
        .help("Tracking \(ti.identifier) — \(ti.state.rawValue)")
    }

    /// Which single tracking capsule to show. Prefer whichever is in a non-watching
    /// (active) state; when a PR and an issue are both present, the PR wins unless
    /// only the issue is active — the loser is folded into the survivor's tooltip.
    /// An untracked branch PR counts as a PR for the capsule slot, but never as an
    /// active one — a tracked issue mid-flight still outranks it.
    private var hasPr: Bool { tracked != nil || branchPr != nil }
    private var prActive: Bool { tracked.map { $0.state != .watching } ?? false }
    private var issueActive: Bool { trackedIssue.map { $0.state != .watching } ?? false }
    private var showPr: Bool {
        guard hasPr else { return false }
        guard trackedIssue != nil else { return true }
        return !(issueActive && !prActive)
    }
    private var showIssue: Bool { trackedIssue != nil && !showPr }

    private var isWorktree: Bool { meta.worktreePath != nil }

    private var subtitle: String {
        var parts: [String] = []
        // Worktree rows lead with the branch (e.g. `juancode/48e86fc1`) rather than
        // the worktree dir's bare hash, so the row reads meaningfully. Falls back to
        // the dir name until the branch loads (or on a detached HEAD). Non-worktree
        // rows skip it — the folder/project name is redundant under the project header.
        if isWorktree {
            parts.append(worktreeBranch ?? (meta.cwd as NSString).lastPathComponent)
        }
        parts.append(SessionDateFormat.compact(msSinceEpoch: meta.createdAt))
        if let u = meta.usage, u.totalTokens > 0 {
            parts.append("\(SessionUsageFormat.tokens(u.totalTokens)) tok")
            if let c = SessionUsageFormat.cost(u.costUsd) { parts.append(c) }
        }
        return parts.joined(separator: " · ")
    }

    /// Detailed usage breakdown for the subtitle tooltip (was the trailing badge's
    /// `.help`). Falls back to the plain subtitle when no usage is reported.
    private var usageHelp: String {
        guard let u = meta.usage, u.totalTokens > 0 else { return subtitle }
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

    private func trackColor(_ state: TrackState) -> Color {
        switch state {
        case .watching: return .secondary
        case .fixing: return .blue
        case .needsDecision: return .orange
        }
    }

    private func issueTrackColor(_ state: IssueTrackState) -> Color {
        switch state {
        case .watching: return .secondary
        case .active: return .blue
        case .needsDecision: return .orange
        case .done: return .green
        }
    }

    private var statusRailColor: Color {
        SessionStatusAppearance.color(live: live, activity: activity, unread: unread,
                         unseenDone: unseenDone, activating: activating)
    }
}

/// The agent-state vocabulary (juancode-t9p), one glyph per state so a session
/// list answers "who's working / who needs me / who finished" at a glance:
/// working = pulsing orange dot, waiting = amber question mark, done-unseen =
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
                // Pulsing reads as motion without a spinner's churn in a long list.
                Image(systemName: "circle.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(.orange)
                    .symbolEffect(.pulse)
                    .help("Agent is working")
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

/// Status-dot color for a session: busy = orange, waiting = amber, live-but-idle =
/// blue (reads as "running/ready" and stays clearly distinct from the faint grey of
/// an exited session — green is reserved for the done-unseen check, juancode-t9p),
/// exited = dimmer grey. Shared by the sidebar `SessionRow` and the Oracle dock's
/// session rail (juancode-cwa) so the two stay visually in sync.
func sessionDotColor(live: Bool, activity: SessionActivity?) -> Color {
    guard live else { return .secondary.opacity(0.4) }
    switch activity {
    case .busy: return .orange
    case .waitingInput: return .yellow
    case .idle, .none: return .blue
    }
}

struct DetailView: View {
    @Environment(AppModel.self) private var model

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
                SessionContainer(meta: meta)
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
            if model.showingToday {
                TodayView()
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
    let meta: SessionMeta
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
    /// a `/model` switch moves) over the session's actual cwd (the worktree path, for a
    /// worktree session). It fills the row's middle and truncates the path from the
    /// middle, so it can never run under the buttons beside it.
    private var sessionHeader: some View {
        let path = (meta.cwd as NSString).abbreviatingWithTildeInPath
        let model = (meta.usage?.model ?? meta.pinnedModel).map(SessionUsageFormat.modelLabel)
        let title = [Self.providerName(meta.provider), model].compactMap { $0 }.joined(separator: " · ")
        return VStack(spacing: 1) {
            Text(title)
                .font(.callout.weight(.semibold))
                .help(meta.usage?.model.map { "Model: \($0)" } ?? "")
            Text(path)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .truncationMode(.middle)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity)
        .layoutPriority(-1)
    }

    private static func providerName(_ id: ProviderId) -> String {
        switch id {
        case .opencode: return "OpenCode"
        default: return id.rawValue.capitalized
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                // Title lives in the window titlebar (.navigationTitle); no need to
                // repeat it here — this row is the session's tabs (once it has an
                // editor) and its action buttons. The tabs sit in this row rather
                // than above the pane so opening one never reflows the agent's grid.
                if let pair {
                    SessionPairStrip(pair: pair, active: meta.id,
                                     title: { id in model.sessions.first(where: { $0.id == id })?.title ?? id },
                                     onSelect: { model.activatePairedPane($0); model.focusTerminal() },
                                     onFlip: { model.flipSessionSplit(meta.id) },
                                     onSwap: { model.swapSessionSplit(meta.id) },
                                     onClose: { model.closeSessionSplit(keeping: meta.id) })
                } else if model.editorTabs.tabs(for: meta.id).count > 1 {
                    SessionTabStrip(agent: meta.provider.rawValue.capitalized,
                                    tabs: model.editorTabs.tabs(for: meta.id),
                                    active: model.editorTabs.activeTab(for: meta.id),
                                    onSelect: { model.showSessionTab($0, for: meta.id) },
                                    onCloseEditor: { model.closeSessionEditor(meta.id) },
                                    onCloseTerminal: { model.closeSessionTerminal($0, for: meta.id) },
                                    onSplit: { model.splitSessionTab($0, for: meta.id, axis: $1) })
                }
                sessionHeader
                HStack(spacing: 12) {
                Text(SessionDateFormat.compact(msSinceEpoch: meta.createdAt))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help("Session started")
                if let label = meta.usage?.badgeLabel {
                    Text(label)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(pressureTint(
                            meta.usage?.contextPressure(handoffTokens: handoffTokens) ?? .ok))
                        .help("Token usage" + (meta.usage?.costUsd != nil ? " · estimated cost" : "")
                            + (SessionHandoff.hint(meta.usage, handoffTokens: handoffTokens)
                                .map { "\n" + $0 } ?? ""))
                }
                changeReviewBanner
                // When this session's branch has an open PR, offer a one-click jump
                // into the in-app PR view (scoped + deep-linked to that PR).
                if let pr = model.openPr(forSession: meta) {
                    Button {
                        model.openGitHubForSession(meta)
                    } label: {
                        Label("PR #\(pr.number)", systemImage: "arrow.triangle.pull")
                    }
                    .help("Open PR #\(pr.number) \"\(pr.title)\" for this branch in juancode")
                    .hintTarget { model.openGitHubForSession(meta) }
                    .clickCursor()
                }
                if meta.kind != .editor {
                    Button {
                        model.openEditorSession(meta.id)
                    } label: {
                        Image(systemName: "chevron.left.forwardslash.chevron.right")
                    }
                    .help(model.editorTabs.hasEditor(meta.id)
                          ? "Show this session's editor (⌘2)"
                          : "Open the editor on this session's worktree, in a tab beside the agent (⌘⇧E)")
                    .hintTarget { model.openEditorSession(meta.id) }
                    .clickCursor()
                    splitButton
                }
                Button {
                    model.toggleBottomTerminal()
                } label: {
                    Image(systemName: model.bottomTerminalShown ? "menubar.dock.rectangle.badge.record" : "menubar.dock.rectangle")
                }
                .help(model.bottomTerminalShown ? "Hide the terminal panel (⌃T)" : "Show the terminal panel (⌃T)")
                .hintTarget { model.toggleBottomTerminal() }
                .clickCursor()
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
                // View toggles above, actions below.
                Divider().frame(height: 16)
                Menu {
                    Button("New Terminal Tab") { model.openSessionTerminal(meta.id) }
                    Button("New Terminal Side by Side") { model.openSessionTerminal(meta.id, split: .sideBySide) }
                    Button("New Terminal Stacked") { model.openSessionTerminal(meta.id, split: .stacked) }
                } label: {
                    Image(systemName: "plus.rectangle")
                }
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
                .fixedSize()
            }
            .padding(8)
            Divider()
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
        .navigationTitle(meta.title)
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
                    let visible = (entry.session === current && agentShown) || isPartner
                    let rect = isPartner ? (partner ?? .zero) : CGRect(origin: .zero, size: size)
                    // `entry.live` re-types the pooled handle (see `LivePanePool.Entry.live`).
                    if let session = entry.live {
                        GhosttyLive(session: session,
                                    remembersSize: pair == nil,
                                    focusToken: model.terminalFocusToken,
                                    resyncToken: model.terminalResyncToken,
                                    autoFocusOnAppear: !model.suppressTerminalAutoFocus,
                                    hidden: !visible,
                                    topHitInset: terminalTopHitInset,
                                    passive: isPartner,
                                    onFocused: {
                                        if isPartner { model.activatePairedPane(entry.sessionId) }
                                        else if visible { model.editorTabs.select(.agent, for: meta.id) }
                                    })
                            .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY)
                            .opacity(visible ? 1 : 0)
                            .allowsHitTesting(visible)
                    }
                }
                if current == nil { nonLivePane(meta).frame(width: size.width, height: size.height) }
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
                          autoFocusOnAppear: agentShown && !model.suppressTerminalAutoFocus,
                          topHitInset: terminalTopHitInset,
                          onOpenPath: { path, line in model.openEditorSession(meta.id, file: path, line: line) },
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
    @State private var creating = false
    @State private var showingDirPicker = false

    init() {}

    /// Open the full form pre-filled — the provider chooser's "More options…" hands
    /// over the agent and folder it had picked.
    init(provider: ProviderId, cwd: String) {
        _provider = State(initialValue: provider)
        _cwd = State(initialValue: cwd)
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
                Text("Submitted once the CLI is ready. Leave blank to start idle.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Form {
                Picker("Agent", selection: $provider) {
                    ForEach(ProviderId.allCases, id: \.self) { p in
                        Text(Providers.spec(for: p).label).tag(p)
                    }
                }
                HStack {
                    TextField("Working directory", text: $cwd)
                    Button("Choose…") { showingDirPicker = true }
                        .clickCursor()
                }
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
        creating = true
        let seed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let initialInput = seed.isEmpty ? nil : seed
        Task {
            let started: Bool
            let isolate = isolateWorktree && folderIsGit
            if isolate, agentCount > 1 {
                let sessions = await model.createFanOut(
                    provider: provider, cwd: cwd, skipPermissions: skipPermissions,
                    count: agentCount, initialInput: initialInput)
                started = !sessions.isEmpty
            } else {
                let session = await model.create(
                    provider: provider, cwd: cwd, skipPermissions: skipPermissions,
                    isolateWorktree: isolate, initialInput: initialInput, select: true)
                started = session != nil
            }
            creating = false
            if started { dismiss() }
        }
    }
}
