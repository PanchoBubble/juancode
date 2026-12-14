import Foundation
import Testing
@testable import JuancodeCore

/// The Agents at work map layout (juancode-l4im.2): same order, same map; additions and
/// removals move nobody; hollows grow only at Fibonacci steps; 96 sessions never overlap.
@Suite struct PebbleLayoutTests {
    private func leaves(_ prefix: String, _ n: Int) -> [PebbleNode] {
        (1...n).map { PebbleNode(id: "\(prefix)\($0)") }
    }

    @Test func mixedProjectWorkersKeepTheirSeatsAcrossReordering() throws {
        var workers = leaves("worker", 6)
        for i in workers.indices { workers[i].project = i.isMultiple(of: 2) ? "a" : "b" }
        let first = PebbleLayout.layout([PebbleNode(id: "lead", children: workers)])
        let seats = try #require(first.seats.seats["lead"])
        let byAngle = workers.sorted {
            func angle(_ node: PebbleNode) -> Double {
                (Double(seats[node.id]! - 1) * PebbleLayout.goldenAngle).truncatingRemainder(dividingBy: 360)
            }
            return angle($0) < angle($1)
        }
        #expect(byAngle.map(\.project) == ["a", "a", "a", "b", "b", "b"])
        let next = PebbleLayout.layout([PebbleNode(id: "lead", children: workers.reversed())], seats: first.seats)
        #expect(next.seats.seats["lead"] == seats)
    }

    /// Roughly the Overview: three chains (one with a nested chain), groups inside them,
    /// unchained sessions at the origin. 96 sessions in all.
    private func overview() -> [PebbleNode] {
        let prWatch = PebbleNode(id: "pr-lead", children: leaves("pr", 9))
        let relay = PebbleNode(id: "relay", children:
            leaves("relay-", 12)
            + [PebbleNode(id: "transport", children: leaves("tr", 8)),
               PebbleNode(id: "storage", children: leaves("st", 5)),
               prWatch,
               PebbleNode(id: "frames", children: leaves("fr", 13))])
        let search = PebbleNode(id: "search", children:
            leaves("se", 4) + [PebbleNode(id: "index", children: leaves("ix", 12))])
        let runtime = PebbleNode(id: "runtime", children: leaves("rt", 21))
        let tree = [relay, search, runtime] + leaves("solo", 4)
        return tree
    }

    private func count(_ nodes: [PebbleNode]) -> Int { nodes.reduce(0) { $0 + 1 + count($1.children) } }

    private func positions(_ r: PebbleLayoutResult) -> [String: CGPoint] {
        Dictionary(uniqueKeysWithValues: r.pebbles.map { ($0.id, $0.center) })
    }

    private func dist(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }

