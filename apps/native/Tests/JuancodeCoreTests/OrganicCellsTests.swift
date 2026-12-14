import Foundation
import Testing
@testable import JuancodeCore

/// Cell walls from a layout (juancode-m3mt.36): the tween eases member weights, a rigidly moved
/// cell keeps its contour cache key (and so its built contour), and hit testing is the SDF.
@Suite struct OrganicCellsTests {
    private let old = PebbleLayout.layout([PebbleNode(id: "lead", children: ["w1", "w2", "w3"].map { PebbleNode(id: $0) })])
    private var new: PebbleLayoutResult {
        PebbleLayout.layout([PebbleNode(id: "lead", children: ["w1", "w3", "w4"].map { PebbleNode(id: $0) })], seats: old.seats)
    }
    private func weight(_ l: PebbleLayoutResult, _ id: String) -> Double? { l.pebbles.first { $0.id == id }?.weight }

    @Test func tweenBudsArrivalsAndRetractsLeavers() {
        let new = self.new
        for t in [0.0, 0.25, 0.5, 0.9] {
            let f = new.interpolated(from: old, t: t)
            #expect(weight(f, "w4") == t, "arrival at \(t)")
            #expect(abs(weight(f, "w2")! - (1 - t)) < 1e-12, "leaver at \(t)")
            #expect(weight(f, "w1") == 1 && weight(f, "lead") == 1)
        }
        #expect(new.interpolated(from: old, t: 1).pebbles.allSatisfy { $0.weight == 1 })
    }

