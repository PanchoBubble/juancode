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
}
