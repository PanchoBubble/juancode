import Observation
import SwiftUI
import JuancodeCore
import JuancodeWire

/// Approved compact epic map. Geometry owns both the painted marks and their hit targets;
/// activity changes prioritize running sessions without changing ancestry or the drilldown path.
struct DenseAgentMap: View {
    @Environment(AppModel.self) private var model
    let map: AgentMap
    let projects: [String: String]
    @Binding var selected: String?
    let openTerminal: (String) -> Void
    let browseTerminal: (String) -> Void
    typealias TaskInput = EpicMapTasks.Input
    struct ClusterMeta: Equatable {
        var title: String
        var subtitle: String
        var progressFraction: Double
        var working: Int
        /// Needs you or Blocked sessions; the detail line turns orange when any.
        var attention: Int
        var detail: String
        var chainSlug: String?
    }
    private struct EpicSummary {
        var id: String
        var projectName: String
        var rootID: String
        var rootSessionID: String?
        var sessionIDs: [String]
        var taskCount: Int
        var completedTasks: Int
        var chainSlug: String?
    }
    @MainActor @Observable final class Latest {
        @ObservationIgnored var layout: EpicMapGeometry.Layout?
        @ObservationIgnored var tasks = EpicMapTasks(epics: [])
        @ObservationIgnored var sessions: [String: MapSession] = [:]
        @ObservationIgnored var titles: [String: String] = [:]
        @ObservationIgnored var ticketStatuses: [String: String] = [:]
        @ObservationIgnored var roots: [EpicMapGeometry.Node] = []
        @ObservationIgnored var byEpic: [String: EpicMapGeometry.Epic] = [:]
        @ObservationIgnored var byRoot: [String: EpicMapGeometry.Node] = [:]
        @ObservationIgnored var clusterMeta: [String: ClusterMeta] = [:]
        @ObservationIgnored var queuedCounts: [String: Int] = [:]
        @ObservationIgnored var runningSessionIDs: Set<String> = []
        @ObservationIgnored var failedSessionIDs: Set<String> = []
        /// Each pebble's chain status, superseded crashes already folded into ended early.
        @ObservationIgnored var chainStatuses: [String: ChainStatus] = [:]
        @ObservationIgnored var runningPhases: [String: Double] = [:]
        @ObservationIgnored var viewport = EpicMapGeometry.Viewport(size: .zero)
        @ObservationIgnored private(set) var isSynced = false
        /// Bumped atomically when derived task/queue snapshots change; body reads only this.
        private(set) var revision = 0
        /// Tracked project directories for the beads refresh loop.
        private(set) var ticketProjects: [String] = []
        /// Incremented only when structural TaskInput changes and EpicMapTasks rebuilds.
        @ObservationIgnored private(set) var tasksRevision = 0
        /// Incremented only when EpicMapGeometry.layout recomputes the column grid.
        @ObservationIgnored private(set) var layoutRevision = 0
        /// True when the latest layout recomputation came solely from a column-count resize.
        @ObservationIgnored private(set) var lastLayoutWasResizeOnly = false

        @ObservationIgnored private var taskInput: TaskInput?
        @ObservationIgnored private var displayMap: AgentMap?
        @ObservationIgnored private var baseTitles: [String: String] = [:]
        @ObservationIgnored private var epicSummaries: [EpicSummary] = []
        @ObservationIgnored private var resolvedTasksRevision = -1
        @ObservationIgnored private var epics: [EpicMapGeometry.Epic] = []
        @ObservationIgnored private var columns = 0
        @ObservationIgnored private var layoutRunningSessionIDs: Set<String> = []
        @ObservationIgnored private var cachedEpicsMap: AgentMap?
        @ObservationIgnored private var cachedEpicsProjects: [String: String]?
        @ObservationIgnored private var cachedEpics: [EpicMapGeometry.Epic] = []
        @ObservationIgnored private var cachedMapSessions: [MapSession] = []
        @ObservationIgnored private var cachedMapSessionIDs: Set<String> = []
        @ObservationIgnored private var cachedLineage: [String: String] = [:]

