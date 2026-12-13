import Foundation

/// Low-zoom seat compaction for the Agents at work map: one screen-space transform that draw
/// and hit-test share. Design: designs/agents-at-work-low-zoom-pebbles.fig, frames
/// "Low zoom / A · Packed hollows · 18%|25%" and "Spec".
///
/// The map draws world geometry × zoom, so at overview a hollow is a few dozen points across
/// and its pebbles are dots. Below `identityZoom` each hollow instead gets a floor radius that
/// fits its live pebbles at the target sizes: every seat keeps its golden-angle bearing and only
/// its distance from the lead is packed onto rings, and the hollow shrinks to what it draws.
/// Hollows that would touch are pushed apart locally (`centres`), the whole thing eases into
/// today's geometry by `identityZoom`, and below `compactZoom` it all scales down together. Pure: no SwiftUI, no state, and seats are never touched, so settled and
/// folded seats keep every `PebbleLayout` guarantee.
///
/// Every output is in screen points relative to the world origin: the renderer adds its pan.
public enum MapCompaction {
    /// Fully compact at or below this zoom.
    public static let compactZoom = 0.18
    /// Today's geometry exactly, at or above this zoom.
    public static let identityZoom = 0.8
    /// Target diameters at `compactZoom`, rising to `MapShelf.leadCap` / `workerCap`.
    public static let leadFloor = 46.0
    public static let workerFloor = 34.0
    /// Room between two packed pebbles, and between the lead and the first ring.
    public static let pebbleGap = 4.0
    /// How far a packed hollow reaches past its outermost pebble edge.
    public static let rim = 8.0
    /// Least room between two unrelated chains' grounds, past both pads.
    public static let groundGap = 26.0
    /// Least room across a sub-chain's neck: the ↳ rim tab sits there.
    public static let neckGap = 36.0
    /// A docked header is kept as a row of circles this wide across its centre line, close enough
    /// that they cover its 22 pt pill and 2 pt of air to the corners.
    public static let headerHalf = 16.0

    public struct Member: Equatable, Sendable {
        public var id: String
        /// World centre and diameter, as `PebbleLayout` placed it.
        public var center: CGPoint
        public var diameter: Double
        /// The hollow's dispatcher at its centre (`MapShelf.cellDiameter`'s `lead`).
        public var lead: Bool
        /// Its hollow's `MapShelf.fillScale`: today's growth.
        public var fill: Double
        public init(id: String, center: CGPoint, diameter: Double, lead: Bool, fill: Double = 1) {
            self.id = id
            self.center = center
            self.diameter = diameter
            self.lead = lead
            self.fill = fill
        }
    }

    public struct Hollow: Equatable, Sendable {
        public var id: String
        public var circle: PebbleCircle
        /// Its top-level group: hollows of different chains are unrelated.
        public var chain: String
        /// Its ground's pad in world units (`PebbleLayout.chainGround`; 0 for a bare pebble).
        public var pad: Double
        /// Its live pebbles: the lead and its leaf seats. Folded ones are left out.
        public var members: [Member]
        /// The docked header on its ground's top edge, in screen points from the hollow's centre
        /// line (left edge ... right edge, its "+ Task" included); nil for none. Other grounds keep
        /// off it while the scene is packed.
        public var header: ClosedRange<Double>?
        public init(id: String, circle: PebbleCircle, chain: String, pad: Double, members: [Member],
                    header: ClosedRange<Double>? = nil) {
            self.id = id
            self.circle = circle
            self.chain = chain
            self.pad = pad
            self.members = members
            self.header = header
        }
    }

    public struct Seat: Equatable, Sendable {
        public var id: String
        /// From its hollow's on-screen centre.
        public var offset: CGPoint
        public var diameter: Double
    }

    public struct Placed: Equatable, Sendable {
        public var id: String
        public var center: CGPoint
        public var radius: Double
        public var seats: [Seat]
    }

    /// 0 at `compactZoom` and below, 1 at `identityZoom` and above, smooth between.
    public static func weight(_ zoom: Double) -> Double {
        let t = min(1, max(0, (zoom - compactZoom) / (identityZoom - compactZoom)))
        return t * t * (3 - 2 * t)
    }