    /// The pebbles (and kept rings) of `before` that moved in `after`, other than a leaf easing
    /// along its own seat's bearing because its dispatcher's `n_eff` (so `D_o`) changed
    /// (juancode-m3mt.34): groups and hollows never move, and no seat changes bearing.
    private func moved(_ before: PebbleLayoutResult, _ after: PebbleLayoutResult) -> [String] {
        let hollow = Dictionary(after.hollows.map { ($0.id, $0.circle.center) }, uniquingKeysWith: { a, _ in a })
        let old = Dictionary((before.pebbles + before.kept).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let oldHollow = Dictionary(before.hollows.map { ($0.id, $0.circle.center) }, uniquingKeysWith: { a, _ in a })
        return (after.pebbles + after.kept).compactMap { p in
            guard let q = old[p.id] else { return nil }
            if dist(p.center, q.center) < 1e-6 { return nil }
            guard !p.isGroup, let c = hollow[p.parent], let c0 = oldHollow[p.parent], dist(c, c0) < 1e-6 else { return p.id }
            let a = atan2(p.center.y - c.y, p.center.x - c.x), b = atan2(q.center.y - c.y, q.center.x - c.x)
            return abs(remainder(a - b, 2 * .pi)) < 1e-9 ? nil : p.id
        }
    }

    /// Cluster sizing (juancode-m3mt.34, docs/map-organic-cells-proposal.md §2 and §9 rev 2).
    @Test func dispatcherGrowsLogarithmicallyWithItsLiveWork() {
        #expect(PebbleLayout.dispatcherDiameter(0) == 56 && PebbleLayout.dispatcherDiameter(1) == 56)
        #expect(PebbleLayout.dispatcherDiameter(40) == 112 && PebbleLayout.dispatcherDiameter(500) == 112)
        // The worked reference clusters: Search, PR watch, Relay, Epic.
        for (n, d) in [(4.0, 77.0), (3, 72.7), (13.05, 95.0), (21, 102.2)] {
            #expect(abs(PebbleLayout.dispatcherDiameter(n) - d) < 0.05, "D_o(\(n))")
        }
        // Every doubling adds the same step.
        let step = PebbleLayout.dispatcherDiameter(2) - PebbleLayout.dispatcherDiameter(1)
        for n in [2.0, 4, 8, 16] {
            #expect(abs(PebbleLayout.dispatcherDiameter(2 * n) - PebbleLayout.dispatcherDiameter(n) - step) < 1e-9)
        }
        // Relay: 11 workers + PR watch (lead + 3) is 12 direct + 0.35 × 3; folded work counts for nothing.
        let relay = leaves("r", 11) + [PebbleNode(id: "pr", children: leaves("p", 3))]
        #expect(abs(PebbleLayout.effectiveCount(relay) - 13.05) < 1e-9)
        #expect(abs(PebbleLayout.effectiveCount(relay, folded: ["r1", "p1"]) - 11.7) < 1e-9)
    }

    @Test func seatSpiralClearsTheDispatcherAtEverySize() {
        #expect(abs(PebbleLayout.seatRadius(1) - 60) < 1e-9)
        for d in stride(from: 56.0, through: 112, by: 7) {
            // Seat 1 sits exactly g_0 off the dispatcher's rim, and every ring adds the same area.
            #expect(abs(PebbleLayout.seatRadius(1, dispatcherDiameter: d) - d / 2 - 22 - 10) < 1e-9)
            for k in 2...60 {
                let a = PebbleLayout.seatRadius(k, dispatcherDiameter: d), b = PebbleLayout.seatRadius(k - 1, dispatcherDiameter: d)
                #expect(abs(a * a - b * b - 37.4 * 37.4) < 1e-6)
            }
            // Workers never crowd each other: at least 17 pt of air between any two seats.
            let at = (1...60).map { k -> CGPoint in
                let a = Double(k) * PebbleLayout.goldenAngle * .pi / 180, r = PebbleLayout.seatRadius(k, dispatcherDiameter: d)
                return CGPoint(x: cos(a) * r, y: sin(a) * r)
            }
            for i in at.indices { for j in at.indices where j > i { #expect(dist(at[i], at[j]) >= 44 + 17, "D_o \(d): \(i + 1)–\(j + 1)") } }
        }
    }

    @Test func reservationTiersHoldEveryLiveSeat() {
        #expect([0, 1, 2, 3, 4, 6, 9, 14, 22].map(PebbleLayout.hollowSize) == [0, 1, 2, 3, 5, 8, 13, 21, 34])
        // Reservations (spec §9): the outermost seat round D_o(T) plus 22 + 16 + 4; a coordinator's
        // round the largest dispatcher, since its sub-groups' work lifts n_eff past its seats.
        for (t, r) in [(1, 102.0), (5, 146.0), (21, 228.8)] {
            #expect(abs(PebbleLayout.hollowRadius(size: t) - r) < 0.05, "tier \(t)")
        }
        for (t, r) in [(1, 130.0), (5, 157.5), (21, 231.0)] {
            #expect(abs(PebbleLayout.hollowRadius(size: t, coordinator: true) - r) < 0.05, "coordinator tier \(t)")
        }
        #expect(PebbleLayout.hollowRadius(size: 0, coordinator: true) == 56 + 12 + 4)
        // Every live seat's pebble plus p_cell and the wall's bulge fits: a leaf-only dispatcher's
        // n_eff is at most its seats, a coordinator's anything.
        for seats in 1...40 {
            let size = PebbleLayout.hollowSize(seats)
            for nEff in stride(from: 0.0, through: Double(seats), by: 0.5) {
                let d = PebbleLayout.dispatcherDiameter(nEff)
                #expect(PebbleLayout.seatRadius(seats, dispatcherDiameter: d) + 42 <= PebbleLayout.hollowRadius(size: size) + 1e-9)
            }
            let d = PebbleLayout.dispatcherMax
            #expect(PebbleLayout.seatRadius(seats, dispatcherDiameter: d) + 42 <= PebbleLayout.hollowRadius(size: size, coordinator: true) + 1e-9)
            #expect(d / 2 + 16 <= PebbleLayout.hollowRadius(size: 0, coordinator: true))
        }
    }

    @Test func groupPebblesTakeTheirClusterDiameterAndPureCoordinatorsKeepANucleus() {
        let tree = [PebbleNode(id: "lead", children: [PebbleNode(id: "a", children: leaves("a", 3)),
                                                      PebbleNode(id: "b", children: leaves("b", 1))])]
        let r = PebbleLayout.layout(tree)
        let pebble = Dictionary(uniqueKeysWithValues: r.pebbles.map { ($0.id, $0) })
        // lead: 2 direct + 0.35 × 4 indirect.
        #expect(abs(pebble["lead"]!.diameter - PebbleLayout.dispatcherDiameter(3.4)) < 1e-9)
        #expect(pebble["a"]!.diameter == PebbleLayout.dispatcherDiameter(3))
        #expect(pebble["b"]!.diameter == PebbleLayout.dispatcher)
        #expect(pebble["a1"]!.diameter == PebbleLayout.pebble)
        let nucleus = r.hollows.first { $0.id == "lead" }!
        #expect(nucleus.visible && nucleus.size == 0)
        #expect(nucleus.circle.radius == PebbleLayout.hollowRadius(size: 0, coordinator: true))
        #expect(nucleus.circle.radius > pebble["lead"]!.diameter / 2 + 12)
        // Every leaf sits on the spiral round its own dispatcher's live D_o.
        let a = pebble["a"]!.center, a1 = pebble["a1"]!.center
        #expect(abs(dist(a, a1) - PebbleLayout.seatRadius(1, dispatcherDiameter: PebbleLayout.dispatcherDiameter(3))) < 1e-9)
    }

    @Test func sameOrderSameMap() {
        let tree = overview()
        let a = PebbleLayout.layout(tree)
        let b = PebbleLayout.layout(tree)
        #expect(a == b)
        // Feeding the persisted seats back is a fixed point.
        #expect(PebbleLayout.layout(tree, seats: a.seats) == a)
    }

    @Test func firstChildSitsAtZeroDegreesAroundTheOrigin() {
        let r = PebbleLayout.layout([PebbleNode(id: "a"), PebbleNode(id: "b")])
        let p = positions(r)
        #expect(abs(p["a"]!.y) < 1e-9 && abs(p["a"]!.x - PebbleLayout.seatRadius(1)) < 1e-9)
        #expect(r.hollows.first { $0.id == PebbleLayout.origin }?.visible == false)
    }

    @Test func addingASessionOrAGroupMovesNobody() {
        var tree = overview()
        let before = PebbleLayout.layout(tree)

        // A session into PR watch's 13-hollow (9 → 10 seats: no Fibonacci step).
        let pr = tree[0].children.firstIndex { $0.id == "pr-lead" }!
        tree[0].children[pr].children.append(PebbleNode(id: "pr10"))
        // A new group under Search, a new chain, a new unchained session.
        tree[1].children.append(PebbleNode(id: "ranking", children: leaves("rk", 3)))
        tree.insert(PebbleNode(id: "docs", children: leaves("dc", 2)), at: 3)
        tree.append(PebbleNode(id: "solo5"))

        let after = PebbleLayout.layout(tree, seats: before.seats)
        let new = positions(after)
        #expect(moved(before, after) == [])
        #expect(new["pr10"] != nil && new["docs"] != nil && new["solo5"] != nil)
    }

    @Test func aRemovedSessionKeepsItsSeatAndNobodyMoves() {
        var tree = overview()
        let before = PebbleLayout.layout(tree)
        let seat = before.seats.seats["runtime"]!["rt3"]!

        tree[2].children.remove(at: 2) // rt3 exits and is archived
        tree[0].children.removeAll { $0.id == "storage" } // a whole group goes
        let gone = PebbleLayout.layout(tree, seats: before.seats)
        #expect(moved(before, gone) == [])

        // The next session takes a fresh seat, never rt3's.
        tree[2].children.append(PebbleNode(id: "rt22"))
        let added = PebbleLayout.layout(tree, seats: gone.seats)
        #expect(added.seats.seats["runtime"]!["rt3"] == seat)
        #expect(added.seats.seats["runtime"]!["rt22"] == 22)
        #expect(added.seats.groupSeats["relay"]!["storage"] != nil)
    }

    @Test func aHollowOnlyGrowsAtAFibonacciStep() {
        var last = 0.0
        var grewAt: [Int] = []
        var seats = PebbleSeats()
        for n in 1...22 {
            let r = PebbleLayout.layout([PebbleNode(id: "lead", children: leaves("s", n))], seats: seats)
            seats = r.seats
            let radius = r.hollows.first { $0.id == "lead" }!.circle.radius
            if radius > last { grewAt.append(n) }
            #expect(radius >= last)
            last = radius
        }
        #expect(grewAt == [1, 2, 3, 4, 6, 9, 14, 22])
        // Removing sessions never shrinks it.
        let shrunk = PebbleLayout.layout([PebbleNode(id: "lead", children: leaves("s", 2))], seats: seats)
        #expect(shrunk.hollows.first { $0.id == "lead" }!.circle.radius == last)
    }

    @Test func ninetySixSessionsNeverOverlap() {
        let tree = overview()
        #expect(count(tree) == 96)
        let r = PebbleLayout.layout(tree)
        #expect(r.pebbles.count == 96)

        let ps = r.pebbles
        for i in ps.indices {
            for j in ps.indices where j > i {
                let gap = dist(ps[i].center, ps[j].center) - (ps[i].diameter + ps[j].diameter) / 2
                #expect(gap > 0, "\(ps[i].id) overlaps \(ps[j].id)")
            }
        }
        // Visible hollows clear each other by at least the sibling gap.
        let hs = r.hollows.filter(\.visible)
        for i in hs.indices {
            for j in hs.indices where j > i {
                let gap = dist(hs[i].circle.center, hs[j].circle.center) - hs[i].circle.radius - hs[j].circle.radius
                #expect(gap >= PebbleLayout.siblingGap - 1e-4, "\(hs[i].id) and \(hs[j].id)")
            }
        }
        // Two chains' grounds stay a chain gap apart.
        let chains = r.grounds.filter(\.isChain)
        #expect(chains.count == 3)
        for i in chains.indices {
            for j in chains.indices where j > i {
                for a in chains[i].hollows {
                    for b in chains[j].hollows {
                        let gap = dist(a.center, b.center) - a.radius - b.radius - 2 * PebbleLayout.chainGround
                        #expect(gap >= PebbleLayout.chainGap - 1e-4, "\(chains[i].id) and \(chains[j].id)")
                    }
                }
            }
        }
        // Every leaf sits inside its dispatcher's hollow.
        let hollow = Dictionary(uniqueKeysWithValues: r.hollows.map { ($0.id, $0) })
        for p in ps where !p.isGroup && p.parent != PebbleLayout.origin {
            let h = hollow[p.parent]!.circle
            #expect(dist(p.center, h.center) + p.diameter / 2 <= h.radius)
        }
    }

    private func group(_ id: String, _ n: Int, _ sub: [PebbleNode] = []) -> PebbleNode {
        PebbleNode(id: id, children: leaves(id + "-", n) + sub)
    }

    /// The hollows that reach into another chain's ground, drawn along its dispatch stems:
    /// a ground is its hollows and the hull of each stem, grown by `d`; a stem's hull is
    /// sampled as circles stepping from the dispatcher's hollow to the group's.
    private func intrusions(_ r: PebbleLayoutResult, chains: Int) -> [String] {
        let parent = Dictionary(uniqueKeysWithValues: r.pebbles.map { ($0.id, $0.parent) })
        func chain(_ id: String) -> String {
            var c = id
            while let p = parent[c], p != PebbleLayout.origin { c = p }
            return c
        }
        let hollow = Dictionary(uniqueKeysWithValues: r.hollows.map { ($0.id, $0.circle) })
        let hollows = r.hollows.filter(\.visible)
        var ground: [String: [PebbleCircle]] = [:]
        for h in hollows { ground[chain(h.id), default: []].append(h.circle) }
        for p in r.pebbles where p.isGroup && p.parent != PebbleLayout.origin {
            let a = hollow[p.parent]!, b = hollow[p.id]!
            for i in 1..<32 {
                let f = Double(i) / 32
                ground[chain(p.id)]!.append(PebbleCircle(
                    center: CGPoint(x: a.center.x + (b.center.x - a.center.x) * f, y: a.center.y + (b.center.y - a.center.y) * f),
                    radius: a.radius + (b.radius - a.radius) * f))
            }
        }
        #expect(ground.count == chains)
        return hollows.compactMap { h in
            ground.contains { id, circles in
                id != chain(h.id) && circles.contains {
                    dist($0.center, h.circle.center) < $0.radius + PebbleLayout.chainGround + h.circle.radius
                }
            } ? h.id : nil
        }
    }

    private func bigTree() -> [PebbleNode] {
        var tree = [
            group("relay", 12, [group("transport", 8), group("storage", 5),
                                group("prwatch", 9, [group("checks", 6), group("reviews", 4)]),
                                group("frames", 13), group("tests", 7)]),
            group("search", 4, [group("index", 12), group("tokenizer", 6), group("shards", 8)]),
            group("runtime", 21, [group("sandbox", 6), group("sched", 7)]),
            group("docs", 6, [group("site", 9), group("api", 5), group("guides", 11)]),
            group("infra", 8, [group("ci", 13), group("deploy", 6), group("metrics", 5), group("alerts", 4)]),
            group("ui", 10, [group("canvas", 12), group("sidebar", 7), group("panel", 8, [group("tabs", 5)])]),
            PebbleNode(id: "chain:loose", children: leaves("loose", 7)),
        ]
        tree += leaves("solo", 292 - count(tree))
        return tree
    }

    /// Chains do not interleave (juancode-l4im.14): at ~300 sessions no chain's hollow reaches
    /// into another chain's ground.
    @Test func chainsStayApartAtThreeHundredSessions() {
        #expect(intrusions(PebbleLayout.layout(bigTree()), chains: 7) == [])
    }

    /// A group added later to an already-settled chain does not land past a neighbouring
    /// chain, and nobody moves (juancode-l4im.16).
    @Test func aGroupAddedToASettledChainStaysClearOfOtherChains() {
        var tree = bigTree()
        var r = PebbleLayout.layout(tree)
        for (i, chain) in [0, 1, 2, 3, 4, 5].enumerated() {
            let before = r
            tree[chain].children.append(group("late\(i)", 9))
            r = PebbleLayout.layout(tree, seats: r.seats)
            #expect(moved(before, r) == [])
            #expect(intrusions(r, chains: 7) == [], "late\(i) reaches into another chain")
        }
        // Laid out again from the persisted seats, everybody is where they were.
        let again = PebbleLayout.layout(tree, seats: r.seats)
        for (id, p) in positions(r) { #expect(dist(p, positions(again)[id]!) < 1e-6, "\(id) moved") }
        #expect(again.seats == r.seats)
    }

    /// Archived sessions keep their seats, marked as kept, and nobody moves until the owner
    /// Tidies; Tidy releases them and keeps chains compact and apart (juancode-l4im.18).
    @Test func departedUnchainedSessionsLeaveNoKeptRingsAtTheOrigin() {
        let many = leaves("solo", 150)
        let before = PebbleLayout.layout(many)
        let few = Array(many.prefix(5))
        let after = PebbleLayout.layout(few, seats: before.seats)
        #expect(after.kept.filter { $0.parent == PebbleLayout.origin }.isEmpty)
        let old = positions(before)
        for p in after.pebbles { #expect(dist(p.center, old[p.id]!) < 1e-6, "\(p.id) moved") }
        // The seats are still reserved: the next solo does not take a departed one's.
        let next = PebbleLayout.layout(few + [PebbleNode(id: "solo151")], seats: after.seats)
        #expect(next.seats.seats[PebbleLayout.origin]!["solo151"] == 151)
    }

    @Test func seatsStayUntilTidyAndTidyKeepsChainsCompact() {
        var tree = bigTree()
        let before = PebbleLayout.layout(tree)
        #expect(before.kept.isEmpty)

        let archived = Set((3...10).map { "runtime-\($0)" })
        tree[2].children.removeAll { archived.contains($0.id) }  // archived: 21 → 13 left
        tree[0].children.removeAll { $0.id == "storage" }  // a whole group goes
        var r = PebbleLayout.layout(tree, seats: before.seats)
        for _ in 0..<3 { r = PebbleLayout.layout(tree, seats: r.seats) }  // any number of relayouts
        #expect(moved(before, r) == [], "moved without Tidy")
        #expect(Set(r.kept.map(\.id)) == archived)
        #expect(r.hollows.first { $0.id == "runtime" }!.size == 21)
        // A kept ring sits on its seat: where its session was, eased along the same bearing.
        let wasAt = Dictionary(before.pebbles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var asKept = before
        asKept.kept = r.kept.map { wasAt[$0.id]! }
        #expect(moved(asKept, r) == [])

        let tidy = PebbleLayout.tidy(tree)
        #expect(tidy.kept.isEmpty)
        #expect(tidy.pebbles.count == r.pebbles.count)
        // Seats run 1…n with no gaps, and Runtime's hollow shrank back from 21 to 13.
        for (_, members) in tidy.seats.seats { #expect(Set(members.values) == Set(1...members.count)) }
        #expect(tidy.hollows.first { $0.id == "runtime" }!.size == 13)
        #expect(intrusions(tidy, chains: 7) == [])
        // Tidy's seats are the new normal: the next layout keeps them.
        let after = PebbleLayout.layout(tree, seats: tidy.seats)
        for (id, p) in positions(tidy) { #expect(dist(p, positions(after)[id]!) < 1e-6, "\(id) moved after Tidy") }
    }

    /// The gap between two chains' lead hollows, past both chains' grounds.
    private func groundGap(_ r: PebbleLayoutResult, _ a: String, _ b: String) -> Double {
        let h = Dictionary(uniqueKeysWithValues: r.hollows.map { ($0.id, $0.circle) })
        return dist(h[a]!.center, h[b]!.center) - h[a]!.radius - h[b]!.radius - 2 * PebbleLayout.chainGround
    }

    /// A new chain linked to a settled one takes the free seat nearest it, and nobody else
    /// moves, now or on any later layout (juancode-l4im.57: linked groups seated far apart).
    @Test func aLinkedNewChainSeatsNearItsPartnerAndNobodyMoves() {
        var tree = (1...6).map { group("c\($0)", 5 + $0) }
        let before = PebbleLayout.layout(tree)
        let old = positions(before)
        tree.append(group("late", 6))
        let blindLayout = PebbleLayout.layout(tree, seats: before.seats)
        let blind = positions(blindLayout)
        // Its partner: the settled chain a link-blind layout puts farthest from it.
        let partner = (1...6).map { "c\($0)" }.max { dist(blind["late"]!, blind[$0]!) < dist(blind["late"]!, blind[$1]!) }!
        let links = [("late-2", partner + "-3"), ("late", partner)]  // a handoff and a successor

        let linked = PebbleLayout.layout(tree, seats: before.seats, links: links)
        let p = positions(linked)
        for (id, q) in old { #expect(dist(q, p[id]!) < 1e-6, "\(id) moved") }
        #expect(groundGap(blindLayout, "late", partner) > 3 * PebbleLayout.chainGap)
        #expect(groundGap(linked, "late", partner) < PebbleLayout.chainGap + PebbleLayout.pebble)
        #expect(intrusions(linked, chains: 7) == [])
        // Laid out again, with or without the links, it stays put.
        #expect(PebbleLayout.layout(tree, seats: linked.seats, links: links) == linked)
        #expect(positions(PebbleLayout.layout(tree, seats: linked.seats)) == p)
    }

    /// Tidy seats linked chains next to each other, however far apart they were dispatched.
    @Test func tidyPlacesLinkedChainsTogether() {
        let tree = (1...7).map { group("c\($0)", 5 + $0) }
        let links = [("c7-1", "c1-2")]
        #expect(groundGap(PebbleLayout.tidy(tree), "c7", "c1") > 3 * PebbleLayout.chainGap)
        let tidy = PebbleLayout.tidy(tree, links: links)
        #expect(groundGap(tidy, "c7", "c1") < PebbleLayout.chainGap + PebbleLayout.pebble)
        #expect(intrusions(tidy, chains: 7) == [])
        // The app lays the map out again in dispatch order from the stored seats: nobody moves.
        let again = positions(PebbleLayout.layout(tree, seats: tidy.seats, links: links))
        for (id, q) in positions(tidy) { #expect(dist(q, again[id]!) < 1e-6, "\(id) moved after Tidy") }
    }

    @Test func foldedSessionsKeepTheirSeatsAndTheHollowShrinksToItsLiveWork() {
        let tree = [PebbleNode(id: "lead", children: leaves("w", 9) + [PebbleNode(id: "sub", children: leaves("s", 3))])]
        let all = PebbleLayout.layout(tree)
        #expect(all.hollows.first { $0.id == "lead" }?.size == 13)

        // w4…w9 finished and went onto the shelf: the hollow is sized for w3, nobody else moves.
        let shelf: Set<String> = Set((4...9).map { "w\($0)" })
        let live = [PebbleNode(id: "lead", children: leaves("w", 3) + [PebbleNode(id: "sub", children: leaves("s", 3))])]
        let folded = PebbleLayout.layout(live, seats: all.seats, folded: shelf)
        #expect(folded.hollows.first { $0.id == "lead" }?.size == 3)
        #expect(folded.kept.isEmpty)
        #expect(folded.seats.seats["lead"] == all.seats.seats["lead"])
        // The lead's D_o shrinks to its live work, so w1…w3 ease inward along their bearings.
        #expect(moved(all, folded) == [])
        let before = positions(all)

        // Opening the shelf puts each one back in its own seat.
        let open = positions(PebbleLayout.layout(tree, seats: folded.seats))
        for id in shelf { #expect(dist(before[id]!, open[id]!) < 1e-6, "\(id) came back elsewhere") }

        // All of a hollow's work finished: it stays drawn at the smallest size for its shelf.
        let empty = PebbleLayout.layout([PebbleNode(id: "lead", children: [PebbleNode(id: "sub", children: leaves("s", 3))])],
                                        seats: all.seats, folded: Set((1...9).map { "w\($0)" }))
        #expect(empty.hollows.first { $0.id == "lead" }?.size == 1)
    }
}
