import Foundation
import CoreGraphics
import Testing
@testable import JuancodeCore

@Suite struct EpicMapGeometryTests {
    typealias G = EpicMapGeometry
    private let viewport = G.Viewport(size: CGSize(width: 1440, height: 900), leading: 288)
    private func epic(_ id: String, project: String = "juancode", count: Int = 8) -> G.Epic {
        G.Epic(id: id, project: project, lead: G.Node(id: id + "-lead", sessionID: id + "-live"),
               agents: (0..<count).map { G.Node(id: "\(id)-\($0)", sessionID: "\(id)-live-\($0)",
                   children: [G.Node(id: "\(id)-\($0)-child", sessionID: "\(id)-child-live-\($0)",
                       children: [G.Node(id: "\(id)-\($0)-grandchild")])]) })
    }

    @Test func sharedTransformRoutesEveryVisibleAvatarAtEveryZoomAndPan() {
        let layout = G.layout([epic("a"), epic("b"), epic("c")], in: viewport)
        for zoom in [0.18, 0.5, 1, 2.5] {
            for cluster in layout.clusters {
                for agent in cluster.agents {
                    let camera = G.Camera(zoom: zoom).focused(on: agent.frame, in: viewport)
                    let point = camera.screen(CGPoint(x: agent.frame.midX, y: agent.frame.midY))
                    #expect(layout.hit(at: point, camera: camera, viewport: viewport) ==
                        .agent(epic: cluster.id, node: agent.node.id, sessionID: agent.node.sessionID))
                    #expect(abs(camera.world(point).x - agent.frame.midX) < 1e-8)
                    #expect(abs(camera.world(point).y - agent.frame.midY) < 1e-8)
                }
            }
        }
    }

    @Test func descendantsAndOverflowAlwaysHaveReachableDrilldownAnchors() throws {
        let layout = G.layout([epic("a")], in: viewport)
        let cluster = try #require(layout.clusters.first)
        let camera = layout.fit(in: viewport)
        for agent in cluster.agents where !agent.node.children.isEmpty {
            let disclosure = try #require(agent.disclosure)
            #expect(layout.anchors[agent.node.children[0].id] == disclosure)
            #expect(layout.anchors[agent.node.children[0].children[0].id] == disclosure)
            let point = camera.screen(CGPoint(x: disclosure.midX, y: disclosure.midY))
            #expect(layout.hit(at: point, camera: camera, viewport: viewport) == .disclosure(epic: "a", node: agent.node.id))
        }
        let overflow = try #require(cluster.overflow)
        #expect(cluster.overflowCount == 3)
        #expect(layout.anchors["a-7"] == overflow)
        #expect(layout.anchors["a-7-child"] == overflow)
        #expect(layout.sessionAnchors["a-child-live-7"] == overflow)
        #expect(layout.hit(at: camera.screen(CGPoint(x: overflow.midX, y: overflow.midY)), camera: camera,
                           viewport: viewport) == .overflow(epic: "a"))
    }

    @Test func railsNeverReceiveMapHitsEvenWhenPannedUnderThem() {
        let layout = G.layout([epic("a")], in: viewport)
        for point in [CGPoint(x: 100, y: 100), CGPoint(x: 1300, y: 100), CGPoint(x: 500, y: 20), CGPoint(x: 500, y: 880)] {
            let camera = G.Camera(pan: CGPoint(x: point.x - 40, y: point.y - 68))
            #expect(layout.hit(at: point, camera: camera, viewport: viewport) == nil)
        }
    }

    @Test func zoomKeepsThePointerWorldPointAndDoesNotRepack() {
        let camera = G.Camera(zoom: 0.5, pan: CGPoint(x: 310, y: 80))
        let pointer = CGPoint(x: 700, y: 300)
        let before = camera.world(pointer)
        let after = camera.zoomed(to: 1.75, around: pointer).world(pointer)
        #expect(hypot(before.x - after.x, before.y - after.y) < 1e-8)
        #expect(G.Camera(zoom: 0).zoom > 0)
        #expect(G.Camera(zoom: .nan).zoom == 1)
    }

    @Test func cameraKeepsFittingContentCenteredAndBothEndsOfLargeMapsReachable() {
        let layout = G.layout([epic("a"), epic("b"), epic("c"), epic("d", project: "z")], in: viewport)
        let fit = layout.fit(in: viewport)
        for direction in [-1.0, 1.0] {
            let pan = CGPoint(x: direction * 10_000, y: direction * 10_000)
            #expect(layout.constrained(G.Camera(zoom: fit.zoom, pan: pan), in: viewport) == fit)
        }

        let shorter = G.Viewport(size: CGSize(width: 1440, height: 600), leading: 288)
        for (index, pan) in [(0, CGPoint(x: 10_000, y: 10_000)), (2, CGPoint(x: -10_000, y: 10_000)),
                             (3, CGPoint(x: -10_000, y: -10_000))] {
            let zoomed = layout.constrained(G.Camera(zoom: 3, pan: pan), in: shorter)
            let cluster = layout.clusters[index]
            let lead = zoomed.screen(cluster.agents[0].frame)
            let center = CGPoint(x: lead.midX, y: lead.midY)
            #expect(shorter.rect.contains(center))
            #expect(layout.hit(at: center, camera: zoomed, viewport: shorter) ==
                .agent(epic: cluster.id, node: cluster.agents[0].node.id, sessionID: cluster.agents[0].node.sessionID))
        }

        let resized = G.Viewport(size: CGSize(width: 600, height: 340))
        let reflowed = G.layout([epic("d", project: "z")], in: resized)
        let stale = G.Camera(zoom: 0.5, pan: CGPoint(x: -2_000, y: -2_000))
        let zoomedOut = reflowed.constrained(stale.zoomed(to: 0.25, around: .zero), in: resized)
        #expect(resized.rect.contains(zoomedOut.screen(reflowed.bounds)))
    }

    @Test func resizingAndInputOrderDoNotShuffleStableSeats() {
        let input = (0..<11).map { epic("e\($0)", project: $0 < 8 ? "juancode" : "mobile") }
        let layout = G.layout(input, in: viewport)
        #expect(layout == G.layout(input.reversed(), in: viewport))
        let nearby = G.Viewport(size: CGSize(width: 1445, height: 905), leading: 288)
        #expect(layout == G.layout(input, in: nearby))
        for width in [720.0, 900, 1040, 1440, 1920] {
            let v = G.Viewport(size: CGSize(width: width, height: 900), leading: 288)
            let result = G.layout(input, in: v)
            let camera = result.fit(in: v)
            let screen = camera.screen(result.bounds)
            #expect(screen.minX >= v.rect.minX - 1e-6)
            #expect(screen.maxX <= v.rect.maxX + 1e-6 || v.rect.width == 0)
            #expect(screen.minY >= v.rect.minY - 1e-6)
            #expect(screen.maxY <= v.rect.maxY + 1e-6)
            for (i, a) in result.clusters.enumerated() {
                #expect(result.projects.contains { $0.id == a.project && $0.frame.contains(a.frame) })
                for b in result.clusters.dropFirst(i + 1) { #expect(!a.frame.intersects(b.frame)) }
                for (j, agent) in a.agents.enumerated() {
                    #expect(a.frame.contains(agent.frame))
                    #expect(!agent.frame.intersects(a.title))
                    #expect(!agent.frame.intersects(a.metadata))
                    for other in a.agents.dropFirst(j + 1) { #expect(!agent.frame.intersects(other.frame)) }
                }
            }
        }
    }

    @Test func realMapBridgeRetainsSuccessorSeatsAndNestedChainAncestry() throws {
        func session(_ id: String, seat: String? = nil, children: [MapSession] = [], subchains: [MapChain] = []) -> MapSession {
            MapSession(id: id, seatKey: seat ?? id, title: id, role: nil,
                       status: MapStatus(state: .working, processGone: false), predecessors: [],
                       children: children, subchains: subchains)
        }
        let nested = MapChain(slug: "nested", name: "Nested", roots: [session("grandchild")], subchains: [])
        let worker = session("successor", seat: "original", subchains: [nested])
        let lead = session("lead", children: [worker])
        let chain = MapChain(slug: "epic", name: "Epic", project: "repo", roots: [lead], subchains: [])
        let map = AgentMap(chains: [chain], unchained: [session("solo")], links: [])
        let before = map
        let input = G.epics(from: map, projects: ["lead": "/w/repo", "solo": "/w/other"])
        #expect(input[0].project == "/w/repo")
        #expect(input[0].agents[0].id == "original")
        #expect(input[0].agents[0].sessionID == "successor")
        #expect(input[0].agents[0].children[0].id == "chain:nested")
        let result = G.layout(input, in: viewport)
        let cluster = try #require(result.clusters.first { $0.id == "chain:epic" })
        #expect(result.sessionAnchors["successor"] == cluster.agents[1].frame)
        #expect(result.sessionAnchors["grandchild"] == cluster.agents[1].disclosure)
        #expect(map == before)
        var successor = input
        successor[0].agents[0].sessionID = "next-successor"
        let changed = G.layout(successor, in: viewport)
        #expect(changed.anchors == result.anchors)
        #expect(changed.bounds == result.bounds)
    }

    @Test func emptyAndLargeMapsStayFiniteAndBoundVisibleGeometry() {
        #expect(G.layout([], in: viewport).clusters.isEmpty)
        let layout = G.layout((0..<200).map { epic("e\($0)", count: 100) }, in: viewport)
        #expect(layout.clusters.count == 200)
        #expect(layout.clusters.allSatisfy { $0.agents.count == 6 && $0.overflowCount == 95 })
        #expect(layout.bounds.height.isFinite)
        #expect(layout.anchors.count == 200 * 301)
    }

    @Test func precomputedRunningSortMatchesPriorAlgorithmAndStaysUnder5msAtScale() {
        // ~350 epics / ~800 sessions across 3 projects with running leads, direct workers, and deep descendants.
        let projects = ["/work/alpha", "/work/beta", "/work/gamma"]
        var epics: [G.Epic] = []
        var running = Set<String>()
        epics.reserveCapacity(350)
        for i in 0..<100 {
            let proj = projects[i % projects.count]
            let workerCount = i < 57 ? 5 : 4
            var agents: [G.Node] = []
            for w in 0..<workerCount {
                let sid = "c\(i)-w\(w)"
                let childSid = "c\(i)-w\(w)-sub"
                let child = G.Node(id: "n-\(childSid)", sessionID: childSid)
                agents.append(G.Node(id: "n-\(sid)", sessionID: sid, children: w == 2 ? [child] : []))
                if i % 17 == 0 && w == 3 { running.insert(sid) }
                if i % 19 == 0 && w == 2 { running.insert(childSid) }
            }
            let leadSid = "c\(i)-lead"
            if i % 23 == 0 { running.insert(leadSid) }
            let lead = G.Node(id: "n-\(leadSid)", sessionID: leadSid, children: agents)
            epics.append(G.Epic(id: String(format: "chain:%03d", i), project: proj, lead: lead, agents: agents))
        }
        for i in 0..<250 {
            let proj = projects[i % projects.count]
            let sid = "solo-\(i)"
            if i == 240 { running.insert(sid) }
            epics.append(G.Epic(id: String(format: "session:%03d", i), project: proj,
                                lead: G.Node(id: "n-\(sid)", sessionID: sid), agents: []))
        }

        // Reference implementation mirroring the prior recursive sort algorithm.
        func referenceLayout(_ epics: [G.Epic], in viewport: G.Viewport, runningSessionIDs: Set<String>) -> G.Layout {
            func isRunning(_ node: G.Node) -> Bool {
                node.sessionID.map { runningSessionIDs.contains($0) } == true || node.children.contains(where: isRunning)
            }
            func isRunningEpic(_ epic: G.Epic) -> Bool {
                epic.lead.map(isRunning) == true || epic.agents.contains(where: isRunning)
            }
            let columns = max(1, Int(max(0, viewport.rect.width - 32) / G.columnWidth))
            let width = Double(columns) * G.columnWidth
            let grouped = Dictionary(grouping: epics, by: \.project)
            var out = G.Layout(clusters: [], projects: [], bounds: .zero, anchors: [:], sessionAnchors: [:])
            var y = 16.0
            func remember(_ node: G.Node, at rect: CGRect) {
                out.anchors[node.id] = rect
                if let id = node.sessionID { out.sessionAnchors[id] = rect }
                node.children.forEach { remember($0, at: rect) }
            }
            let sortedProjects = grouped.keys.sorted().sorted {
                grouped[$0]!.contains(where: isRunningEpic) && !grouped[$1]!.contains(where: isRunningEpic)
            }
            for project in sortedProjects {
                let list = grouped[project]!.sorted { $0.id < $1.id }.sorted { isRunningEpic($0) && !isRunningEpic($1) }
                let start = y
                let title = CGRect(x: 16, y: y, width: width - 16, height: 20)
                y += 28
                var pitch = 0.0
                for (i, epic) in list.enumerated() {
                    if i % columns == 0 {
                        y += pitch
                        pitch = list[i...].prefix(columns).allSatisfy { $0.agents.isEmpty } ? 112 : G.rowHeight
                    }
                    let x = 16 + Double(i % columns) * G.columnWidth
                    let top = y
                    let frame = CGRect(x: x, y: top, width: G.columnWidth - 24, height: pitch - 16)
                    var agents: [G.Agent] = []
                    func place(_ node: G.Node, x: Double, y: Double, lead: Bool) {
                        let d = lead ? G.leadDiameter : G.agentDiameter
                        let rect = CGRect(x: x, y: y, width: d, height: d)
                        let disclosure = node.children.isEmpty ? nil : CGRect(x: x, y: y + d + 2, width: d, height: 18)
                        node.children.forEach { remember($0, at: disclosure ?? rect) }
                        out.anchors[node.id] = rect
                        if let id = node.sessionID { out.sessionAnchors[id] = rect }
                        agents.append(G.Agent(node: node, frame: rect, isLead: lead, disclosure: disclosure))
                    }
                    if let lead = epic.lead { place(lead, x: x, y: top, lead: true) }
                    let siblings = epic.agents.sorted {
                        let a = $0.sessionID.map { runningSessionIDs.contains($0) } == true
                        let b = $1.sessionID.map { runningSessionIDs.contains($0) } == true
                        if a != b { return a }
                        return isRunning($0) && !isRunning($1)
                    }
                    for (j, node) in siblings.prefix(G.visibleAgents).enumerated() {
                        place(node, x: x + Double(j) * 38, y: top + 76, lead: false)
                    }
                    let count = max(0, epic.agents.count - G.visibleAgents)
                    let overflow: CGRect? = count > 0 ? CGRect(x: x + 190, y: top + 76, width: 30, height: 30) : nil
                    if let overflow { siblings.dropFirst(G.visibleAgents).forEach { remember($0, at: overflow) } }
                    out.clusters.append(G.Cluster(id: epic.id, project: project, frame: frame,
                        title: CGRect(x: x + 60, y: top, width: frame.width - 60, height: 48),
                        metadata: CGRect(x: x, y: frame.maxY - 22, width: frame.width, height: 22),
                        agents: agents, overflow: overflow, overflowCount: count))
                }
                y += pitch
                out.projects.append(G.Project(id: project, frame: CGRect(x: 16, y: start, width: width - 24, height: y - start), title: title))
            }
            if !out.clusters.isEmpty {
                out.bounds = out.clusters.reduce(CGRect.null) { $0.union($1.frame) }.insetBy(dx: -12, dy: -12)
            }
            return out
        }

        let expected = referenceLayout(epics, in: viewport, runningSessionIDs: running)
        let actual = G.layout(epics, in: viewport, runningSessionIDs: running)
        #expect(actual == expected)

        // Warmup + measure median of 5 runs to avoid one-off JIT/scheduler jitter.
        let clock = ContinuousClock()
        var samplesMs: [Double] = []
        for _ in 0..<5 {
            let elapsed = clock.measure {
                _ = G.layout(epics, in: viewport, runningSessionIDs: running)
            }
            let c = elapsed.components
            samplesMs.append(Double(c.seconds) * 1000.0 + Double(c.attoseconds) / 1e15)
        }
        samplesMs.sort()
        let medianMs = samplesMs[samplesMs.count / 2]
        #expect(medianMs < 5.0, "Expected EpicMapGeometry.layout <5ms on 350 epics, got \(medianMs)ms")
    }
}
