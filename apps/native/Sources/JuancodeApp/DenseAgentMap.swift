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
                for session in mapSessions {
                    if sessions[session.id] == nil { sessions[session.id] = session }
                    if session.status.state.isRunning { running.insert(session.id) }
                }
                self.sessions = sessions
                self.runningSessionIDs = running
            }

            var titles = baseTitles
            for chain in map.chains {
                let key = "chain:" + chain.slug
                if titles[key] == nil { titles[key] = chain.name }
            }
            var meta: [String: ClusterMeta] = [:]
            meta.reserveCapacity(epicSummaries.count)
            for summary in epicSummaries {
                var done = 0, working = 0, rowCount = 0
                for id in summary.sessionIDs {
                    guard let row = sessions[id] else { continue }
                    rowCount += 1
                    if row.status.state == .done { done += 1 }
                    if row.status.state.isRunning { working += 1 }
                }
                let progress = summary.taskCount == 0 ? (done, rowCount) : (summary.completedTasks, summary.taskCount)
                let detail = summary.taskCount == 0 ? "\(working) running · \(rowCount) sessions"
                    : "\(summary.taskCount) tasks · \(working) running"
                let clusterTitle = titles[summary.rootID] ?? summary.rootSessionID.flatMap { sessions[$0]?.title } ?? "Task branch"
                meta[summary.id] = ClusterMeta(
                    title: clusterTitle,
                    subtitle: "\(summary.projectName) · \(progress.0)/\(progress.1) done",
                    progressFraction: Double(progress.0) / Double(max(1, progress.1)),
                    working: working,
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
            if layout == nil || resolvedTasksRevision != tasksRevision || count != columns
                || runningSessionIDs != layoutRunningSessionIDs {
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

    @State private var latest = Latest()
    @State private var cameraState = CameraState()
    /// A pebble's Hand Off… / Delete… awaiting the same confirmation the sidebar asks.
    @State private var handingOff: MapSession?
    @State private var deleting: SessionMeta?
    @State private var killing: SessionMeta?
    @State private var ticketDetail: WorkspaceTicketKey?
    /// Width of sliding trailing side panels covering the right edge of the stable map container.
    /// Used for fit, pan clamping, hit-testing and recentering without reflowing layout columns.
    var trailingInset: CGFloat = 0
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
            let fitZoom = layout.fit(in: viewport).zoom
            ZStack(alignment: .topLeading) {
                MapCanvasView(latest: latest, cameraState: cameraState, selected: selected,
                              revision: revision, viewport: viewport)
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
                MapRunningAgentsView(latest: latest, cameraState: cameraState,
                                     revision: revision, viewport: viewport, size: proxy.size)
                    .allowsHitTesting(false).accessibilityHidden(true)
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
            Text("\(node.children.count) child tasks").foregroundStyle(WorkspaceTheme.secondary)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(node.children, id: \.id) { child in
                        Button { branch.open(child.id, in: roots) } label: {
                            HStack(spacing: 8) {
                                if let session = child.sessionID.flatMap({ sessions[$0] }) {
                                    if session.status.state.isRunning {
                                        WorkingSpinner(color: AgentMapStyle.color(session.status.state))
                                    } else {
                                        Image(systemName: session.status.state == .done ? "checkmark.circle" : "circle.fill")
                                            .foregroundStyle(AgentMapStyle.color(session.status.state))
                                    }
                                    Text(title(child)).lineLimit(2)
                                    Spacer(minLength: 4)
                                    Text(child.children.isEmpty ? taskStatus(child) : "\(child.children.count) tasks ›")
                                        .foregroundStyle(WorkspaceTheme.secondary)
                                } else {
                                    Text(title(child)); Spacer()
                                    Text(child.children.isEmpty ? taskStatus(child) : "\(child.children.count) tasks ›")
                                        .foregroundStyle(WorkspaceTheme.secondary)
                                }
                            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                                .background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 5))
                        }.buttonStyle(.plain)
                        .contextMenu { sessionMenu(child.sessionID) }
                    }
                    if node.children.isEmpty {
                        Text(taskStatus(node)).foregroundStyle(WorkspaceTheme.secondary)
                    }
                }
            }.frame(height: node.children.isEmpty ? 24 : min(CGFloat(node.children.count) * 42, max(40, min(260, size.height - 190))))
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
        func label(_ text: String, in rect: CGRect, size: Double = 11, color: Color = WorkspaceTheme.text) {
            let fontSize = size * cam.zoom
            guard fontSize >= 2.5 else { return }
            let r = cam.screen(rect)
            guard bounds.intersects(r) else { return }
            let resolved = ctx.resolve(Text(text).font(.system(size: fontSize)).foregroundColor(color))
            var clipped = ctx
            clipped.clip(to: Path(r))
            clipped.draw(resolved, in: r)
        }
        let tasks = latest.tasks.tickets
        let bySession = latest.sessions
        let clusterMeta = latest.clusterMeta
        let marks = EpicMapGeometry.leadDiameter * cam.zoom >= PebbleArt.markTier ? PebbleArt.resolveMarks(ctx) : [:]
        var drawn = 0
        for cluster in layout.clusters {
            guard bounds.intersects(cam.screen(cluster.frame)) else { continue }
            guard let meta = clusterMeta[cluster.id] else { continue }
            drawn += 1
            label(meta.title, in: cluster.title, size: 12)
            label(meta.subtitle, in:
                    CGRect(x: cluster.title.minX, y: cluster.title.minY + 33, width: cluster.title.width, height: 16),
                  size: 10, color: WorkspaceTheme.secondary)
            let track = cam.screen(CGRect(x: cluster.title.minX, y: cluster.title.maxY + 4, width: cluster.title.width, height: 2))
            ctx.fill(Path(track), with: .color(WorkspaceTheme.border))
            ctx.fill(Path(CGRect(x: track.minX, y: track.minY, width: track.width * meta.progressFraction, height: track.height)), with: .color(WorkspaceTheme.inProgress))
            for agent in cluster.agents {
                let r = cam.screen(agent.frame)
                if let s = agent.node.sessionID.flatMap({ bySession[$0] }) {
                    if s.id == selected {
                        let halo = Path(ellipseIn: r.insetBy(dx: -3, dy: -3))
                        ctx.fill(halo, with: .color(WorkspaceTheme.focus.opacity(0.16)))
                        ctx.stroke(halo, with: .color(WorkspaceTheme.focus), lineWidth: 1.5)
                    }
                    if !s.status.state.isRunning {
                        PebbleArt.draw(&ctx, status: s.status, provider: s.provider,
                                       at: CGPoint(x: r.midX, y: r.midY), diameter: r.width, marks: marks)
                    }
                } else {
                    ctx.stroke(Path(ellipseIn: r), with: .color(WorkspaceTheme.secondary), lineWidth: 1)
                    label(tasks[agent.node.id] == nil ? "O" : "◇", in: agent.frame.insetBy(dx: 9, dy: 7))
                }
                if let disclosure = agent.disclosure {
                    label("\(agent.node.children.count) ›", in: disclosure, size: 10, color: WorkspaceTheme.accent)
                }
            }
            if let overflow = cluster.overflow { label("+\(cluster.overflowCount)", in: overflow, size: 12) }
            let queued = meta.chainSlug.map { queuedCounts[$0, default: 0] } ?? 0
            label(queued > 0 ? "\(meta.working) running · \(queued) queued" : meta.detail,
                  in: cluster.metadata, size: 10, color: WorkspaceTheme.secondary)
        }
        return drawn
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

/// Draws the static map Canvas; observes CameraState so pan/zoom redraw only this view.
private struct MapCanvasView: View {
    let latest: DenseAgentMap.Latest
    let cameraState: DenseAgentMap.CameraState
    let selected: String?
    let revision: Int
    let viewport: EpicMapGeometry.Viewport

    var body: some View {
        let _ = revision
        let layout = latest.layout ?? latest.resolveLayout(in: viewport)
        let cam = cameraState.effective(layout: layout, viewport: viewport)
        let queuedCounts = latest.queuedCounts
        Canvas { context, size in
            DenseAgentMap.draw(&context, size: size, layout: layout, camera: cam,
                               latest: latest, selected: selected, queuedCounts: queuedCounts)
        }
    }
}

/// Keeps layout, labels and inactive agents off the 24fps animation clock.
private struct MapRunningAgentsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    let latest: DenseAgentMap.Latest
    let cameraState: DenseAgentMap.CameraState
    let revision: Int
    let viewport: EpicMapGeometry.Viewport
    let size: CGSize

    var body: some View {
        let _ = revision
        if !latest.runningSessionIDs.isEmpty, let layout = latest.layout {
            let cam = cameraState.effective(layout: layout, viewport: viewport)
            let bounds = CGRect(origin: .zero, size: size)
            let byID = latest.sessions
            let visible: [(MapSession, CGRect)] = layout.clusters.flatMap { cluster -> [(MapSession, CGRect)] in
                guard bounds.intersects(cam.screen(cluster.frame)) else { return [] }
                return cluster.agents.compactMap { agent in
                    guard let id = agent.node.sessionID, let session = byID[id], session.status.state.isRunning else { return nil }
                    let rect = cam.screen(agent.frame)
                    return bounds.intersects(rect) ? (session, rect) : nil
                }
            }
            if !visible.isEmpty {
                let paused = reduceMotion || scenePhase != .active
                TimelineView(.animation(minimumInterval: 1.0 / 24, paused: paused)) { tick in
                    let time = paused ? nil : tick.date.timeIntervalSinceReferenceDate
                    Canvas { context, _ in
                        let perf = PerfMonitor.begin(.mapLayerDraw)
                        defer { PerfMonitor.end(.mapLayerDraw, perf) }
                        let marks = PebbleArt.resolveMarks(context)
                        for (session, rect) in visible {
                            let phase = Double(abs(session.seatKey.hashValue % 1000)) / 1000
                            PebbleArt.draw(&context, status: session.status, provider: session.provider,
                                at: CGPoint(x: rect.midX, y: rect.midY), diameter: rect.width,
                                time: time, phase: phase, marks: marks)
                        }
                    }
                }
            }
        }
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
