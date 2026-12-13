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
        var cam = AgentMapCamera.fit(cache.compacted(0.18).bounds, in: Self.size, insets: Self.insets, zoom: 0.18)
        let lead = { (c: AgentMapCamera) in c.toScreen(cache.compacted(c.zoom).pebbles.first { $0.session.id == "epic" }!.center) }
        let anchor = lead(cam)
        var z = 0.18
        while z < 1 {
            z *= 1.07
            cam.setZoom(z, around: anchor, ratio: cache.ratio)
            let at = lead(cam)
            #expect(hypot(at.x - anchor.x, at.y - anchor.y) < 0.5, "drifted at \(z)")
        }
    }

    /// juancode-fg1s: a chain header and its "+ Task" never sit over a neighbouring chain's ground.
    @Test func chainHeadersKeepOffNeighbouringGrounds() {
        let cache = Self.cache()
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
                for g in scene.grounds where !g.path.contains(tab.rim!.center) {
                    #expect(!g.path.cgPath.intersects(world), "\(slug) over \(g.chain ?? "?") at \(z)")
                }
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
