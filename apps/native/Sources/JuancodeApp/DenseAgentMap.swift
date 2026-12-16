import SwiftUI
import JuancodeCore
import JuancodeWire

/// Approved compact epic map. Geometry owns both the painted marks and their hit targets;
/// activity changes prioritize running sessions without changing ancestry or the drilldown path.
struct DenseAgentMap: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    let map: AgentMap
    let projects: [String: String]
    @Binding var selected: String?
    let openTerminal: (String) -> Void
    let browseTerminal: (String) -> Void
    struct TaskInput: Equatable {
        var epics: [EpicMapGeometry.Epic]
        var issues: [String: [BeadsIssue]]
        var book: ChainBook
        var sessions: [SessionMeta]
        var results: [AttentionItem]
        var map: AgentMap
    }
    struct ClusterMeta: Equatable {
        var title: String
        var subtitle: String
        var progressFraction: Double
        var working: Int
        var detail: String
        var chainSlug: String?
    }
    final class Latest {
        var layout: EpicMapGeometry.Layout?
        var tasks = EpicMapTasks(epics: [])
        var sessions: [String: MapSession] = [:]
        var titles: [String: String] = [:]
        var ticketStatuses: [String: String] = [:]
        var roots: [EpicMapGeometry.Node] = []
        var byEpic: [String: EpicMapGeometry.Epic] = [:]
        var byRoot: [String: EpicMapGeometry.Node] = [:]
        var clusterMeta: [String: ClusterMeta] = [:]
        private var taskInput: TaskInput?
        func resolveTasks(_ input: TaskInput) {
            guard input != taskInput else { return }
            let tasks = EpicMapTasks(epics: input.epics, issues: input.issues, book: input.book,
                sessions: input.sessions, results: input.results, map: input.map)
            let sessions = Dictionary(input.map.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var titles: [String: String] = [:]
            titles.reserveCapacity(tasks.tickets.count + input.book.chains.count + input.map.chains.count)
            var ticketStatuses: [String: String] = [:]
            ticketStatuses.reserveCapacity(tasks.tickets.count)
            for (id, ticket) in tasks.tickets {
                titles[id] = ticket.issue.title
                ticketStatuses[id] = ticket.issue.blocked ? "Blocked" : BeadsColumn.of(ticket.issue).title
            }
            for chain in input.book.chains {
                let key = "chain:" + chain.slug
                if titles[key] == nil { titles[key] = chain.name }
            }
            for chain in input.map.chains {
                let key = "chain:" + chain.slug
                if titles[key] == nil { titles[key] = chain.name }
            }
            let roots = EpicMapBranch.roots(tasks.epics)
            let byEpic = Dictionary(tasks.epics.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let byRoot = Dictionary(roots.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var meta: [String: ClusterMeta] = [:]
            meta.reserveCapacity(tasks.epics.count)
            for epic in tasks.epics {
                guard meta[epic.id] == nil, let root = byRoot[epic.id] else { continue }
                var ids = Set<String>()
                func collect(_ node: EpicMapGeometry.Node) {
                    if let id = node.sessionID { ids.insert(id) }
                    node.children.forEach(collect)
                }
                epic.lead.map(collect); epic.agents.forEach(collect)
                var done = 0, working = 0, rowCount = 0
                for id in ids {
                    guard let row = sessions[id] else { continue }
                    rowCount += 1
                    if row.status.state == .done { done += 1 }
                    if row.status.state.isRunning { working += 1 }
                }
                var taskIDs = Set<String>()
                func collectTasks(_ node: EpicMapGeometry.Node) {
                    if tasks.tickets[node.id] != nil { taskIDs.insert(node.id) }
                    node.children.forEach(collectTasks)
                }
                epic.agents.forEach(collectTasks)
                let completed = taskIDs.filter { tasks.tickets[$0]?.issue.isClosed == true }.count
                let progress = taskIDs.isEmpty ? (done, rowCount) : (completed, taskIDs.count)
                let detail = taskIDs.isEmpty ? "\(working) running · \(rowCount) sessions"
                    : "\(taskIDs.count) tasks · \(working) running"
                let clusterTitle = titles[root.id] ?? root.sessionID.flatMap { sessions[$0]?.title } ?? "Task branch"
                meta[epic.id] = ClusterMeta(
                    title: clusterTitle,
                    subtitle: "\(MapProjects.name(epic.project)) · \(progress.0)/\(progress.1) done",
                    progressFraction: Double(progress.0) / Double(max(1, progress.1)),
                    working: working,
                    detail: detail,
                    chainSlug: root.id.hasPrefix("chain:") ? String(root.id.dropFirst(6)) : nil
                )
            }
            self.tasks = tasks
            self.sessions = sessions
            self.titles = titles
            self.ticketStatuses = ticketStatuses
            self.roots = roots
            self.byEpic = byEpic
            self.byRoot = byRoot
            self.clusterMeta = meta
            taskInput = input
        }
        func title(_ node: EpicMapGeometry.Node) -> String {
            titles[node.id] ?? node.sessionID.flatMap { sessions[$0]?.title } ?? "Task branch"
        }
        func taskStatus(_ node: EpicMapGeometry.Node) -> String {
            if let status = ticketStatuses[node.id] { return status }
            return node.sessionID.flatMap { sessions[$0] }.map { AgentMapStyle.name($0.status.state) } ?? "Task branch"
        }
        var viewport = EpicMapGeometry.Viewport(size: .zero)
        private var epics: [EpicMapGeometry.Epic] = []
        private var columns = 0
        private var runningSessionIDs: Set<String> = []

        func resolve(_ input: [EpicMapGeometry.Epic], in viewport: EpicMapGeometry.Viewport,
                     runningSessionIDs: Set<String>) -> EpicMapGeometry.Layout {
            let count = max(1, Int(max(0, viewport.rect.width - 32) / EpicMapGeometry.columnWidth))
            if layout == nil || input != epics || count != columns || runningSessionIDs != self.runningSessionIDs {
                layout = EpicMapGeometry.layout(input, in: viewport, runningSessionIDs: runningSessionIDs)
                epics = input; columns = count
                self.runningSessionIDs = runningSessionIDs
            }
            self.viewport = viewport
            return layout!
        }
    }
    @State private var latest = Latest()
    @State private var camera: EpicMapGeometry.Camera?
    @State private var dragTranslation = CGSize.zero
    /// A pebble's Hand Off… / Delete… awaiting the same confirmation the sidebar asks.
    @State private var handingOff: MapSession?
    @State private var deleting: SessionMeta?
    @State private var hoveredSessionID: String?
    @State private var killing: SessionMeta?
    @State private var ticketDetail: WorkspaceTicketKey?
    @State private var branchCardSize = CGSize(width: 380, height: 220)
    @Binding var branch: EpicMapBranch
    var clearSelection: () -> Void = {}
    @State private var panZoom = ChainGraphPanZoom()
    @FocusState private var focused: Bool

    private var activeCamera: EpicMapGeometry.Camera {
        get {
            guard let layout = latest.layout else { return .init() }
            return camera.map { layout.constrained($0, in: latest.viewport) } ?? layout.fit(in: latest.viewport)
        }
        nonmutating set {
            guard let layout = latest.layout, !layout.bounds.isEmpty, !latest.viewport.rect.isEmpty else { return }
            let bounded = layout.constrained(newValue, in: latest.viewport)
            if bounded != (camera ?? layout.fit(in: latest.viewport)) { camera = bounded }
        }
    }

    private func pan(byX dx: CGFloat, y dy: CGFloat) {
        let base = activeCamera
        activeCamera = .init(zoom: base.zoom, pan: CGPoint(x: base.pan.x + dx, y: base.pan.y + dy))
    }

    private var ticketProjects: [String] {
        let ids = Set(map.sessions.map(\.id))
        return Set(model.sessions.filter { ids.contains($0.id) }.map(\.cwd)).sorted()
    }
    private var taskMap: EpicMapTasks { latest.tasks }
    private func refreshTasks() {
        latest.resolveTasks(TaskInput(epics: EpicMapGeometry.epics(from: map, projects: projects),
            issues: Dictionary(uniqueKeysWithValues: ticketProjects.compactMap { cwd in model.beads(cwd).map { (cwd, $0.issues) } }),
            book: model.chains, sessions: model.sessions, results: model.attentionItems ?? [], map: map))
    }
    private var epics: [EpicMapGeometry.Epic] { taskMap.epics }
    private var roots: [EpicMapGeometry.Node] { latest.roots }
    private var sessions: [String: MapSession] { latest.sessions }

    var body: some View {
        let _ = PerfMonitor.record(.mapBody)
        let queuedCounts = Dictionary(grouping: SidebarDispatchQueue.shared.rows(book: model.chains, sessions: model.sessions)
            .filter { $0.state == .queued }, by: \.chain).mapValues(\.count)
        GeometryReader { proxy in
            let _ = refreshTasks()
            let viewport = EpicMapGeometry.Viewport(size: proxy.size, trailing: 0, top: 16, bottom: 48)
            let layout = latest.resolve(epics, in: viewport,
                runningSessionIDs: Set(map.sessions.filter { $0.status.state.isRunning }.map(\.id)))
            let cam = activeCamera
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    Self.draw(&context, size: size, layout: layout, camera: cam, latest: latest,
                              selected: selected, queuedCounts: queuedCounts)
                }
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
                    .help(hoveredSessionID.flatMap { sessions[$0] }.map { $0.title + " · " + AgentMapStyle.name($0.status.state) } ?? "")
                    .contextMenu { sessionMenu(hoveredSessionID) }
                    .contentShape(Rectangle())
                    .onTapGesture { point in
                        focused = true
                        switch layout.hit(at: point, camera: cam, viewport: viewport) {
                        case let .agent(_, node, session):
                            if let session { openTerminal(session) }
                            else { branch.open(node, in: roots) }
                        case let .disclosure(epic, node):
                            // The epic lead and its synthetic root share a seat; open its workers.
                            branch.open(node == epics.first(where: { $0.id == epic })?.lead?.id ? epic : node, in: roots)
                        case let .epic(id), let .overflow(id): branch.open(id, in: roots)
                        case nil:
                            branch = EpicMapBranch()
                            clearSelection()
                        }
                    }
                    .gesture(DragGesture(minimumDistance: 4).onChanged { value in
                        pan(byX: value.translation.width - dragTranslation.width,
                            y: value.translation.height - dragTranslation.height)
                        dragTranslation = value.translation
                    }.onEnded { _ in dragTranslation = .zero })
                    .onContinuousHover { phase in hover(phase, layout: layout, camera: cam, viewport: viewport) }
                runningAgents(layout, camera: cam, bounds: CGRect(origin: .zero, size: proxy.size))
                    .allowsHitTesting(false).accessibilityHidden(true)
                if let node = branch.nodes(in: roots).last {
                    let anchor = layout.anchors[node.id]
                        ?? layout.clusters.first(where: { $0.id == node.id })?.agents.first?.frame ?? .zero
                    let at = cam.screen(anchor)
                    branchCard(node, size: proxy.size)
                        .onHover { if $0 { panZoom.pointer = nil } }
                        .frame(width: min(380, max(0, proxy.size.width - 24)))
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { branchCardSize = $0 }
                        .offset(x: min(max(12, at.minX), max(12, proxy.size.width - branchCardSize.width - 12)),
                                y: min(max(12, at.maxY + 8), max(12, proxy.size.height - branchCardSize.height - 48)))
                }
            }
            .background(WorkspaceTheme.canvas)
            .overlay(alignment: .bottom) { chrome(layout, cam: cam, viewport: viewport) }
            .overlay {
                if epics.isEmpty { Text("No agent sessions in this scope").foregroundStyle(WorkspaceTheme.secondary) }
            }
            .clipped()
            .focusable().focused($focused).focusEffectDisabled()
            .onKeyPress(keys: [.escape, .leftArrow, .rightArrow, .upArrow, .downArrow, .tab, .return, "+", "=", "-", "0"]) {
                handleKey($0, camera: cam, viewport: viewport)
            }
            .onAppear {
                focused = true
                panZoom.install(pan: { pan(byX: $0, y: $1) }, zoomBy: { factor, point in
                    let base = activeCamera
                    activeCamera = base.zoomed(to: min(3, max(0.12, base.zoom * factor)),
                                         around: point ?? CGPoint(x: latest.viewport.rect.midX, y: latest.viewport.rect.midY))
                })
            }
            .onDisappear {
                panZoom.remove()
                dragTranslation = .zero
            }
            .onChange(of: model.agentMapFocusScope) { _, scope in
                if case let .chains(slugs) = scope, let slug = slugs.sorted().first {
                    let id = "chain:" + slug
                    branch.open(id, in: roots)
                    if let frame = layout.clusters.first(where: { $0.id == id })?.frame {
                        activeCamera = cam.focused(on: frame, in: viewport)
                    }
                }
            }
            .onChange(of: roots) { _, next in branch.reconcile(in: next) }
            .onChange(of: proxy.size) { previous, next in
                // A terminal or full-width tool can leave the mounted map no canvas.
                // Refit when it becomes visible instead of reusing a zero-width focus.
                if previous.width <= 0 && next.width > 0 { camera = nil }
                else if camera != nil && !viewport.rect.isEmpty { camera = cam }
            }
            .onChange(of: selected) { _, id in
                guard let id else { focused = true; return }
                guard !viewport.rect.isEmpty, let rect = layout.sessionAnchors[id] else { return }
                if !viewport.rect.contains(cam.screen(CGPoint(x: rect.midX, y: rect.midY))) {
                    activeCamera = cam.focused(on: rect, in: viewport)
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
        .task(id: ticketProjects) {
            while !Task.isCancelled {
                for cwd in ticketProjects { model.loadBeads(cwd) }
                await Nap.duration(.seconds(15))
            }
        }
    }

    private func hover(_ phase: HoverPhase, layout: EpicMapGeometry.Layout,
                       camera: EpicMapGeometry.Camera, viewport: EpicMapGeometry.Viewport) {
        switch phase {
        case let .active(point):
            panZoom.pointer = point
            if case let .agent(_, _, id) = layout.hit(at: point, camera: camera, viewport: viewport) {
                hoveredSessionID = id
            } else { hoveredSessionID = nil }
        case .ended: panZoom.pointer = nil; hoveredSessionID = nil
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

    private func handleKey(_ press: KeyPress, camera cam: EpicMapGeometry.Camera,
                           viewport: EpicMapGeometry.Viewport) -> KeyPress.Result {
        let nav = MapNavigation(map)
        switch press.key {
        case .escape: return branch.back() ? .handled : .ignored
        case .leftArrow, .upArrow:
            if branch.back() { return .handled }
            let next = selected.flatMap { press.key == .upArrow ? nav.dispatcher(of: $0) : nav.sibling(of: $0, step: -1) }
            guard let next else { return .ignored }
            browseTerminal(next)
        case .rightArrow, .downArrow:
            if let first = branch.nodes(in: roots).last?.children.first {
                branch.open(first.id, in: roots)
            } else if let id = selected.flatMap({ press.key == .downArrow ? nav.children[$0]?.first : nav.sibling(of: $0, step: 1) }) ?? map.sessions.first?.id {
                browseTerminal(id)
            }
        case .tab:
            guard let id = MapAttention.tab(from: selected, in: MapAttention.tabOrder(map), back: press.modifiers.contains(.shift)) else { return .ignored }
            browseTerminal(id)
        case .return:
            guard let id = branch.nodes(in: roots).last?.sessionID ?? selected ?? map.sessions.first?.id else { return .ignored }
            openTerminal(id)
        case "0": camera = nil
        case "+", "=", "-":
            activeCamera = cam.zoomed(to: min(3, max(0.12, cam.zoom * (press.key == "-" ? 0.8 : 1.25))),
                around: CGPoint(x: viewport.rect.midX, y: viewport.rect.midY))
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

    // Keep layout, labels and inactive agents off the animation clock.
    @ViewBuilder private func runningAgents(_ layout: EpicMapGeometry.Layout, camera: EpicMapGeometry.Camera,
                                           bounds: CGRect) -> some View {
        let byID = sessions
        let visible = layout.clusters.flatMap(\.agents).compactMap { agent -> (MapSession, CGRect)? in
            guard let id = agent.node.sessionID, let session = byID[id], session.status.state.isRunning else { return nil }
            let rect = camera.screen(agent.frame)
            return bounds.intersects(rect) ? (session, rect) : nil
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

    private func chrome(_ layout: EpicMapGeometry.Layout, cam: EpicMapGeometry.Camera,
                        viewport: EpicMapGeometry.Viewport) -> some View {
        HStack(spacing: 10) {
            Text("\(epics.count) groups · \(map.sessions.count) sessions").lineLimit(1).minimumScaleFactor(0.7)
            Spacer(minLength: 0)
            Button("−") { activeCamera = cam.zoomed(to: max(0.12, cam.zoom / 1.25), around: CGPoint(x: viewport.rect.midX, y: viewport.rect.midY)) }
            Text("\(Int(cam.zoom * 100))%").monospacedDigit()
            Button("+") { activeCamera = cam.zoomed(to: min(3, cam.zoom * 1.25), around: CGPoint(x: viewport.rect.midX, y: viewport.rect.midY)) }
            Button("Fit") { camera = nil }
        }
        .font(.system(size: 10)).foregroundStyle(WorkspaceTheme.secondary).buttonStyle(.plain)
        .padding(12).background(WorkspaceTheme.canvas)
    }
}
