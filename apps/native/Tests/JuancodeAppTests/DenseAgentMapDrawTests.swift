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
}

@MainActor private struct DenseMapDrawHost: View {
    let map: AgentMap
    let projects: [String: String]
    let state: DenseMapDrawProbeState
    var body: some View {
        DenseAgentMap(map: map, projects: projects,
                      selected: Binding(get: { state.selected }, set: { state.selected = $0 }),
                      openTerminal: { _ in }, browseTerminal: { _ in },
                      branch: Binding(get: { state.branch }, set: { state.branch = $0 }))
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
        ))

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
        ))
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
        ))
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
}