    private static func today(_ m: Member, _ zoom: Double) -> Double {
        MapShelf.cellDiameter(base: m.diameter, fill: m.fill, zoom: zoom, lead: m.lead)
    }

    /// A pebble's on-screen diameter: the floor at `compactZoom` (scaled down with zoom below it), rising toward today's size at
    /// `identityZoom`, and never below today's. Nondecreasing in zoom when today's size at
    /// `identityZoom` reaches the floor; when it does not (a hollow whose seat 1 is live has
    /// fill ≈ 1: a 42.7 pt lead, a 33.6 pt worker), it eases down by that shortfall over the
    /// blend so it can land exactly on today's.
    public static func diameter(_ m: Member, zoom: Double) -> Double {
        if zoom >= identityZoom { return today(m, zoom) }
        if zoom < compactZoom { return diameter(m, zoom: compactZoom) * zoom / compactZoom }
        let floor = m.lead ? leadFloor : workerFloor, cap = m.lead ? MapShelf.leadCap : MapShelf.workerCap
        let hi = today(m, identityZoom)
        let t = min(1, max(0, (zoom - compactZoom) / (identityZoom - compactZoom)))
        let target = min(floor + (cap - floor) * t, max(floor, hi))
        let w = weight(zoom)
        return max(today(m, zoom), (1 - w) * target + w * hi)
    }

    /// One hollow at `zoom` around its own centre: radius and seats, before any spread.
    static func pack(_ h: Hollow, zoom: Double) -> (radius: Double, seats: [Seat]) {
        let c = h.circle.center
        func off(_ m: Member) -> CGPoint { CGPoint(x: m.center.x - c.x, y: m.center.y - c.y) }
        if zoom >= identityZoom {
            return (h.circle.radius * zoom, h.members.map {
                Seat(id: $0.id, offset: CGPoint(x: off($0).x * zoom, y: off($0).y * zoom), diameter: today($0, zoom))
            })
        }
        let w = weight(zoom)
        let d = Dictionary(h.members.map { ($0.id, diameter($0, zoom: zoom)) }, uniquingKeysWith: { a, _ in a })
        // The centre piece: the lead, or a bare pebble that is its own hollow.
        func central(_ m: Member) -> Bool { m.lead || hypot(off(m).x, off(m).y) < 1e-9 }
        let lead = h.members.filter(central).map { d[$0.id]! }.max() ?? 0
        // Seat order is distance from the lead (seat radius grows with k), so a ring takes a prefix.
        let workers = h.members.filter { !central($0) }.sorted { hypot(off($0).x, off($0).y) < hypot(off($1).x, off($1).y) }
        let wide = workers.map { d[$0.id]! }.max() ?? 0
        let pitch = wide + pebbleGap
        // The radius at which pebbles of width `wide` on these bearings stop touching.
        func fit(_ bearings: [Double]) -> Double {
            guard bearings.count > 1 else { return 0 }
            let a = bearings.sorted()
            var gap = a[0] + 2 * .pi - a[a.count - 1]
            for i in 1..<a.count { gap = min(gap, a[i] - a[i - 1]) }
            return gap >= .pi ? pitch / 2 : pitch / (2 * sin(gap / 2))
        }
        var packed: [String: Double] = [:]
        var base = 0.65 * lead + pebbleGap + wide / 2, outer = 0.0, i = 0
        while i < workers.count {
            var ring = [atan2(off(workers[i]).y, off(workers[i]).x)], j = i + 1
            // A ring takes seats while it stays no wider than the next ring out would be.
            while j < workers.count {
                let next = ring + [atan2(off(workers[j]).y, off(workers[j]).x)]
                guard fit(next) <= base + pitch else { break }
                ring = next
                j += 1
            }
            let r = max(base, fit(ring))
            for m in workers[i..<j] { packed[m.id] = r }
            outer = r
            base = r + pitch
            i = j
        }
        let floor = workers.isEmpty ? max(lead, wide) / 2 + rim : outer + wide / 2 + rim
        var seats: [Seat] = []
        var edge = 0.0
        for m in h.members {
            let o = off(m), world = hypot(o.x, o.y) * zoom
            // Bearing kept, distance blended toward today's: a seat far out past folded ones comes
            // in with its hollow. Never into the lead, whatever the blend.
            let r = packed[m.id].map { max((1 - w) * $0 + w * world, (lead + d[m.id]!) / 2 + pebbleGap * (1 - w)) } ?? world
            let u = world > 0 ? r / world * zoom : 0
            seats.append(Seat(id: m.id, offset: CGPoint(x: o.x * u, y: o.y * u), diameter: d[m.id]!))
            edge = max(edge, r + d[m.id]! / 2)
        }
        let today = h.circle.radius * zoom
        // Sized to what it draws, not to today's room for folded seats; today's by `identityZoom`.
        return (max((1 - w) * floor + w * today, edge + rim * (1 - w)), seats)
    }