        @discardableResult
        func resolveTasks(_ input: TaskInput, map: AgentMap, precomputedSessions: [MapSession]? = nil) -> Bool {
            let tasksChanged = input != taskInput
            let mapChanged = map != displayMap
            guard tasksChanged || mapChanged else { return false }

            if tasksChanged {
                let tasks = EpicMapTasks(input)
                var baseTitles: [String: String] = [:]
                baseTitles.reserveCapacity(tasks.tickets.count + input.book.chains.count)
                var ticketStatuses: [String: String] = [:]
                ticketStatuses.reserveCapacity(tasks.tickets.count)
                for (id, ticket) in tasks.tickets {
                    baseTitles[id] = ticket.issue.title
                    ticketStatuses[id] = ticket.issue.blocked ? "Blocked" : BeadsColumn.of(ticket.issue).title
                }
                for chain in input.book.chains {
                    let key = "chain:" + chain.slug
                    if baseTitles[key] == nil { baseTitles[key] = chain.name }
                }
                let roots = EpicMapBranch.roots(tasks.epics)
                let byEpic = Dictionary(tasks.epics.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                let byRoot = Dictionary(roots.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                var summaries: [EpicSummary] = []
                summaries.reserveCapacity(tasks.epics.count)
                var seen = Set<String>()
                for epic in tasks.epics {
                    guard seen.insert(epic.id).inserted, let root = byRoot[epic.id] else { continue }
                    var ids = Set<String>()
                    func collect(_ node: EpicMapGeometry.Node) {
                        if let id = node.sessionID { ids.insert(id) }
                        node.children.forEach(collect)
                    }
                    epic.lead.map(collect); epic.agents.forEach(collect)
                    var taskIDs = Set<String>()
                    func collectTasks(_ node: EpicMapGeometry.Node) {
                        if tasks.tickets[node.id] != nil { taskIDs.insert(node.id) }
                        node.children.forEach(collectTasks)
                    }
                    epic.agents.forEach(collectTasks)
                    let completed = taskIDs.filter { tasks.tickets[$0]?.issue.isClosed == true }.count
                    summaries.append(EpicSummary(
                        id: epic.id,
                        projectName: MapProjects.name(epic.project),
                        rootID: root.id,
                        rootSessionID: root.sessionID,
                        sessionIDs: Array(ids),
                        taskCount: taskIDs.count,
                        completedTasks: completed,
                        chainSlug: root.id.hasPrefix("chain:") ? String(root.id.dropFirst(6)) : nil
                    ))
                }
                self.tasks = tasks
                self.baseTitles = baseTitles
                self.ticketStatuses = ticketStatuses
                self.roots = roots
                self.byEpic = byEpic
                self.byRoot = byRoot
                self.epicSummaries = summaries
                taskInput = input
                tasksRevision += 1
            }

            if mapChanged {
                let mapSessions = precomputedSessions ?? map.sessions
                var sessions: [String: MapSession] = [:]
                sessions.reserveCapacity(mapSessions.count)
                var running = Set<String>()
                var failed = Set<String>()
                var phases: [String: Double] = [:]
                let statuses = ChainStatus.all(in: map)
                var chainStatuses: [String: ChainStatus] = [:]
                for var session in mapSessions {
                    // A crash the chain moved past needs nothing: a grey shell, not a red pebble (juancode-jx9m.15).
                    if session.status.state == .failed, statuses[session.id] == .done(endedEarly: true) {
                        session.status = MapStatus(state: .exited, processGone: true)
                    }
                    chainStatuses[session.id] = ChainStatus.of(session)
                    if sessions[session.id] == nil { sessions[session.id] = session }
                    if session.status.state.isRunning {
                        running.insert(session.id)
                        phases[session.id] = Self.phase(for: session.seatKey)
                    } else if session.status.state == .failed {
                        failed.insert(session.id)
                    }
                }
                self.sessions = sessions
                self.runningSessionIDs = running
                self.failedSessionIDs = failed
                self.chainStatuses = chainStatuses
                self.runningPhases = phases
            }

            var titles = baseTitles
            for chain in map.chains {
                let key = "chain:" + chain.slug
                if titles[key] == nil { titles[key] = chain.name }
            }
            var meta: [String: ClusterMeta] = [:]
            meta.reserveCapacity(epicSummaries.count)
            for summary in epicSummaries {
                var done = 0, working = 0, attention = 0, rowCount = 0
                for id in summary.sessionIDs {
                    guard let status = chainStatuses[id] else { continue }
                    rowCount += 1
                    switch status {
                    case .done: done += 1
                    case .working: working += 1
                    case .needsYou, .blocked: attention += 1
                    }
                }
                let progress = summary.taskCount == 0 ? (done, rowCount) : (summary.completedTasks, summary.taskCount)
                let lead = attention > 0 ? "\(attention) need you or blocked · " : ""
                let detail = lead + (summary.taskCount == 0 ? "\(working) running · \(rowCount) sessions"
                    : "\(summary.taskCount) tasks · \(working) running")
                let clusterTitle = titles[summary.rootID] ?? summary.rootSessionID.flatMap { sessions[$0]?.title } ?? "Task branch"
                meta[summary.id] = ClusterMeta(
                    title: clusterTitle,
                    subtitle: "\(summary.projectName) · \(progress.0)/\(progress.1) done",
                    progressFraction: Double(progress.0) / Double(max(1, progress.1)),
                    working: working,
                    attention: attention,
                    detail: detail,
                    chainSlug: summary.chainSlug
                )
            }
            self.titles = titles
            self.clusterMeta = meta
            displayMap = map
            revision += 1
            return true
        }

        @discardableResult
        func syncTasks(map: AgentMap, projects: [String: String], model: AppModel) -> Bool {
            let mapChanged = cachedEpicsMap != map
            if mapChanged || cachedEpicsProjects != projects {
                cachedEpics = EpicMapGeometry.epics(from: map, projects: projects)
                if mapChanged {
                    let mapSessions = map.sessions
                    cachedMapSessions = mapSessions
                    cachedMapSessionIDs = Set(mapSessions.map(\.id))
                    cachedLineage = EpicMapTasks.Input.lineage(from: mapSessions)
                }
                cachedEpicsMap = map
                cachedEpicsProjects = projects
            }
            let nextProjects = Set(model.sessions.filter { cachedMapSessionIDs.contains($0.id) }.map(\.cwd)).sorted()
            if nextProjects != ticketProjects { ticketProjects = nextProjects }
            let issues = Dictionary(uniqueKeysWithValues: nextProjects.compactMap { cwd in
                model.beads(cwd).map { (cwd, $0.issues) }
            })
            let wasSynced = isSynced
            isSynced = true
            let input = TaskInput(
                epics: cachedEpics,
                issues: issues,
                book: model.chains,
                lineage: cachedLineage,
                sessions: model.sessions,
                results: model.attentionItems ?? []
            )
            let changed = resolveTasks(input, map: map, precomputedSessions: cachedMapSessions)
            if !changed && !wasSynced { revision += 1 }
            return changed
        }

        @discardableResult
        func syncQueuedCounts(book: ChainBook, sessions: [SessionMeta]) -> Bool {
            let next = Dictionary(
                grouping: SidebarDispatchQueue.shared.rows(book: book, sessions: sessions).filter { $0.state == .queued },
                by: \.chain
            ).mapValues(\.count)
            guard next != queuedCounts else { return false }
            queuedCounts = next
            revision += 1
            return true
        }

        static func phase(for seatKey: String) -> Double {
            Double(abs(seatKey.hashValue % 1000)) / 1000
        }

        func title(_ node: EpicMapGeometry.Node) -> String {
            titles[node.id] ?? node.sessionID.flatMap { sessions[$0]?.title } ?? "Task branch"
        }
        func taskStatus(_ node: EpicMapGeometry.Node) -> String {
            if let status = ticketStatuses[node.id] { return status }
            return node.sessionID.flatMap { sessions[$0] }.map { AgentMapStyle.name($0.status.state) } ?? "Task branch"
        }

        func resolve(_ input: [EpicMapGeometry.Epic], in viewport: EpicMapGeometry.Viewport,
                     runningSessionIDs: Set<String>) -> EpicMapGeometry.Layout {
            let count = max(1, Int(max(0, viewport.rect.width - 32) / EpicMapGeometry.columnWidth))
            if layout == nil || input != epics || count != columns || runningSessionIDs != layoutRunningSessionIDs {
                layout = EpicMapGeometry.layout(input, in: viewport, runningSessionIDs: runningSessionIDs)
                epics = input; columns = count
                layoutRunningSessionIDs = runningSessionIDs
                layoutRevision += 1
            }
            self.viewport = viewport
            return layout!
        }

        func resolveLayout(in layoutViewport: EpicMapGeometry.Viewport,
                           visibleViewport: EpicMapGeometry.Viewport? = nil) -> EpicMapGeometry.Layout {
            let count = max(1, Int(max(0, layoutViewport.rect.width - 32) / EpicMapGeometry.columnWidth))
            let tasksChanged = resolvedTasksRevision != tasksRevision
            let runningChanged = runningSessionIDs != layoutRunningSessionIDs
            if layout == nil || tasksChanged || count != columns || runningChanged {
                lastLayoutWasResizeOnly = layout != nil && count != columns && !tasksChanged && !runningChanged
                layout = EpicMapGeometry.layout(tasks.epics, in: layoutViewport, runningSessionIDs: runningSessionIDs)
                epics = tasks.epics; columns = count
                layoutRunningSessionIDs = runningSessionIDs
                resolvedTasksRevision = tasksRevision
                layoutRevision += 1
            }
            self.viewport = visibleViewport ?? layoutViewport
            return layout!
        }
    }

    /// Reference box for camera and drag state; observed only by the Canvas, running-agents,
    /// branch-card offset, and chrome zoom label so pan/zoom never re-run DenseAgentMap.body.
    @MainActor @Observable final class CameraState {
        private(set) var camera: EpicMapGeometry.Camera?
        /// Zoom override for chrome display; unchanged during pan so pan does not re-run chrome.
        private(set) var customZoom: Double?
        @ObservationIgnored var dragTranslation = CGSize.zero
        @ObservationIgnored weak var latest: Latest?

        func attach(_ latest: Latest) {
            if self.latest !== latest { self.latest = latest }
        }

        func effective(layout: EpicMapGeometry.Layout, viewport: EpicMapGeometry.Viewport) -> EpicMapGeometry.Camera {
            camera.map { layout.constrained($0, in: viewport) } ?? layout.fit(in: viewport)
        }

        var active: EpicMapGeometry.Camera {
            guard let latest, let layout = latest.layout else { return .init() }
            return effective(layout: layout, viewport: latest.viewport)
        }

        func set(_ next: EpicMapGeometry.Camera) {
            guard let latest, let layout = latest.layout,
                  !layout.bounds.isEmpty, !latest.viewport.rect.isEmpty else { return }
            let bounded = layout.constrained(next, in: latest.viewport)
            if bounded != (camera ?? layout.fit(in: latest.viewport)) {
                camera = bounded
                if customZoom != bounded.zoom { customZoom = bounded.zoom }
            }
        }

        func fit() {
            if camera != nil { camera = nil }
            if customZoom != nil { customZoom = nil }
        }

        func pan(byX dx: CGFloat, y dy: CGFloat) {
            let base = active
            set(.init(zoom: base.zoom, pan: CGPoint(x: base.pan.x + dx, y: base.pan.y + dy)))
        }

        func zoom(by factor: Double, around point: CGPoint? = nil) {
            guard let latest else { return }
            let base = active
            let anchor = point ?? CGPoint(x: latest.viewport.rect.midX, y: latest.viewport.rect.midY)
            set(base.zoomed(to: min(3, max(0.12, base.zoom * factor)), around: anchor))
        }

        func focus(on rect: CGRect, in viewport: EpicMapGeometry.Viewport) {
            set(active.focused(on: rect, in: viewport))
        }

        func handleViewportResize(previous: CGSize, next: CGSize) {
            guard let latest, let layout = latest.layout else { return }
            // A terminal or full-width tool can leave the mounted map no canvas.
            // Refit when it becomes visible instead of reusing a zero-width focus.
            if previous.width <= 0 && next.width > 0 {
                fit()
            } else if let current = camera, !latest.viewport.rect.isEmpty {
                let bounded = layout.constrained(current, in: latest.viewport)
                if bounded != current {
                    camera = bounded
                    if customZoom != bounded.zoom { customZoom = bounded.zoom }
                }
            }
        }
    }

    /// Non-observed transition engine with a narrow settle counter observed only by
    /// `MapCanvasView` and `MapRunningAgentsView` so animation ticks and settle never re-run `DenseAgentMap.body`.
    @MainActor @Observable final class TransitionAnimator {
        @ObservationIgnored private var engine = EpicMapTransition()
        @ObservationIgnored private var syncedLayoutRevision = -1
        @ObservationIgnored private var syncedFailedIDs: Set<String> = []
        @ObservationIgnored private var previousSessions: [String: MapSession] = [:]
        @ObservationIgnored private(set) var departingSessions: [String: MapSession] = [:]
        @ObservationIgnored private(set) var isTransitioning = false
        @ObservationIgnored private var settleTask: Task<Void, Never>?
        @ObservationIgnored let clock: () -> Double
        /// Bumped once when an in-flight transition settles so Canvas pauses at 0 fps and CA resumes.
        private(set) var settleRevision = 0

        init(clock: @escaping () -> Double = CACurrentMediaTime) {
            self.clock = clock
        }

        func sync(
            latest: Latest,
            layout: EpicMapGeometry.Layout,
            layoutViewport: EpicMapGeometry.Viewport,
            reduceMotion: Bool,
            allowAnimation: Bool
        ) {
            guard latest.isSynced, !layoutViewport.rect.isEmpty else { return }

            let layoutChanged = latest.layoutRevision != syncedLayoutRevision
            let failedChanged = latest.failedSessionIDs != syncedFailedIDs
            guard layoutChanged || failedChanged else {
                if (!allowAnimation || reduceMotion) && isTransitioning {
                    cancelWithoutBump()
                }
                return
            }

            let now = clock()
            let priorSessions = previousSessions
            previousSessions = latest.sessions
            syncedLayoutRevision = latest.layoutRevision
            syncedFailedIDs = latest.failedSessionIDs

            let shouldAnimate = allowAnimation && !reduceMotion && !(layoutChanged && latest.lastLayoutWasResizeOnly)
            engine.update(
                to: layout,
                at: now,
                failedSessionIDs: latest.failedSessionIDs,
                reduceMotion: reduceMotion,
                animate: shouldAnimate
            )

            if engine.isActive(at: now) {
                let snap = engine.snapshot(at: now)
                if !snap.departing.isEmpty {
                    var retained = departingSessions
                    for dep in snap.departing {
                        if let sid = dep.node.sessionID, let s = priorSessions[sid] ?? latest.sessions[sid] {
                            retained[sid] = s
                        }
                    }
                    departingSessions = retained
                }
                isTransitioning = true
                scheduleSettle()
            } else {
                cancelWithoutBump()
            }
        }

        func snapshot(at time: Double? = nil) -> EpicMapTransition.Snapshot {
            engine.snapshot(at: time ?? clock())
        }

        func stop() {
            settleTask?.cancel()
            settleTask = nil
        }

        private func cancelWithoutBump() {
            settleTask?.cancel()
            settleTask = nil
            engine.cancel()
            departingSessions = [:]
            isTransitioning = false
        }

        private func scheduleSettle() {
            settleTask?.cancel()
            settleTask = Task { @MainActor [weak self] in
                while let self, let remaining = self.engine.remainingDuration(at: self.clock()), remaining > 0 {
                    let ms = max(16, Int(ceil(remaining * 1000)) + 4)
                    await Nap.ms(ms)
                    if Task.isCancelled { return }
                }
                guard let self, !Task.isCancelled else { return }
                self.departingSessions = [:]
                self.settleTask = nil
                if self.isTransitioning {
                    self.isTransitioning = false
                    self.settleRevision += 1
                }
            }
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var latest = Latest()
    @State private var cameraState = CameraState()
    @State private var animator = TransitionAnimator()
    /// A pebble's Hand Off… / Delete… awaiting the same confirmation the sidebar asks.
    @State private var handingOff: MapSession?
    @State private var deleting: SessionMeta?
    @State private var killing: SessionMeta?
    @State private var ticketDetail: WorkspaceTicketKey?
    /// The branch card's Done group, folded by default.
    @State private var doneOpen = false
    /// Width of sliding trailing side panels covering the right edge of the stable map container.
    /// Used for fit, pan clamping, hit-testing and recentering without reflowing layout columns.
    var trailingInset: CGFloat = 0
    /// True when an opaque overlay completely covers the canvas so running animations pause.
    var covered: Bool = false
    @Binding var branch: EpicMapBranch
    var clearSelection: () -> Void = {}
    @State private var panZoom = ChainGraphPanZoom()
    @FocusState private var focused: Bool

    private var taskMap: EpicMapTasks { latest.tasks }
    private var epics: [EpicMapGeometry.Epic] { taskMap.epics }
    private var roots: [EpicMapGeometry.Node] { latest.roots }
    private var sessions: [String: MapSession] { latest.sessions }

    var body: some View {
        let _ = PerfMonitor.record(.mapBody)
        let _ = cameraState.attach(latest)
        let revision = latest.revision
        GeometryReader { proxy in
            let layoutViewport = EpicMapGeometry.Viewport(size: proxy.size, trailing: 0, top: 16, bottom: 48)
            let viewport = EpicMapGeometry.Viewport(size: proxy.size, trailing: trailingInset, top: 16, bottom: 48)
            let layout = latest.resolveLayout(in: layoutViewport, visibleViewport: viewport)
            let allowAnimation = !reduceMotion && !covered && scenePhase == .active
            let _ = animator.sync(
                latest: latest,
                layout: layout,
                layoutViewport: layoutViewport,
                reduceMotion: reduceMotion,
                allowAnimation: allowAnimation
            )
            let transitionActive = animator.isTransitioning && allowAnimation
            let fitZoom = layout.fit(in: viewport).zoom
            ZStack(alignment: .topLeading) {
                MapCanvasView(latest: latest, cameraState: cameraState, animator: animator,
                              selected: selected, revision: revision, viewport: viewport,
                              transitionActive: transitionActive)
                    .accessibilityRepresentation {
                        VStack {
                            ForEach(map.sessions) { session in
                                Button("\(session.title), \(AgentMapStyle.name(session.status.state))") { openTerminal(session.id) }
                            }
                            ForEach(roots, id: \.id) { root in
                                Button(title(root)) { branch.open(root.id, in: roots) }
                            }
                        }
                    }
                MapRunningAgentsView(latest: latest, cameraState: cameraState, animator: animator,
                                     revision: revision, viewport: viewport, size: proxy.size,
                                     covered: covered)
                    .allowsHitTesting(false).accessibilityHidden(true)
                    .transaction { $0.animation = nil }
                MapInteractionOverlay(latest: latest, cameraState: cameraState, panZoom: panZoom,
                                      revision: revision, onTap: handleTap, menu: sessionMenu)
                if let node = branch.nodes(in: roots).last {
                    let anchor = layout.anchors[node.id]
                        ?? layout.clusters.first(where: { $0.id == node.id })?.agents.first?.frame ?? .zero
                    MapBranchCardOverlay(anchor: anchor, size: proxy.size, latest: latest,
                                         cameraState: cameraState, viewport: viewport) {
                        branchCard(node, size: proxy.size)
                            .onHover { if $0 { panZoom.pointer = nil } }
                    }
                }
            }
            .background(WorkspaceTheme.canvas)
            .background {
                MapModelSync(map: map, projects: projects, latest: latest) { next in
                    branch.reconcile(in: next)
                }
            }
            .overlay(alignment: .bottom) {
                if viewport.rect.width > 0 {
                    MapChromeView(groupCount: epics.count, sessionCount: map.sessions.count,
                                  fitZoom: fitZoom, cameraState: cameraState)
                        .padding(.trailing, trailingInset)
                }
            }
            .overlay {
                if latest.isSynced && epics.isEmpty {
                    Text("No agent sessions in this scope").foregroundStyle(WorkspaceTheme.secondary)
                        .padding(.trailing, trailingInset)
                }
            }
            .clipped()
            .focusable().focused($focused).focusEffectDisabled()
            .onKeyPress(keys: [.escape, .leftArrow, .rightArrow, .upArrow, .downArrow, .tab, .return, "+", "=", "-", "0"]) {
                handleKey($0)
            }
            .onAppear {
                focused = true
                panZoom.install(
                    pan: { [cameraState] dx, dy in cameraState.pan(byX: dx, y: dy) },
                    zoomBy: { [cameraState] factor, point in cameraState.zoom(by: factor, around: point) }
                )
            }
            .onDisappear {
                panZoom.remove()
                cameraState.dragTranslation = .zero
                animator.stop()
            }
            .onChange(of: model.agentMapFocusScope) { _, scope in
                if case let .chains(slugs) = scope, let slug = slugs.sorted().first {
                    let id = "chain:" + slug
                    branch.open(id, in: latest.roots)
                    if let layout = latest.layout,
                       let frame = layout.clusters.first(where: { $0.id == id })?.frame {
                        cameraState.focus(on: frame, in: latest.viewport)
                    }
                }
            }
            .onChange(of: viewport.rect.size) { previous, next in
                cameraState.handleViewportResize(previous: previous, next: next)
                if let id = selected, !latest.viewport.rect.isEmpty,
                   let rect = latest.layout?.sessionAnchors[id] {
                    let vp = latest.viewport
                    let cam = cameraState.active
                    if !vp.rect.contains(cam.screen(CGPoint(x: rect.midX, y: rect.midY))) {
                        cameraState.focus(on: rect, in: vp)
                    }
                }
            }
            .onChange(of: selected) { _, id in
                guard let id else { focused = true; return }
                let viewport = latest.viewport
                guard !viewport.rect.isEmpty, let rect = latest.layout?.sessionAnchors[id] else { return }
                let cam = cameraState.active
                if !viewport.rect.contains(cam.screen(CGPoint(x: rect.midX, y: rect.midY))) {
                    cameraState.focus(on: rect, in: viewport)
                }
            }
        }
        .sheet(isPresented: Binding(get: { ticketDetail != nil }, set: { if !$0 { ticketDetail = nil } })) {
            if let ticketDetail { WorkspaceTicketDetail(key: ticketDetail) }
        }
        .confirmationDialog("Hand off “\(handingOff?.title ?? "")” to a fresh session?",
                            isPresented: Binding(get: { handingOff != nil }, set: { if !$0 { handingOff = nil } }),
                            titleVisibility: .visible) {
            Button("Hand Off") { handingOff.map { model.handOffSession($0.id) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It writes a short note first, which can take up to 15 minutes. The new session "
                 + "starts in the same checkout with the note, then this one goes to sleep.")
        }
        .alert("Delete \"\(deleting?.title ?? "session")\"?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { meta in
            Button("Cancel", role: .cancel) {}
            if model.deleteBlockReason(forSession: meta) == nil {
                Button("Delete Session", role: .destructive) { model.delete(meta.id) }
            }
        } message: { meta in
            Text(model.deleteBlockReason(forSession: meta) ?? model.closeWarning(meta))
        }
        .alert("Kill “\(killing?.title ?? "agent")”?", isPresented: Binding(
            get: { killing != nil }, set: { if !$0 { killing = nil } }
        ), presenting: killing) { meta in
            Button("Cancel", role: .cancel) {}
            Button("Kill Agent", role: .destructive) { model.killSession(meta.id) }
        } message: { _ in
            Text("Stops the running agent. Session history and the worktree are kept.")
        }
        .accessibilityLabel("Epic map")
    }

    private func handleTap(at point: CGPoint) {
        focused = true
        guard let layout = latest.layout else { return }
        let cam = cameraState.active
        switch layout.hit(at: point, camera: cam, viewport: latest.viewport) {
        case let .agent(_, node, session):
            if let session { openTerminal(session) }
            else { branch.open(node, in: latest.roots) }
        case let .disclosure(epic, node):
            // The epic lead and its synthetic root share a seat; open its workers.
            branch.open(node == latest.byEpic[epic]?.lead?.id ? epic : node, in: latest.roots)
        case let .epic(id), let .overflow(id): branch.open(id, in: latest.roots)
        case nil:
            branch = EpicMapBranch()
            clearSelection()
        }
    }

    /// A pebble's right-click actions, each the app's existing one (sidebar row menu, tucked handle).
    @ViewBuilder private func sessionMenu(_ id: String?) -> some View {
        if let id, let session = sessions[id], let meta = model.sessions.first(where: { $0.id == id }) {
            sessionActions(session, meta)
        }
    }

    @ViewBuilder private func sessionActions(_ s: MapSession, _ meta: SessionMeta) -> some View {
        Text(s.title)
        if model.splitTarget(for: s.id) != nil {
            Button("Open in Split") { model.openInSplit(s.id) }
        }
        Button("Open Terminal") { model.agentMap(.terminal(s.id)) }
        if TerminalBackend.shared.useGhostty, model.liveSession(s.id) != nil,
           !model.sessionPopOuts.poppedOut.contains(s.id) {
            Button("Pop Out") {
                let id = s.id, title = s.title
                model.sessionPopOuts.popOut(id) { SessionPopOuts.window(for: id, title: title, model: model) }
            }
        }
        if model.isLive(s.id) {
            if model.activities[s.id] == .busy {
                Button("Stop Turn") { model.liveSession(s.id)?.write(AssistantChatView.stopKeystroke) }
            }
            if meta.kind == .agent {
                Button("Hand Off…") { handingOff = s }.disabled(model.handoffsInFlight.contains(s.id))
            }
            Button("Kill Agent…", role: .destructive) { killing = meta }
        }
        Button("Delete Session…", role: .destructive) { deleting = meta }
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        let nav = MapNavigation(map)
        switch press.key {
        case .escape: return branch.back() ? .handled : .ignored
        case .leftArrow, .upArrow:
            if branch.back() { return .handled }
            let next = selected.flatMap { press.key == .upArrow ? nav.dispatcher(of: $0) : nav.sibling(of: $0, step: -1) }
            guard let next else { return .ignored }
            browseTerminal(next)
        case .rightArrow, .downArrow:
            if let first = branch.nodes(in: latest.roots).last?.children.first {
                branch.open(first.id, in: latest.roots)
            } else if let id = selected.flatMap({ press.key == .downArrow ? nav.children[$0]?.first : nav.sibling(of: $0, step: 1) }) ?? map.sessions.first?.id {
                browseTerminal(id)
            }
        case .tab:
            guard let id = MapAttention.tab(from: selected, in: MapAttention.tabOrder(map), back: press.modifiers.contains(.shift)) else { return .ignored }
            browseTerminal(id)
        case .return:
            guard let id = branch.nodes(in: latest.roots).last?.sessionID ?? selected ?? map.sessions.first?.id else { return .ignored }
            openTerminal(id)
        case "0": cameraState.fit()
        case "+", "=", "-":
            cameraState.zoom(by: press.key == "-" ? 0.8 : 1.25)
        default: return .ignored
        }
        return .handled
    }

    private func title(_ node: EpicMapGeometry.Node) -> String {
        latest.title(node)
    }

    private func ticket(_ node: EpicMapGeometry.Node) -> WorkspaceTicketKey? {
        if let ticket = taskMap.tickets[node.id] { return ticket.key }
        guard let id = node.sessionID, let meta = model.sessions.first(where: { $0.id == id }),
              let chain = model.chain(forSession: id),
              let ticket = chain.members.first(where: { $0.kind == .session && $0.ref == id })?.ticket ?? chain.epic
        else { return nil }
        return WorkspaceTicketKey(project: meta.cwd, ticket: ticket)
    }

    private func taskStatus(_ node: EpicMapGeometry.Node) -> String {
        latest.taskStatus(node)
    }

    private func openTicket(_ key: WorkspaceTicketKey) {
        ticketDetail = key
    }

    private typealias StatusRow = (EpicMapGeometry.Node, ChainStatus?)

    /// A branch's children by `ChainStatus`, each group in dispatch order. A task branch
    /// with no session of its own takes its sessions' most urgent status.
    private func chainRows(_ children: [EpicMapGeometry.Node]) -> (attention: [StatusRow], working: [StatusRow], done: [StatusRow]) {
        func statuses(_ nodes: [EpicMapGeometry.Node]) -> [String: ChainStatus] {
            let own = nodes.compactMap { n in n.sessionID.flatMap { sessions[$0] }.map { (n.id, $0) } }
            var out = Dictionary(zip(own.map(\.0), ChainStatus.of(siblings: own.map(\.1))), uniquingKeysWith: { a, _ in a })
            for n in nodes where n.sessionID == nil {
                if let s = ChainStatus.rollup(Array(statuses(n.children).values)) { out[n.id] = s }
            }
            return out
        }
        let map = statuses(children)
        var rows: (attention: [StatusRow], working: [StatusRow], done: [StatusRow]) = ([], [], [])
        for child in children {
            let status = map[child.id]
            switch status {
            case .needsYou?, .blocked?: rows.attention.append((child, status))
            case .done?: rows.done.append((child, status))
            case .working?, nil: rows.working.append((child, status))
            }
        }
        rows.done.sort { ($0.1?.rank ?? 0) < ($1.1?.rank ?? 0) }
        return rows
    }

    private func statusColor(_ status: ChainStatus?) -> Color {
        switch status {
        case .needsYou?, .blocked?: AgentMapStyle.color(.needsYou)
        case .done(endedEarly: true)?: AgentMapStyle.color(.exited)
        case .done?: AgentMapStyle.color(.done)
        case .working?, nil: AgentMapStyle.color(.working)
        }
    }

    private func childRow(_ child: EpicMapGeometry.Node, _ status: ChainStatus?) -> some View {
        Button { branch.open(child.id, in: roots) } label: {
            HStack(spacing: 8) {
                if status == .working {
                    WorkingSpinner(color: statusColor(status))
                } else if let status {
                    Image(systemName: status == .done(endedEarly: false) ? "checkmark.circle" : "circle.fill")
                        .foregroundStyle(statusColor(status))
                }
                Text(title(child)).lineLimit(2)
                    .foregroundStyle(status == .done(endedEarly: true) ? WorkspaceTheme.secondary : WorkspaceTheme.text)
                Spacer(minLength: 4)
                Text(child.children.isEmpty ? (status?.label ?? taskStatus(child)) : "\(child.children.count) tasks ›")
                    .foregroundStyle(WorkspaceTheme.secondary)
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain)
        .contextMenu { sessionMenu(child.sessionID) }
    }

    /// One attention row: what it is, why, and one action (open the session to answer or
    /// unstick it); a failure also offers Acknowledge, which folds it into Done.
    private func attentionRow(_ child: EpicMapGeometry.Node, _ status: ChainStatus?) -> some View {
        let id = child.sessionID
        let failed = id.flatMap { sessions[$0] }?.status.state == .failed
        return HStack(spacing: 8) {
            Image(systemName: status == .needsYou ? "questionmark.bubble" : "exclamationmark.octagon")
                .foregroundStyle(statusColor(status))
            VStack(alignment: .leading, spacing: 2) {
                Text(title(child)).fontWeight(.semibold).lineLimit(1)
                Text(status?.reason ?? (child.children.isEmpty ? "Waiting for your answer" : "\(child.children.count) tasks ›"))
                    .foregroundStyle(WorkspaceTheme.secondary).lineLimit(2)
            }
            Spacer(minLength: 4)
            if let id {
                Button(status == .needsYou ? "Answer" : "Open") { openTerminal(id) }
                    .buttonStyle(.borderedProminent).tint(statusColor(status)).controlSize(.small)
                if failed {
                    WorkspaceIconButton(label: "Acknowledge: nothing to do", systemImage: "xmark") { model.acknowledgeFailure(id) }
                }
            } else {
                Button("Show") { branch.open(child.id, in: roots) }.controlSize(.small)
            }
        }
        .padding(.vertical, 4)
        .contextMenu { sessionMenu(id) }
    }

    private func branchCard(_ node: EpicMapGeometry.Node, size: CGSize) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { _ = branch.back() } label: { Image(systemName: "chevron.left") }.help("Back (Esc or Left Arrow)")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Button("Map") { branch = EpicMapBranch() }
                        ForEach(branch.nodes(in: roots), id: \.id) { ancestor in
                            Text("/").foregroundStyle(WorkspaceTheme.secondary)
                            Button(title(ancestor)) { branch.returnTo(ancestor.id) }
                        }
                    }.fixedSize()
                }
                WorkspaceIconButton(label: "Close branch", systemImage: "xmark") { branch = EpicMapBranch() }
            }
            Text(title(node)).font(.system(size: 14, weight: .semibold))
            // Design 'Chain statuses B' (juancode-jx9m.15): attention band, Working, Done folded.
            let rows = chainRows(node.children)
            let shown = rows.attention.count + rows.working.count + (doneOpen ? rows.done.count : 0)
            let headers = [rows.attention, rows.working, rows.done].filter { !$0.isEmpty }.count
            HStack(spacing: 8) {
                Text("\(node.children.count) child tasks").foregroundStyle(WorkspaceTheme.secondary)
                if !rows.attention.isEmpty {
                    Text("\(rows.attention.count) need you or blocked").foregroundStyle(AgentMapStyle.color(.needsYou))
                }
                if !rows.working.isEmpty { Text("\(rows.working.count) working").foregroundStyle(AgentMapStyle.color(.working)) }
                if !rows.done.isEmpty { Text("\(rows.done.count) done").foregroundStyle(AgentMapStyle.color(.done)) }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if !rows.attention.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("NEEDS YOU OR BLOCKED · \(rows.attention.count)")
                                .font(.system(size: 10, weight: .bold)).foregroundStyle(AgentMapStyle.color(.needsYou))
                            ForEach(rows.attention, id: \.0.id) { child, status in attentionRow(child, status) }
                        }
                        .padding(6)
                        .background(AgentMapStyle.color(.needsYou).opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(AgentMapStyle.color(.needsYou).opacity(0.35)))
                    }
                    if !rows.working.isEmpty {
                        Text("Working · \(rows.working.count)").fontWeight(.semibold).padding(.top, 4)
                        ForEach(rows.working, id: \.0.id) { child, status in childRow(child, status) }
                    }
                    if !rows.done.isEmpty {
                        let early = rows.done.filter { $0.1 == .done(endedEarly: true) }.count
                        Button { doneOpen.toggle() } label: {
                            HStack(spacing: 6) {
                                Image(systemName: doneOpen ? "chevron.down" : "chevron.right")
                                Text("Done · \(rows.done.count)").fontWeight(.semibold)
                                Spacer()
                                if early > 0 { Text("incl. \(early) ended early").foregroundStyle(WorkspaceTheme.secondary) }
                            }.padding(.vertical, 4).contentShape(Rectangle())
                        }.buttonStyle(.plain).padding(.top, 4)
                        if doneOpen { ForEach(rows.done, id: \.0.id) { child, status in childRow(child, status) } }
                    }
                    if node.children.isEmpty {
                        Text(taskStatus(node)).foregroundStyle(WorkspaceTheme.secondary)
                    }
                }
            }.frame(height: node.children.isEmpty ? 24 : min(CGFloat(shown) * 42 + CGFloat(headers) * 26, max(40, min(300, size.height - 190))))
            Divider()
            HStack {
                if let key = ticket(node) {
                    Button("\(key.ticket) ↗") { openTicket(key) }.help("Open ticket details")
                    let links = WorkspaceAssociations.links(for: key, book: model.chains,
                        sessions: model.sessions, results: model.attentionItems ?? [])
                    if !links.resultIDs.isEmpty {
                        Text("\(links.resultIDs.count) outputs linked").foregroundStyle(WorkspaceTheme.secondary)
                    }
                }
                if let id = node.sessionID {
                    Button("Open session ↗") { openTerminal(id) }
                        .contextMenu { sessionMenu(id) }
                }
                Spacer(minLength: 0)
                Text("Esc Back").foregroundStyle(WorkspaceTheme.secondary)
            }
            if node.id.hasPrefix("chain:") {
                SidebarQueuedTickets(chain: String(node.id.dropFirst(6)))
            }
        }
        .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.text)
        .buttonStyle(.plain).padding(12)
        .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(WorkspaceTheme.border))
    }

    @discardableResult
    static func draw(_ ctx: inout GraphicsContext, size: CGSize, layout: EpicMapGeometry.Layout,
                     camera cam: EpicMapGeometry.Camera, latest: Latest, selected: String?,
                     queuedCounts: [String: Int]) -> Int {
        let perf = PerfMonitor.begin(.mapLayerDraw)
        defer { PerfMonitor.end(.mapLayerDraw, perf) }
        let bounds = CGRect(origin: .zero, size: size)
        guard !bounds.isEmpty else { return 0 }
        let tasks = latest.tasks.tickets
        let bySession = latest.sessions
        let clusterMeta = latest.clusterMeta
        let marks = EpicMapGeometry.leadDiameter * cam.zoom >= PebbleArt.markTier ? PebbleArt.resolveMarks(ctx) : [:]
        var drawn = 0
        for cluster in layout.clusters {
            guard bounds.intersects(cam.screen(cluster.frame)) else { continue }
            guard let meta = clusterMeta[cluster.id] else { continue }
            drawn += 1
            drawClusterChrome(&ctx, bounds: bounds, cam: cam, meta: meta,
                              title: cluster.title, metadata: cluster.metadata,
                              overflow: cluster.overflow, overflowCount: cluster.overflowCount,
                              queuedCounts: queuedCounts)
            for agent in cluster.agents {
                drawAgent(&ctx, bounds: bounds, cam: cam, node: agent.node, frame: agent.frame,
                          disclosure: agent.disclosure, scale: 1, opacity: 1,
                          highlightProgress: nil, shake: nil,
                          bySession: bySession, tasks: tasks, latest: latest,
                          selected: selected, marks: marks, drawRunning: false, time: nil)
            }
        }
        return drawn
    }

    @discardableResult
    static func draw(_ ctx: inout GraphicsContext, size: CGSize, snapshot: EpicMapTransition.Snapshot,
                     camera cam: EpicMapGeometry.Camera, latest: Latest, selected: String?,
                     queuedCounts: [String: Int], departingSessions: [String: MapSession] = [:],
                     drawRunning: Bool = true, time: Double? = nil) -> Int {
        let perf = PerfMonitor.begin(.mapLayerDraw)
        defer { PerfMonitor.end(.mapLayerDraw, perf) }
        let bounds = CGRect(origin: .zero, size: size)
        guard !bounds.isEmpty else { return 0 }
        let tasks = latest.tasks.tickets
        let bySession = latest.sessions
        let clusterMeta = latest.clusterMeta
        let marks = EpicMapGeometry.leadDiameter * cam.zoom >= PebbleArt.markTier ? PebbleArt.resolveMarks(ctx) : [:]
        var drawn = 0
        for cluster in snapshot.clusters {
            guard bounds.intersects(cam.screen(cluster.cullFrame)) else { continue }
            guard let meta = clusterMeta[cluster.id] else { continue }
            drawn += 1
            if let hp = cluster.highlightProgress {
                let eased = EpicMapTransition.easeOutCubic(hp)
                let borderRect = cam.screen(cluster.frame).insetBy(dx: -4 * cam.zoom, dy: -4 * cam.zoom)
                ctx.stroke(
                    Path(roundedRect: borderRect, cornerRadius: max(4, 8 * cam.zoom)),
                    with: .color(WorkspaceTheme.accent.opacity((1 - eased) * 0.65)),
                    lineWidth: max(1, 1.5 * cam.zoom)
                )
            }
            var clusterCtx = ctx
            if cluster.opacity < 1 { clusterCtx.opacity *= cluster.opacity }
            drawClusterChrome(&clusterCtx, bounds: bounds, cam: cam, meta: meta,
                              title: cluster.title, metadata: cluster.metadata,
                              overflow: cluster.overflow, overflowCount: cluster.overflowCount,
                              queuedCounts: queuedCounts)
            for agent in cluster.agents {
                drawAgent(&clusterCtx, bounds: bounds, cam: cam, node: agent.node, frame: agent.frame,
                          disclosure: agent.disclosure, scale: agent.scale, opacity: agent.opacity,
                          highlightProgress: agent.highlightProgress, shake: agent.shake,
                          bySession: bySession, tasks: tasks, latest: latest,
                          selected: selected, marks: marks, drawRunning: drawRunning, time: time)
            }
        }
        for dep in snapshot.departing {
            guard dep.opacity > 0.001 else { continue }
            let r = cam.screen(dep.frame)
            guard bounds.intersects(r) else { continue }
            let center = CGPoint(x: r.midX, y: r.midY)
            var depCtx = ctx
            depCtx.opacity *= dep.opacity
            if dep.scale != 1 {
                depCtx.translateBy(x: center.x, y: center.y)
                depCtx.scaleBy(x: dep.scale, y: dep.scale)
                depCtx.translateBy(x: -center.x, y: -center.y)
            }
            if let s = dep.node.sessionID.flatMap({ bySession[$0] ?? departingSessions[$0] }) {
                let runningTime = (drawRunning && s.status.state.isRunning) ? time : nil
                PebbleArt.draw(&depCtx, status: s.status, provider: s.provider,
                               at: center, diameter: r.width, time: runningTime,
                               phase: latest.runningPhases[s.id] ?? 0, marks: marks)
            } else {
                depCtx.stroke(Path(ellipseIn: r), with: .color(WorkspaceTheme.secondary), lineWidth: 1)
            }
        }
        return drawn
    }

    private static func drawLabel(_ ctx: inout GraphicsContext, bounds: CGRect, cam: EpicMapGeometry.Camera,
                                  _ text: String, in rect: CGRect, size: Double = 11,
                                  color: Color = WorkspaceTheme.text) {
        let fontSize = size * cam.zoom
        guard fontSize >= 2.5 else { return }
        let r = cam.screen(rect)
        guard bounds.intersects(r) else { return }
        let resolved = ctx.resolve(Text(text).font(.system(size: fontSize)).foregroundColor(color))
        var clipped = ctx
        clipped.clip(to: Path(r))
        clipped.draw(resolved, in: r)
    }

    private static func drawClusterChrome(_ ctx: inout GraphicsContext, bounds: CGRect, cam: EpicMapGeometry.Camera,
                                          meta: ClusterMeta, title: CGRect, metadata: CGRect,
                                          overflow: CGRect?, overflowCount: Int, queuedCounts: [String: Int]) {
        drawLabel(&ctx, bounds: bounds, cam: cam, meta.title, in: title, size: 12)
        drawLabel(&ctx, bounds: bounds, cam: cam, meta.subtitle,
                  in: CGRect(x: title.minX, y: title.minY + 33, width: title.width, height: 16),
                  size: 10, color: WorkspaceTheme.secondary)
        let track = cam.screen(CGRect(x: title.minX, y: title.maxY + 4, width: title.width, height: 2))
        ctx.fill(Path(track), with: .color(WorkspaceTheme.border))
        ctx.fill(Path(CGRect(x: track.minX, y: track.minY, width: track.width * meta.progressFraction, height: track.height)),
                 with: .color(WorkspaceTheme.inProgress))
        if let overflow {
            drawLabel(&ctx, bounds: bounds, cam: cam, "+\(overflowCount)", in: overflow, size: 12)
        }
        let queued = meta.chainSlug.map { queuedCounts[$0, default: 0] } ?? 0
        let lead = meta.attention > 0 ? "\(meta.attention) need you or blocked · " : ""
        drawLabel(&ctx, bounds: bounds, cam: cam,
                  queued > 0 ? lead + "\(meta.working) running · \(queued) queued" : meta.detail,
                  in: metadata, size: 10,
                  color: meta.attention > 0 ? AgentMapStyle.color(.needsYou) : WorkspaceTheme.secondary)
    }

    private static func drawAgent(_ ctx: inout GraphicsContext, bounds: CGRect, cam: EpicMapGeometry.Camera,
                                  node: EpicMapGeometry.Node, frame: CGRect, disclosure: CGRect?,
                                  scale: Double, opacity: Double, highlightProgress: Double?, shake: Double?,
                                  bySession: [String: MapSession], tasks: [String: EpicMapTasks.Ticket],
                                  latest: Latest, selected: String?,
                                  marks: [ProviderId: GraphicsContext.ResolvedImage],
                                  drawRunning: Bool, time: Double?) {
        let r = cam.screen(frame)
        let center = CGPoint(x: r.midX, y: r.midY)
        if let hp = highlightProgress {
            let eased = EpicMapTransition.easeOutCubic(hp)
            let ringR = r.width * (0.5 + 0.42 * eased)
            let ring = Path(ellipseIn: CGRect(x: center.x - ringR, y: center.y - ringR,
                                              width: 2 * ringR, height: 2 * ringR))
            ctx.stroke(ring, with: .color(WorkspaceTheme.accent.opacity((1 - eased) * 0.85)),
                       lineWidth: max(1, 1.8 * cam.zoom))
        }
        var agentCtx = ctx
        if opacity < 1 { agentCtx.opacity *= opacity }
        var discCtx = agentCtx
        if scale != 1 {
            agentCtx.translateBy(x: center.x, y: center.y)
            agentCtx.scaleBy(x: scale, y: scale)
            agentCtx.translateBy(x: -center.x, y: -center.y)
        }
        if let s = node.sessionID.flatMap({ bySession[$0] }) {
            if s.id == selected {
                let halo = Path(ellipseIn: r.insetBy(dx: -3, dy: -3))
                agentCtx.fill(halo, with: .color(WorkspaceTheme.focus.opacity(0.16)))
                agentCtx.stroke(halo, with: .color(WorkspaceTheme.focus), lineWidth: 1.5)
            }
            if s.status.state.isRunning {
                if drawRunning {
                    PebbleArt.draw(&agentCtx, status: s.status, provider: s.provider,
                                   at: center, diameter: r.width, time: time,
                                   phase: latest.runningPhases[s.id] ?? 0, marks: marks)
                }
            } else {
                PebbleArt.draw(&agentCtx, status: s.status, provider: s.provider,
                               at: center, diameter: r.width, shake: shake, marks: marks)
            }
        } else {
            agentCtx.stroke(Path(ellipseIn: r), with: .color(WorkspaceTheme.secondary), lineWidth: 1)
            drawLabel(&agentCtx, bounds: bounds, cam: cam, tasks[node.id] == nil ? "O" : "◇",
                      in: frame.insetBy(dx: 9, dy: 7))
        }
        if let disclosure {
            drawLabel(&discCtx, bounds: bounds, cam: cam, "\(node.children.count) ›",
                      in: disclosure, size: 10, color: WorkspaceTheme.accent)
        }
    }
}

