import Foundation

/// Low-zoom seat compaction for the Agents at work map: one screen-space transform that draw
/// and hit-test share. Design: designs/agents-at-work-low-zoom-pebbles.fig, frames
/// "Low zoom / A · Packed hollows · 18%|25%" and "Spec".
///
/// The map draws world geometry × zoom, so at overview a hollow is a few dozen points across
/// and its pebbles are dots. Below `identityZoom` each hollow instead gets a floor radius that
/// fits its live pebbles at the target sizes: every seat keeps its golden-angle bearing and only
/// its distance from the lead is packed onto rings. Hollow centres spread by the smallest uniform
/// factor that keeps them apart, and the whole thing eases into today's geometry by
/// `identityZoom`. Pure: no SwiftUI, no state, and seats are never touched, so settled and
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
        public init(id: String, circle: PebbleCircle, chain: String, pad: Double, members: [Member]) {
            self.id = id
            self.circle = circle
            self.chain = chain
            self.pad = pad
            self.members = members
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

    /// A pebble's on-screen diameter: the floor at overview, rising toward today's size at
    /// `identityZoom`, and never below today's. Nondecreasing in zoom when today's size at
    /// `identityZoom` reaches the floor; when it does not (a hollow whose seat 1 is live has
    /// fill ≈ 1: a 42.7 pt lead, a 33.6 pt worker), it eases down by that shortfall over the
    /// blend so it can land exactly on today's.
    public static func diameter(_ m: Member, zoom: Double) -> Double {
        if zoom >= identityZoom { return today(m, zoom) }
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
            // Bearing kept, distance blended toward today's, never inside today's.
            // Never into the lead, whatever the blend: today's geometry already clears it.
            let r = packed[m.id].map { max(world, (1 - w) * $0 + w * world, (lead + d[m.id]!) / 2 + pebbleGap * (1 - w)) } ?? world
            let u = world > 0 ? r / world * zoom : 0
            seats.append(Seat(id: m.id, offset: CGPoint(x: o.x * u, y: o.y * u), diameter: d[m.id]!))
            edge = max(edge, r + d[m.id]! / 2)
        }
        let today = h.circle.radius * zoom
        return (max(today, (1 - w) * floor + w * today, edge + rim * (1 - w)), seats)
    }

    /// The room two hollows must keep at `zoom` past both radii.
    private static func gap(_ a: Hollow, _ b: Hollow, neck: Bool, zoom: Double) -> Double {
        if a.chain != b.chain { return groundGap + (a.pad + b.pad) * zoom }
        return (neck ? neckGap : pebbleGap) * (1 - weight(zoom))
    }

    /// Screen points per world unit for hollow centres at `zoom` alone.
    private static func required(_ hollows: [Hollow], necks: Set<[String]>, zoom: Double) -> Double {
        let radii = hollows.map { pack($0, zoom: zoom).radius }
        var s = 0.0
        for i in hollows.indices {
            for j in hollows.indices where j > i {
                let a = hollows[i], b = hollows[j]
                let dist = hypot(a.circle.center.x - b.circle.center.x, a.circle.center.y - b.circle.center.y)
                guard dist > 0 else { continue }
                let neck = necks.contains([a.id, b.id]) || necks.contains([b.id, a.id])
                s = max(s, (radii[i] + radii[j] + gap(a, b, neck: neck, zoom: zoom)) / dist)
            }
        }
        return s
    }

    /// Screen points per world unit applied to hollow centres: `zoom` itself (today) or more,
    /// the least that keeps every pair of hollows apart at this and every lower zoom, so the
    /// map never shrinks as you zoom in. Exactly `zoom` from `identityZoom` on.
    /// shortcut: hollows are kept apart circle by circle (as `PebbleLayout` does), not hull by
    /// hull; a ground's bridge between two far hollows could still graze another chain's.
    public static func spread(_ hollows: [Hollow], necks: [(String, String)] = [], zoom: Double) -> Double {
        guard zoom < identityZoom else { return zoom }
        let necks = Set(necks.map { [$0.0, $0.1] })
        var s = max(zoom, required(hollows, necks: necks, zoom: zoom))
        var z = 0.02
        while z < zoom {
            s = max(s, required(hollows, necks: necks, zoom: z))
            z += 0.02
        }
        return s
    }

    /// Every hollow's on-screen centre, radius and live seats at `zoom`.
    public static func compact(_ hollows: [Hollow], necks: [(String, String)] = [], zoom: Double)
        -> (spread: Double, hollows: [Placed]) {
        let s = spread(hollows, necks: necks, zoom: zoom)
        return (s, hollows.map { h in
            let p = pack(h, zoom: zoom)
            return Placed(id: h.id, center: CGPoint(x: h.circle.center.x * s, y: h.circle.center.y * s),
                          radius: p.radius, seats: p.seats)
        })
    }

    /// The compaction's input from a layout, the way the map groups it: every hollow but the
    /// origin's holds its dispatcher and leaves (with `MapShelf.fillScale`), and each bare
    /// unchained pebble is a lone hollow of its own. `drawn` drops pebbles the map does not
    /// draw (a chain centred on itself has no session at its centre); nil keeps all.
    public static func hollows(from layout: PebbleLayoutResult, drawn: Set<String>? = nil) -> [Hollow] {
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
                              members: pebbles.filter { drawn?.contains($0.id) ?? true }.map { member($0, fill: fill) }))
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
                              zoom: Double) -> (layout: PebbleLayoutResult, diameters: [String: Double]) {
        guard zoom < identityZoom, zoom > 0 else { return (layout, [:]) }
        let input = hollows(from: layout, drawn: drawn)
        let placed = compact(input, necks: necks, zoom: zoom).hollows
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

    /// Screen points per world unit for hollow centres at `zoom`, over `zoom`: how far the
    /// compacted map is spread past today's. Zoom about a point divides by it before and
    /// multiplies after, so the hollow under the pointer stays under it. 1 from `identityZoom` on.
    public static func ratio(_ layout: PebbleLayoutResult, drawn: Set<String>? = nil, necks: [(String, String)] = [],
                             zoom: Double) -> Double {
        guard zoom < identityZoom, zoom > 0 else { return 1 }
        return spread(hollows(from: layout, drawn: drawn), necks: necks, zoom: zoom) / zoom
    }
}
