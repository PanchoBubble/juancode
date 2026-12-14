import Foundation

/// The Agents at work map layout (juancode-l4im.2): the φ rule of
/// `designs/pebbles-v2-fable.fig` (frame `Fable Pebbles v2 / Phi rule`, constants in
/// docs/design/agents-at-work/README.md). Pure: a tree plus the seats handed out so far in,
/// positions plus the updated seats out. No SwiftUI, no state.
///
/// One rule at three scales: every child takes the next golden angle around whoever
/// dispatched it. A leaf session sits in its dispatcher's hollow at seat `k`; a child that
/// dispatched others is a group, placed outside at the first clear distance along the
/// bearing of its seat. The origin is "you": chains are its groups, unchained sessions its
/// leaves (bare pebbles, no hollow).
///
/// Angles are degrees, clockwise from +x in a y-down plane; the renderer may rotate.
/// With no stem (the origin) seat `k` sits at `(k - 1) × 137.5°`, so the first child is at 0°.
/// Inside a group the stem to its own dispatcher holds 0° and seat `k` sits at `k × 137.5°`.
public enum PebbleLayout {
    public static let phi = (1 + 5.0.squareRoot()) / 2
    public static let goldenAngle = 137.5
    /// Worker pebble diameter `d` (organic cells rev 2, docs/map-organic-cells-proposal.md §9).
    public static let pebble = 44.0
    /// The smallest dispatcher, `D_o(1)`.
    public static let dispatcher = 56.0
    /// The largest dispatcher, `D_o(n ≥ saturation)`.
    public static let dispatcherMax = 112.0
    /// `N_sat`: the `n_eff` at which a dispatcher stops growing.
    public static let saturation = 40.0
    /// `γ`: what each non-direct live descendant adds to `n_eff`.
    public static let indirectWeight = 0.35
    /// `g_0`: air between a dispatcher's rim and seat 1's pebble edge.
    public static let seatAir = 10.0
    /// `p_cell`: how far a cell wall reaches past its outermost pebble edge (`OrganicContour`).
    public static let cellPad = 16.0
    /// Pad a pure coordinator's nucleus cell keeps around its dispatcher.
    public static let nucleusPad = 12.0
    /// Slack on every reservation for the smooth-union bulge of the drawn wall (≤ 3.2 pt).
    public static let bulge = 4.0
    /// `d / φ²`: a group ground's pad inside a chain.
    public static let rim = pebble / (phi * phi)
    /// `d / φ`: the gap between sibling hollows.
    public static let siblingGap = pebble / phi
    /// `d × φ`: the gap between two chains' grounds.
    public static let chainGap = pebble * phi
    /// `d`: how far a chain's ground reaches past its hollows.
    public static let chainGround = pebble
    /// The seat key for the origin ("you").
    public static let origin = ""

    // Cluster sizing (juancode-m3mt.34, spec §2 and §9). A dispatcher grows with its live work:
    // `n_eff = n_direct + γ · n_indirect` over unfolded descendants, and its diameter is
    // `D_o = 56 + 56 · clamp(ln n_eff / ln 40)`, so every doubling adds the same few points and
    // nothing is normalised against the rest of the map. Seats sit on a core-aware Vogel spiral,
    // `r_seat(k, D_o) = √((D_o/2 + r_w + g_0)² + (0.85 d)² (k − 1))`, which keeps seat 1 exactly
    // `g_0` off the dispatcher's rim at any size and the spiral's packing density unchanged. What a
    // hollow reserves for placement (`hollowRadius`) is decoupled from the wall drawn around the
    // live seats: it is a Fibonacci tier of seats (1, 2, 3, 5, 8…) round the largest dispatcher
    // its `n_eff` could reach, so a session added between tiers moves no other cell, yet
    // every live seat's pebble plus `p_cell` and the wall's bulge stays inside it. A dispatcher with
    // no leaf seats (a pure coordinator) reserves a nucleus. All pure functions of their arguments.

