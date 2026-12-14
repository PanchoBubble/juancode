import AppKit
import Foundation
import SwiftUI
import Testing
@testable import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

/// juancode-tsoj.10: the map draws and hit-tests the compacted scene below 80%, Fit frames it,
/// and zooming about a point keeps it put. The scene of designs/agents-at-work-low-zoom-pebbles.fig.
/// Set JUANCODE_MAP_SNAPSHOTS to a folder to also write what the canvas draws at 18% and 25%.
@MainActor @Suite struct AgentMapLowZoomTests {
    static let providers: [ProviderId] = [.claude, .codex, .opencode]

    static func session(_ id: String, _ state: MapState, children: [MapSession] = [], subchains: [MapChain] = [],
                        role: String? = nil) -> MapSession {
        var s = MapSession(id: id, seatKey: id, title: id, role: role, status: MapStatus(state: state, processGone: false),
                           predecessors: [], children: children, subchains: subchains)
        s.provider = providers[abs(id.hashValue) % providers.count]
        return s
    }

    static func chain(_ slug: String, _ name: String, workers: Int, subchains: [MapChain] = []) -> MapChain {
        let states: [MapState] = [.working, .needsYou, .idle, .working, .done]
        let ws = (1...workers).map { session("\(slug).w\($0)", states[$0 % states.count]) }
        return MapChain(slug: slug, name: name, project: "juancode",
                        roots: [session(slug, .working, children: ws, subchains: subchains, role: "orchestrator")], subchains: [])
    }

    static let map = AgentMap(chains: [
        chain("fable", "Fable Pebbles v2", workers: 4, subchains: [chain("mapfix", "Map & sidebar fixes", workers: 2)]),
        chain("epic", "Epic Coordinator", workers: 3),
        chain("drive", "Drive Redesign Followups", workers: 2),
        chain("pr29495", "PR 29495 review fixes", workers: 2),
        chain("checkout", "Checkout flow v2", workers: 3),
    ], unchained: [session("solo1", .working), session("solo2", .idle)], links: [])

    static func cache() -> AgentMapLayoutCache {
        let c = AgentMapLayoutCache()
        _ = c.scene(for: map, store: MapSeatStore(defaults: UserDefaults(suiteName: "lowzoom-\(UUID())")!))
        return c
    }

    static let size = CGSize(width: 1600, height: 1000)
    static let insets = EdgeInsets(top: 90, leading: 24, bottom: 64, trailing: 24)

    @Test func eachDrawnPebbleIsTheOneItsClickHits() {
        let cache = Self.cache()
        for z in [0.18, 0.25, 0.5, 0.79, 1.0] {
            let scene = cache.compacted(z)
            let cam = AgentMapCamera.fit(scene.bounds, in: Self.size, insets: Self.insets, zoom: z)
            #expect(scene.pebbles.count == 24)
            for p in scene.pebbles {
                let at = cam.toScreen(p.center), r = p.screenDiameter(cam) / 2
                for dx in [0, r * 0.9, -r * 0.9] {
                    let hit = AgentMapView.hit(CGPoint(x: at.x + dx, y: at.y), scene: scene, camera: cam)
                    #expect(hit?.session.id == p.session.id, "\(p.session.id) at \(z)")
                }
            }
            if z == 0.18 {
                for p in scene.pebbles {
                    let lead = p.session.isDispatcher
                    #expect(p.screenDiameter(cam) >= (lead ? 46 : 34) - 1e-6, "\(p.session.id)")
                }
            }
        }
    }

    @Test func fitFramesTheCompactedMap() {
        let cache = Self.cache()
        let cam = cache.fit(in: Self.size, insets: Self.insets)
        let b = cache.compacted(cam.zoom).bounds
        let a = cam.toScreen(CGPoint(x: b.minX, y: b.minY)), c = cam.toScreen(CGPoint(x: b.maxX, y: b.maxY))
        let room = CGRect(x: Self.insets.leading, y: Self.insets.top, width: Self.size.width - 48, height: Self.size.height - 154)
        #expect(cam.zoom < MapCompaction.identityZoom, "\(cam.zoom)")
        #expect(room.insetBy(dx: -1, dy: -1).contains(a) && room.insetBy(dx: -1, dy: -1).contains(c))
        // Not needlessly small: a step in no longer fits.
        let bigger = cam.zoom * 1.05, nb = cache.compacted(bigger).bounds
        #expect(nb.width * bigger > room.width || nb.height * bigger > room.height)
    }

