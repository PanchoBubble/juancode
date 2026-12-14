import Foundation
import Testing
@testable import JuancodeCore

/// juancode-8f6n.3: a layout change eases. `interpolated` starts where the old layout was,
/// lands exactly on the new one, and brings new work out of its dispatcher.
@Suite struct PebbleLayoutTweenTests {
    private func leaves(_ ids: [String]) -> [PebbleNode] { ids.map { PebbleNode(id: $0) } }

    private let old = PebbleLayout.layout([PebbleNode(id: "lead", children: [PebbleNode(id: "w1"), PebbleNode(id: "w2"),
                                                                              PebbleNode(id: "w3"), PebbleNode(id: "w4"),
                                                                              PebbleNode(id: "w5")])])

    /// w2 leaves, w6 and w7 join (the hollow outgrows its Fibonacci 5), w1 starts dispatching
    /// w1a, and a new top-level chain c2 appears.
    private var new: PebbleLayoutResult {
        PebbleLayout.layout([PebbleNode(id: "lead", children: [PebbleNode(id: "w1", children: leaves(["w1a"]))]
                                + leaves(["w3", "w4", "w5", "w6", "w7"])),
                             PebbleNode(id: "c2", children: leaves(["c2a"]))], seats: old.seats)
    }

    private func pebble(_ l: PebbleLayoutResult, _ id: String) -> PebblePlacement? { l.pebbles.first { $0.id == id } }
    private func hollow(_ l: PebbleLayoutResult, _ id: String) -> PebbleCircle? { l.hollows.first { $0.id == id }?.circle }

    @Test func startsOnTheOldLayoutAndLandsExactlyOnTheNew() {
        let new = self.new
        #expect(new.interpolated(from: old, t: 1) == new)
        let start = new.interpolated(from: old, t: 0)
        for p in start.pebbles {
            if let o = pebble(old, p.id) { #expect(p.center == o.center, "\(p.id)") }
        }
        for h in start.hollows {
            if let o = hollow(old, h.id) { #expect(h.circle == o, "\(h.id)") }
        }
        // Ground circles are the hollows they stand for, eased with them.
        let ground = try! #require(start.grounds.first { $0.id == "lead" })
        #expect(ground.hollows.contains(try! #require(hollow(start, "lead"))))
    }

    @Test func newWorkLeavesItsDispatcher() {
        let start = new.interpolated(from: old, t: 0)
        let lead = try! #require(pebble(old, "lead")).center
        #expect(pebble(start, "w6")?.center == lead)
        #expect(pebble(start, "w7")?.center == lead)
        // w1 now dispatches: its hollow opens from nothing where w1 was, and w1a leaves it.
        let w1 = try! #require(pebble(old, "w1")).center
        #expect(hollow(start, "w1") == PebbleCircle(center: w1, radius: 0))
        #expect(pebble(start, "w1a")?.center == w1)
        // A new top-level chain grows in place.
        let c2 = try! #require(pebble(new, "c2")).center
        #expect(pebble(start, "c2")?.center == c2)
        #expect(hollow(start, "c2") == PebbleCircle(center: c2, radius: 0))
        #expect(pebble(start, "c2a")?.center == c2)
    }

    @Test func aGrownHollowGrowsMonotonically() {
        let new = self.new
        let from = try! #require(hollow(old, "lead")).radius, to = try! #require(hollow(new, "lead")).radius
        #expect(to > from)
        var last = from
        for i in 0...20 {
            let frame = new.interpolated(from: old, t: Double(i) / 20)
            let r = try! #require(hollow(frame, "lead")).radius
            #expect(r >= last)
            last = r
        }
        #expect(last == to)
    }

    /// juancode-m3mt.10: a leaver shrinks out at its old seat and is gone once the tween lands.
    @Test func aLeaverShrinksOutAndIsGoneAtTheEnd() throws {
        let new = self.new
        let o = try #require(pebble(old, "w2"))
        var last = o.diameter
        for i in 0..<20 {
            let t = Double(i) / 20
            let w2 = try #require(pebble(new.interpolated(from: old, t: t), "w2"))
            #expect(w2.leaving == t)
            #expect(w2.center == o.center)
            #expect(w2.diameter <= last)
            last = w2.diameter
        }
        #expect(last < o.diameter / 10)
        #expect(pebble(new.interpolated(from: old, t: 1), "w2") == nil)
        // Staying pebbles are never marked.
        #expect(new.interpolated(from: old, t: 0.5).pebbles.filter { $0.leaving != nil }.map(\.id) == ["w2"])
    }

    /// A settled worker folded onto its hollow's shelf travels into the chip on the bottom rim.
    @Test func aFoldedLeaverEndsAtItsShelfChip() throws {
        let tree = [PebbleNode(id: "lead", children: leaves(["w1", "w3", "w4", "w5"]))]
        let folded = PebbleLayout.layout(tree, seats: old.seats, folded: ["w2"])
        let near = folded.interpolated(from: old, t: 0.999, folded: ["w2"])
        let w2 = try #require(pebble(near, "w2"))
        let h = try #require(hollow(near, "lead"))
        #expect(abs(w2.center.x - h.center.x) < 1)
        #expect(abs(w2.center.y - (h.center.y + h.radius)) < 1)
        // Without the fold it would have stayed at its seat.
        #expect(pebble(folded.interpolated(from: old, t: 0.999), "w2")?.center == pebble(old, "w2")?.center)
        #expect(pebble(folded.interpolated(from: old, t: 1, folded: ["w2"]), "w2") == nil)
    }

    /// A closed chain's hollow shrinks to nothing and its ground closes with it.
    @Test func aLeavingHollowAndItsGroundClose() throws {
        let two = PebbleLayout.layout([PebbleNode(id: "a", children: leaves(["a1", "a2"])),
                                       PebbleNode(id: "b", children: leaves(["b1"]))])
        let one = PebbleLayout.layout([PebbleNode(id: "a", children: leaves(["a1", "a2"]))], seats: two.seats)
        let from = try #require(hollow(two, "b"))
        let mid = one.interpolated(from: two, t: 0.5)
        let b = try #require(mid.hollows.first { $0.id == "b" })
        #expect(b.leaving == 0.5)
        #expect(b.circle.radius == from.radius / 2)
        let ground = try #require(mid.grounds.first { $0.id == "b" })
        #expect(ground.leaving == 0.5)
        #expect(ground.hollows == [b.circle])
        let pad = try #require(two.grounds.first { $0.id == "b" }).pad
        #expect(ground.pad == pad / 2)
        let end = one.interpolated(from: two, t: 1)
        #expect(hollow(end, "b") == nil && !end.grounds.contains { $0.id == "b" } && pebble(end, "b1") == nil)
    }
}