    /// The room two hollows must keep at `zoom` past both radii.
    private static func gap(_ a: Hollow, _ b: Hollow, neck: Bool, zoom: Double) -> Double {
        if a.chain != b.chain { return groundGap + (a.pad + b.pad) * zoom }
        return (neck ? neckGap : pebbleGap) * (1 - weight(zoom))
    }

    /// Hollow centres on screen at `zoom`: today's (`centre × zoom`), each chain grown about its
    /// root by the least factor that clears its own hollows and headers, then whole chains pushed
    /// apart pair by pair until unrelated grounds keep their gap and keep off each other's
    /// headers. Only chains that would touch move, so one tight pair never spreads the rest of
    /// the map. Exactly today's when nothing touches.
    static func centres(_ hollows: [Hollow], radii: [Double], necks: Set<[String]>, zoom: Double) -> [CGPoint] {
        var c = hollows.map { CGPoint(x: $0.circle.center.x * zoom, y: $0.circle.center.y * zoom) }
        let ground = hollows.indices.map { radii[$0] + hollows[$0].pad * zoom }
        // A header holds off grounds while packed, letting go by `identityZoom` so today's
        // geometry is reached without a jump (the chrome slides a header clear from there).
        let hold = min(1, 3 * (1 - weight(zoom)))
        // Two bodies that must stay `need` apart: hollow i at offset `a`, hollow j at offset `b`.
        struct Rule { var i: Int; var a: CGPoint; var j: Int; var b: CGPoint; var need: Double }
        var rules: [Rule] = []
        func parts(_ i: Int) -> [CGPoint] {
            guard let h = hollows[i].header, hold > 0 else { return [] }
            let y = -ground[i]
            var out: [CGPoint] = [], x = h.lowerBound + 8
            while x < h.upperBound - 8 { out.append(CGPoint(x: x, y: y)); x += 10 }
            return out + [CGPoint(x: max(h.lowerBound + 8, h.upperBound - 8), y: y)]
        }
        let headers = hollows.indices.map(parts)
        for i in hollows.indices {
            for j in hollows.indices where j != i {
                if j > i {
                    let neck = necks.contains([hollows[i].id, hollows[j].id]) || necks.contains([hollows[j].id, hollows[i].id])
                    rules.append(Rule(i: i, a: .zero, j: j, b: .zero,
                                      need: radii[i] + radii[j] + gap(hollows[i], hollows[j], neck: neck, zoom: zoom)))
                }
                for o in headers[i] { rules.append(Rule(i: i, a: o, j: j, b: .zero, need: hold * (headerHalf + ground[j]))) }
            }
        }
        var order: [String] = []
        var members: [String: [Int]] = [:]
        for (i, h) in hollows.enumerated() {
            if members[h.chain] == nil { order.append(h.chain) }
            members[h.chain, default: []].append(i)
        }
        let group = hollows.map { order.firstIndex(of: $0.chain)! }
        // Within a chain: the least k with |(c_i − c_j)·k + (a − b)| ≥ need for every rule.
        var k = [Double](repeating: 1, count: order.count)
        for r in rules where group[r.i] == group[r.j] {
            let dx = c[r.i].x - c[r.j].x, dy = c[r.i].y - c[r.j].y
            let ox = r.a.x - r.b.x, oy = r.a.y - r.b.y
            let qa = dx * dx + dy * dy, qb = 2 * (dx * ox + dy * oy), qc = ox * ox + oy * oy - r.need * r.need
            // shortcut: a rule already met at k = 1 is skipped, though a larger k from another rule
            // could break it again; only header rules can, and only by a little.
            guard qa > 1e-12, hypot(dx + ox, dy + oy) < r.need else { continue }
            let disc = qb * qb - 4 * qa * qc
            guard disc >= 0 else { continue }
            k[group[r.i]] = max(k[group[r.i]], (-qb + disc.squareRoot()) / (2 * qa))
        }
        for (g, chain) in order.enumerated() where k[g] > 1 {
            let idx = members[chain]!
            let o = c[idx.first { hollows[$0].id == chain } ?? idx[0]]
            for i in idx { c[i] = CGPoint(x: o.x + (c[i].x - o.x) * k[g], y: o.y + (c[i].y - o.y) * k[g]) }
        }
        let mass = order.map { Double(members[$0]!.count) }
        let across = rules.filter { group[$0.i] != group[$0.j] }
        // shortcut: Gauss–Seidel push-apart, capped; a pathological crowd could stop short of
        // every gap. Upgrade to a constraint solver if a map ever shows overlapping chains.
        for _ in 0..<400 {
            var moved = false
            for r in across {
                let pa = CGPoint(x: c[r.i].x + r.a.x, y: c[r.i].y + r.a.y), pb = CGPoint(x: c[r.j].x + r.b.x, y: c[r.j].y + r.b.y)
                let dx = pb.x - pa.x, dy = pb.y - pa.y, d = hypot(dx, dy)
                let deficit = r.need - d
                guard deficit > 1e-9 else { continue }
                // Coincident points part along their hollows' world offset, or sideways.
                var u = d > 1e-9 ? CGPoint(x: dx / d, y: dy / d) : CGPoint(x: 1, y: 0)
                if d <= 1e-9 {
                    let wx = hollows[r.j].circle.center.x - hollows[r.i].circle.center.x
                    let wy = hollows[r.j].circle.center.y - hollows[r.i].circle.center.y, wd = hypot(wx, wy)
                    if wd > 1e-9 { u = CGPoint(x: wx / wd, y: wy / wd) }
                }
                let step = deficit + 1e-6, a = group[r.i], b = group[r.j], total = mass[a] + mass[b]
                // The lighter chain moves further: a solo gives way to a big chain.
                let ka = step * mass[b] / total, kb = step * mass[a] / total
                for m in members[order[a]]! { c[m].x -= u.x * ka; c[m].y -= u.y * ka }
                for m in members[order[b]]! { c[m].x += u.x * kb; c[m].y += u.y * kb }
                moved = true
            }
            if !moved { break }
        }
        return c
    }

