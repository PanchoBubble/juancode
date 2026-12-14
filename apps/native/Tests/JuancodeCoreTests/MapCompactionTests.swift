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
    static let hollows = MapCompaction.hollows(from: PebbleLayout.layout(tree))
    static let zooms = stride(from: 0.04, through: 1.2, by: 0.02).map { $0 }

    struct Dot { var id: String; var at: CGPoint; var d: Double; var lead: Bool }
    static func dots(_ zoom: Double) -> [Dot] {
        let lead = Dictionary(hollows.flatMap(\.members).map { ($0.id, $0.lead) }, uniquingKeysWith: { a, _ in a })
        return MapCompaction.compact(hollows, zoom: zoom).flatMap { h in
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

    @Test func unrelatedHollowsKeepTheirGroundGap() {
        for z in Self.zooms {
            let placed = MapCompaction.compact(Self.hollows, zoom: z)
            // Below `compactZoom` the scene, gaps included, scales down whole.
            let k = min(1, z / MapCompaction.compactZoom), zc = max(z, MapCompaction.compactZoom)
            for (i, a) in placed.enumerated() {
                for (j, b) in placed.enumerated() where j > i {
                    let ha = Self.hollows[i], hb = Self.hollows[j]
                    let room = hypot(a.center.x - b.center.x, a.center.y - b.center.y) - a.radius - b.radius
                    if ha.chain != hb.chain {
                        let pads = MapCompaction.groundPad(ha.pad, zoom: zc) + MapCompaction.groundPad(hb.pad, zoom: zc)
                        #expect(room >= (MapCompaction.groundGap + pads) * k - 1e-6, "\(a.id)/\(b.id) at \(z)")
                    } else {
                        #expect(room >= -1e-6, "\(a.id)/\(b.id) overlap at \(z)")
                    }
                }
            }
        }
    }

    @Test func fromPoint8OnItIsTodaysGeometryAndItGetsThereContinuously() {
        for z in [0.8, 0.9, 1, 1.5, 3] {
            let r = MapCompaction.compact(Self.hollows, zoom: z)
            for (h, p) in zip(Self.hollows, r) {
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

    @Test func diametersRiseWithZoomFromCompactZoom() {
        for m in Self.hollows.flatMap(\.members) {
            let today08 = MapShelf.cellDiameter(base: m.diameter, fill: m.fill, zoom: 0.8, lead: m.lead)
            // Where today's size at 0.8 falls short of the floor, it may ease down by that much.
            let slack = max(0, MapCompaction.floor(m) - today08)
            var last = 0.0, peak = 0.0
            for z in Self.zooms where z >= MapCompaction.compactZoom {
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
            for (h, p) in zip(Self.hollows, MapCompaction.compact(Self.hollows, zoom: z)) {
                for (m, s) in zip(h.members, p.seats) where !m.lead {
                    let world = atan2(m.center.y - h.circle.center.y, m.center.x - h.circle.center.x)
                    // From the lead: packed, the cell's centre is its cluster's, not the lead's.
                    let o = CGPoint(x: s.offset.x - p.lead.x, y: s.offset.y - p.lead.y)
                    #expect(abs(remainder(atan2(o.y, o.x) - world, 2 * .pi)) < 1e-9)
                }
            }
        }
    }

    /// juancode-m3mt.35 (anisotropic packing): a lead with one worker packs as a capsule, so its
    /// cell is the tight circle round the pair, centred between them, not a ring round the lead.
    @Test func aSmallClusterPacksIntoItsTightCircle() {
        let h = MapCompaction.hollows(from: PebbleLayout.layout([Self.chain("pair", workers: 1)]))
        let p = MapCompaction.compact(h, zoom: MapCompaction.compactZoom)[0]
        let lead = p.seats.first { $0.id == "pair" }!, worker = p.seats.first { $0.id != "pair" }!
        #expect(lead.offset == p.lead)
        let span = hypot(worker.offset.x - lead.offset.x, worker.offset.y - lead.offset.y) + (lead.diameter + worker.diameter) / 2
        // Within 2 pt of the pair's exact enclosing circle (the box centre is exact only on an axis),
        // where a ring round the lead would reach a whole worker further.
        #expect(p.radius < span / 2 + MapCompaction.rim + 2, "\(p) \(span)")
        for s in p.seats { #expect(hypot(s.offset.x, s.offset.y) + s.diameter / 2 <= p.radius) }
        // A lead's floor scales with its D_o: a big dispatcher packs bigger than a small one.
        let small = MapCompaction.Member(id: "a", center: .zero, diameter: PebbleLayout.dispatcher, lead: true)
        let big = MapCompaction.Member(id: "b", center: .zero, diameter: PebbleLayout.dispatcherMax, lead: true)
        #expect(MapCompaction.floor(big) == 2 * MapCompaction.floor(small))
    }

    @Test func aCrowdedHollowTakesASecondRingWithoutOverlap() {
        let hollows = MapCompaction.hollows(from: PebbleLayout.layout([Self.chain("big", workers: 13)]))
        let seats = MapCompaction.compact(hollows, zoom: 0.18)[0].seats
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
        for z in [0.18, 0.25, 0.4, MapCompaction.freezeZoom] {
            let c = MapCompaction.layout(layout, zoom: z)
            let at = Dictionary(c.layout.pebbles.map { ($0.id, $0.center) }, uniquingKeysWith: { a, _ in a })
            for d in Self.dots(z) {
                let p = at[d.id]!
                #expect(abs(p.x * z - d.at.x) < 1e-6 && abs(p.y * z - d.at.y) < 1e-6, "\(d.id) at \(z)")
                #expect(abs(c.diameters[d.id]! * z - d.d) < 1e-6)
            }
            let placed = MapCompaction.compact(Self.hollows, zoom: z)
            for h in c.layout.hollows where h.id != PebbleLayout.origin {
                let p = placed.first { $0.id == h.id }!
                #expect(abs(h.circle.radius * z - p.radius) < 1e-6)
            }
            // Grounds hug the moved hollows.
            let circles = c.layout.hollows.map(\.circle)
            for g in c.layout.grounds { for h in g.hollows { #expect(circles.contains(h)) } }
        }
    }

    /// juancode-m3mt.2: above `freezeZoom` the layout stops changing with zoom, so zooming in
    /// only magnifies: clusters keep their world position and size.
    @Test func theLayoutIsFrozenAboveFreezeZoom() {
        let layout = PebbleLayout.layout(Self.tree)
        let at = MapCompaction.layout(layout, zoom: MapCompaction.freezeZoom)
        for z in [0.62, 1.0, 2.6, 40] {
            let c = MapCompaction.layout(layout, zoom: z)
            #expect(c.layout == at.layout && c.diameters == at.diameters, "changed at \(z)")
        }
        #expect(MapCompaction.layout(layout, zoom: 0.4).layout != at.layout)
    }

    /// juancode-map-lowzoom-fix: below 18% the compacted scene only scales, so every hollow and
    /// pebble shrinks with zoom, in step, with no floor; and the compacted world stays put.
    @Test func belowCompactZoomHollowsAndPebblesShrinkTogether() {
        let at = MapCompaction.compact(Self.hollows, zoom: MapCompaction.compactZoom)
        var last = at
        for z in stride(from: 0.17, through: 0.02, by: -0.01) {
            let now = MapCompaction.compact(Self.hollows, zoom: z)
            let k = z / MapCompaction.compactZoom
            for (a, (b, c)) in zip(at, zip(now, last)) {
                #expect(b.radius < c.radius && abs(b.radius - a.radius * k) < 1e-9)
                #expect(abs(b.center.x - a.center.x * k) < 1e-9 && abs(b.center.y - a.center.y * k) < 1e-9)
                for (s, (t, u)) in zip(a.seats, zip(b.seats, c.seats)) {
                    #expect(t.diameter < u.diameter && abs(t.diameter - s.diameter * k) < 1e-9)
                }
            }
            last = now
        }
        for m in Self.hollows.flatMap(\.members) {
            #expect(MapCompaction.diameter(m, zoom: 0.09) < MapCompaction.diameter(m, zoom: 0.18))
        }
    }

    /// juancode-map-lowzoom-fix: two solos almost on top of each other part locally; a chain far
    /// from them stays exactly where today's map has it.
    @Test func aTightPairDoesNotSpreadDistantChains() {
        let far = MapCompaction.hollows(from: PebbleLayout.layout([Self.chain("far", workers: 3)]))
            .map { h -> MapCompaction.Hollow in
                var h = h
                let shift = CGPoint(x: 20_000, y: 0)
                h.circle.center.x += shift.x
                h.members = h.members.map { var m = $0; m.center.x += shift.x; return m }
                return h
            }
        func solo(_ id: String, x: Double) -> MapCompaction.Hollow {
            let m = MapCompaction.Member(id: id, center: CGPoint(x: x, y: 0), diameter: PebbleLayout.pebble, lead: false)
            return MapCompaction.Hollow(id: id, circle: PebbleCircle(center: m.center, radius: m.diameter / 2), chain: id,
                                        pad: 0, members: [m])
        }
        let hollows = [solo("a", x: 0), solo("b", x: 1)] + far
        for z in [0.18, 0.3, 0.5] {
            let placed = MapCompaction.compact(hollows, zoom: z)
            let a = placed[0], b = placed[1]
            #expect(hypot(a.center.x - b.center.x, a.center.y - b.center.y) >= a.radius + b.radius + MapCompaction.groundGap - 1e-6)
            for (h, p) in zip(far, placed.dropFirst(2)) {
                #expect(abs(p.center.x - h.circle.center.x * z) < 1e-6 && abs(p.center.y - h.circle.center.y * z) < 1e-6,
                        "\(h.id) moved at \(z)")
            }
        }
    }

    /// A crowded hollow packed against a neighbour in its own chain parts from it locally; the
    /// chain's far hollows keep their place instead of the whole chain swelling about its root.
    @Test func aCrowdedPairDoesNotSpreadTheRestOfItsChain() {
        func hollow(_ id: String, at c: CGPoint, radius: Double, workers: Int) -> MapCompaction.Hollow {
            let lead = MapCompaction.Member(id: id, center: c, diameter: 60, lead: true)
            let ws = (0..<workers).map { k -> MapCompaction.Member in
                let a = Double(k) * 2.39996, r = radius * 0.85 * (Double(k + 1) / Double(workers)).squareRoot()
                return MapCompaction.Member(id: "\(id).w\(k)", center: CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a)),
                                            diameter: PebbleLayout.pebble, lead: false)
            }
            return MapCompaction.Hollow(id: id, circle: PebbleCircle(center: c, radius: radius), chain: "root",
                                        pad: 0, members: [lead] + ws)
        }
        let hollows = [hollow("root", at: .zero, radius: 150, workers: 3),
                       hollow("dense", at: CGPoint(x: 0, y: -20_000), radius: 400, workers: 100),
                       hollow("near", at: CGPoint(x: 600, y: -20_000), radius: 150, workers: 3)]
        for z in [0.18, 0.3, 0.5] {
            let p = MapCompaction.compact(hollows, zoom: z)
            for (i, a) in p.enumerated() {
                for b in p[(i + 1)...] {
                    #expect(hypot(a.center.x - b.center.x, a.center.y - b.center.y) >= a.radius + b.radius - 1e-6,
                            "\(a.id)/\(b.id) overlap at \(z)")
                }
            }
            let span = hypot(p[1].center.x - p[0].center.x, p[1].center.y - p[0].center.y)
            #expect(span < 20_000 * z * 1.05, "root and dense are \(span) pt apart at \(z), world \(20_000 * z)")
        }
    }

    /// juancode-map-lowzoom-fix: a hollow whose drawn pebbles sit far out past folded seats is
    /// sized to them below 80%, not pinned to today's empty room.
    @Test func aHollowShrinksToWhatItDraws() {
        let lead = MapCompaction.Member(id: "lead", center: .zero, diameter: 60, lead: true)
        let far = MapCompaction.Member(id: "w9", center: CGPoint(x: 0, y: 540), diameter: PebbleLayout.pebble, lead: false)
        let h = MapCompaction.Hollow(id: "lead", circle: PebbleCircle(center: .zero, radius: 600), chain: "lead",
                                     pad: PebbleLayout.chainGround, members: [lead, far])
        let p = MapCompaction.compact([h], zoom: 0.25)[0]
        #expect(p.radius < 600 * 0.25 * 0.6, "\(p.radius)")
        for s in p.seats { #expect(hypot(s.offset.x, s.offset.y) + s.diameter / 2 <= p.radius + 1e-6) }
        #expect(MapCompaction.compact([h], zoom: 0.8)[0].radius == 600 * 0.8)
    }

    @Test func precomputedHollowsAndSubCompactLayoutStayExact() {
        let layout = PebbleLayout.layout(Self.tree)
        let headers = ["fable": -120.0...160.0, "epic": -90.0...120.0]
        let hollows = MapCompaction.hollows(from: layout, headers: headers)
        for z in [0.09, 0.18, 0.35, 0.7] {
            let direct = MapCompaction.layout(layout, headers: headers, zoom: z)
            let precomputed = MapCompaction.layout(layout, hollows: hollows, zoom: z)
            #expect(direct.layout == precomputed.layout)
            #expect(direct.diameters == precomputed.diameters)
        }
        // Below compactZoom the world-unit compacted layout is invariant.
        let at18 = MapCompaction.layout(layout, hollows: hollows, zoom: MapCompaction.compactZoom)
        let at08 = MapCompaction.layout(layout, hollows: hollows, zoom: 0.08)
        #expect(at08.layout == at18.layout)
        #expect(at08.diameters == at18.diameters)
    }

    @Test func zoomSweepIsContinuousAcrossCrowdedMapWithHeadersAndSolos() {
        let bigTree: [PebbleNode] = (1...14).map { i in
            Self.chain("c\(i)", workers: i % 4 == 0 ? 11 : 4,
                       subchains: i % 3 == 0 ? [Self.chain("s\(i)", workers: 3)] : [])
        } + (1...6).map { PebbleNode(id: "solo\($0)") }
        let layout = PebbleLayout.layout(bigTree)
        var headers: [String: ClosedRange<Double>] = [:]
        for i in 1...14 {
            headers["c\(i)"] = -110.0...170.0
            if i % 3 == 0 { headers["s\(i)"] = -85.0...115.0 }
        }
        let hollows = MapCompaction.hollows(from: layout, headers: headers)
        let plan = MapCompaction.Plan(hollows: hollows)
        var prevZ = 0.06
        var prev = plan.compact(zoom: prevZ)
        var maxCenterJump = 0.0, maxShiftJump = 0.0, maxRadiusJump = 0.0, maxSeatJump = 0.0
        var worstCenter = "", worstShift = "", worstRadius = "", worstSeat = ""
        for step in 1...420 {
            let z = 0.06 + Double(step) * 0.002
            let cur = plan.compact(zoom: z)
            let scale = z / prevZ
            for (a, b) in zip(prev, cur) {
                let dc = hypot(b.center.x - a.center.x, b.center.y - a.center.y)
                if dc > maxCenterJump { maxCenterJump = dc; worstCenter = "\(b.id) at z=\(String(format: "%.3f", z)) dc=\(String(format: "%.2f", dc))" }
                let dShift = hypot(b.center.x - a.center.x * scale, b.center.y - a.center.y * scale)
                if dShift > maxShiftJump { maxShiftJump = dShift; worstShift = "\(b.id) at z=\(String(format: "%.3f", z)) dShift=\(String(format: "%.2f", dShift))" }
                let dr = abs(b.radius - a.radius)
                if dr > maxRadiusJump { maxRadiusJump = dr; worstRadius = "\(b.id) at z=\(String(format: "%.3f", z)) dr=\(String(format: "%.2f", dr))" }
                for (sa, sb) in zip(a.seats, b.seats) {
                    let ds = hypot((b.center.x + sb.offset.x) - (a.center.x + sa.offset.x),
                                   (b.center.y + sb.offset.y) - (a.center.y + sa.offset.y))
                    if ds > maxSeatJump { maxSeatJump = ds; worstSeat = "\(sb.id) at z=\(String(format: "%.3f", z)) ds=\(String(format: "%.2f", ds))" }
                }
            }
            // Spot-check no pebble overlaps along the sweep.
            if step % 20 == 0 {
                let dots = cur.flatMap { h in
                    h.seats.map { (id: $0.id, x: h.center.x + $0.offset.x, y: h.center.y + $0.offset.y, d: $0.diameter) }
                }
                for i in dots.indices {
                    for j in (i + 1)..<dots.count {
                        let d = hypot(dots[i].x - dots[j].x, dots[i].y - dots[j].y)
                        #expect(d >= (dots[i].d + dots[j].d) / 2 - 1e-4, "\(dots[i].id)/\(dots[j].id) overlap at \(z)")
                    }
                }
            }
            prev = cur
            prevZ = z
        }
        #expect(maxCenterJump < 12, "center jump: \(worstCenter)")
        #expect(maxShiftJump < 8, "compaction shift jump: \(worstShift)")
        #expect(maxRadiusJump < 4, "radius jump: \(worstRadius)")
        #expect(maxSeatJump < 12, "seat jump: \(worstSeat)")
    }

    /// juancode-8f6n.2: from 18% up a chain reads as one connected ground: every dispatch link
    /// inside it (sub-chain stems too) stays within what its ground's fillet bridges, while
    /// unrelated chains stay clearly further apart than anything inside one.
    @Test func chainsStayOneGroundWhileUnrelatedChainsStayApart() {
        let tree: [PebbleNode] = [
            Self.chain("fable", workers: 4, subchains: [
                Self.chain("mapfix", workers: 2, subchains: [Self.chain("deep", workers: 2)]),
                Self.chain("side", workers: 2),
                // A worker that dispatched its own: a dispatcher hollow inside the chain.
                PebbleNode(id: "lead", children: (1...3).map { PebbleNode(id: "lead.w\($0)") }),
            ]),
            Self.chain("epic", workers: 12),
            Self.chain("drive", workers: 2),
            Self.chain("other", workers: 2, subchains: [Self.chain("oc", workers: 2)]),
            PebbleNode(id: "solo"),
        ]
        let layout = PebbleLayout.layout(tree)
        let parent = Dictionary(layout.pebbles.map { ($0.id, $0.parent) }, uniquingKeysWith: { a, _ in a })
        // Every chain and sub-chain hollow carries a docked header, as on the map.
        let headers = Dictionary(uniqueKeysWithValues: ["fable", "mapfix", "deep", "side", "epic", "drive", "other", "oc"]
            .map { ($0, -110.0...150.0) })
        let hollows = MapCompaction.hollows(from: layout, headers: headers)
        let plan = MapCompaction.Plan(hollows: hollows)
        for z in stride(from: 0.18, through: 0.78, by: 0.02) {
            let placed = plan.compact(zoom: z)
            var widestWithin = 0.0, nearestAcross = Double.infinity
            for (i, a) in placed.enumerated() {
                for (j, b) in placed.enumerated() where j != i {
                    let ha = hollows[i], hb = hollows[j]
                    let room = hypot(a.center.x - b.center.x, a.center.y - b.center.y) - a.radius - b.radius
                    if ha.chain == hb.chain, parent[hb.id] == ha.id {
                        let pad = MapCompaction.groundPad(ha.pad, zoom: z)
                        #expect(room <= 2 * pad + 1e-6, "\(ha.id)→\(hb.id) \(room) pt apart at \(z), pad \(pad)")
                        widestWithin = max(widestWithin, room)
                    } else if ha.chain != hb.chain, j > i {
                        nearestAcross = min(nearestAcross, room - MapCompaction.groundPad(ha.pad, zoom: z)
                            - MapCompaction.groundPad(hb.pad, zoom: z))
                    }
                }
            }
            #expect(nearestAcross >= 2 * widestWithin - 1e-6, "across \(nearestAcross) vs within \(widestWithin) at \(z)")
        }
    }

    /// juancode-m3mt.32: a new project's territory never lands on another's, at any drawn zoom.
    /// The frames are the scene's: each project's grounds (compacted pad), padded, badge row on top.
    @Test func projectTerritoriesNeverOverlapAtAnyDrawnZoom() {
        let project = ["fable": "juancode", "epic": "juancode", "drive": "juancode", "solo1": "juancode",
                       "solo2": "juancode", "pr29495": "luma", "checkout": "coolblue"]
        let settled = PebbleLayout.layout(Self.tree)
        // A new project's chain arrives after the rest settled, as in the owner's screenshot.
        let newcomer = Self.chain("triage", workers: 3)
        let layout = PebbleLayout.layout(Self.tree + [newcomer], seats: settled.seats)
        func of(_ id: String) -> String? { id == "triage" ? "triagerepo" : project[id] }
        func frames(_ hollows: [MapCompaction.Hollow], _ z: Double) -> [String: CGRect] {
            let c = MapCompaction.layout(layout, hollows: hollows, zoom: z).layout
            var rects: [String: CGRect] = [:]
            let circle = Dictionary(c.hollows.map { ($0.id, $0.circle) }, uniquingKeysWith: { a, _ in a })
            let pebble = Dictionary(c.pebbles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let lz = MapCompaction.layoutZoom(z)
            for h in hollows {
                guard let p = h.project else { continue }
                let pc = circle[h.id] ?? pebble[h.id].map { PebbleCircle(center: $0.center, radius: $0.diameter / 2) }!
                let g = pc.radius + MapCompaction.groundPad(h.pad, zoom: lz) / lz
                rects[p] = (rects[p] ?? .null).union(CGRect(x: pc.center.x - g, y: pc.center.y - g, width: 2 * g, height: 2 * g))
            }
            let pad = PebbleLayout.chainGap / 2, row = MapCompaction.badgeRow(zoom: z)
            return rects.mapValues { CGRect(x: $0.minX - pad, y: $0.minY - pad - row, width: $0.width + 2 * pad, height: $0.height + 2 * pad + row) }
        }
        let hollows = MapCompaction.hollows(from: layout, project: of)
        for z in stride(from: 0.12, through: 0.6, by: 0.02) {
            let f = frames(hollows, z).sorted { $0.key < $1.key }
            for (i, a) in f.enumerated() {
                for b in f[(i + 1)...] {
                    #expect(!a.value.intersects(b.value), "\(a.key) and \(b.key) territories overlap at \(z)")
                }
            }
        }
    }

    /// The project badge row clears the chain headers docked on the ground tops at every zoom
    /// (juancode-mock): the 22 pt pill, 16 pt down from the frame top, ends 27 pt in; a header
    /// reaches 11 pt above its ground, which sits `pad` below the row.
    @Test func badgeRowClearsDockedHeadersAtEveryZoom() {
        for z in stride(from: 0.05, through: 1.2, by: 0.01) {
            let lz = MapCompaction.layoutZoom(z)
            let clear = (MapCompaction.badgeRow(zoom: z) + PebbleLayout.chainGap / 2) * lz
            #expect(clear >= 27 + 11, "badge row too short at \(z): \(clear) pt")
        }
    }
}