    /// `n_eff` of a dispatcher with these `children`: live direct children (leaves and groups)
    /// plus `γ` per live deeper descendant. `folded` sessions (on a shelf) count for nothing.
    public static func effectiveCount(_ children: [PebbleNode], folded: Set<String> = []) -> Double {
        func all(_ n: [PebbleNode]) -> Int { n.reduce(0) { $0 + (folded.contains($1.id) ? 0 : 1) + all($1.children) } }
        let direct = children.filter { !folded.contains($0.id) }.count
        return Double(direct) + indirectWeight * Double(children.reduce(0) { $0 + all($1.children) })
    }

    /// `D_o(n_eff)`: 56 pt for one child or fewer, logarithmic up to 112 pt at `saturation`.
    public static func dispatcherDiameter(_ nEff: Double) -> Double {
        let u = min(max(log(max(1, nEff)) / log(saturation), 0), 1)
        return dispatcher + (dispatcherMax - dispatcher) * u
    }

    /// Seat `k` (1-based) radius around a dispatcher of `dispatcherDiameter` (the smallest one
    /// for the origin): `√((D_o/2 + d/2 + g_0)² + (0.85 d)² (k − 1))`.
    public static func seatRadius(_ k: Int, dispatcherDiameter: Double = dispatcher) -> Double {
        let core = dispatcherDiameter / 2 + pebble / 2 + seatAir, step = 0.85 * pebble
        return (core * core + step * step * Double(k - 1)).squareRoot()
    }

    /// Reservation tiers: the smallest Fibonacci number of 1, 2, 3, 5, 8, 13… holding `seats`;
    /// 0 for none.
    public static func hollowSize(_ seats: Int) -> Int {
        guard seats > 0 else { return 0 }
        var (a, b) = (1, 2)
        while a < seats { (a, b) = (b, a + b) }
        return a
    }

    /// The radius a hollow of tier `size` reserves: the outermost seat's pebble edge plus `p_cell`
    /// and the bulge, round `D_o(size)` (spec §9), or round the largest dispatcher for a
    /// `coordinator` (one that has ever held a group seat). A leaf-only dispatcher's `n_eff` never
    /// exceeds its seats, so `D_o(size)` bounds it; a coordinator's grows with its sub-groups'
    /// work, and sizing its reservation at the live `D_o` would grow it, shoving whole groups into
    /// a neighbouring chain, every time a sub-group lifted `n_eff` past a tier. Size 0 is a pure
    /// coordinator's nucleus. 1 → 102, 5 → 146, 21 → 229; a coordinator's 1 → 130, 5 → 157.5.
    public static func hollowRadius(size: Int, coordinator: Bool = false) -> Double {
        let core = coordinator ? dispatcherMax : dispatcherDiameter(Double(size))
        guard size > 0 else { return core / 2 + nucleusPad + bulge }
        return seatRadius(size, dispatcherDiameter: core) + pebble / 2 + cellPad + bulge
    }

    /// Tidy, on the owner's explicit action only: the map laid out afresh in dispatch order, as if
    /// every current session had just arrived. Reserved seats are released, so chains repack
    /// compact; the result's seats replace the stored ones (`MapSeatStore.replace`). Linked
    /// groups land next to each other: each one's linked groups are pulled up to follow it in
    /// dispatch order, then seated nearest it as `layout` seats any linked newcomer.
    public static func tidy(_ tree: [PebbleNode], links: [(String, String)] = []) -> PebbleLayoutResult {
        var top: [String: Int] = [:]
        for (i, n) in tree.enumerated() {
            func walk(_ m: PebbleNode) { top[m.id] = i; m.children.forEach(walk) }
            walk(n)
        }
        var linked = Array(repeating: Set<Int>(), count: tree.count)
        for (a, b) in links {
            guard let i = top[a], let j = top[b], i != j else { continue }
            linked[i].insert(j)
            linked[j].insert(i)
        }
        var order: [Int] = [], seen: Set<Int> = []
        func pull(_ i: Int) {
            guard seen.insert(i).inserted else { return }
            order.append(i)
            linked[i].sorted().forEach(pull)
        }
        tree.indices.forEach(pull)
        return layout(order.map { tree[$0] }, links: links)
    }