    @Test func zoomingAboutAHollowKeepsItUnderThePointer() {
        let cache = Self.cache()
        // From below `compactZoom`, where the scene only scales, up through the blend to today's.
        var z = 0.05
        var cam = AgentMapCamera.fit(cache.compacted(z).bounds, in: Self.size, insets: Self.insets, zoom: z)
        let lead = { (c: AgentMapCamera) in c.toScreen(cache.compacted(c.zoom).pebbles.first { $0.session.id == "epic" }!.center) }
        let anchor = lead(cam)
        while z < 1 {
            z *= 1.07
            cam.setZoom(z, around: anchor, carry: cache.carry)
            let at = lead(cam)
            #expect(hypot(at.x - anchor.x, at.y - anchor.y) < 0.5, "drifted at \(z)")
        }
    }

    /// juancode-map-lowzoom-fix: Fit frames a big map whole, however far out that takes it.
    @Test func fitFramesABigMapWhole() {
        let chains = (1...14).map { Self.chain("c\($0)", "Chain \($0)", workers: 5,
                                                subchains: $0 % 3 == 0 ? [Self.chain("s\($0)", "Sub \($0)", workers: 3)] : []) }
        let big = AgentMap(chains: chains, unchained: (1...6).map { Self.session("solo\($0)", .working) }, links: [])
        let cache = AgentMapLayoutCache()
        _ = cache.scene(for: big, store: MapSeatStore(defaults: UserDefaults(suiteName: "lowzoom-big-\(UUID())")!))
        let size = CGSize(width: 900, height: 600)
        let cam = cache.fit(in: size, insets: Self.insets)
        let b = cache.compacted(cam.zoom).bounds
        let a = cam.toScreen(CGPoint(x: b.minX, y: b.minY)), c = cam.toScreen(CGPoint(x: b.maxX, y: b.maxY))
        let room = CGRect(x: Self.insets.leading, y: Self.insets.top, width: size.width - 48, height: size.height - 154)
            .insetBy(dx: -1, dy: -1)
        #expect(room.contains(a) && room.contains(c), "\(cam.zoom): \(a) \(c)")
        // Zooming out from there still shrinks the map: no floor.
        let out = cache.compacted(cam.zoom * 0.8).bounds
        #expect(out.width * cam.zoom * 0.8 < b.width * cam.zoom)
    }

    /// juancode-map-lowzoom-fix: every origin tether lands on a drawn top rim (a chain's ground
    /// over its hollow, or a bare pebble), at every zoom; never in empty air above a ground.
    @Test func originTethersLandOnDrawnRims() {
        let origin = MapAssistantOrigin(id: "astra", title: "Astra")
        var chains = Self.map.chains
        for i in [0, 2] { chains[i].origin = origin }
        var solo = Self.session("solo3", .working)
        solo.origin = origin
        let map = AgentMap(chains: chains, unchained: Self.map.unchained + [solo], links: [])
        let cache = AgentMapLayoutCache()
        _ = cache.scene(for: map, store: MapSeatStore(defaults: UserDefaults(suiteName: "lowzoom-origin-\(UUID())")!))
        for z in [0.1, 0.18, 0.4, 1.0] {
            let scene = cache.compacted(z)
            let anchor = try! #require(scene.originAnchors.first)
            #expect(anchor.targets.count == 3, "at \(z)")
            for t in anchor.targets {
                let onGround = scene.rimTabs.contains { $0.rim.map { abs($0.center.x - t.x) < 1e-6 && abs($0.center.y - $0.radius - t.y) < 1e-6 } ?? false }
                let onPebble = scene.pebbles.contains { p in
                    let d = p.compacted ?? p.diameter
                    return abs(p.center.x - t.x) < 1e-6 && abs(p.center.y - d / 2 - t.y) < 1e-6
                }
                #expect(onGround || onPebble, "\(t) at \(z)")
            }
        }
    }

