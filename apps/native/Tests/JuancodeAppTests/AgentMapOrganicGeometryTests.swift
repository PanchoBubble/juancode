import AppKit
import SwiftUI
import Testing
@testable import JuancodeApp
@testable import JuancodeCore
import JuancodeWire

@MainActor @Suite struct AgentMapOrganicGeometryTests {
    private func session(_ id: String, _ state: MapState = .working, children: [MapSession] = []) -> MapSession {
        MapSession(id: id, seatKey: id, title: id, role: id == "lead" ? "orchestrator" : nil,
                   status: MapStatus(state: state, processGone: false), predecessors: [], children: children,
                   subchains: [], provider: id.hasPrefix("remote") ? .claude : .codex)
    }

    private var map: AgentMap {
        let local = (1...7).map { session("local\($0)", $0.isMultiple(of: 2) ? .idle : .working) }
        let remote = session("remote", children: (1...3).map { session("remote\($0)", $0 == 2 ? .idle : .working) })
        return AgentMap(chains: [MapChain(slug: "triage", name: "PR triage & notifications", project: "juancode",
                                         roots: [session("lead", children: local + [remote])], subchains: [])],
                        unchained: [session("solo", .idle), session("solo-live")], links: [])
    }

    private var projects: [String: String] {
        Dictionary(map.sessions.map { ($0.id, $0.id.hasPrefix("remote") ? "/oracle-mcp" : "/juancode") },
                   uniquingKeysWith: { a, _ in a })
    }

    private func store() -> MapSeatStore { MapSeatStore(defaults: UserDefaults(suiteName: "organic-\(UUID())")!) }