/// Observes model inputs outside DenseAgentMap.body and writes derived snapshots into Latest.
private struct MapModelSync: View {
    @Environment(AppModel.self) private var model
    let map: AgentMap
    let projects: [String: String]
    let latest: DenseAgentMap.Latest
    let onRootsChange: ([EpicMapGeometry.Node]) -> Void

    var body: some View {
        let projectsToPoll = latest.ticketProjects
        Color.clear
            .onChange(of: map, initial: true) { _, _ in syncTasks() }
            .onChange(of: projects) { _, _ in syncTasks() }
            .onChange(of: model.chains) { _, _ in syncTasks(); syncQueuedCounts() }
            .onChange(of: model.sessions) { _, _ in syncTasks(); syncQueuedCounts() }
            .onChange(of: model.beadsByCwd) { _, _ in syncTasks() }
            .onChange(of: model.attentionItems) { _, _ in syncTasks() }
            .onChange(of: SidebarDispatchQueue.shared.statuses, initial: true) { _, _ in syncQueuedCounts() }
            .task(id: projectsToPoll) {
                while !Task.isCancelled {
                    for cwd in projectsToPoll { model.loadBeads(cwd) }
                    await Nap.duration(.seconds(15))
                }
            }
    }

    private func syncTasks() {
        let prevRoots = latest.roots
        let changed = latest.syncTasks(map: map, projects: projects, model: model)
        if changed && latest.roots != prevRoots {
            onRootsChange(latest.roots)
        }
    }

