import Foundation
import Testing
@testable import JuancodeCore

/// juancode-tsoj.9: the scene of designs/agents-at-work-low-zoom-pebbles.fig.
@Suite struct MapCompactionTests {
    static func chain(_ id: String, workers: Int, subchains: [PebbleNode] = []) -> PebbleNode {
        PebbleNode(id: id, children: (1...workers).map { PebbleNode(id: "\(id).w\($0)") } + subchains)
    }

    /// juancode: Fable Pebbles v2 (↳ Map & sidebar fixes), Epic Coordinator, Drive Redesign
    /// Followups, two solo; luma-core: PR 29495 review fixes; coolblue: Checkout flow v2.
    static let tree: [PebbleNode] = [
        chain("fable", workers: 4, subchains: [chain("mapfix", workers: 2)]),
        chain("epic", workers: 3),
        chain("drive", workers: 2),
        PebbleNode(id: "solo1"),
        PebbleNode(id: "solo2"),
        chain("pr29495", workers: 2),
        chain("checkout", workers: 3),
    ]
    static let necks = [("mapfix", "fable")]
    static let hollows = MapCompaction.hollows(from: PebbleLayout.layout(tree))
    static let zooms = stride(from: 0.04, through: 1.2, by: 0.02).map { $0 }

    struct Dot { var id: String; var at: CGPoint; var d: Double; var lead: Bool }
    static func dots(_ zoom: Double) -> [Dot] {
        let lead = Dictionary(hollows.flatMap(\.members).map { ($0.id, $0.lead) }, uniquingKeysWith: { a, _ in a })
        return MapCompaction.compact(hollows, necks: necks, zoom: zoom).hollows.flatMap { h in
            h.seats.map { Dot(id: $0.id, at: CGPoint(x: h.center.x + $0.offset.x, y: h.center.y + $0.offset.y),
                              d: $0.diameter, lead: lead[$0.id]!) }
        }
    }