    /// The layout for `tree` (the origin's children, in dispatch order), keeping every seat
    /// and settled distance already in `seats`. New children take the next free seat in the
    /// order given; removed ones keep theirs. Groups that already settled are placed first and
    /// stay put; newcomers settle after them at the first clear distance, so an addition moves
    /// nobody. A new chain settles as one piece, laid out alone and then slid out along its
    /// bearing, so its groups never land beyond another chain's hollows. A new group in a settled
    /// chain whose bearing ray would run into another chain's hollow takes the next seat whose ray is clear. A settled group moves out along its bearing only if a neighbouring hollow grew
    /// (a Fibonacci step) into it.
    ///
    /// `folded` (seat keys) are settled sessions on their hollow's shelf (`MapShelf`): they keep
    /// their seats, draw no kept ring, and a hollow is sized for the highest seat still shown, so
    /// it shrinks back to its live work and grows again when the shelf opens.
    ///
    /// `links` (handoffs, successors, shared PR watches; any two node ids) give a new top-level
    /// group an affinity (juancode-l4im.57): of the free seats around the origin it takes the one
    /// that settles it nearest the already-placed nodes it links to. Settled seats never move.
    public static func layout(_ tree: [PebbleNode], seats: PebbleSeats = PebbleSeats(),
                              links: [(String, String)] = [], folded: Set<String> = []) -> PebbleLayoutResult {
        var b = Builder(seats: seats)
        b.links = links
        b.folded = folded
        b.visit(id: origin, children: tree, center: .zero, stem: nil, path: [], fixedOnly: true)
        // Newcomers settle with every settled group already in place; this pass defers nothing.
        // A new chain settles whole, so it never reaches past another chain's hollows.
        for d in b.deferred {
            if d.parent == origin { b.settleChain(b.nearestPartners(d)) } else { b.settle(d, fixedOnly: false) }
        }
        return b.finish()
    }
}

/// One session in the dispatch tree. A node with children is a group (its dispatcher sits at
/// the centre of its own hollow); a node without is a pebble in its dispatcher's hollow.
public struct PebbleNode: Equatable, Sendable {
    public var id: String
    public var children: [PebbleNode]
    public var project: String?
    /// A project cell keeps its outline even when Active leaves only its lead.
    public var cell = false
    public var isGroup: Bool { cell || !children.isEmpty }
    public init(id: String, children: [PebbleNode] = []) {
        self.id = id
        self.children = children
    }
}

/// What the map persists so positions survive: per dispatcher (or `PebbleLayout.origin`), the
/// seat each child holds for good, and the distance each group settled at. Entries for removed
/// sessions stay: that is the reservation, and why a hollow never shrinks. A leaf that starts
/// dispatching keeps its leaf seat reserved and takes a group seat.
public struct PebbleSeats: Equatable, Codable, Sendable {
    /// Dispatcher → leaf → seat in its hollow.
    public var seats: [String: [String: Int]]
    /// Dispatcher → group → seat outside its hollow (a separate sequence on the same bearings).
    public var groupSeats: [String: [String: Int]]
    /// Group → distance from its dispatcher along its bearing.
    public var groupDistance: [String: Double]
    public init(seats: [String: [String: Int]] = [:], groupSeats: [String: [String: Int]] = [:],
                groupDistance: [String: Double] = [:]) {
        self.seats = seats
        self.groupSeats = groupSeats
        self.groupDistance = groupDistance
    }
}

public struct PebbleCircle: Equatable, Sendable {
    public var center: CGPoint
    public var radius: Double
    public init(center: CGPoint, radius: Double) {
        self.center = center
        self.radius = radius
    }
}

public struct PebblePlacement: Equatable, Sendable {
    public var id: String
    public var center: CGPoint
    public var diameter: Double
    /// The dispatcher it hangs off (`PebbleLayout.origin` for chains and unchained sessions).
    public var parent: String
    public var seat: Int
    public var isGroup: Bool
    /// Set only on a tween frame's leaver (`interpolated`): how far it is through leaving, 0…1.
    public var leaving: Double? = nil
    /// Its cell wall weight `w` (spec §3.3): 1 when settled, eased 0 → 1 as it arrives and
    /// 1 → 0 as it leaves, so the wall buds out round it and retracts instead of popping.
    public var weight: Double = 1
}

