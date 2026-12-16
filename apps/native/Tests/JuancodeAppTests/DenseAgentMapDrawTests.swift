import AppKit
import Observation
import SwiftUI
import Testing
import JuancodeWire
@testable import JuancodeCore
@testable import JuancodeClient
@testable import JuancodeApp

@MainActor @Observable final class DenseMapDrawProbeState {
    var selected: String? = "chain-000-lead"
    var branch = EpicMapBranch()
    var covered = false
    var scenePhase: ScenePhase = .active
}

@MainActor @Observable final class DenseMapLiveTransitionState {
    var map: AgentMap
    var branch = EpicMapBranch()
    init(map: AgentMap) { self.map = map }
}

@MainActor private struct DenseMapLiveTransitionHost: View {
    let state: DenseMapLiveTransitionState
    var body: some View {
        DenseAgentMap(map: state.map, projects: [:], selected: .constant(nil),
                      openTerminal: { _ in }, browseTerminal: { _ in },
                      covered: false,
                      branch: Binding(get: { state.branch }, set: { state.branch = $0 }))
            .environment(\.scenePhase, .active)
    }
}

@MainActor private struct DenseMapDrawHost: View {
    let map: AgentMap
    let projects: [String: String]
    let state: DenseMapDrawProbeState
    var browseTerminal: (String) -> Void = { _ in }
    var body: some View {
        DenseAgentMap(map: map, projects: projects,
                      selected: Binding(get: { state.selected }, set: { state.selected = $0 }),
                      openTerminal: { _ in }, browseTerminal: browseTerminal,
                      covered: state.covered,
                      branch: Binding(get: { state.branch }, set: { state.branch = $0 }))
            .environment(\.scenePhase, state.scenePhase)
    }
}

@MainActor @Suite(.serialized) struct DenseAgentMapDrawTests {
    private static func ownerSizedFixture() -> (map: AgentMap, projects: [String: String], chains: [Chain], metas: [SessionMeta]) {
        let projectRoots = ["/work/alpha", "/work/beta", "/work/gamma"]
        let providers: [ProviderId] = [.claude, .codex, .opencode]
        let idleStates: [MapState] = [.done, .idle, .needsYou, .done, .exited]
        var chains: [MapChain] = []
        var unchained: [MapSession] = []
        var projects: [String: String] = [:]
        var bookChains: [Chain] = []
        var metas: [SessionMeta] = []

        func makeSession(_ id: String, title: String, state: MapState, project: String,
                         children: [MapSession] = [], role: String? = nil) -> MapSession {
            var s = MapSession(id: id, seatKey: id, title: title, role: role,
                               status: MapStatus(state: state, processGone: state == .exited),
                               predecessors: [], children: children, subchains: [])
            s.provider = providers[abs(id.hashValue) % providers.count]
            projects[id] = project
            metas.append(SessionMeta(id: id, provider: s.provider, cwd: project, title: title,
                                     status: state.isRunning ? .running : .exited, exitCode: 0,
                                     createdAt: 1, updatedAt: 1, cliSessionId: nil,
                                     skipPermissions: false, worktreePath: nil, usage: nil))
            return s
        }

        for i in 0..<100 {
            let slug = String(format: "chain-%03d", i)
            let proj = projectRoots[i % projectRoots.count]
            let workerCount = i < 57 ? 5 : 4
            var workers: [MapSession] = []
            for w in 0..<workerCount {
                let state: MapState = (i == 0 && w == 0) ? .working : idleStates[(i + w) % idleStates.count]
                workers.append(makeSession("\(slug)-w\(w)", title: "Worker \(w) on \(slug)", state: state, project: proj))
            }
            let lead = makeSession("\(slug)-lead", title: "Lead \(slug)", state: .done, project: proj,
                                   children: workers, role: "orchestrator")
            chains.append(MapChain(slug: slug, name: "Epic \(i): Improve pipeline \(slug)", project: proj,
                                   roots: [lead], subchains: []))
            bookChains.append(Chain(slug: slug, name: "Epic \(i): Improve pipeline \(slug)"))
        }
        for i in 100..<450 {
            let slug = String(format: "chain-%03d", i)
            bookChains.append(Chain(slug: slug, name: "Historical chain \(i)"))
        }
        for i in 0..<250 {
            let proj = projectRoots[i % projectRoots.count]
            let state = idleStates[i % idleStates.count]
            unchained.append(makeSession(String(format: "solo-%03d", i), title: "Solo task \(i) investigating perf",
                                         state: state, project: proj))
        }
        let map = AgentMap(chains: chains, unchained: unchained, links: [])
        return (map, projects, bookChains, metas)
    }

