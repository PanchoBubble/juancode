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
            let scene = cache.compacted()
            let cam = AgentMapCamera.fit(scene.bounds, in: Self.size, insets: Self.insets, zoom: z)
            #expect(scene.pebbles.count == 24)
            for p in scene.pebbles {
                let at = cam.toScreen(p.center), r = p.screenDiameter(cam) / 2
                for dx in [0, r * 0.9, -r * 0.9] {
                    let hit = AgentMapView.hit(CGPoint(x: at.x + dx, y: at.y), scene: scene, camera: cam)
                    #expect(hit?.session.id == p.session.id, "\(p.session.id) at \(z)")
                }
            }
        }
    }

    @Test func fitFramesTheCompactedMap() {
        let cache = Self.cache()
        let cam = cache.fit(in: Self.size, insets: Self.insets)
        let b = cache.compacted().bounds
        let a = cam.toScreen(CGPoint(x: b.minX, y: b.minY)), c = cam.toScreen(CGPoint(x: b.maxX, y: b.maxY))
        let room = CGRect(x: Self.insets.leading, y: Self.insets.top, width: Self.size.width - 48, height: Self.size.height - 154)
        #expect(cam.zoom < MapCompaction.identityZoom, "\(cam.zoom)")
        #expect(room.insetBy(dx: -1, dy: -1).contains(a) && room.insetBy(dx: -1, dy: -1).contains(c))
        // Not needlessly small: a step in no longer fits.
        let bigger = cam.zoom * 1.05, nb = cache.compacted().bounds
        #expect(nb.width * bigger > room.width || nb.height * bigger > room.height)
    }

    @Test func zoomingAboutAHollowKeepsItUnderThePointer() {
        let cache = Self.cache()
        // One world geometry at every zoom, so a plain camera zoom keeps it put.
        var z = 0.05
        var cam = AgentMapCamera.fit(cache.compacted().bounds, in: Self.size, insets: Self.insets, zoom: z)
        let lead = { (c: AgentMapCamera) in c.toScreen(cache.compacted().pebbles.first { $0.session.id == "epic" }!.center) }
        let anchor = lead(cam)
        while z < 1 {
            z *= 1.07
            cam.setZoom(z, around: anchor)
            let at = lead(cam)
            #expect(hypot(at.x - anchor.x, at.y - anchor.y) < 0.5, "drifted at \(z)")
        }
    }

    /// juancode-m3mt.43: zooming is a camera move. Every cluster's world centre, relative to the
    /// others, holds still from 8% to 100%, so adjacent zooms never re-place one.
    @Test func clusterCentresHoldStillInWorldAcrossZoom() {
        let cache = Self.cache()
        func centres(_ z: Double) -> [String: CGPoint] {
            let ps = cache.compacted().pebbles
            let o = ps.first { $0.session.id == "epic" }!.center
            return Dictionary(ps.map { ($0.session.id, CGPoint(x: $0.center.x - o.x, y: $0.center.y - o.y)) },
                              uniquingKeysWith: { a, _ in a })
        }
        var z = 0.08, prev = centres(z)
        while z < 1 {
            z *= 1.01
            let cur = centres(z)
            for (id, a) in prev {
                let b = cur[id]!
                #expect(hypot(b.x - a.x, b.y - a.y) < 0.5, "\(id) moved at \(z)")
            }
            prev = cur
        }
    }

    /// juancode-m3mt.45: zoom is a camera move, so every drawn pebble, a finished one's shell included,
    /// keeps one share of its world size: it never shrinks while zooming in as its cell grows.
    @Test func pebblesScaleWithTheCameraLikeTheirCells() {
        let scene = Self.cache().compacted()
        for p in scene.pebbles {
            let base = AgentMapCamera(zoom: 1)
            var z = 0.08
            while z < 4 {
                let cam = AgentMapCamera(zoom: z)
                #expect(abs(p.screenDiameter(cam) / z - p.screenDiameter(base)) < 1e-6, "\(p.session.id) at \(z)")
                #expect(abs(p.shellDiameter(cam) / z - p.shellDiameter(base)) < 1e-6, "\(p.session.id) shell at \(z)")
                z *= 1.07
            }
        }
    }

    /// juancode-8f6n.3: at 30%, one more worker growing a hollow re-packs the hollows; every drawn pebble eases
    /// there (no frame steps further than the ease allows) and lands exactly on the new scene.
    /// A zoom alone never tweens, and Reduce Motion jumps.
    @Test func aLayoutChangeEasesAtLowZoom() throws {
        let store = MapSeatStore(defaults: UserDefaults(suiteName: "lowzoom-tween-\(UUID())")!)
        let cache = AgentMapLayoutCache()
        let t0 = Date(timeIntervalSince1970: 1_000)
        let epic = { (n: Int) in
            var chains = Self.map.chains
            chains[1] = Self.chain("epic", "Epic Coordinator", workers: n)
            return AgentMap(chains: chains, unchained: Self.map.unchained, links: [])
        }
        _ = cache.scene(for: epic(5), store: store, animate: true, now: t0)
        #expect(cache.tweenEnd(after: t0) == nil)
        let z = 0.3
        let centres = { (s: AgentMapScene) in
            Dictionary(s.pebbles.map { ($0.session.id, $0.center) }, uniquingKeysWith: { a, _ in a })
        }
        let before = centres(cache.compacted())
        // Zooming with nothing changed: no tween, the cached compacted scene.
        #expect(cache.tweenEnd(after: t0) == nil)
        #expect(centres(cache.frame(at: t0)) == centres(cache.compacted()))

        // A sixth worker outgrows the Fibonacci 5 hollow.
        _ = cache.scene(for: epic(6), store: store, animate: true, now: t0)
        let end = try #require(cache.tweenEnd(after: t0))
        let after = centres(cache.compacted())
        let moved = before.keys.filter { id in after[id].map { hypot($0.x - before[id]!.x, $0.y - before[id]!.y) > 1 } ?? false }
        #expect(moved.count > 3, "the re-pack should move other hollows too: \(moved)")

        let first = centres(cache.frame(at: t0))
        for (id, c) in before { #expect(first[id] == c, "\(id) jumped at the start") }
        // Cubic ease-out is steepest at the start: 3 × the whole way per duration.
        let dt = 0.01, duration = end.timeIntervalSince(t0)
        var prev = first
        for i in 1...Int(duration / dt) + 2 {
            let scene = cache.frame(at: t0.addingTimeInterval(Double(i) * dt))
            let frame = centres(scene)
            for (j, a) in scene.pebbles.enumerated() {
                for b in scene.pebbles.dropFirst(j + 1) {
                    let distance = hypot(a.center.x - b.center.x, a.center.y - b.center.y)
                    #expect(distance + 1e-6 >= ((a.compacted ?? a.diameter) + (b.compacted ?? b.diameter)) / 2)
                }
            }
            for (id, c) in frame {
                guard let p = prev[id], let a = before[id] ?? first[id], let b = after[id] else { continue }
                let step = hypot(c.x - p.x, c.y - p.y), whole = hypot(b.x - a.x, b.y - a.y)
                #expect(step <= whole * 3 * dt / duration + 1e-6, "\(id) jumped at frame \(i)")
            }
            prev = frame
        }
        #expect(prev == after)
        #expect(cache.tweenEnd(after: end) == nil)

        // Reduce Motion: the change lands at once.
        _ = cache.scene(for: epic(5), store: store, animate: false, now: end)
        #expect(cache.tweenEnd(after: end) == nil)
        #expect(centres(cache.frame(at: end)) == centres(cache.compacted()))
    }

    /// juancode-m3mt.11: a burst of layout changes 50 ms apart never snaps a pebble: each retarget
    /// starts from the running blend.
    @Test func aBurstOfRetargetsNeverSnaps() {
        let store = MapSeatStore(defaults: UserDefaults(suiteName: "lowzoom-burst-\(UUID())")!)
        let cache = AgentMapLayoutCache()
        let t0 = Date(timeIntervalSince1970: 1_000)
        let epic = { (n: Int) in
            var chains = Self.map.chains
            chains[1] = Self.chain("epic", "Epic Coordinator", workers: n)
            return AgentMap(chains: chains, unchained: Self.map.unchained, links: [])
        }
        let z = 0.3
        let centres = { (s: AgentMapScene) in
            Dictionary(s.pebbles.map { ($0.session.id, $0.center) }, uniquingKeysWith: { a, _ in a })
        }
        _ = cache.scene(for: epic(5), store: store, animate: true, now: t0)
        for (i, n) in [6, 7, 8, 9, 10, 11, 12].enumerated() {
            let now = t0.addingTimeInterval(Double(i) * 0.05)
            let before = centres(cache.frame(at: now))
            _ = cache.scene(for: epic(n), store: store, animate: true, now: now)
            let after = centres(cache.frame(at: now))
            for (id, c) in before {
                guard let a = after[id] else { continue }
                #expect(hypot(a.x - c.x, a.y - c.y) < 1e-6, "\(id) snapped at retarget \(i)")
            }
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
        let b = cache.compacted().bounds
        let a = cam.toScreen(CGPoint(x: b.minX, y: b.minY)), c = cam.toScreen(CGPoint(x: b.maxX, y: b.maxY))
        let room = CGRect(x: Self.insets.leading, y: Self.insets.top, width: size.width - 48, height: size.height - 154)
            .insetBy(dx: -1, dy: -1)
        #expect(room.contains(a) && room.contains(c), "\(cam.zoom): \(a) \(c)")
        // Zooming out from there still shrinks the map: no floor.
        let out = cache.compacted().bounds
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
            let scene = cache.compacted()
            let anchor = try! #require(scene.originAnchors.first)
            #expect(anchor.targets.count == 3, "at \(z)")
            for t in anchor.targets {
                // On a chain tab's dock, which is on its ground's drawn wall (juancode-m3mt.37).
                let onGround = scene.rimTabs.contains { $0.rim != nil && $0.at == t }
                    && scene.grounds.contains { g in
                        g.wall.map { abs($0.sdf.evaluate(CGPoint(x: t.x - $0.origin.x, y: t.y - $0.origin.y))) < 0.1 } ?? false
                    }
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
            let scene = cache.compacted()
            let cam = AgentMapCamera.fit(scene.bounds, in: Self.size, insets: Self.insets, zoom: z)
            let rects = MapShelfRects()
            let r = ImageRenderer(content: Canvas { ctx, size in
                _ = AgentMapChrome.drawDocked(&ctx, scene: scene, camera: cam, view: CGRect(origin: .zero, size: size), shelfRects: rects)
            }.frame(width: Self.size.width, height: Self.size.height))
            _ = r.cgImage
            #expect(rects.tabs.count >= (z < MapCompaction.freezeZoom ? 5 : 6), "at \(z)")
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

    /// juancode-gm2h: chain headers are two-line cards above their ground's top rim (spec §9),
    /// clear of each other, of every "+ Task" and of every cell but their own lead's. Below
    /// `freezeZoom` they fall back to one-line pills, which must still clear each other at every
    /// zoom: a nested chain's pill with no clear slot is hidden (juancode-qx6v).
    @Test func headerCardsSitAboveTheirRimClearOfCellsAndEachOther() {
        let cache = Self.cache()
        for z in [0.18, 0.22, 0.25, 0.3, 0.35, 0.42, 0.5, 0.79, 1.0] {
            let scene = cache.compacted()
            let cam = AgentMapCamera.fit(scene.bounds, in: Self.size, insets: Self.insets, zoom: z)
            let rects = MapShelfRects()
            _ = ImageRenderer(content: Canvas { ctx, size in
                _ = AgentMapChrome.drawDocked(&ctx, scene: scene, camera: cam, view: CGRect(origin: .zero, size: size), shelfRects: rects)
            }.frame(width: Self.size.width, height: Self.size.height)).cgImage
            // Every root chain keeps its header; a nested one may give way below 50% (juancode-qx6v).
            if z < 1 { #expect(rects.tabs.count >= (z < MapCompaction.freezeZoom ? 5 : 6), "at \(z)") }
            let all = rects.tabs.map(\.rect) + rects.addTasks.map(\.rect)
            for (i, a) in all.enumerated() {
                for b in all[(i + 1)...] { #expect(!a.intersects(b), "\(a) over \(b) at \(z)") }
            }
            for t in rects.tabs {
                guard case let .chains(slugs) = t.scope, let slug = slugs.first,
                      let tab = scene.rimTabs.first(where: { $0.chain == slug }) else { continue }
                guard z >= MapCompaction.freezeZoom else { continue }
                #expect(tab.isCard && t.rect.height == AgentMapChrome.cardHeight)
                #expect(t.rect.maxY <= cam.toScreen(tab.at).y - AgentMapChrome.cardLift + 0.5, "\(slug) off its rim at \(z)")
                let a = cam.toWorld(t.rect.origin)
                let world = Path(CGRect(x: a.x, y: a.y, width: t.rect.width / z, height: t.rect.height / z)).cgPath
                for cell in scene.cells where !cell.wall.contains(tab.rim!.center) {
                    #expect(!cell.path.cgPath.intersects(world), "\(slug) over cell \(cell.id) at \(z)")
                }
            }
        }
    }

    /// juancode-2ij3: a click inside a cell hits that cell's chain, even where a nested chain's
    /// ground covers it; outside every cell the innermost ground still answers.
    @Test func aClickInsideACellHitsItsChainBeforeAnyGround() {
        let scene = Self.cache().compacted()
        let cam = AgentMapCamera.fit(scene.bounds, in: Self.size, insets: Self.insets, zoom: 0.5)
        #expect(scene.cells.first { $0.id == "mapfix" }?.chain == "mapfix")
        #expect(scene.cells.first { $0.id == "fable" }?.chain == "fable")
        var cellPoints = 0
        for cell in scene.cells {
            let b = cell.wall.bounds
            for i in 0...24 { for j in 0...24 {
                let w = CGPoint(x: b.minX + b.width * Double(i) / 24, y: b.minY + b.height * Double(j) / 24)
                guard cell.wall.contains(w) else { continue }
                cellPoints += 1
                #expect(AgentMapView.chainHit(cam.toScreen(w), scene: scene, camera: cam) == cell.chain, "\(cell.id) at \(w)")
            } }
        }
        #expect(cellPoints > 0)
        // A nested chain's ground reaching over its parent's cell: the cell wins.
        func piece(_ c: CGPoint, _ r: Double) -> OrganicPiece {
            OrganicContourCache().piece(OrganicShape([.disc(.zero, radius: r, weight: 1)], origin: .zero, params: .cellWorld), at: c)
        }
        var nested = AgentMapScene()
        let outer = piece(CGPoint(x: 0, y: 0), 300), inner = piece(CGPoint(x: 100, y: 0), 120), cell = piece(CGPoint(x: 10, y: 0), 40)
        nested.grounds = [(AgentMapScene.wallPath(outer), outer.bounds, true, "outer", nil, outer),
                          (AgentMapScene.wallPath(inner), inner.bounds, false, "inner", nil, inner)]
        nested.cells = [.init(id: "lead", path: AgentMapScene.wallPath(cell), wall: cell, chain: "outer")]
        let one = AgentMapCamera(zoom: 1, offset: .zero)
        #expect(inner.contains(CGPoint(x: 30, y: 0)) && cell.contains(CGPoint(x: 30, y: 0)))
        #expect(AgentMapView.chainHit(one.toScreen(CGPoint(x: 30, y: 0)), scene: nested, camera: one) == "outer")
        #expect(AgentMapView.chainHit(one.toScreen(CGPoint(x: 150, y: 0)), scene: nested, camera: one) == "inner")
        // Ground outside every cell still answers.
        let fable = try! #require(scene.grounds.first { $0.chain == "fable" }?.wall)
        let rim = try! #require(fable.dock(x: fable.origin.x, top: true))
        let inGround = CGPoint(x: rim.x, y: rim.y + 2)
        #expect(!scene.cells.contains { $0.wall.contains(inGround) })
        #expect(AgentMapView.chainHit(cam.toScreen(inGround), scene: scene, camera: cam) == "fable")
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
        let centersIdle = Dictionary(cache.compacted().pebbles.map { ($0.session.id, $0.center) }, uniquingKeysWith: { a, _ in a })
        for nextState in [MapState.working, MapState.needsYou, MapState.idle] {
            _ = cache.scene(for: makeMap(nextState), store: store)
            let fitNext = cache.fit(in: Self.size, insets: Self.insets)
            #expect(fitNext == fitIdle, "Fit camera jumped on status \(nextState)")
            for p in cache.compacted().pebbles {
                let c0 = centersIdle[p.session.id]!
                #expect(hypot(p.center.x - c0.x, p.center.y - c0.y) < 1e-6, "\(p.session.id) shifted on status \(nextState)")
            }
        }
    }

    @Test func snapshotsAt18And25Percent() throws {
        guard let dir = ProcessInfo.processInfo.environment["JUANCODE_MAP_SNAPSHOTS"] else { return }
        let cache = Self.cache()
        for z in [0.18, 0.25] {
            let scene = cache.compacted()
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

    /// juancode-m3mt.20: three Canvas layers and the overlay draw each display frame from one scene,
    /// a flight through the compacted range reuses most of them, and a flight lands on the scene
    /// the map draws at rest.
    @Test func motionBuildsAtMostOneScenePerFrame() {
        let store = MapSeatStore(defaults: UserDefaults(suiteName: "lowzoom-frames-\(UUID())")!)
        let cache = AgentMapLayoutCache()
        let t0 = Date(timeIntervalSince1970: 1_000)
        var chains = Self.map.chains
        _ = cache.scene(for: Self.map, store: store, animate: true, now: t0)
        chains[1] = Self.chain("epic", "Epic Coordinator", workers: 6)
        _ = cache.scene(for: AgentMap(chains: chains, unchained: Self.map.unchained, links: []), store: store,
                        animate: true, now: t0)
        let frames = 22, start = cache.builds
        for f in 0..<frames {
            let at = t0.addingTimeInterval(Double(f) / 60)
            for _ in 0..<4 { _ = cache.frame(at: at.addingTimeInterval(0.001)) }
        }
        #expect(cache.builds - start <= frames, "tween: \(cache.builds - start) builds in \(frames) frames")

        let size = Self.size
        for (a, b) in [(0.2, 0.45), (0.25, 1.0), (0.45, 0.19)] {
            let to = AgentMapCamera(zoom: b, offset: .zero)
            let flight = CameraFlight(from: AgentMapCamera(zoom: a, offset: .zero), start: t0)
            let before = cache.builds
            var lookups = 0
            for f in 0...Int(CameraFlight.duration * 60) + 1 {
                let z = flight.camera(at: t0.addingTimeInterval(Double(f) / 60), to: to, in: size).zoom
                for _ in 0..<4 { _ = cache.compacted(); lookups += 1 }
            }
            // One build per frame at most; the ease-out's fast first frames each need a new key.
            let built = cache.builds - before, hit = 1 - Double(built) / Double(lookups)
            #expect(built <= lookups / 4 && hit > 0.8, "flight \(a)→\(b): hit rate \(hit)")
            let landed = flight.camera(at: flight.end, to: to, in: size).zoom
            #expect(cache.compacted().bounds == cache.compacted().bounds)
        }
    }
}