public struct PebbleHollow: Equatable, Sendable {
    /// The dispatcher at its centre, or `PebbleLayout.origin`.
    public var id: String
    public var circle: PebbleCircle
    /// Reservation tier (1, 2, 3, 5, 8…); 0 for a dispatcher with no leaf seats (a pure
    /// coordinator, whose hollow is its nucleus cell: the lead plus `nucleusPad`, drawn by `OrganicShapes`).
    public var size: Int
    /// False for the origin: unchained sessions are bare pebbles with no hollow drawn.
    public var visible: Bool
    /// Set only on a tween frame's leaver (`interpolated`): how far it is through leaving, 0…1.
    public var leaving: Double? = nil
}

/// A group's ground: the convex hull of `hollows` grown by `pad` (rim inside a chain, `d`
/// for a chain). The hull itself is the renderer's.
public struct PebbleGround: Equatable, Sendable {
    public var id: String
    public var hollows: [PebbleCircle]
    public var pad: Double
    public var isChain: Bool
    /// Set only on a tween frame's leaver (`interpolated`): how far it is through leaving, 0…1.
    public var leaving: Double? = nil
}

public struct PebbleLayoutResult: Equatable, Sendable {
    public var pebbles: [PebblePlacement] = []
    public var hollows: [PebbleHollow] = []
    /// Outermost first, so drawing in order nests inner grounds on top.
    public var grounds: [PebbleGround] = []
    /// Reserved leaf seats with nobody in them (an archived or departed session's): where the
    /// map draws a small "seat kept" ring. `id` is the member that holds the seat.
    public var kept: [PebblePlacement] = []
    /// The updated seats to persist.
    public var seats: PebbleSeats

    /// Only the top-level groups of `tree` (the tree this was laid out from) that `keep` admits,
    /// where they already sit (juancode-l4im.27): a filter hides groups, it never re-lays-out.
    /// `seats` are untouched, so what is persisted stays the whole map's.
    public func keeping(_ tree: [PebbleNode], where keep: (Int) -> Bool) -> PebbleLayoutResult {
        var ids: Set<String> = [PebbleLayout.origin]
        func walk(_ n: PebbleNode) { ids.insert(n.id); n.children.forEach(walk) }
        for (i, n) in tree.enumerated() where keep(i) { walk(n) }
        var out = self
        out.pebbles.removeAll { !ids.contains($0.id) }
        out.hollows.removeAll { !ids.contains($0.id) }
        out.grounds.removeAll { !ids.contains($0.id) }
        out.kept.removeAll { !ids.contains($0.parent) }
        return out
    }
}

// MARK: - Engine

private struct Pending {
    var node: PebbleNode
    var parent: String
    var parentCenter: CGPoint
    var bearing: Double
    var seat: Int
    /// The dispatcher's stem in degrees (nil for the origin), to find another seat's bearing.
    var stem: Double?
    /// Group ancestors, outermost (the chain) first, not counting the node itself.
    var path: [String]
}

private struct Builder {
    var seats: PebbleSeats
    var out = PebbleLayoutResult(seats: PebbleSeats())
    /// Every hollow placed so far, with the group path it belongs to (empty for the origin).
    var placed: [(circle: PebbleCircle, path: [String])] = []
    var deferred: [Pending] = []
    var links: [(String, String)] = []
    var folded: Set<String> = []

    init(seats: PebbleSeats) { self.seats = seats }

    /// A new top-level group with links to placed nodes takes, of its own seat, the origin's
    /// unused seats and the next 8, the one that settles its linked nodes nearest their partners
    /// (summed distance; the lower seat on a tie). Unlinked, it keeps its seat.
    mutating func nearestPartners(_ p: Pending) -> Pending {
        var mine: Set<String> = []
        func walk(_ n: PebbleNode) { mine.insert(n.id); n.children.forEach(walk) }
        walk(p.node)
        let at = Dictionary(out.pebbles.map { ($0.id, $0.center) }, uniquingKeysWith: { a, _ in a })
        let pairs = links.compactMap { a, b -> (String, CGPoint)? in
            if mine.contains(a), !mine.contains(b), let q = at[b] { return (a, q) }
            if mine.contains(b), !mine.contains(a), let q = at[a] { return (b, q) }
            return nil
        }
        guard !pairs.isEmpty else { return p }
        let held = Set(seats.groupSeats[p.parent, default: [:]].filter { $0.key != p.node.id }.values)
        let top = (held.max() ?? 0) + 8
        var best = p, bestCost = Double.infinity
        for k in 1...max(top, p.seat) where !held.contains(k) {
            var q = p
            q.seat = k
            q.bearing = Self.bearing(stem: p.stem, seat: k)
            var trial = self
            trial.seats.groupSeats[p.parent, default: [:]][p.node.id] = k
            trial.settleChain(q)
            let placed = Dictionary(trial.out.pebbles.map { ($0.id, $0.center) }, uniquingKeysWith: { a, _ in a })
            let cost = pairs.reduce(0.0) { sum, pair in
                guard let c = placed[pair.0] else { return sum }
                return sum + hypot(c.x - pair.1.x, c.y - pair.1.y)
            }
            if cost < bestCost - 1e-6 { (best, bestCost) = (q, cost) }
        }
        seats.groupSeats[p.parent, default: [:]][p.node.id] = best.seat
        return best
    }