    @Test func precomputedLookupsResolveTitlesStatusesAndClusterMeta() {
        let lead = MapSession(id: "s-lead", seatKey: "s-lead", title: "Lead session", role: "orchestrator",
                              status: MapStatus(state: .working, processGone: false),
                              predecessors: [], children: [], subchains: [])
        let worker = MapSession(id: "s-done", seatKey: "s-done", title: "Done worker", role: nil,
                                status: MapStatus(state: .done, processGone: false),
                                predecessors: [], children: [], subchains: [])
        let solo = MapSession(id: "s-solo", seatKey: "s-solo", title: "Solo title", role: nil,
                              status: MapStatus(state: .needsYou, processGone: false),
                              predecessors: [], children: [], subchains: [])
        var chainLead = lead
        chainLead.children = [worker]
        let map = AgentMap(
            chains: [
                MapChain(slug: "book-win", name: "Map name", project: "/work/alpha", roots: [chainLead], subchains: []),
                MapChain(slug: "map-only", name: "Map only chain", project: "/work/alpha", roots: [], subchains: []),
            ],
            unchained: [solo],
            links: []
        )
        let book = ChainBook([Chain(slug: "book-win", name: "Book name")])
        let latest = DenseAgentMap.Latest()
        latest.resolveTasks(.init(
            epics: EpicMapGeometry.epics(from: map, projects: ["s-solo": "/work/alpha"]),
            issues: [:], book: book, sessions: [], results: [], map: map
        ), map: map)

        #expect(latest.sessions.count == 3)
        #expect(latest.roots.count == 3)
        #expect(latest.byEpic.count == 3)
        #expect(latest.byRoot.count == 3)
        #expect(latest.title(.init(id: "chain:book-win", sessionID: "s-lead")) == "Book name")
        #expect(latest.title(.init(id: "chain:map-only")) == "Map only chain")
        #expect(latest.title(.init(id: "session:s-solo", sessionID: "s-solo")) == "Solo title")
        #expect(latest.title(.init(id: "unknown")) == "Task branch")

        #expect(latest.taskStatus(.init(id: "session:s-solo", sessionID: "s-solo")) == AgentMapStyle.name(.needsYou))
        #expect(latest.taskStatus(.init(id: "unknown")) == "Task branch")

        let meta = latest.clusterMeta["chain:book-win"]
        #expect(meta?.title == "Book name")
        #expect(meta?.subtitle == "alpha · 1/2 done")
        #expect(meta?.progressFraction == 0.5)
        #expect(meta?.working == 1)
        #expect(meta?.detail == "1 running · 2 sessions")
        #expect(meta?.chainSlug == "book-win")

        // Ticket title and status take precedence over chain and session fallbacks.
        let cwd = "/work/alpha"
        let openIssue = BeadsIssue(id: "epic-1", title: "Ticket epic title", status: "in_progress", priority: 1,
                                   issueType: "epic", parent: nil, dependencyCount: 0, dependentCount: 2,
                                   ready: false, blocked: false)
        let blockedIssue = BeadsIssue(id: "epic-1.1", title: "Blocked child", status: "open", priority: 1,
                                      issueType: "task", parent: "epic-1", dependencyCount: 1, dependentCount: 0,
                                      ready: false, blocked: true)
        let closedIssue = BeadsIssue(id: "epic-1.2", title: "Closed child", status: "closed", priority: 2,
                                     issueType: "task", parent: "epic-1", dependencyCount: 0, dependentCount: 0,
                                     ready: false, blocked: false)
        let ticketMeta = SessionMeta(id: "s-lead", provider: .claude, cwd: cwd, title: "Lead session",
                                     status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                                     cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let ticketBook = ChainBook([Chain(slug: "book-win", name: "Book name",
                                          members: [.init(kind: .session, ref: "s-lead", role: "orchestrator")],
                                          epic: "epic-1")])
        latest.resolveTasks(.init(
            epics: EpicMapGeometry.epics(from: map, projects: ["s-solo": cwd]),
            issues: [cwd: [openIssue, blockedIssue, closedIssue]],
            book: ticketBook, sessions: [ticketMeta], results: [], map: map
        ), map: map)
        let blockedNodeID = "ticket:\(cwd.utf8.count):\(cwd):epic-1.1"
        #expect(latest.title(.init(id: "chain:book-win", sessionID: "s-lead")) == "Ticket epic title")
        #expect(latest.title(.init(id: blockedNodeID)) == "Blocked child")
        #expect(latest.taskStatus(.init(id: blockedNodeID)) == "Blocked")
        #expect(latest.clusterMeta["chain:book-win"]?.subtitle == "alpha · 1/2 done")
        #expect(latest.clusterMeta["chain:book-win"]?.detail == "2 tasks · 1 running")
    }

    @Test func drawCullsOffscreenClustersAndScalesWithVisibleClusters() throws {
        let fixture = Self.ownerSizedFixture()
        #expect(fixture.map.sessions.count == 807)
        let latest = DenseAgentMap.Latest()
        latest.resolveTasks(.init(
            epics: EpicMapGeometry.epics(from: fixture.map, projects: fixture.projects),
            issues: [:], book: ChainBook(fixture.chains),
            sessions: fixture.metas, results: [], map: fixture.map
        ), map: fixture.map)
        let canvasSize = CGSize(width: 1200, height: 800)
        let viewport = EpicMapGeometry.Viewport(size: canvasSize, trailing: 0, top: 16, bottom: 48)
        let running = Set(fixture.map.sessions.filter { $0.status.state.isRunning }.map(\.id))
        let layout = latest.resolve(latest.tasks.epics, in: viewport, runningSessionIDs: running)
        #expect(layout.clusters.count == 350)

        func render(camera: EpicMapGeometry.Camera, drawSize: CGSize = canvasSize) -> (drawn: Int, ms: Double) {
            var drawn = -1
            var ms = 0.0
            let renderer = ImageRenderer(content: Canvas { ctx, _ in
                let t0 = CACurrentMediaTime()
                drawn = DenseAgentMap.draw(&ctx, size: drawSize, layout: layout, camera: camera,
                                           latest: latest, selected: "chain-000-lead", queuedCounts: [:])
                ms = (CACurrentMediaTime() - t0) * 1000
            }.frame(width: canvasSize.width, height: canvasSize.height))
            renderer.scale = 1
            _ = renderer.cgImage
            return (drawn, ms)
        }

        let fit = render(camera: layout.fit(in: viewport))
        #expect(fit.drawn == 350)

        let firstCluster = try #require(layout.clusters.first)
        let zoom100 = render(camera: EpicMapGeometry.Camera(zoom: 1.0).focused(on: firstCluster.frame, in: viewport))
        #expect(zoom100.drawn > 0 && zoom100.drawn < 40)

        let singleCluster = render(camera: EpicMapGeometry.Camera(zoom: 3.0).focused(on: firstCluster.frame, in: viewport))
        #expect(singleCluster.drawn >= 1 && singleCluster.drawn <= 6)
        #expect(singleCluster.drawn < zoom100.drawn)

        // Zero-size canvas draws nothing.
        let empty = render(camera: layout.fit(in: viewport), drawSize: .zero)
        #expect(empty.drawn == 0)
    }

    @Test func hudRecordsDenseAgentMapBodyAndLayerDrawCounters() async throws {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        let state = DenseMapDrawProbeState()
        state.selected = "fable"
        let view = DenseMapDrawHost(map: AgentMapLowZoomTests.map, projects: [:], state: state).environment(app)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10000, y: -10000), size: CGSize(width: 960, height: 680)),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        defer { window.close() }
        await Nap.ms(100)