    @Test func aRigidlyTranslatedCellKeepsItsKeyAndContour() {
        func moved(_ l: PebbleLayoutResult, _ dx: Double, _ dy: Double) -> PebbleLayoutResult {
            var l = l
            func m(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + dx, y: p.y + dy) }
            for i in l.pebbles.indices { l.pebbles[i].center = m(l.pebbles[i].center) }
            for i in l.hollows.indices { l.hollows[i].circle.center = m(l.hollows[i].circle.center) }
            for i in l.kept.indices { l.kept[i].center = m(l.kept[i].center) }
            return l
        }
        let a = OrganicShapes(old), b = OrganicShapes(moved(old, 137.3, -912.9))
        let key = try! #require(a.cells["lead"]).shape
        #expect(key == b.cells["lead"]?.shape)
        #expect(a.grounds["lead"]?.shape == b.grounds["lead"]?.shape)
        let cache = OrganicContourCache()
        let pa = cache.piece(key, at: a.cells["lead"]!.origin)
        let pb = cache.piece(b.cells["lead"]!.shape, at: b.cells["lead"]!.origin)
        #expect(cache.builds == 1)
        #expect(pb.bounds.midX - pa.bounds.midX == 137.3 || abs(pb.bounds.midX - pa.bounds.midX - 137.3) < 1e-9)
        // A member moving against its lead, or a weight easing, is a new shape.
        var shifted = old
        shifted.pebbles[shifted.pebbles.firstIndex { $0.id == "w1" }!].center.x += 3
        #expect(OrganicShapes(shifted).cells["lead"]?.shape != key)
        #expect(OrganicShapes(new.interpolated(from: old, t: 0.5)).cells["lead"]?.shape != key)
    }

    @Test func hitTestingIsTheField() {
        let shapes = OrganicShapes(old)
        let cell = OrganicContourCache().piece(shapes.cells["lead"]!.shape, at: shapes.cells["lead"]!.origin)
        for p in old.pebbles { #expect(cell.contains(p.center), "\(p.id)") }
        let lead = old.pebbles.first { $0.id == "lead" }!.center
        #expect(!cell.contains(CGPoint(x: lead.x + 400, y: lead.y)))
        // The reservation circle's far edge is empty space, not cell, opposite a lone worker.
        let w = old.pebbles.first { $0.id == "w1" }!.center
        let away = CGPoint(x: lead.x - (w.x - lead.x), y: lead.y - (w.y - lead.y))
        #expect(!cell.contains(away))
        // The ground wraps the cell; docking lands on the wall.
        let ground = OrganicContourCache().piece(shapes.grounds["lead"]!.shape, at: shapes.grounds["lead"]!.origin)
        #expect(ground.contains(w) && ground.bounds.contains(cell.bounds))
        let top = try! #require(cell.dock(x: lead.x, top: true))
        #expect(top.y < lead.y && abs(cell.sdf.evaluate(CGPoint(x: top.x - lead.x, y: top.y - lead.y))) < 0.05)
    }

    /// juancode-l3dx: chrome slides against the wall's field, not its bounding box.
    @Test func rectOverlapIsTheField() {
        let o = CGPoint(x: 500, y: -200)
        let disc = OrganicPiece(origin: o, sdf: OrganicSDF(primitives: [.disc(.zero, radius: 100)], lambda: 12), contour: .empty)
        func at(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> CGRect { CGRect(x: o.x + x, y: o.y + y, width: w, height: h) }
        #expect(!disc.overlaps(at(75, 75, 20, 20)), "inside the bounds, past the wall")
        #expect(disc.overlaps(at(60, 60, 20, 20)))
        #expect(disc.overlaps(at(-50, 99, 100, 11)), "a sliver across the rim")
        #expect(!disc.overlaps(at(-50, 101.5, 100, 11), tolerance: 0.5))
        #expect(disc.overlaps(at(-300, -300, 600, 600)), "a box around it")
        #expect(!disc.overlaps(at(400, 0, 20, 20)))
    }

    /// juancode-j72v: a pure coordinator (size-0 hollow) gets a nucleus cell, its lead disc plus
    /// `nucleusPad`; its daughters keep their own cells; unchained sessions get none.
    @Test func pureCoordinatorsGetANucleusCell() throws {
        let l = PebbleLayout.layout([
            PebbleNode(id: "lead", children: [PebbleNode(id: "a", children: [PebbleNode(id: "a1"), PebbleNode(id: "a2")])]),
            PebbleNode(id: "solo"),
        ])
        #expect(l.hollows.first { $0.id == "lead" }?.size == 0)
        let shapes = OrganicShapes(l)
        #expect(Set(shapes.cells.keys) == ["lead", "a"])
        let nucleus = OrganicContourCache().piece(try #require(shapes.cells["lead"]).shape, at: shapes.cells["lead"]!.origin)
        let lead = try #require(l.pebbles.first { $0.id == "lead" })
        let r = lead.diameter / 2 + PebbleLayout.nucleusPad
        #expect(nucleus.contains(CGPoint(x: lead.center.x, y: lead.center.y - r + 1)))
        #expect(!nucleus.contains(CGPoint(x: lead.center.x, y: lead.center.y - r - 1)))
        // The ground still wraps the nucleus and the daughter cell.
        let ground = OrganicContourCache().piece(try #require(shapes.grounds["lead"]).shape, at: shapes.grounds["lead"]!.origin)
        #expect(ground.bounds.contains(nucleus.bounds))
    }

    /// juancode-588r: a root chain ground holds every descendant cell, so one member moving in a
    /// nested sub-chain is a new root ground shape; it re-marches only the quadtree blocks that
    /// member reaches, and every shape it is not in stays a lookup. Counts cache misses, not time.
    @Test func oneMovingMemberRebuildsOnlyWhatItTouches() throws {
        func chain(_ id: String, workers: Int, subchains: [PebbleNode] = []) -> PebbleNode {
            PebbleNode(id: id, children: (1...workers).map { PebbleNode(id: "\(id).w\($0)") } + subchains)
        }
        let tree = [chain("root", workers: 4, subchains: [
            chain("a", workers: 3, subchains: [chain("a1", workers: 3), chain("a2", workers: 2)]),
            chain("b", workers: 4, subchains: [chain("b1", workers: 3)]),
            chain("c", workers: 2)])]
        let at = MapCompaction.layout(PebbleLayout.layout(tree))
        let cache = OrganicContourCache()
        func build(_ layout: PebbleLayoutResult) -> (contours: Int, blocks: Int, root: OrganicPiece) {
            let c0 = cache.builds, b0 = cache.tiles.builds
            let s = OrganicShapes(layout, diameters: at.diameters)
            for v in s.cells.values { _ = cache.piece(v.shape, at: v.origin) }
            for v in s.grounds.values { _ = cache.piece(v.shape, at: v.origin) }
            let root = try! #require(s.grounds["root"])
            return (cache.builds - c0, cache.tiles.builds - b0, cache.piece(root.shape, at: root.origin))
        }
        let rootShape = try #require(OrganicShapes(at.layout, diameters: at.diameters).grounds["root"]).shape
        let alone = OrganicTileCache()
        _ = rootShape.contour(rootShape.sdf, tiles: alone)
        let cold = build(at.layout)
        #expect(cold.contours == 14)

        var moved = at.layout
        let k = try #require(moved.pebbles.firstIndex { $0.id == "a1.w2" })
        moved.pebbles[k].center.x += 1.5
        let next = OrganicShapes(moved, diameters: at.diameters)
        let one = build(moved)
        // Its cell and the three grounds around it (a1, a, root); the other ten are lookups.
        #expect(one.contours == 4)
        let b0 = cache.tiles.builds
        let fresh = OrganicContourCache().piece(next.grounds["root"]!.shape, at: next.grounds["root"]!.origin)
        #expect(cache.tiles.builds == b0)
        // Reused blocks draw exactly what a cold build draws.
        #expect(one.root.contour == fresh.contour)
        #expect(one.blocks < cold.blocks / 2, "\(one.blocks) of \(cold.blocks) blocks")
        // The root ground alone re-marches a fraction of its blocks: the ones the member reaches.
        let whole = alone.builds
        _ = next.grounds["root"]!.shape.contour(next.grounds["root"]!.shape.sdf, tiles: alone)
        #expect(alone.builds - whole < whole / 2, "\(alone.builds - whole) of \(whole) root ground blocks")

        // Moving it back is all lookups.
        moved.pebbles[k].center.x -= 1.5
        let back = build(moved)
        #expect(back.contours == 0 && back.blocks == 0)
    }
}