    private func syncQueuedCounts() {
        latest.syncQueuedCounts(book: model.chains, sessions: model.sessions)
    }
}

/// Draws the map Canvas; observes CameraState and TransitionAnimator.settleRevision so pan/zoom
/// and transition ticks/settle never re-run DenseAgentMap.body.
private struct MapCanvasView: View {
    let latest: DenseAgentMap.Latest
    let cameraState: DenseAgentMap.CameraState
    let animator: DenseAgentMap.TransitionAnimator
    let selected: String?
    let revision: Int
    let viewport: EpicMapGeometry.Viewport
    let transitionActive: Bool

    var body: some View {
        let _ = revision
        let _ = animator.settleRevision
        let layout = latest.layout ?? latest.resolveLayout(in: viewport)
        let cam = cameraState.effective(layout: layout, viewport: viewport)
        let queuedCounts = latest.queuedCounts
        let animating = transitionActive && animator.isTransitioning
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !animating)) { timeline in
            let _ = timeline.date
            Canvas { context, size in
                if animating {
                    let now = animator.clock()
                    let snap = animator.snapshot(at: now)
                    DenseAgentMap.draw(&context, size: size, snapshot: snap, camera: cam,
                                       latest: latest, selected: selected, queuedCounts: queuedCounts,
                                       departingSessions: animator.departingSessions,
                                       drawRunning: true, time: now)
                } else {
                    DenseAgentMap.draw(&context, size: size, layout: layout, camera: cam,
                                       latest: latest, selected: selected, queuedCounts: queuedCounts)
                }
            }
        }
    }
}