    /// juancode-fg1s: a chain header and its "+ Task" never sit over a neighbouring chain's ground.
    /// Its own sub-chain's ground may run under it (a linked pair keeps its link), never its pebbles.
    @Test func chainHeadersKeepOffNeighbouringGrounds() {
        let cache = Self.cache()
        func subchains(_ slug: String) -> [String] {
            Self.map.chains.first { $0.slug == slug }?.roots.flatMap { $0.subchains.map(\.slug) } ?? []
        }
        func linked(_ a: String, _ b: String?) -> Bool { b.map { subchains(a).contains($0) || subchains($0).contains(a) } ?? false }
        for z in [0.18, 0.25, 0.5, 0.79] {
            let scene = cache.compacted(z)
            let cam = AgentMapCamera.fit(scene.bounds, in: Self.size, insets: Self.insets, zoom: z)
            let rects = MapShelfRects()
            let r = ImageRenderer(content: Canvas { ctx, size in
                _ = AgentMapChrome.drawDocked(&ctx, scene: scene, camera: cam, view: CGRect(origin: .zero, size: size), shelfRects: rects)
            }.frame(width: Self.size.width, height: Self.size.height))
            _ = r.cgImage
            #expect(rects.tabs.count == 6, "at \(z)")
            let docked = rects.tabs.compactMap { t -> (String, CGRect)? in
                guard case let .chains(slugs) = t.scope, let slug = slugs.first else { return nil }
                return (slug, t.rect)
            } + rects.addTasks.map { ($0.chain, $0.rect) }
            for (slug, rect) in docked {
                let a = cam.toWorld(rect.origin)
                let world = Path(CGRect(x: a.x, y: a.y, width: rect.width / z, height: rect.height / z)).cgPath
                let tab = scene.rimTabs.first { $0.chain == slug }!
                // Never over a pebble of its own sub-chain, though.
                for p in scene.pebbles where subchains(slug).contains(where: { p.session.id.hasPrefix($0) }) {
                    let r = (p.compacted ?? p.diameter) / 2
                    #expect(!world.boundingBox.insetBy(dx: -r, dy: -r).contains(p.center), "\(slug) over \(p.session.id) at \(z)")
                }
                for g in scene.grounds where !g.path.contains(tab.rim!.center) && !linked(slug, g.chain) {
                    #expect(!g.path.cgPath.intersects(world), "\(slug) over \(g.chain ?? "?") at \(z)")
                }
            }
        }
    }

    @Test func compactedBoundsMatchSceneBoundsAcrossZoomsAndTerritories() {
        let groups = MapProjects.groups(Self.map) { id in
            id.hasPrefix("pr29495") ? "/w/luma-core" : id.hasPrefix("checkout") ? "/w/coolblue" : "/w/juancode"
        }
        let attribution = MapProjects.attribution(groups)
        let cache = AgentMapLayoutCache()
        _ = cache.scene(for: Self.map, store: MapSeatStore(defaults: UserDefaults(suiteName: "lowzoom-bounds-\(UUID())")!),
                        attribution: attribution, groups: groups)
        for z in [0.08, 0.18, 0.25, 0.45, 0.79, 1.0] {
            let fast = cache.compactedBounds(at: z)
            let full = cache.compacted(z).bounds
            #expect(abs(fast.minX - full.minX) < 1e-3 && abs(fast.minY - full.minY) < 1e-3, "origin mismatch at \(z)")
            #expect(abs(fast.width - full.width) < 1e-3 && abs(fast.height - full.height) < 1e-3, "size mismatch at \(z)")
        }
        // Below compactZoom, carry is an exact identity because the compacted world scene is invariant.
        let p = CGPoint(x: 123.4, y: -56.7)
        #expect(cache.carry(p, from: 0.05, to: 0.18) == p)
        #expect(cache.carry(p, from: 0.18, to: 0.07) == p)
    }

    @Test func cameraCarryIsSmoothEverywhereAndExactAtLandmarks() {
        let cache = Self.cache()
        // Exact at both a hollow lead and a worker pebble across 0.06...0.90.
        for id in ["epic", "fable.w1", "solo1"] {
            var cam = AgentMapCamera.fit(cache.compacted(0.06).bounds, in: Self.size, insets: Self.insets, zoom: 0.06)
            let anchor = cam.toScreen(cache.compacted(cam.zoom).pebbles.first { $0.session.id == id }!.center)
            var z = 0.06
            while z < 0.90 {
                z += 0.005
                cam.setZoom(z, around: anchor, carry: cache.carry)
                let at = cam.toScreen(cache.compacted(cam.zoom).pebbles.first { $0.session.id == id }!.center)
                #expect(hypot(at.x - anchor.x, at.y - anchor.y) < 0.5, "\(id) drifted at \(z)")
            }
        }
        // Smooth over empty space (midpoint between chains + far off-center): bounded camera delta per step,
        // no nearest-landmark Voronoi seam cliff or lever-arm explosion.
        let base = AgentMapCamera.fit(cache.compacted(0.20).bounds, in: Self.size, insets: Self.insets, zoom: 0.20)
        let s20 = cache.compacted(0.20)
        let a = base.toScreen(s20.pebbles.first { $0.session.id == "fable" }!.center)
        let b = base.toScreen(s20.pebbles.first { $0.session.id == "epic" }!.center)
        let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        for anchor in [mid, CGPoint(x: 1500, y: 900)] {
            var cam = base
            var maxDelta = 0.0
            for step in 1...168 {
                let z = 0.06 + Double(step) * 0.005
                let prev = cam
                cam.setZoom(z, around: anchor, carry: cache.carry)
                let d = hypot(cam.offset.x - prev.offset.x, cam.offset.y - prev.offset.y)
                if step > 1 { maxDelta = max(maxDelta, d) }
            }
            #expect(maxDelta < 35, "camera jump \(maxDelta) at anchor \(anchor)")
        }
        // Spatial continuity across the midpoint between two chains: 1 pt cursor shift moves carry by ~1 pt.
        let wMid = base.toWorld(mid)
        let c1 = cache.carry(wMid, from: 0.20, to: 0.45)
        let c2 = cache.carry(CGPoint(x: wMid.x + 1, y: wMid.y), from: 0.20, to: 0.45)
        #expect(hypot(c2.x - c1.x, c2.y - c1.y) < 2.0, "Voronoi seam jump in carry")
    }