    private static func seat(_ children: [PebbleNode], in table: inout [String: [String: Int]], of id: String) -> [String: Int] {
        var mine = table[id] ?? [:]
        let next = (mine.values.max() ?? 0) + 1
        var arrivals = children.filter { mine[$0.id] == nil }
        var slots = Array(next..<(next + arrivals.count))
        // Give each repo adjacent bearings inside a dispatcher, without reassigning any saved seat.
        if id != PebbleLayout.origin, Set(arrivals.compactMap(\.project)).count > 1 {
            arrivals.sort { ($0.project ?? "") < ($1.project ?? "") }
            slots.sort { bearing(stem: nil, seat: $0).truncatingRemainder(dividingBy: 2 * .pi)
                       < bearing(stem: nil, seat: $1).truncatingRemainder(dividingBy: 2 * .pi) }
        }
        for (child, slot) in zip(arrivals, slots) { mine[child.id] = slot }
        table[id] = mine
        return mine
    }

    /// Seats are handed out 1, 2, 3… and never freed, so the count held is the highest seat.
    /// Reserved seats count: a hollow only ever grows, and only at a Fibonacci step.
    private func hollowRadius(leafSeats: Int, coordinator: Bool, origin: Bool) -> Double {
        if origin && leafSeats == 0 { return 0 }
        return PebbleLayout.hollowRadius(size: PebbleLayout.hollowSize(leafSeats), coordinator: coordinator && !origin)
    }

    /// Whether `id` has ever held a group seat or is about to (`children` has a group): its
    /// reservation then leaves room for the largest dispatcher.
    private func coordinator(_ id: String, _ children: [PebbleNode]) -> Bool {
        !(seats.groupSeats[id] ?? [:]).isEmpty || children.contains { $0.isGroup }
    }

    /// The seats a hollow is sized for: all it holds, or with members on the shelf, the highest
    /// seat held by anyone else (at least one, so a hollow whose work all finished stays drawn).
    private func sized(_ held: [String: Int]) -> Int {
        guard !folded.isEmpty, !held.isEmpty else { return held.count }
        return max(1, held.filter { !folded.contains($0.key) }.values.max() ?? 0)
    }