    @Test func theDesignSceneReachesTheTargetsAt18Percent() {
        let all = Self.dots(0.18)
        #expect(all.count == 24)
        for d in all { #expect(d.d >= (d.lead ? 46 : 34), "\(d.id) is \(d.d) pt") }
        #expect(all.filter(\.lead).count == 6)
    }

    @Test func noTwoLivePebblesOverlapAtAnyZoom() {
        for z in Self.zooms {
            let all = Self.dots(z)
            for (i, a) in all.enumerated() {
                for b in all[(i + 1)...] {
                    let dist = hypot(a.at.x - b.at.x, a.at.y - b.at.y)
                    #expect(dist >= (a.d + b.d) / 2 - 1e-6, "\(a.id) and \(b.id) overlap at \(z)")
                }
            }
        }
    }

    @Test func unrelatedHollowsKeepTheirGroundGapAndNecksTheirTab() {
        for z in Self.zooms {
            let placed = MapCompaction.compact(Self.hollows, necks: Self.necks, zoom: z).hollows
            for (i, a) in placed.enumerated() {
                for (j, b) in placed.enumerated() where j > i {
                    let ha = Self.hollows[i], hb = Self.hollows[j]
                    let room = hypot(a.center.x - b.center.x, a.center.y - b.center.y) - a.radius - b.radius
                    if ha.chain != hb.chain {
                        #expect(room >= MapCompaction.groundGap + (ha.pad + hb.pad) * z - 1e-6, "\(a.id)/\(b.id) at \(z)")
                    } else {
                        #expect(room >= -1e-6, "\(a.id)/\(b.id) overlap at \(z)")
                    }
                }
            }
            let fable = placed.first { $0.id == "fable" }!, mapfix = placed.first { $0.id == "mapfix" }!
            let neck = hypot(fable.center.x - mapfix.center.x, fable.center.y - mapfix.center.y) - fable.radius - mapfix.radius
            if z <= MapCompaction.compactZoom { #expect(neck >= MapCompaction.neckGap - 1e-6) }
        }
    }

    @Test func fromPoint8OnItIsTodaysGeometryAndItGetsThereContinuously() {
        for z in [0.8, 0.9, 1, 1.5, 3] {
            let r = MapCompaction.compact(Self.hollows, necks: Self.necks, zoom: z)
            #expect(r.spread == z)
            for (h, p) in zip(Self.hollows, r.hollows) {
                #expect(p.center == CGPoint(x: h.circle.center.x * z, y: h.circle.center.y * z))
                #expect(p.radius == h.circle.radius * z)
                for (m, s) in zip(h.members, p.seats) {
                    #expect(s.offset == CGPoint(x: (m.center.x - h.circle.center.x) * z, y: (m.center.y - h.circle.center.y) * z))
                    #expect(s.diameter == MapShelf.cellDiameter(base: m.diameter, fill: m.fill, zoom: z, lead: m.lead))
                }
            }
        }
        let below = Self.dots(0.8 - 1e-6), at = Self.dots(0.8)
        for (a, b) in zip(below, at) {
            #expect(abs(a.at.x - b.at.x) < 1e-3 && abs(a.at.y - b.at.y) < 1e-3 && abs(a.d - b.d) < 1e-3)
        }
    }

    @Test func spreadAndDiametersRiseWithZoom() {
        var spread = 0.0
        for z in Self.zooms {
            let s = MapCompaction.spread(Self.hollows, necks: Self.necks, zoom: z)
            #expect(s >= spread - 1e-9, "spread fell at \(z)")
            #expect(s >= z)
            spread = s
        }
        // About ×3 at 18%, per the spec.
        #expect(MapCompaction.spread(Self.hollows, necks: Self.necks, zoom: 0.18) / 0.18 > 1.5)
        for m in Self.hollows.flatMap(\.members) {
            let today08 = MapShelf.cellDiameter(base: m.diameter, fill: m.fill, zoom: 0.8, lead: m.lead)
            // Where today's size at 0.8 falls short of the floor, it may ease down by that much.
            let slack = max(0, (m.lead ? MapCompaction.leadFloor : MapCompaction.workerFloor) - today08)
            var last = 0.0, peak = 0.0
            for z in Self.zooms {
                let d = MapCompaction.diameter(m, zoom: z)
                #expect(d >= MapShelf.cellDiameter(base: m.diameter, fill: m.fill, zoom: z, lead: m.lead))
                #expect(d >= peak - slack - 1e-9, "\(m.id) fell at \(z)")
                if slack == 0 { #expect(d >= last - 1e-9, "\(m.id) fell at \(z)") }
                last = d
                peak = max(peak, d)
            }
        }
    }

    @Test func seatsKeepTheirBearings() {
        for z in [0.1, 0.18, 0.25, 0.5, 0.7] {
            for (h, p) in zip(Self.hollows, MapCompaction.compact(Self.hollows, necks: Self.necks, zoom: z).hollows) {
                for (m, s) in zip(h.members, p.seats) where !m.lead {
                    let world = atan2(m.center.y - h.circle.center.y, m.center.x - h.circle.center.x)
                    #expect(abs(remainder(atan2(s.offset.y, s.offset.x) - world, 2 * .pi)) < 1e-9)
                }
            }
        }
    }

    @Test func aCrowdedHollowTakesASecondRingWithoutOverlap() {
        let hollows = MapCompaction.hollows(from: PebbleLayout.layout([Self.chain("big", workers: 13)]))
        let seats = MapCompaction.compact(hollows, zoom: 0.18).hollows[0].seats
        let rings = Set(seats.dropFirst().map { (hypot($0.offset.x, $0.offset.y) * 1000).rounded() })
        #expect(rings.count > 1)
        for (i, a) in seats.enumerated() {
            for b in seats[(i + 1)...] {
                #expect(hypot(a.offset.x - b.offset.x, a.offset.y - b.offset.y) >= (a.diameter + b.diameter) / 2 - 1e-6)
            }
        }
    }

    /// juancode-tsoj.10: the map draws and hit-tests the compacted layout through a camera at
    /// `zoom`, so its centres and diameters × zoom must be exactly where `compact` puts them.
    @Test func theCompactedLayoutIsTheCompactionInThatZoomsWorldUnits() {
        let layout = PebbleLayout.layout(Self.tree)
        for z in [0.18, 0.25, 0.5, 0.79] {
            let c = MapCompaction.layout(layout, necks: Self.necks, zoom: z)
            let at = Dictionary(c.layout.pebbles.map { ($0.id, $0.center) }, uniquingKeysWith: { a, _ in a })
            for d in Self.dots(z) {
                let p = at[d.id]!
                #expect(abs(p.x * z - d.at.x) < 1e-6 && abs(p.y * z - d.at.y) < 1e-6, "\(d.id) at \(z)")
                #expect(abs(c.diameters[d.id]! * z - d.d) < 1e-6)
            }
            let placed = MapCompaction.compact(Self.hollows, necks: Self.necks, zoom: z).hollows
            for h in c.layout.hollows where h.id != PebbleLayout.origin {
                let p = placed.first { $0.id == h.id }!
                #expect(abs(h.circle.radius * z - p.radius) < 1e-6)
            }
            // Grounds hug the moved hollows.
            let circles = c.layout.hollows.map(\.circle)
            for g in c.layout.grounds { for h in g.hollows { #expect(circles.contains(h)) } }
            #expect(abs(MapCompaction.ratio(layout, necks: Self.necks, zoom: z)
                - MapCompaction.spread(Self.hollows, necks: Self.necks, zoom: z) / z) < 1e-9)
        }
        let same = MapCompaction.layout(layout, necks: Self.necks, zoom: 0.8)
        #expect(same.layout == layout && same.diameters.isEmpty)
        #expect(MapCompaction.ratio(layout, zoom: 0.8) == 1)
    }
}