/// Renders visible running pebbles (.working / .starting) on their own layer so the static map
/// stays off any animation clock. Active motion uses per-pebble Core Animation layers (zero
/// main-thread ticks); during layout transitions `MapCanvasView` paints running pebbles at their
/// interpolated frames and hands back to CA on settle; covered pauses/unmounts completely;
/// Reduce Motion or inactive windows paint the still form once with no clock.
struct MapRunningAgentsView: View {
    struct Item: Identifiable {
        var id: String { session.id }
        let session: MapSession
        let rect: CGRect
        let phase: Double
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    let latest: DenseAgentMap.Latest
    let cameraState: DenseAgentMap.CameraState
    let animator: DenseAgentMap.TransitionAnimator
    let revision: Int
    let viewport: EpicMapGeometry.Viewport
    let size: CGSize
    let covered: Bool

    static func shouldAnimate(covered: Bool, reduceMotion: Bool, scenePhase: ScenePhase) -> Bool {
        !covered && !reduceMotion && scenePhase == .active
    }

    static func visibleItems(
        latest: DenseAgentMap.Latest,
        layout: EpicMapGeometry.Layout,
        camera: EpicMapGeometry.Camera,
        viewport: EpicMapGeometry.Viewport,
        size: CGSize
    ) -> [Item] {
        let visibleBounds = CGRect(x: 0, y: 0, width: max(0, viewport.rect.maxX), height: size.height)
        guard !visibleBounds.isEmpty, !latest.runningSessionIDs.isEmpty else { return [] }
        let byID = latest.sessions
        let phases = latest.runningPhases
        var items: [Item] = []
        for cluster in layout.clusters {
            guard visibleBounds.intersects(camera.screen(cluster.frame)) else { continue }
            for agent in cluster.agents {
                guard let id = agent.node.sessionID,
                      latest.runningSessionIDs.contains(id),
                      let session = byID[id] else { continue }
                let rect = camera.screen(agent.frame)
                let margin = rect.width * 0.35
                guard visibleBounds.intersects(rect.insetBy(dx: -margin, dy: -margin)) else { continue }
                items.append(Item(session: session, rect: rect, phase: phases[id] ?? 0))
            }
        }
        return items
    }