    /// Every hollow's on-screen centre, radius and live seats at `zoom`. Below `compactZoom` it
    /// is the compaction at `compactZoom` scaled by `zoom / compactZoom`: pebbles, hollows and
    /// spacing shrink together, so zooming out has no floor.
    public static func compact(_ hollows: [Hollow], necks: [(String, String)] = [], zoom: Double) -> [Placed] {
        if zoom < compactZoom {
            let k = zoom / compactZoom
            return compact(hollows, necks: necks, zoom: compactZoom).map { p in
                Placed(id: p.id, center: CGPoint(x: p.center.x * k, y: p.center.y * k), radius: p.radius * k,
                       seats: p.seats.map { Seat(id: $0.id, offset: CGPoint(x: $0.offset.x * k, y: $0.offset.y * k),
                                                 diameter: $0.diameter * k) })
            }
        }
        let packs = hollows.map { pack($0, zoom: zoom) }
        let c = zoom >= identityZoom
            ? hollows.map { CGPoint(x: $0.circle.center.x * zoom, y: $0.circle.center.y * zoom) }
            : centres(hollows, radii: packs.map(\.radius), necks: Set(necks.map { [$0.0, $0.1] }), zoom: zoom)
        return zip(hollows, zip(c, packs)).map { h, cp in Placed(id: h.id, center: cp.0, radius: cp.1.radius, seats: cp.1.seats) }
    }