    /// Lays out one dispatcher whose centre is known: its hollow, its leaves, and its groups
    /// (now, or later when `fixedOnly` and the group has not settled before).
    mutating func visit(id: String, children: [PebbleNode], center: CGPoint, stem: Double?, path: [String],
                        fixedOnly: Bool) {
        let leaves = children.filter { !$0.isGroup }
        let groups = children.filter { $0.isGroup }
        let leafSeats = Self.seat(leaves, in: &seats.seats, of: id)
        let groupSeats = Self.seat(groups, in: &seats.groupSeats, of: id)

        func bearing(_ k: Int) -> Double { Self.bearing(stem: stem, seat: k) }

        let shown = sized(leafSeats)
        let size = PebbleLayout.hollowSize(shown)
        // The origin is "you", not a dispatcher pebble: its seats spiral round the smallest core.
        let nEff = path.isEmpty ? 0 : PebbleLayout.effectiveCount(children, folded: folded)
        let core = PebbleLayout.dispatcherDiameter(nEff)
        let radius = hollowRadius(leafSeats: shown, coordinator: coordinator(id, children), origin: path.isEmpty)
        let circle = PebbleCircle(center: center, radius: radius)
        out.hollows.append(PebbleHollow(id: id, circle: circle, size: size, visible: !path.isEmpty))
        placed.append((circle, path))

        func at(_ k: Int) -> CGPoint {
            let a = bearing(k), r = PebbleLayout.seatRadius(k, dispatcherDiameter: core)
            return CGPoint(x: center.x + cos(a) * r, y: center.y + sin(a) * r)
        }
        for c in leaves {
            let k = leafSeats[c.id]!
            out.pebbles.append(PebblePlacement(id: c.id, center: at(k), diameter: PebbleLayout.pebble,
                                               parent: id, seat: k, isGroup: false))
        }
        // A leaf that went on to dispatch keeps its leaf seat too, but it is on the map as a group.
        // The origin keeps its seats but draws no rings: finished solos pile up there for good, and
        // it is no compaction hollow, so the rings would never move with the packed map (juancode-8f6n.1).
        let present = Set(children.map(\.id))
        for (m, k) in leafSeats.sorted(by: { $0.value < $1.value }) where !present.contains(m) && !folded.contains(m) && id != PebbleLayout.origin {
            out.kept.append(PebblePlacement(id: m, center: at(k), diameter: PebbleLayout.rim, parent: id, seat: k, isGroup: false))
        }
        for c in groups {
            let k = groupSeats[c.id]!
            let p = Pending(node: c, parent: id, parentCenter: center, bearing: bearing(k), seat: k, stem: stem, path: path)
            if fixedOnly && seats.groupDistance[c.id] == nil {
                deferred.append(p)
            } else {
                settle(p, fixedOnly: fixedOnly)
            }
        }
    }

    private static func bearing(stem: Double?, seat k: Int) -> Double {
        let deg = stem.map { $0 + Double(k) * PebbleLayout.goldenAngle } ?? Double(k - 1) * PebbleLayout.goldenAngle
        return deg * .pi / 180
    }

    /// A group new to a settled chain keeps its seat unless the first clear distance along its
    /// bearing lies past another chain's hollow (its stem would cross it). Then it takes the next
    /// seat whose ray is clear; the skipped seats stay reserved, so a bearing never changes later.
    /// shortcut: gives up after 12 seats and keeps the original one, when every ray is blocked.
    private mutating func clearSeat(_ p: Pending, radius: Double) -> Pending {
        let path = p.path + [p.node.id]
        func crosses(_ q: Pending) -> Bool {
            let u = CGPoint(x: cos(q.bearing), y: sin(q.bearing))
            let t = firstClear(forbidden(from: q.parentCenter, along: u, radius: radius, path: path), lo: 0)
            return forbidden(from: q.parentCenter, along: u, radius: radius, path: path, otherChains: true)
                .contains { $0.0 < t && $0.1 > 0 }
        }
        var q = p
        for _ in 0..<12 where crosses(q) {
            q.seat = (seats.groupSeats[p.parent]?.values.max() ?? 0) + 1
            seats.groupSeats[p.parent]?[p.node.id] = q.seat
            q.bearing = Self.bearing(stem: p.stem, seat: q.seat)
        }
        if crosses(q) {
            seats.groupSeats[p.parent]?[p.node.id] = p.seat
            return p
        }
        return q
    }

    /// Places a group at the first clear distance along its bearing (from where it settled
    /// before, if it did), then lays out its own dispatcher.
    mutating func settle(_ p: Pending, fixedOnly: Bool) {
        var p = p
        let path = p.path + [p.node.id]
        // Its hollow, from the seats it will hold once its new leaves sit down.
        let newLeaves = p.node.children.filter { !$0.isGroup && seats.seats[p.node.id]?[$0.id] == nil }
        let held = seats.seats[p.node.id] ?? [:]
        let nEff = PebbleLayout.effectiveCount(p.node.children, folded: folded)
        let radius = hollowRadius(leafSeats: newLeaves.isEmpty ? sized(held) : held.count + newLeaves.count,
                                  coordinator: coordinator(p.node.id, p.node.children), origin: false)
        if seats.groupDistance[p.node.id] == nil && !p.path.isEmpty { p = clearSeat(p, radius: radius) }
        let u = CGPoint(x: cos(p.bearing), y: sin(p.bearing))
        let t = firstClear(forbidden(from: p.parentCenter, along: u, radius: radius, path: path),
                           lo: seats.groupDistance[p.node.id] ?? 0)
        seats.groupDistance[p.node.id] = t
        let center = CGPoint(x: p.parentCenter.x + u.x * t, y: p.parentCenter.y + u.y * t)
        out.pebbles.append(PebblePlacement(id: p.node.id, center: center, diameter: PebbleLayout.dispatcherDiameter(nEff),
                                           parent: p.parent, seat: p.seat, isGroup: true))
        // The stem back to its dispatcher holds 0° for the group's own children.
        visit(id: p.node.id, children: p.node.children, center: center, stem: p.bearing * 180 / .pi + 180,
              path: path, fixedOnly: fixedOnly)
    }