    var body: some View {
        let _ = revision
        let _ = animator.settleRevision
        let canvasOwnsRunning = animator.isTransitioning && !reduceMotion && !covered && scenePhase == .active
        if !covered, !canvasOwnsRunning, !latest.runningSessionIDs.isEmpty, let layout = latest.layout {
            let cam = cameraState.effective(layout: layout, viewport: viewport)
            let visible = Self.visibleItems(latest: latest, layout: layout, camera: cam,
                                            viewport: viewport, size: size)
            if !visible.isEmpty {
                if Self.shouldAnimate(covered: covered, reduceMotion: reduceMotion, scenePhase: scenePhase) {
                    ZStack(alignment: .topLeading) {
                        ForEach(visible) { item in
                            let side = RunningPebbleView.frameSide(for: item.rect.width)
                            RunningPebbleView(
                                status: item.session.status,
                                provider: item.session.provider,
                                diameter: item.rect.width,
                                phase: item.phase
                            )
                            .frame(width: side, height: side)
                            .position(x: item.rect.midX, y: item.rect.midY)
                        }
                    }
                    .frame(width: size.width, height: size.height, alignment: .topLeading)
                } else {
                    Canvas { context, _ in
                        let perf = PerfMonitor.begin(.mapLayerDraw)
                        defer { PerfMonitor.end(.mapLayerDraw, perf) }
                        let marks = PebbleArt.resolveMarks(context)
                        for item in visible {
                            PebbleArt.draw(&context, status: item.session.status, provider: item.session.provider,
                                           at: CGPoint(x: item.rect.midX, y: item.rect.midY),
                                           diameter: item.rect.width, time: nil, phase: item.phase, marks: marks)
                        }
                    }
                }
            }
        }
    }
}

/// Small per-pebble Core Animation host for `.working` and `.starting` pebbles so active
/// animation runs on the render server with zero main-thread frame work (like `SpinningArcView`).
private struct RunningPebbleView: NSViewRepresentable {
    let status: MapStatus
    let provider: ProviderId
    let diameter: Double
    let phase: Double