    /// The compaction's input from a layout, the way the map groups it: every hollow but the
    /// origin's holds its dispatcher and leaves (with `MapShelf.fillScale`), and each bare
    /// unchained pebble is a lone hollow of its own. `drawn` drops pebbles the map does not
    /// draw (a chain centred on itself has no session at its centre); nil keeps all.
    /// `headers`: each hollow's docked header extent (`Hollow.header`), by hollow id.
    public static func hollows(from layout: PebbleLayoutResult, drawn: Set<String>? = nil,
                               headers: [String: ClosedRange<Double>] = [:]) -> [Hollow] {
        let byId = Dictionary(layout.pebbles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func chain(_ id: String) -> String {
            var id = id
            while let p = byId[id], p.parent != PebbleLayout.origin { id = p.parent }
            return id
        }
        func member(_ p: PebblePlacement, fill: Double) -> Member {
            Member(id: p.id, center: p.center, diameter: p.diameter, lead: p.diameter > PebbleLayout.pebble, fill: fill)
        }
        var out: [Hollow] = []
        for h in layout.hollows where h.id != PebbleLayout.origin {
            let pebbles = layout.pebbles.filter { $0.id == h.id || $0.parent == h.id && !$0.isGroup }
            let fill = h.visible && h.size > 0
                ? MapShelf.fillScale(hollow: h.circle, members: pebbles.map { PebbleCircle(center: $0.center, radius: $0.diameter / 2) })
                : 1
            out.append(Hollow(id: h.id, circle: h.circle, chain: chain(h.id), pad: PebbleLayout.chainGround,
                              members: pebbles.filter { drawn?.contains($0.id) ?? true }.map { member($0, fill: fill) },
                              header: headers[h.id]))
        }
        for p in layout.pebbles where p.parent == PebbleLayout.origin && !p.isGroup && (drawn?.contains(p.id) ?? true) {
            out.append(Hollow(id: p.id, circle: PebbleCircle(center: p.center, radius: p.diameter / 2), chain: p.id, pad: 0,
                              members: [member(p, fill: 1)]))
        }
        return out
    }
}

extension MapCompaction {
    /// `layout` as `compact` places it at `zoom`, in that zoom's world units (screen points over
    /// `zoom`), so a camera at `zoom` draws, hit-tests and docks chrome on the compacted geometry
    /// with no other change. `diameters` is each drawn pebble's on-screen diameter over `zoom`.
    /// Seats nobody sits in and undrawn centres move with their hollow; below `identityZoom` only.
    public static func layout(_ layout: PebbleLayoutResult, drawn: Set<String>? = nil, necks: [(String, String)] = [],
                              headers: [String: ClosedRange<Double>] = [:],
                              zoom: Double) -> (layout: PebbleLayoutResult, diameters: [String: Double]) {
        guard zoom < identityZoom, zoom > 0 else { return (layout, [:]) }
        let input = hollows(from: layout, drawn: drawn, headers: headers)
        let placed = compact(input, necks: necks, zoom: zoom)
        var circle: [String: (from: PebbleCircle, to: PebbleCircle)] = [:]
        var center: [String: CGPoint] = [:], diameters: [String: Double] = [:]
        for (h, p) in zip(input, placed) {
            let c = CGPoint(x: p.center.x / zoom, y: p.center.y / zoom)
            circle[h.id] = (h.circle, PebbleCircle(center: c, radius: p.radius / zoom))
            for s in p.seats {
                center[s.id] = CGPoint(x: c.x + s.offset.x / zoom, y: c.y + s.offset.y / zoom)
                diameters[s.id] = s.diameter / zoom
            }
        }
        // A point of hollow `id`: moved with it, its offset grown as the hollow grew.
        func carry(_ pt: CGPoint, in id: String) -> CGPoint {
            guard let (from, to) = circle[id] else { return pt }
            let u = from.radius > 0 ? to.radius / from.radius : 1
            return CGPoint(x: to.center.x + (pt.x - from.center.x) * u, y: to.center.y + (pt.y - from.center.y) * u)
        }
        var out = layout
        for i in out.pebbles.indices {
            let p = out.pebbles[i]
            out.pebbles[i].center = center[p.id] ?? circle[p.id]?.to.center ?? carry(p.center, in: p.parent)
        }
        for i in out.hollows.indices { if let c = circle[out.hollows[i].id] { out.hollows[i].circle = c.to } }
        let moved = circle.values
        for i in out.grounds.indices {
            out.grounds[i].hollows = out.grounds[i].hollows.map { c in moved.first { $0.from == c }?.to ?? c }
        }
        for i in out.kept.indices { out.kept[i].center = carry(out.kept[i].center, in: out.kept[i].parent) }
        return (out, diameters)
    }
}