    /// A new chain as one piece: laid out alone with its lead at `p.parentCenter`, then slid out
    /// along its bearing to the first distance where every one of its hollows clears every
    /// placed hollow. Its groups keep the distances they settled at alone.
    mutating func settleChain(_ p: Pending) {
        var unit = Builder(seats: seats)
        unit.folded = folded
        unit.settle(p, fixedOnly: false)
        let u = CGPoint(x: cos(p.bearing), y: sin(p.bearing))
        var intervals: [(Double, Double)] = []
        for (c, path) in unit.placed {
            // A hair of slack: each hollow is later re-checked along its own bearing, where an
            // exact touch can read as a small overlap and push it out.
            intervals += forbidden(from: c.center, along: u, radius: c.radius + 1e-3, path: path)
        }
        // Then placed for real from the stored distances, exactly as every later layout will.
        seats = unit.seats
        seats.groupDistance[p.node.id] = firstClear(intervals, lo: 0)
        settle(p, fixedOnly: false)
    }

    /// The `t` at which a hollow of `radius` at `origin + t·u` would come too close to a placed
    /// hollow: within the sibling gap inside one chain, the chain gap between two chains'
    /// grounds. Exact: each placed hollow forbids one open interval of `t`.
    private func forbidden(from origin: CGPoint, along u: CGPoint, radius: Double, path: [String],
                           otherChains: Bool = false) -> [(Double, Double)] {
        var forbidden: [(Double, Double)] = []
        for (a, aPath) in placed {
            let sameChain = !aPath.isEmpty && aPath[0] == path[0]
            if otherChains && sameChain { continue }
            let need = a.radius + radius + (sameChain
                ? PebbleLayout.siblingGap
                : PebbleLayout.chainGap + PebbleLayout.chainGround + (aPath.isEmpty ? 0 : PebbleLayout.chainGround))
            let w = CGPoint(x: origin.x - a.center.x, y: origin.y - a.center.y)
            let uw = u.x * w.x + u.y * w.y
            let disc = uw * uw - (w.x * w.x + w.y * w.y) + need * need
            guard disc > 0 else { continue }
            let s = disc.squareRoot()
            // Shrunk a hair so a stored distance that touched exactly still counts as clear.
            forbidden.append((-uw - s + 1e-6, -uw + s - 1e-6))
        }
        return forbidden
    }

    /// The smallest `t ≥ lo` outside every forbidden interval.
    private func firstClear(_ forbidden: [(Double, Double)], lo: Double) -> Double {
        // Sorted by start, one sweep is exact: once an interval starts at or past t, so do the rest.
        var t = lo
        for (a, b) in forbidden.sorted(by: { $0.0 < $1.0 }) where a < t && t < b {
            t = b
        }
        return t
    }

    mutating func finish() -> PebbleLayoutResult {
        out.seats = seats
        // A group's ground holds every hollow in its subtree; outermost first.
        var paths: [String: [String]] = [:]
        for (_, path) in placed where !path.isEmpty { paths[path.last!] = path }
        let groups = paths.sorted { ($0.value.count, $0.key) < ($1.value.count, $1.key) }
        out.grounds = groups.map { id, path in
            PebbleGround(id: id, hollows: placed.filter { $0.path.starts(with: path) }.map(\.circle),
                         pad: path.count == 1 ? PebbleLayout.chainGround : PebbleLayout.rim,
                         isChain: path.count == 1)
        }
        return out
    }
}