        PerfMonitor.shared.visible = true
        defer { PerfMonitor.shared.visible = false }
        state.selected = "solo1"
        await Nap.ms(1150)

        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapBody.rawValue] > 0)
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapLayerDraw.rawValue] > 0)
    }

    @Test func cameraStatePanAndZoomStayClampedWithinBounds() {
        let fixture = Self.ownerSizedFixture()
        let latest = DenseAgentMap.Latest()
        latest.resolveTasks(.init(
            epics: EpicMapGeometry.epics(from: fixture.map, projects: fixture.projects),
            issues: [:], book: ChainBook(fixture.chains),
            sessions: fixture.metas, results: [], map: fixture.map
        ), map: fixture.map)
        let viewport = EpicMapGeometry.Viewport(size: CGSize(width: 960, height: 680), trailing: 0, top: 16, bottom: 48)
        let layout = latest.resolveLayout(in: viewport)
        let cam = DenseAgentMap.CameraState()
        cam.attach(latest)

        #expect(cam.camera == nil)
        #expect(cam.customZoom == nil)
        #expect(cam.active == layout.fit(in: viewport))

        // Zoom in so panning has room, then verify customZoom stays stable across pans.
        cam.zoom(by: 2.0)
        let zoomed = cam.active
        #expect(zoomed.zoom > layout.fit(in: viewport).zoom)
        #expect(cam.customZoom == zoomed.zoom)

        cam.pan(byX: 40, y: 20)
        let panned = cam.active
        #expect(panned == layout.constrained(.init(zoom: zoomed.zoom, pan: CGPoint(x: zoomed.pan.x + 40, y: zoomed.pan.y + 20)), in: viewport))
        #expect(cam.customZoom == zoomed.zoom)

        // Extreme pan must clamp to layout.constrained (37fb7680 behaviour).
        cam.pan(byX: 1_000_000, y: 1_000_000)
        let clampedPos = cam.active
        #expect(clampedPos == layout.constrained(clampedPos, in: viewport))
        #expect(clampedPos.pan.x < 10_000 && clampedPos.pan.y < 10_000)

        cam.pan(byX: -1_000_000, y: -1_000_000)
        let clampedNeg = cam.active
        #expect(clampedNeg == layout.constrained(clampedNeg, in: viewport))

        // 0 -> >0 resize refits; normal resize re-clamps.
        cam.handleViewportResize(previous: .zero, next: CGSize(width: 960, height: 680))
        #expect(cam.camera == nil)
        #expect(cam.customZoom == nil)

        cam.zoom(by: 1.5)
        #expect(cam.camera != nil)
        cam.fit()
        #expect(cam.camera == nil)
        #expect(cam.customZoom == nil)
    }

    @Test func hoverTargetAndTooltipTrackPannedCamera() throws {
        let map = AgentMapLowZoomTests.map
        let latest = DenseAgentMap.Latest()
        latest.resolveTasks(.init(
            epics: EpicMapGeometry.epics(from: map),
            issues: [:], book: ChainBook([]),
            sessions: [], results: [], map: map
        ), map: map)
        let viewport = EpicMapGeometry.Viewport(size: CGSize(width: 960, height: 680), trailing: 0, top: 16, bottom: 48)
        let layout = latest.resolveLayout(in: viewport)
        let cam = DenseAgentMap.CameraState()
        cam.attach(latest)
        cam.zoom(by: 1.25)
        cam.pan(byX: -30, y: -20)

        let targetAgent = try #require(layout.clusters.first?.agents.first(where: { $0.node.sessionID != nil }))
        let targetID = try #require(targetAgent.node.sessionID)
        let screenRect = cam.active.screen(targetAgent.frame)
        let center = CGPoint(x: screenRect.midX, y: screenRect.midY)
        let panZoom = ChainGraphPanZoom()

        let hit = MapInteractionOverlay<EmptyView>.hoveredSession(
            for: .active(center), latest: latest, camera: cam.active, panZoom: panZoom
        )
        #expect(hit == targetID)
        #expect(panZoom.pointer == center)

        let session = try #require(latest.sessions[targetID])
        let help = MapInteractionOverlay<EmptyView>.helpText(for: hit, sessions: latest.sessions)
        #expect(help == "\(session.title) · \(AgentMapStyle.name(session.status.state))")

        let miss = MapInteractionOverlay<EmptyView>.hoveredSession(
            for: .active(CGPoint(x: 1, y: 1)), latest: latest, camera: cam.active, panZoom: panZoom
        )
        #expect(miss == nil)
        #expect(MapInteractionOverlay<EmptyView>.helpText(for: miss, sessions: latest.sessions) == "")

        let ended = MapInteractionOverlay<EmptyView>.hoveredSession(
            for: .ended, latest: latest, camera: cam.active, panZoom: panZoom
        )
        #expect(ended == nil)
        #expect(panZoom.pointer == nil)
    }

    @Test func latestSyncCachesUnchangedInputsAndQueuedCounts() {
        let meta = SessionMeta(id: "s1", provider: .claude, cwd: "/work/alpha", title: "Session 1",
                               status: .exited, exitCode: 0, createdAt: 1, updatedAt: 1,
                               cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let app = AppModel(core: FakeOracleCore([meta]))
        app.sessions = [meta]
        let map = AgentMap(chains: [], unchained: [AgentMapLowZoomTests.session("s1", .idle)], links: [])
        let latest = DenseAgentMap.Latest()

        #expect(latest.syncTasks(map: map, projects: ["s1": "/work/alpha"], model: app) == true)
        #expect(latest.isSynced == true)
        #expect(latest.ticketProjects == ["/work/alpha"])
        let revAfterSync = latest.revision

        // Repeated sync with identical inputs or unrelated beads must not bump revision.
        app.beadsByCwd["/work/unrelated"] = BeadsResult(available: true, issues: [], error: nil)
        #expect(latest.syncTasks(map: map, projects: ["s1": "/work/alpha"], model: app) == false)
        #expect(latest.revision == revAfterSync)

        // Queued counts deduplicate when unchanged.
        #expect(latest.syncQueuedCounts(book: app.chains, sessions: app.sessions) == false)
        #expect(latest.revision == revAfterSync)
    }

    @Test func statusFlipAndUsageUpdatesDoNotRebuildEpicMapTasks() {
        let cwd = "/work/alpha"
        let leadMeta = SessionMeta(id: "s-lead", provider: .claude, cwd: cwd, title: "Lead",
                                   status: .running, exitCode: nil, createdAt: 1, updatedAt: 10,
                                   cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let workerMeta = SessionMeta(id: "s-worker", provider: .codex, cwd: cwd, title: "Worker",
                                     status: .running, exitCode: nil, createdAt: 1, updatedAt: 10,
                                     cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let chain = Chain(slug: "c1", name: "Chain 1", members: [
            .init(kind: .session, ref: "s-lead", role: "orchestrator"),
            .init(kind: .session, ref: "s-worker", ticket: "epic-1.1"),
        ], epic: "epic-1")
        let app = AppModel(core: FakeOracleCore([leadMeta, workerMeta], chains: [chain]))
        app.sessions = [leadMeta, workerMeta]
        app.beadsByCwd[cwd] = BeadsResult(available: true, issues: [
            BeadsIssue(id: "epic-1", title: "Epic 1", status: "in_progress", priority: 1, issueType: "epic",
                       parent: nil, dependencyCount: 0, dependentCount: 1, ready: false, blocked: false),
            BeadsIssue(id: "epic-1.1", title: "Task 1", status: "open", priority: 1, issueType: "task",
                       parent: "epic-1", dependencyCount: 0, dependentCount: 0, ready: true, blocked: false),
        ], error: nil)

        func makeMap(workerState: MapState) -> AgentMap {
            AgentMap(
                chains: [MapChain(slug: "c1", name: "Chain 1", project: cwd, roots: [
                    AgentMapLowZoomTests.session("s-lead", .idle, children: [
                        AgentMapLowZoomTests.session("s-worker", workerState)
                    ], role: "orchestrator")
                ], subchains: [])],
                unchained: [],
                links: []
            )
        }

        let projects = ["s-lead": cwd, "s-worker": cwd]
        let idleMap = makeMap(workerState: .idle)
        let latest = DenseAgentMap.Latest()
        #expect(latest.syncTasks(map: idleMap, projects: projects, model: app) == true)
        let initialTaskRebuilds = latest.tasksRevision
        #expect(initialTaskRebuilds == 1)
        #expect(latest.runningSessionIDs.isEmpty)
        #expect(latest.clusterMeta["chain:c1"]?.working == 0)

        // Flipping session status (.idle -> .working -> .idle) updates live display/running state
        // without rebuilding EpicMapTasks (rebuild count delta stays 0).
        let workingMap = makeMap(workerState: .working)
        #expect(latest.syncTasks(map: workingMap, projects: projects, model: app) == true)
        #expect(latest.tasksRevision == initialTaskRebuilds)
        #expect(latest.runningSessionIDs == ["s-worker"])
        #expect(latest.sessions["s-worker"]?.status.state == .working)
        #expect(latest.clusterMeta["chain:c1"]?.working == 1)

        #expect(latest.syncTasks(map: idleMap, projects: projects, model: app) == true)
        #expect(latest.tasksRevision == initialTaskRebuilds)
        #expect(latest.runningSessionIDs.isEmpty)
        #expect(latest.clusterMeta["chain:c1"]?.working == 0)

        // Updating SessionMeta.usage on linked sessions triggers neither a task rebuild nor a revision bump.
        let revBeforeUsage = latest.revision
        var updatedWorker = workerMeta
        updatedWorker.usage = SessionUsage(inputTokens: 50_000, outputTokens: 8_000, cacheReadTokens: 1_000,
                                           cacheWriteTokens: 0, totalTokens: 59_000, costUsd: 0.42,
                                           contextTokens: 59_000, contextWindow: 200_000, model: "gpt-5")
        app.sessions = [leadMeta, updatedWorker]
        #expect(latest.syncTasks(map: idleMap, projects: projects, model: app) == false)
        #expect(latest.tasksRevision == initialTaskRebuilds)
        #expect(latest.revision == revBeforeUsage)
    }

    @Test func keyboardZoomAndIdleWorkingAgentDoNotReRunDenseAgentMapBody() async throws {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))

        // Part A: keyboard zoom (+, -, 0) on a calm map redraws Canvas without re-running DenseAgentMap.body.
        let calmMap = AgentMap(
            chains: [
                MapChain(slug: "c1", name: "Chain 1", project: "/work/alpha",
                         roots: [AgentMapLowZoomTests.session("c1", .done, children: [
                             AgentMapLowZoomTests.session("c1.w1", .idle),
                             AgentMapLowZoomTests.session("c1.w2", .done),
                         ], role: "orchestrator")], subchains: []),
            ],
            unchained: [AgentMapLowZoomTests.session("solo1", .idle)],
            links: []
        )
        let state = DenseMapDrawProbeState()
        state.selected = "c1"
        var browsed: [String] = []
        let view = DenseMapDrawHost(map: calmMap, projects: [:], state: state, browseTerminal: { browsed.append($0) })
            .environment(app)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10000, y: -10000), size: CGSize(width: 960, height: 680)),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        defer { window.close() }
        await Nap.ms(150)

        func sendKey(_ chars: String, keyCode: UInt16) throws {
            let ev = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: chars,
                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: keyCode))
            window.sendEvent(ev)
        }

        PerfMonitor.shared.visible = true
        defer { PerfMonitor.shared.visible = false }
        try sendKey("+", keyCode: 24)
        await Nap.ms(80)
        try sendKey("+", keyCode: 24)
        await Nap.ms(80)
        try sendKey("-", keyCode: 27)
        await Nap.ms(80)
        try sendKey("0", keyCode: 29)
        await Nap.ms(1050)

        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapBody.rawValue] == 0)
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapLayerDraw.rawValue] > 0)

        // Arrow key navigation still works.
        try sendKey("\u{F701}", keyCode: 125) // downArrow from c1 -> c1.w1
        await Nap.ms(80)
        #expect(browsed.last == "c1.w1")

        // Part B: idle with one working agent + unrelated beads update keeps mapBody == 0;
        // a real model change then re-runs body and redraws Canvas.
        PerfMonitor.shared.visible = false
        window.close()

        let workingMap = AgentMap(
            chains: [],
            unchained: [
                AgentMapLowZoomTests.session("worker-live", .working),
                AgentMapLowZoomTests.session("worker-idle", .idle),
            ],
            links: []
        )
        let workingState = DenseMapDrawProbeState()
        workingState.selected = nil
        let workingView = DenseMapDrawHost(map: workingMap, projects: [:], state: workingState).environment(app)
        let workingWindow = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10000, y: -10000), size: CGSize(width: 960, height: 680)),
                                     styleMask: [.titled], backing: .buffered, defer: false)
        workingWindow.isReleasedWhenClosed = false
        let workingHost = NSHostingView(rootView: workingView)
        workingWindow.contentView = workingHost
        workingWindow.orderBack(nil)
        workingHost.layoutSubtreeIfNeeded()
        defer { workingWindow.close() }
        await Nap.ms(150)

        PerfMonitor.shared.visible = true
        app.beadsByCwd["/work/unrelated-live"] = BeadsResult(available: true, issues: [], error: nil)
        await Nap.ms(1150)
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapBody.rawValue] == 0)

        workingState.selected = "worker-live"
        await Nap.ms(1150)
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapBody.rawValue] > 0)
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapLayerDraw.rawValue] > 0)
    }

    @Test func trailingPanelInsetAvoidsLayoutReflowsAndClampsCameraToVisibleArea() {
        let fixture = Self.ownerSizedFixture()
        let latest = DenseAgentMap.Latest()
        latest.resolveTasks(.init(
            epics: EpicMapGeometry.epics(from: fixture.map, projects: fixture.projects),
            issues: [:], book: ChainBook(fixture.chains),
            sessions: fixture.metas, results: [], map: fixture.map
        ), map: fixture.map)

        let containerSize = CGSize(width: 1120, height: 760)
        let layoutViewport = EpicMapGeometry.Viewport(size: containerSize, trailing: 0, top: 16, bottom: 48)
        let openLayout = latest.resolveLayout(in: layoutViewport, visibleViewport: layoutViewport)
        let initialLayoutRev = latest.layoutRevision
        #expect(initialLayoutRev == 1)

        // Simulate a sliding side panel crossing multiple EpicMapGeometry.columnWidth (264pt) boundaries.
        let cam = DenseAgentMap.CameraState()
        cam.attach(latest)
        for inset in stride(from: 100.0, through: 700.0, by: 100.0) {
            let visible = EpicMapGeometry.Viewport(size: containerSize, trailing: inset, top: 16, bottom: 48)
            let nextLayout = latest.resolveLayout(in: layoutViewport, visibleViewport: visible)
            #expect(latest.layoutRevision == initialLayoutRev)
            #expect(nextLayout == openLayout)
            #expect(latest.viewport == visible)
        }

        // Camera fit/focus and hit-testing respect the narrowed visible viewport.
        let settledVisible = EpicMapGeometry.Viewport(size: containerSize, trailing: 600, top: 16, bottom: 48)
        _ = latest.resolveLayout(in: layoutViewport, visibleViewport: settledVisible)
        let fitted = cam.active
        #expect(fitted == openLayout.fit(in: settledVisible))
        // Points under the trailing panel (x > visible.rect.maxX) must not hit map targets.
        #expect(openLayout.hit(at: CGPoint(x: 900, y: 200), camera: fitted, viewport: settledVisible) == nil)
    }

    @Test func agentMapPanelOpenCloseHasNoReflowStormAndUnrelatedTicksSkipPanelHosts() async throws {
        _ = NSApplication.shared
        let selectedMeta = SessionMeta(id: "panel-selected", provider: .claude, cwd: "/work/alpha", title: "Selected",
                                       status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                                       cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let noisyMeta = SessionMeta(id: "panel-noisy", provider: .codex, cwd: "/work/beta", title: "Noisy",
                                    status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                                    cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let app = AppModel(core: FakeOracleCore([selectedMeta, noisyMeta], liveIds: [selectedMeta.id, noisyMeta.id]))
        app.agentMapProject = nil
        app.sessions = [selectedMeta, noisyMeta]
        app.activities[selectedMeta.id] = .idle
        app.activities[noisyMeta.id] = .idle
        app.mapStore.rebuild()
        app.openAgentMap()

        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10000, y: -10000), size: CGSize(width: 1360, height: 760)),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentMapView().environment(app))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        defer { window.close() }
        await Nap.ms(150)

        // 1. Open and close session panel + PRs panel: mapBody stays small (no 15-25 GeometryReader frame storm).
        PerfMonitor.shared.visible = true
        defer { PerfMonitor.shared.visible = false }
        app.agentMap(.terminal(selectedMeta.id))
        await Nap.ms(320)
        app.agentMap(.prs)
        await Nap.ms(320)
        app.agentMap(.prs)
        await Nap.ms(500)
        let slideBodyRate = PerfMonitor.shared.counterRates[PerfCounter.mapBody.rawValue]
        #expect(slideBodyRate < 20)

        // 2. While session panel + PRs panel are open, unrelated activity ticks must keep
        // mapSessionPanel and mapRightPanel flat at 0.
        // Turn off HUD while mounting the PRs panel so its mount/settle counters don't leak,
        // and let one quiet sample flush any residual counters before streaming ticks.
        PerfMonitor.shared.visible = false
        app.agentMap(.prs)
        await Nap.ms(350)
        PerfMonitor.shared.visible = true
        await Nap.ms(1100) // flush any pre-existing un-sampled counters
        for tick in 0..<6 {
            app.activities[noisyMeta.id] = tick.isMultiple(of: 2) ? .busy : .waitingInput
            app.mapStore.rebuild()
            await Nap.ms(60)
        }
        await Nap.ms(850)
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapSessionPanel.rawValue] == 0)
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapRightPanel.rawValue] == 0)
    }

    @Test func coveredFlagsAndPausePredicatesGateMapAndTuckedHandleAnimations() {
        // Desktop (total 1360, rail 276, toolRoom 1084):
        #expect(AgentMapView.isMapCovered(
            totalWidth: 1360, compact: false, tab: nil, designShown: false,
            compactInboxOpen: false, replacesCanvas: false,
            railWidth: 276, toolWidth: 0, sessionWidth: 0, panelWidthSum: 276, savedWidth: 0,
            showingDiffReview: false
        ) == false)
        // Tickets panel covers full toolRoom -> pw == totalWidth.
        #expect(AgentMapView.isMapCovered(
            totalWidth: 1360, compact: false, tab: .tickets, designShown: false,
            compactInboxOpen: false, replacesCanvas: true,
            railWidth: 276, toolWidth: 1084, sessionWidth: 0, panelWidthSum: 1360, savedWidth: 0,
            showingDiffReview: false
        ) == true)
        // Design viewer covers canvas even though Designs side list is 320pt.
        #expect(AgentMapView.isMapCovered(
            totalWidth: 1360, compact: false, tab: .designs, designShown: true,
            compactInboxOpen: false, replacesCanvas: true,
            railWidth: 276, toolWidth: 320, sessionWidth: 0, panelWidthSum: 596, savedWidth: 0,
            showingDiffReview: false
        ) == true)
        // Designs list without a design open leaves left canvas visible.
        #expect(AgentMapView.isMapCovered(
            totalWidth: 1360, compact: false, tab: .designs, designShown: false,
            compactInboxOpen: false, replacesCanvas: true,
            railWidth: 276, toolWidth: 320, sessionWidth: 0, panelWidthSum: 596, savedWidth: 0,
            showingDiffReview: false
        ) == false)
        // Compact mode Tickets panel covers the full window even though pw == 0.
        #expect(AgentMapView.isMapCovered(
            totalWidth: 900, compact: true, tab: .tickets, designShown: false,
            compactInboxOpen: false, replacesCanvas: true,
            railWidth: 276, toolWidth: 900, sessionWidth: 0, panelWidthSum: 0, savedWidth: 0,
            showingDiffReview: false
        ) == true)
        // DiffReview overlay covers everything.
        #expect(AgentMapView.isMapCovered(
            totalWidth: 1360, compact: false, tab: nil, designShown: false,
            compactInboxOpen: false, replacesCanvas: false,
            railWidth: 276, toolWidth: 0, sessionWidth: 0, panelWidthSum: 276, savedWidth: 0,
            showingDiffReview: true
        ) == true)

        // Tucked handle coverage.
        #expect(AgentMapView.isTuckedHandleCovered(showingDiffReview: false, savedOutputOpen: false, savedWidth: 0, trailingOffset: 276) == false)
        #expect(AgentMapView.isTuckedHandleCovered(showingDiffReview: true, savedOutputOpen: false, savedWidth: 0, trailingOffset: 276) == true)
        #expect(AgentMapView.isTuckedHandleCovered(showingDiffReview: false, savedOutputOpen: true, savedWidth: 680, trailingOffset: 276) == true)

        // MapRunningAgentsView animation predicate.
        #expect(MapRunningAgentsView.shouldAnimate(covered: false, reduceMotion: false, scenePhase: .active) == true)
        #expect(MapRunningAgentsView.shouldAnimate(covered: true, reduceMotion: false, scenePhase: .active) == false)
        #expect(MapRunningAgentsView.shouldAnimate(covered: false, reduceMotion: true, scenePhase: .active) == false)
        #expect(MapRunningAgentsView.shouldAnimate(covered: false, reduceMotion: false, scenePhase: .inactive) == false)
        #expect(MapRunningAgentsView.shouldAnimate(covered: false, reduceMotion: false, scenePhase: .background) == false)

        // AgentMapTuckedHandle cadence (24-30 fps) and pause predicates.
        #expect(AgentMapTuckedHandle.animationInterval >= 1.0 / 30.0 - 0.0001)
        #expect(AgentMapTuckedHandle.animationInterval <= 1.0 / 24.0 + 0.0001)
        #expect(AgentMapTuckedHandle.shouldAnimate(state: .working, reduceMotion: false, scenePhase: .active, covered: false) == true)
        #expect(AgentMapTuckedHandle.shouldAnimate(state: .starting, reduceMotion: false, scenePhase: .active, covered: false) == true)
        #expect(AgentMapTuckedHandle.shouldAnimate(state: .needsYou, reduceMotion: false, scenePhase: .active, covered: false) == true)
        #expect(AgentMapTuckedHandle.shouldAnimate(state: .stalled, reduceMotion: false, scenePhase: .active, covered: false) == true)
        #expect(AgentMapTuckedHandle.shouldAnimate(state: .done, reduceMotion: false, scenePhase: .active, covered: false) == false)
        #expect(AgentMapTuckedHandle.shouldAnimate(state: .idle, reduceMotion: false, scenePhase: .active, covered: false) == false)
        #expect(AgentMapTuckedHandle.shouldAnimate(state: .working, reduceMotion: true, scenePhase: .active, covered: false) == false)
        #expect(AgentMapTuckedHandle.shouldAnimate(state: .working, reduceMotion: false, scenePhase: .inactive, covered: false) == false)
        #expect(AgentMapTuckedHandle.shouldAnimate(state: .working, reduceMotion: false, scenePhase: .active, covered: true) == false)
    }

    @Test func runningLayerPrecomputesPhasesAndCullsPebblesBehindTrailingPanel() {
        let map = AgentMap(
            chains: [],
            unchained: [
                AgentMapLowZoomTests.session("w1", .working),
                AgentMapLowZoomTests.session("w2", .starting),
                AgentMapLowZoomTests.session("w3", .working),
                AgentMapLowZoomTests.session("idle1", .idle),
            ],
            links: []
        )
        let latest = DenseAgentMap.Latest()
        latest.resolveTasks(.init(
            epics: EpicMapGeometry.epics(from: map),
            issues: [:], book: ChainBook([]), sessions: [], results: [], map: map
        ), map: map)

        #expect(latest.runningSessionIDs == ["w1", "w2", "w3"])
        #expect(latest.runningPhases.count == 3)
        #expect(latest.runningPhases["idle1"] == nil)
        for id in ["w1", "w2", "w3"] {
            let p = latest.runningPhases[id] ?? -1
            #expect(p >= 0 && p < 1)
        }

        let size = CGSize(width: 1000, height: 680)
        let fullViewport = EpicMapGeometry.Viewport(size: size, trailing: 0, top: 16, bottom: 48)
        let layout = latest.resolveLayout(in: fullViewport)
        let cam = layout.fit(in: fullViewport)
        let visibleFull = MapRunningAgentsView.visibleItems(latest: latest, layout: layout, camera: cam,
                                                            viewport: fullViewport, size: size)
        #expect(Set(visibleFull.map(\.id)) == ["w1", "w2", "w3"])

        // When trailing inset covers the entire width, no running items remain visible.
        let coveredViewport = EpicMapGeometry.Viewport(size: size, trailing: size.width, top: 16, bottom: 48)
        let visibleCovered = MapRunningAgentsView.visibleItems(latest: latest, layout: layout, camera: cam,
                                                               viewport: coveredViewport, size: size)
        #expect(visibleCovered.isEmpty)
    }

    @Test func runningPebbleViewsAnimateViaCoreAnimationWithZeroLayerDrawsAndPauseWhenCoveredOrInactive() async throws {
        func findRunningViews(in view: NSView) -> [RunningPebbleNSView] {
            var out: [RunningPebbleNSView] = []
            if let v = view as? RunningPebbleNSView { out.append(v) }
            for sub in view.subviews { out.append(contentsOf: findRunningViews(in: sub)) }
            return out
        }

        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        let map = AgentMap(
            chains: [],
            unchained: [
                AgentMapLowZoomTests.session("w1", .working),
                AgentMapLowZoomTests.session("w2", .working),
                AgentMapLowZoomTests.session("w3", .starting),
                AgentMapLowZoomTests.session("idle1", .idle),
            ],
            links: []
        )
        let state = DenseMapDrawProbeState()
        state.selected = nil
        state.covered = false
        state.scenePhase = .active
        let hostView = DenseMapDrawHost(map: map, projects: [:], state: state).environment(app)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10000, y: -10000), size: CGSize(width: 960, height: 680)),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: hostView)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        defer { window.close() }
        await Nap.ms(180)

        // 3 running pebbles mounted as Core Animation views with active animations.
        let activeViews = findRunningViews(in: host)
        #expect(activeViews.count == 3)
        let allKeys = Set(activeViews.flatMap(\.activeAnimationKeys))
        #expect(allKeys.contains("orbit") || allKeys.contains("dotHalo"))
        #expect(allKeys.contains("creep") || allKeys.contains("dotHalo"))

        // Steady state with 3 working/starting agents visible: 0 main-thread Canvas layer draws/s.
        PerfMonitor.shared.visible = true
        defer { PerfMonitor.shared.visible = false }
        await Nap.ms(1150)
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapLayerDraw.rawValue] == 0)

        // Covered by an opaque panel: running-agent CA views unmount completely and draw nothing.
        state.covered = true
        await Nap.ms(120)
        #expect(findRunningViews(in: host).isEmpty)
        await Nap.ms(1100)
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapLayerDraw.rawValue] == 0)

        // Uncovered + inactive window: still form rendered without CA views; one initial still paint, then 0/s.
        state.covered = false
        state.scenePhase = .inactive
        await Nap.ms(150)
        #expect(findRunningViews(in: host).isEmpty)
        // Flush the 1-shot still paint bucket, then verify steady-state draws/s is 0.
        await Nap.ms(1100)
        await Nap.ms(1100)
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapLayerDraw.rawValue] == 0)

        // Back to active: CA views remount with animations running.
        state.scenePhase = .active
        await Nap.ms(150)
        #expect(findRunningViews(in: host).count == 3)

        // Also verify AgentMapView + Tickets panel covering a working session produces 0 layer draws.
        let liveMeta = SessionMeta(id: "ticket-cover-live", provider: .claude, cwd: "/work/alpha", title: "Live worker",
                                   status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                                   cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let mapApp = AppModel(core: FakeOracleCore([liveMeta], liveIds: [liveMeta.id]))
        mapApp.agentMapProject = nil
        mapApp.sessions = [liveMeta]
        mapApp.activities[liveMeta.id] = .busy
        mapApp.mapStore.rebuild()
        mapApp.openAgentMap()

        let mapWindow = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10000, y: -10000), size: CGSize(width: 1280, height: 720)),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        mapWindow.isReleasedWhenClosed = false
        let mapHost = NSHostingView(rootView: AgentMapView().environment(mapApp).environment(\.scenePhase, .active))
        mapWindow.contentView = mapHost
        mapWindow.orderBack(nil)
        mapHost.layoutSubtreeIfNeeded()
        defer { mapWindow.close() }
        await Nap.ms(180)
        #expect(findRunningViews(in: mapHost).count == 1)

        // Open Tickets panel covering the canvas: running views unmount and steady-state draws/s is 0.
        mapApp.agentMap(.tickets)
        await Nap.ms(250)
        #expect(mapApp.agentMapActivePanel == .tickets)
        #expect(findRunningViews(in: mapHost).isEmpty)
        // Flush the 1-shot transition bucket, then confirm 0 draws/s while covered.
        await Nap.ms(1100)
        await Nap.ms(1100)
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapLayerDraw.rawValue] == 0)
    }

    @Test func transitionSnapshotCullsOffscreenClustersAndAnimatorRespectsReduceMotionAndResize() throws {
        let fixture = Self.ownerSizedFixture()
        let latest = DenseAgentMap.Latest()
        latest.resolveTasks(.init(
            epics: EpicMapGeometry.epics(from: fixture.map, projects: fixture.projects),
            issues: [:], book: ChainBook(fixture.chains),
            sessions: fixture.metas, results: [], map: fixture.map
        ), map: fixture.map)
        let canvasSize = CGSize(width: 1200, height: 800)
        let viewport = EpicMapGeometry.Viewport(size: canvasSize, trailing: 0, top: 16, bottom: 48)
        let l0 = latest.resolveLayout(in: viewport)

        // Simulate a running-state reorder across all 350 clusters.
        var l1 = l0
        let lastRunning = Set(["solo-249"])
        l1 = EpicMapGeometry.layout(latest.tasks.epics, in: viewport, runningSessionIDs: lastRunning)

        var transition = EpicMapTransition()
        transition.update(to: l0, at: 0.0)
        transition.update(to: l1, at: 1.0)
        #expect(transition.isActive(at: 1.0 + EpicMapTransition.moveDuration * 0.5))
        let midSnap = transition.snapshot(at: 1.0 + EpicMapTransition.moveDuration * 0.5)

        func renderSnapshot(camera: EpicMapGeometry.Camera) -> Int {
            var drawn = -1
            let renderer = ImageRenderer(content: Canvas { ctx, _ in
                drawn = DenseAgentMap.draw(&ctx, size: canvasSize, snapshot: midSnap, camera: camera,
                                           latest: latest, selected: nil, queuedCounts: [:],
                                           drawRunning: true, time: 1.16)
            }.frame(width: canvasSize.width, height: canvasSize.height))
            renderer.scale = 1
            _ = renderer.cgImage
            return drawn
        }

        let firstCluster = try #require(midSnap.clusters.first)
        let zoomed = renderSnapshot(camera: EpicMapGeometry.Camera(zoom: 1.5).focused(on: firstCluster.frame, in: viewport))
        #expect(zoomed > 0 && zoomed < 30)

        // TransitionAnimator snaps on initial paint, pure column resize, and Reduce Motion.
        var now = 10.0
        let animator = DenseAgentMap.TransitionAnimator(clock: { now })
        let app = AppModel(core: FakeOracleCore([]))
        let mapA = AgentMap(chains: [], unchained: [
            AgentMapLowZoomTests.session("a", .idle),
            AgentMapLowZoomTests.session("b", .idle),
        ], links: [])
        let latestAnim = DenseAgentMap.Latest()
        latestAnim.syncTasks(map: mapA, projects: [:], model: app)
        let wideVP = EpicMapGeometry.Viewport(size: CGSize(width: 960, height: 680), trailing: 0, top: 16, bottom: 48)
        let initialLayout = latestAnim.resolveLayout(in: wideVP)
        animator.sync(latest: latestAnim, layout: initialLayout, layoutViewport: wideVP,
                      reduceMotion: false, allowAnimation: true)
        #expect(!animator.isTransitioning)

        // Pure column-count resize must snap (no transition).
        let narrowVP = EpicMapGeometry.Viewport(size: CGSize(width: 320, height: 680), trailing: 0, top: 16, bottom: 48)
        let resizedLayout = latestAnim.resolveLayout(in: narrowVP)
        #expect(latestAnim.lastLayoutWasResizeOnly)
        animator.sync(latest: latestAnim, layout: resizedLayout, layoutViewport: narrowVP,
                      reduceMotion: false, allowAnimation: true)
        #expect(!animator.isTransitioning)

        // Running-state reorder with Reduce Motion ON must snap immediately.
        let mapB = AgentMap(chains: [], unchained: [
            AgentMapLowZoomTests.session("a", .idle),
            AgentMapLowZoomTests.session("b", .working),
        ], links: [])
        latestAnim.syncTasks(map: mapB, projects: [:], model: app)
        let reorderedLayout = latestAnim.resolveLayout(in: narrowVP)
        #expect(!latestAnim.lastLayoutWasResizeOnly)
        now = 11.0
        animator.sync(latest: latestAnim, layout: reorderedLayout, layoutViewport: narrowVP,
                      reduceMotion: true, allowAnimation: true)
        #expect(!animator.isTransitioning)

        // Running-state reorder with Reduce Motion OFF activates smooth transition.
        let mapC = AgentMap(chains: [], unchained: [
            AgentMapLowZoomTests.session("a", .working),
            AgentMapLowZoomTests.session("b", .idle),
        ], links: [])
        latestAnim.syncTasks(map: mapC, projects: [:], model: app)
        let reorderedAgain = latestAnim.resolveLayout(in: narrowVP)
        now = 12.0
        animator.sync(latest: latestAnim, layout: reorderedAgain, layoutViewport: narrowVP,
                      reduceMotion: false, allowAnimation: true)
        #expect(animator.isTransitioning)
        animator.stop()
    }

    @Test func layoutTransitionAnimatesInCanvasWithZeroBodyChurnAndHandsBackToCAOnSettle() async throws {
        func findRunningViews(in view: NSView) -> [RunningPebbleNSView] {
            var out: [RunningPebbleNSView] = []
            if let v = view as? RunningPebbleNSView { out.append(v) }
            for sub in view.subviews { out.append(contentsOf: findRunningViews(in: sub)) }
            return out
        }

        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        let initialMap = AgentMap(chains: [], unchained: [
            AgentMapLowZoomTests.session("alpha", .idle),
            AgentMapLowZoomTests.session("beta", .idle),
        ], links: [])
        let state = DenseMapLiveTransitionState(map: initialMap)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10000, y: -10000), size: CGSize(width: 960, height: 680)),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: DenseMapLiveTransitionHost(state: state).environment(app))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        defer { window.close() }
        await Nap.ms(180)
        #expect(findRunningViews(in: host).isEmpty)

        // Trigger a new running session + reorder (beta -> working, gamma appears).
        // Initial update runs body once; during the ~0.70s animation frames, running pebbles are
        // drawn by Canvas (0 CA views) and DenseAgentMap.body must stay quiet.
        state.map = AgentMap(chains: [], unchained: [
            AgentMapLowZoomTests.session("alpha", .idle),
            AgentMapLowZoomTests.session("beta", .working),
            AgentMapLowZoomTests.session("gamma", .working),
        ], links: [])
        // Let the single prop-change body pass finish, then measure mid-flight animation frames.
        await Nap.ms(120)
        #expect(findRunningViews(in: host).isEmpty)

        PerfMonitor.shared.visible = true
        defer { PerfMonitor.shared.visible = false }
        // Wait through the remainder of the 0.70s transition + settle into the PerfMonitor sample.
        await Nap.ms(1050)
        // During the animation window (after the initial prop change), DenseAgentMap.body stays 0
        // while Canvas rendered the transition frames.
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapBody.rawValue] == 0)
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapLayerDraw.rawValue] > 0)

        // Once settled, CA RunningPebbleNSViews remount at final positions and layer draws drop to 0.
        #expect(findRunningViews(in: host).count == 2)
        await Nap.ms(1150)
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapBody.rawValue] == 0)
        #expect(PerfMonitor.shared.counterRates[PerfCounter.mapLayerDraw.rawValue] == 0)
    }
}