    static func frameSide(for diameter: Double) -> CGFloat {
        CGFloat(ceil(max(diameter * 1.65, diameter + 14)))
    }

    func makeNSView(context: Context) -> RunningPebbleNSView {
        RunningPebbleNSView()
    }

    func updateNSView(_ view: RunningPebbleNSView, context: Context) {
        view.configure(status: status, provider: provider, diameter: diameter, phase: phase)
    }
}

@MainActor final class RunningPebbleNSView: NSView {
    private enum AnimMode: Equatable {
        case none
        case dotHalo
        case workingHaloAndOrbit(fullTier: Bool)
        case startingCreep
    }

    private static var tintedMarkCache: [ProviderId: CGImage] = [:]

    private let haloLayer = CAShapeLayer()
    private let coreLayer = CAShapeLayer()
    private let coreTintLayer = CAShapeLayer()
    private let trackLayer = CAShapeLayer()
    private let ringLayer = CAShapeLayer()
    private let markLayer = CALayer()
    private let badgeOutlineLayer = CAShapeLayer()
    private let badgeFillLayer = CAShapeLayer()
    private let badgeGlyphLayer = CAShapeLayer()

    private var status = MapStatus(state: .working, processGone: false)
    private var provider: ProviderId = .claude
    private var diameter: Double = 0
    private var phase: Double = 0
    private var animMode: AnimMode = .none
    private var lastLayoutProvider: ProviderId?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        for sub in [haloLayer, coreLayer, coreTintLayer, trackLayer, ringLayer,
                    markLayer, badgeOutlineLayer, badgeFillLayer, badgeGlyphLayer] {
            layer?.addSublayer(sub)
        }
        trackLayer.fillColor = nil
        ringLayer.fillColor = nil
        ringLayer.lineCap = .round
        markLayer.contentsGravity = .resizeAspect
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var activeAnimationKeys: [String] {
        (haloLayer.animationKeys() ?? []) + (ringLayer.animationKeys() ?? [])
    }

    func configure(status: MapStatus, provider: ProviderId, diameter: Double, phase: Double) {
        let changed = self.status != status || self.provider != provider
            || abs(self.diameter - diameter) > 0.05 || self.phase != phase
        guard changed else { return }
        self.status = status
        self.provider = provider
        self.diameter = diameter
        self.phase = phase
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard diameter > 0, bounds.width > 0, bounds.height > 0 else { return }
        let d = diameter, r = d / 2
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let state = status.state
        let scale = window?.backingScaleFactor ?? 2

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for sub in [haloLayer, coreLayer, coreTintLayer, trackLayer, ringLayer,
                    badgeOutlineLayer, badgeFillLayer, badgeGlyphLayer] {
            sub.frame = bounds
            sub.contentsScale = scale
        }
        markLayer.contentsScale = scale

        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = NSColor(AgentMapStyle.color(state)).cgColor
            let coreColor = NSColor(AgentMapStyle.core).cgColor
            let badgeInk = NSColor(AgentMapStyle.badgeInk).cgColor

            if d < PebbleArt.markTier {
                haloLayer.isHidden = false
                haloLayer.path = Self.circlePath(center: center, radius: r)
                haloLayer.fillColor = color
                haloLayer.strokeColor = nil
                haloLayer.opacity = 0.5

                coreLayer.isHidden = false
                coreTintLayer.isHidden = true
                trackLayer.isHidden = true
                ringLayer.isHidden = true
                markLayer.isHidden = true
                badgeOutlineLayer.isHidden = true
                badgeFillLayer.isHidden = true
                badgeGlyphLayer.isHidden = true

                if state == .working {
                    coreLayer.path = Self.circlePath(center: center, radius: r)
                    coreLayer.fillColor = color
                    coreLayer.strokeColor = nil
                    coreLayer.lineDashPattern = nil
                } else {
                    let w = max(1, r * 0.28)
                    let rr = r - w / 2
                    let seg = 2 * .pi * rr / 6
                    coreLayer.path = Self.circlePath(center: center, radius: rr)
                    coreLayer.fillColor = nil
                    coreLayer.strokeColor = color
                    coreLayer.lineWidth = w
                    coreLayer.lineCap = .butt
                    coreLayer.lineDashPattern = [NSNumber(value: seg * 0.55), NSNumber(value: seg * 0.45)]
                }
            } else {
                if state == .working {
                    haloLayer.isHidden = false
                    haloLayer.path = Self.circlePath(center: center, radius: r)
                    haloLayer.fillColor = color
                    haloLayer.strokeColor = nil
                    haloLayer.opacity = 0.09
                } else {
                    haloLayer.isHidden = true
                }

                let corePath = Self.circlePath(center: center, radius: r)
                coreLayer.isHidden = false
                coreLayer.path = corePath
                coreLayer.fillColor = coreColor
                coreLayer.strokeColor = nil
                coreLayer.lineDashPattern = nil

                coreTintLayer.isHidden = false
                coreTintLayer.path = corePath
                coreTintLayer.fillColor = color.copy(alpha: 0.149)

                ringLayer.isHidden = false
                if state == .working {
                    let w = max(1, d * 0.07), rr = r - w / 2
                    trackLayer.isHidden = false
                    trackLayer.path = Self.circlePath(center: center, radius: rr)
                    trackLayer.strokeColor = color.copy(alpha: 0.278)
                    trackLayer.lineWidth = w

                    let span = Double.pi * 0.55
                    let arc = CGMutablePath()
                    arc.addArc(center: center, radius: rr,
                               startAngle: .pi / 2 + span / 2, endAngle: .pi / 2 - span / 2,
                               clockwise: true)
                    ringLayer.path = arc
                    ringLayer.strokeColor = color
                    ringLayer.lineWidth = w
                    ringLayer.lineDashPattern = nil
                } else {
                    trackLayer.isHidden = true
                    let w = max(1, d * 0.06), rr = r - w / 2
                    let seg = 2 * .pi * rr / 12
                    ringLayer.path = Self.circlePath(center: center, radius: rr)
                    ringLayer.strokeColor = color
                    ringLayer.lineWidth = w
                    ringLayer.lineDashPattern = [NSNumber(value: seg * 0.5), NSNumber(value: seg * 0.5)]
                }

                let m = d * 0.56
                markLayer.isHidden = false
                markLayer.frame = CGRect(x: center.x - m / 2, y: center.y - m / 2, width: m, height: m)
                markLayer.opacity = status.processGone ? 0.6 : 1.0
                if lastLayoutProvider != provider || markLayer.contents == nil {
                    markLayer.contents = Self.tintedMark(for: provider)
                }

                // Layer space is y-up, so bottom-right is (+x, -y).
                let b = max(min(6.5, d * 0.23), d * 0.17)
                let bc = CGPoint(x: center.x + r * 0.7, y: center.y - r * 0.7)
                badgeOutlineLayer.isHidden = false
                badgeOutlineLayer.path = Self.circlePath(center: bc, radius: b + 1.5)
                badgeOutlineLayer.fillColor = badgeInk

                badgeFillLayer.isHidden = false
                badgeFillLayer.path = Self.circlePath(center: bc, radius: b)
                badgeFillLayer.fillColor = color

                badgeGlyphLayer.isHidden = false
                badgeGlyphLayer.path = Self.badgeGlyphPath(for: state, at: bc, size: b * 1.4)
                badgeGlyphLayer.fillColor = badgeInk
            }
        }