    @Test func mixedChainPacksProjectsWithoutInventingDispatch() throws {
        let tree = AgentMapScene.tree(map, projects: projects)
        #expect(tree.nodes[0].id == "lead")
        #expect(tree.nodes[0].children.first { $0.id == "remote" }?.children.count == 3)
        #expect(tree.sessions.count == 14)
        let cache = AgentMapLayoutCache()
        _ = cache.scene(for: map, store: store(), attribution: projects)
        let scene = cache.compacted()
        #expect(scene.cells.filter { $0.chain == "triage" }.count == 2)
        #expect(scene.grounds.filter { $0.chain == "triage" }.count == 1)
        #expect(scene.stems.count == 11)
        #expect(scene.stems.filter(\.crossProject).map(\.toId) == ["remote"])
        #expect(scene.stems.first { $0.toId == "remote3" }?.fromId == "remote")
        #expect(scene.labels.contains { $0.text == "dispatch" })
        #expect(Set(scene.cells.compactMap(\.project)) == ["/juancode", "/oracle-mcp"])
        #expect(scene.pebbles.first { $0.session.id == "remote" }?.session.provider == .claude)
        for zoom in [0.25, 0.5, 0.72, 1.0, 1.5] {
            let cam = AgentMapCamera(zoom: zoom, offset: .zero)
            for (i, a) in scene.pebbles.enumerated() {
                let at = cam.toScreen(a.center)
                #expect(AgentMapView.hit(at, scene: scene, camera: cam)?.session.id == a.session.id)
                for b in scene.pebbles.dropFirst(i + 1) {
                    #expect(hypot(a.center.x - b.center.x, a.center.y - b.center.y) * zoom
                            >= (a.screenDiameter(cam) + b.screenDiameter(cam)) / 2,
                            "\(a.session.id) overlaps \(b.session.id) at \(zoom)")
                }
            }
        }
        try snapshots(scene, suffix: "all")
    }

    @Test func activeRemovesIdleSeatsAndKeepsSelectionAndChainLead() throws {
        let cache = AgentMapLayoutCache(), seats = store()
        _ = cache.scene(for: map, store: seats, attribution: projects)
        let all = cache.compacted()
        _ = cache.scene(for: map, store: seats, attribution: projects, onMap: ["local2"], activeOnly: true)
        let active = cache.compacted()
        #expect(active.pebbles.contains { $0.session.id == "local2" })
        #expect(!active.pebbles.contains { ["local4", "local6", "remote2", "solo"].contains($0.session.id) })
        #expect(active.pebbles.contains { $0.session.id == "lead" })
        #expect(active.kept.isEmpty)
        #expect(active.shelfChips.isEmpty)
        #expect(active.cells.count == 2)
        let lead = try #require(all.pebbles.first { $0.session.id == "lead" })
        let after = try #require(active.pebbles.first { $0.session.id == "lead" })
        #expect(hypot(lead.center.x - after.center.x, lead.center.y - after.center.y) < 1)
        #expect(active.bounds.width <= all.bounds.width && active.bounds.height <= all.bounds.height)
        try snapshots(active, suffix: "active")
        _ = cache.scene(for: map, store: seats, attribution: projects)
        #expect(cache.compacted().pebbles.count == all.pebbles.count)
    }

    @Test func arrivalGrowsLocallyAndZoomKeepsSelectedLeadUnderPointer() throws {
        let cache = AgentMapLayoutCache(), seats = store()
        _ = cache.scene(for: map, store: seats, attribution: projects, onMap: ["lead"])
        let before = cache.compacted()
        var arrival = map
        arrival.chains[0].roots[0].children.append(session("arrival", .starting))
        var attribution = projects
        attribution["arrival"] = "/juancode"
        _ = cache.scene(for: arrival, store: seats, attribution: attribution, onMap: ["lead"])
        let after = cache.compacted()
        #expect(after.pebbles.count == before.pebbles.count + 1)
        for id in ["lead", "remote", "solo", "solo-live"] {
            let a = try #require(before.pebbles.first { $0.session.id == id })
            let b = try #require(after.pebbles.first { $0.session.id == id })
            #expect(hypot(a.center.x - b.center.x, a.center.y - b.center.y) < (id == "lead" ? 1 : 20), "\(id) moved on arrival")
        }
        let lead = try #require(after.pebbles.first { $0.session.id == "lead" })
        var camera = AgentMapCamera(zoom: 0.72, offset: CGPoint(x: 100, y: 100))
        let pointer = camera.toScreen(lead.center)
        for z in [0.25, 0.5, 1.0, 1.5] {
            camera.setZoom(z, around: pointer)
            let at = camera.toScreen(lead.center)
            #expect(hypot(at.x - pointer.x, at.y - pointer.y) < 0.01)
        }
        try snapshots(after, suffix: "arrival")
    }

    @Test func activeRetainsQuietLeadWhenOnlyLooseWorkerIsBusy() {
        var input = map
        input.chains[0].roots = [session("lead", .idle), session("worker")]
        let active = AgentMapGeometry.active(input)
        #expect(active.chains[0].roots.map(\.id) == ["lead", "worker"])
        input.chains[0].roots = [session("lead", .idle)]
        #expect(AgentMapGeometry.active(input).chains.isEmpty)
        #expect(AgentMapGeometry.active(input, keeping: ["lead"]).chains.count == 1)
    }

    @Test func activeMatchesSidebarAndRetainsExplicitExceptions() {
        var input = map
        input.chains[0].roots = [session("lead", .idle, children: [session("failure", .failed)])]
        #expect(AgentMapGeometry.active(input).chains.isEmpty)
        let selected = AgentMapGeometry.active(input, keeping: ["failure"])
        #expect(selected.chains[0].roots[0].children.map(\.id) == ["failure"])
        input.chains[0].roots = [session("lead", .failed, children: [session("worker")])]
        #expect(AgentMapGeometry.active(input).chains[0].roots[0].id == "lead")
    }

    @Test func activeClearsHistoricalReservationsEvenWhenEverySessionIsBusy() {
        let cache = AgentMapLayoutCache(), seats = store()
        var input = map
        input.unchained = []
        input.chains[0].roots[0].children = [session("a"), session("b")]
        _ = cache.scene(for: input, store: seats)
        input.chains[0].roots[0].children.removeLast()
        _ = cache.scene(for: input, store: seats)
        #expect(!cache.compacted().kept.isEmpty)
        _ = cache.scene(for: input, store: seats, activeOnly: true)
        #expect(cache.compacted().kept.isEmpty)
    }

    @Test func cameraHoldsOnArrivalsUntilExplicitFit() {
        let cache = AgentMapLayoutCache(), seats = store()
        _ = cache.scene(for: map, store: seats, attribution: projects, onMap: ["lead"], unread: ["solo"])
        let size = CGSize(width: 440, height: 820)
        let insets = EdgeInsets(top: 70, leading: 24, bottom: 60, trailing: 24)
        let before = cache.automaticFit(in: size, insets: insets)
        var input = map
        input.chains[0].roots[0].children += (1...20).map { session("arrival\($0)") }
        _ = cache.scene(for: input, store: seats, attribution: projects, onMap: ["lead"], unread: ["solo"])
        #expect(cache.automaticFit(in: size, insets: insets) == before)
        #expect(cache.automaticFit(in: size, insets: insets, reset: true) != before)
    }

    @Test func busyMapKeepsChainControlsClear() throws {
        var input = map
        var attribution = projects
        for i in 1...4 {
            let id = "chain\(i)"
            let workers = (1...3).map { session("\(id).worker\($0)") }
            input.chains.append(MapChain(slug: id, name: "Chain \(i) · Review and delivery", project: id,
                                         roots: [session(id, children: workers)], subchains: []))
            for s in workers + [session(id)] { attribution[s.id] = "/" + id }
        }
        let cache = AgentMapLayoutCache()
        _ = cache.scene(for: input, store: store(), attribution: attribution, onMap: ["lead"])
        try snapshots(cache.compacted(), suffix: "busy")
    }

    private func snapshots(_ scene: AgentMapScene, suffix: String) throws {
        let dir = ProcessInfo.processInfo.environment["JUANCODE_MAP_SNAPSHOTS"]
        for width in [740.0, 440.0] {
            let size = CGSize(width: width, height: 820)
            let camera = AgentMapCamera.fit(scene.bounds, in: size, insets: EdgeInsets(top: 70, leading: 24, bottom: 60, trailing: 24))
            let rects = MapShelfRects()
            let canvas = Canvas { ctx, size in
                AgentMapView.draw(&ctx, size: size, scene: scene, camera: camera, context: [:], time: nil,
                                  selected: "lead", shelfRects: rects)
            }.frame(width: width, height: size.height).background(AgentMapStyle.canvas)
            let renderer = ImageRenderer(content: canvas)
            let image = try #require(renderer.nsImage?.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) })
            #expect(rects.tabs.count == scene.rimTabs.filter { $0.kind == .chain }.count)
            let controls = rects.tabs.map(\.rect) + rects.addTasks.map(\.rect)
            for (i, a) in controls.enumerated() {
                #expect(CGRect(origin: .zero, size: size).contains(a), "control clipped at \(width)")
                for b in controls.dropFirst(i + 1) { #expect(!a.intersects(b), "controls overlap at \(width)") }
                for p in scene.pebbles {
                    let c = camera.toScreen(p.center), r = p.screenDiameter(camera) / 2
                    let nearest = CGPoint(x: min(max(c.x, a.minX), a.maxX), y: min(max(c.y, a.minY), a.maxY))
                    #expect(hypot(nearest.x - c.x, nearest.y - c.y) >= r, "control over \(p.session.id) at \(width)")
                }
            }
            if let dir {
                try #require(image.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("organic-\(suffix)-\(Int(width)).png"))
            }
        }
    }
}