    @Test func liveStatusChangesNeverShiftCompactedLayoutOrFitCamera() {
        let store = MapSeatStore(defaults: UserDefaults(suiteName: "lowzoom-status-\(UUID())")!)
        let cache = AgentMapLayoutCache()
        func makeMap(_ state: MapState) -> AgentMap {
            func w(_ id: String) -> MapSession { Self.session(id, state) }
            let chains = [
                MapChain(slug: "fable", name: "Fable Pebbles v2", project: "juancode",
                         roots: [Self.session("fable", state, children: [w("fable.w1"), w("fable.w2"), w("fable.w3")],
                                              subchains: [MapChain(slug: "mapfix", name: "Map & sidebar fixes", project: "juancode",
                                                                   roots: [Self.session("mapfix", state, children: [w("mapfix.w1")], role: "orchestrator")],
                                                                   subchains: [])],
                                              role: "orchestrator")], subchains: []),
                MapChain(slug: "epic", name: "Epic Coordinator", project: "juancode",
                         roots: [Self.session("epic", state, children: [w("epic.w1"), w("epic.w2")], role: "orchestrator")], subchains: []),
                MapChain(slug: "drive", name: "Drive Redesign Followups", project: "juancode",
                         roots: [Self.session("drive", state, children: [w("drive.w1")], role: "orchestrator")], subchains: []),
            ]
            return AgentMap(chains: chains, unchained: [w("solo1"), w("solo2")], links: [])
        }
        _ = cache.scene(for: makeMap(.idle), store: store)
        let fitIdle = cache.fit(in: Self.size, insets: Self.insets)
        let centersIdle = Dictionary(cache.compacted(0.25).pebbles.map { ($0.session.id, $0.center) }, uniquingKeysWith: { a, _ in a })
        for nextState in [MapState.working, MapState.needsYou, MapState.idle] {
            _ = cache.scene(for: makeMap(nextState), store: store)
            let fitNext = cache.fit(in: Self.size, insets: Self.insets)
            #expect(fitNext == fitIdle, "Fit camera jumped on status \(nextState)")
            for p in cache.compacted(0.25).pebbles {
                let c0 = centersIdle[p.session.id]!
                #expect(hypot(p.center.x - c0.x, p.center.y - c0.y) < 1e-6, "\(p.session.id) shifted on status \(nextState)")
            }
        }
    }

    @Test func snapshotsAt18And25Percent() throws {
        guard let dir = ProcessInfo.processInfo.environment["JUANCODE_MAP_SNAPSHOTS"] else { return }
        let cache = Self.cache()
        for z in [0.18, 0.25] {
            let scene = cache.compacted(z)
            let cam = AgentMapCamera.fit(scene.bounds, in: Self.size, insets: Self.insets, zoom: z)
            let view = Canvas { ctx, size in
                AgentMapView.draw(&ctx, size: size, scene: scene, camera: cam, context: [:], time: nil)
            }
            .frame(width: Self.size.width, height: Self.size.height)
            .background(AgentMapStyle.canvas)
            .environment(\.colorScheme, .dark)
            let r = ImageRenderer(content: view)
            r.scale = 2
            let image = try #require(r.nsImage?.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) })
            try image.representation(using: .png, properties: [:])!
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("low-zoom-\(Int(z * 100)).png"))
        }
    }
}