        lastLayoutProvider = provider
        syncAnimations()
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            needsLayout = true
            syncAnimations()
        } else {
            haloLayer.removeAllAnimations()
            ringLayer.removeAllAnimations()
            animMode = .none
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    private func desiredAnimMode() -> AnimMode {
        guard window != nil, diameter > 0 else { return .none }
        if diameter < PebbleArt.markTier { return .dotHalo }
        switch status.state {
        case .working: return .workingHaloAndOrbit(fullTier: diameter >= PebbleArt.fullTier)
        case .starting: return .startingCreep
        default: return .none
        }
    }

    private func syncAnimations() {
        let next = desiredAnimMode()
        guard next != animMode else { return }
        haloLayer.removeAllAnimations()
        ringLayer.removeAllAnimations()
        animMode = next
        let now = CACurrentMediaTime()

        switch next {
        case .none:
            break
        case .dotHalo:
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1.0
            scale.toValue = 1.6
            let opacity = CABasicAnimation(keyPath: "opacity")
            opacity.fromValue = 0.5
            opacity.toValue = 0.0
            let group = CAAnimationGroup()
            group.animations = [scale, opacity]
            group.duration = PebbleArt.haloPeriod
            group.repeatCount = .infinity
            group.isRemovedOnCompletion = false
            group.timeOffset = (now + phase * PebbleArt.haloPeriod).truncatingRemainder(dividingBy: PebbleArt.haloPeriod)
            haloLayer.add(group, forKey: "dotHalo")
        case let .workingHaloAndOrbit(fullTier):
            let half = PebbleArt.haloPeriod / 2
            let haloOffset = (now + phase * PebbleArt.haloPeriod).truncatingRemainder(dividingBy: PebbleArt.haloPeriod)
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1.18
            scale.toValue = 1.28
            scale.duration = half
            scale.autoreverses = true
            scale.repeatCount = .infinity
            scale.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            scale.isRemovedOnCompletion = false
            scale.timeOffset = haloOffset
            haloLayer.add(scale, forKey: "haloScale")
            if fullTier {
                let op = CABasicAnimation(keyPath: "opacity")
                op.fromValue = 0.09
                op.toValue = 0.16
                op.duration = half
                op.autoreverses = true
                op.repeatCount = .infinity
                op.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                op.isRemovedOnCompletion = false
                op.timeOffset = haloOffset
                haloLayer.add(op, forKey: "haloOpacity")
            }

            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -2 * Double.pi
            spin.duration = PebbleArt.orbitPeriod
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            spin.timeOffset = (now + phase * PebbleArt.orbitPeriod).truncatingRemainder(dividingBy: PebbleArt.orbitPeriod)
            ringLayer.add(spin, forKey: "orbit")
        case .startingCreep:
            let creep = CABasicAnimation(keyPath: "transform.rotation.z")
            creep.fromValue = 0
            creep.toValue = -2 * Double.pi
            creep.duration = PebbleArt.creepPeriod
            creep.repeatCount = .infinity
            creep.isRemovedOnCompletion = false
            creep.timeOffset = (now + phase * PebbleArt.creepPeriod).truncatingRemainder(dividingBy: PebbleArt.creepPeriod)
            ringLayer.add(creep, forKey: "creep")
        }
    }

    private static func circlePath(center: CGPoint, radius: Double) -> CGPath {
        CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                 width: 2 * radius, height: 2 * radius), transform: nil)
    }

    private static func badgeGlyphPath(for state: MapState, at c: CGPoint, size g: Double) -> CGPath {
        let pts: [(Double, Double)] = state == .working
            ? [(0.12, -0.55), (-0.34, 0.08), (-0.02, 0.08), (-0.12, 0.55), (0.34, -0.1), (0.02, -0.1)]
            : [(-0.26, -0.42), (0.42, 0), (-0.26, 0.42)]
        let path = CGMutablePath()
        for (i, pt) in pts.enumerated() {
            let p = CGPoint(x: c.x + pt.0 * g, y: c.y - pt.1 * g)
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        path.closeSubpath()
        return path
    }

    private static func tintedMark(for provider: ProviderId) -> CGImage? {
        if let cached = tintedMarkCache[provider] { return cached }
        guard let template = ProviderIcon.templateImage(for: provider) else { return nil }
        let px = 128
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: px, height: px)
        let full = NSRect(x: 0, y: 0, width: px, height: px)
        let src = template.size
        let drawRect: NSRect
        if src.width > 0 && src.height > 0 {
            let fit = min(CGFloat(px) / src.width, CGFloat(px) / src.height)
            let w = src.width * fit, h = src.height * fit
            drawRect = NSRect(x: (CGFloat(px) - w) / 2, y: (CGFloat(px) - h) / 2, width: w, height: h)
        } else {
            drawRect = full
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        template.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1)
        NSColor(AgentMapStyle.providerInk).set()
        full.fill(using: .sourceIn)
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = rep.cgImage else { return nil }
        tintedMarkCache[provider] = cg
        return cg
    }
}

/// Owns hoveredSessionID so pointer movement updates only .help and .contextMenu without
/// re-running DenseAgentMap.body or redrawing the Canvas.
struct MapInteractionOverlay<MenuContent: View>: View {
    let latest: DenseAgentMap.Latest
    let cameraState: DenseAgentMap.CameraState
    let panZoom: ChainGraphPanZoom
    let revision: Int
    let onTap: (CGPoint) -> Void
    @ViewBuilder let menu: (String?) -> MenuContent
    @State private var hoveredSessionID: String?

    var body: some View {
        let _ = revision
        let helpText = Self.helpText(for: hoveredSessionID, sessions: latest.sessions)
        Color.clear
            .contentShape(Rectangle())
            .help(helpText)
            .contextMenu { menu(hoveredSessionID) }
            .onTapGesture { point in onTap(point) }
            .gesture(DragGesture(minimumDistance: 4).onChanged { value in
                cameraState.pan(byX: value.translation.width - cameraState.dragTranslation.width,
                                y: value.translation.height - cameraState.dragTranslation.height)
                cameraState.dragTranslation = value.translation
            }.onEnded { _ in cameraState.dragTranslation = .zero })
            .onContinuousHover { phase in
                let next = Self.hoveredSession(for: phase, latest: latest,
                                               camera: cameraState.active, panZoom: panZoom)
                if hoveredSessionID != next { hoveredSessionID = next }
            }
    }

    static func hoveredSession(for phase: HoverPhase, latest: DenseAgentMap.Latest,
                               camera: EpicMapGeometry.Camera, panZoom: ChainGraphPanZoom) -> String? {
        switch phase {
        case let .active(point):
            panZoom.pointer = point
            guard let layout = latest.layout else { return nil }
            if case let .agent(_, _, id) = layout.hit(at: point, camera: camera, viewport: latest.viewport) {
                return id
            }
            return nil
        case .ended:
            panZoom.pointer = nil
            return nil
        }
    }

    static func helpText(for sessionID: String?, sessions: [String: MapSession]) -> String {
        sessionID.flatMap { sessions[$0] }
            .map { $0.title + " · " + AgentMapStyle.name($0.status.state) } ?? ""
    }
}

/// Positions an open branch drilldown card against the live camera without re-running DenseAgentMap.body.
private struct MapBranchCardOverlay<Card: View>: View {
    let anchor: CGRect
    let size: CGSize
    let latest: DenseAgentMap.Latest
    let cameraState: DenseAgentMap.CameraState
    let viewport: EpicMapGeometry.Viewport
    @ViewBuilder let card: () -> Card
    @State private var cardSize = CGSize(width: 380, height: 220)

    var body: some View {
        let cam = latest.layout.map { cameraState.effective(layout: $0, viewport: viewport) } ?? .init()
        let at = cam.screen(anchor)
        let visibleWidth = max(0, viewport.rect.maxX)
        card()
            .frame(width: min(380, max(0, visibleWidth - 24)))
            .onGeometryChange(for: CGSize.self) { $0.size } action: { cardSize = $0 }
            .offset(x: min(max(12, at.minX), max(12, visibleWidth - cardSize.width - 12)),
                    y: min(max(12, at.maxY + 8), max(12, size.height - cardSize.height - 48)))
    }
}

/// Bottom zoom/count chrome; observes only customZoom so panning does not re-run it.
private struct MapChromeView: View {
    let groupCount: Int
    let sessionCount: Int
    let fitZoom: Double
    let cameraState: DenseAgentMap.CameraState

    var body: some View {
        let zoom = cameraState.customZoom ?? fitZoom
        HStack(spacing: 10) {
            Text("\(groupCount) groups · \(sessionCount) sessions").lineLimit(1).minimumScaleFactor(0.7)
            Spacer(minLength: 0)
            Button("−") { cameraState.zoom(by: 1 / 1.25) }
            Text("\(Int(zoom * 100))%").monospacedDigit()
            Button("+") { cameraState.zoom(by: 1.25) }
            Button("Fit") { cameraState.fit() }
        }
        .font(.system(size: 10)).foregroundStyle(WorkspaceTheme.secondary).buttonStyle(.plain)
        .padding(12).background(WorkspaceTheme.canvas)
    }
}
