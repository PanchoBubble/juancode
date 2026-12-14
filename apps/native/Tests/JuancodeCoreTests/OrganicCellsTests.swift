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
}
