import CoreGraphics
import Foundation

extension PebbleLayoutResult {
    /// The layout `t` of the way from `old` to this one (0 is `old` for what both hold, 1 is
    /// exactly this), so a layout change eases instead of jumping. Entering pebbles and hollows
    /// leave their dispatcher's old centre (a hollow from radius 0); a new top-level chain grows
    /// in place. Ground circles follow the hollow they are.
    ///
    /// Leavers (in `old`, not here) stay until t = 1 marked `leaving` (juancode-m3mt.10): a
    /// pebble shrinks at its old seat, or into its hollow's shelf chip (bottom rim) when it is in
    /// `folded`; a hollow shrinks to radius 0 toward its dispatcher, and its ground closes with it.
    public func interpolated(from old: PebbleLayoutResult, t: Double, folded: Set<String> = []) -> PebbleLayoutResult {
        if t >= 1 { return self }
        let t = max(0, t)
        func mix(_ a: Double, _ b: Double) -> Double { a * (1 - t) + b * t }
        func mix(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: mix(a.x, b.x), y: mix(a.y, b.y)) }
        func mix(_ a: PebbleCircle, _ b: PebbleCircle) -> PebbleCircle {
            PebbleCircle(center: mix(a.center, b.center), radius: mix(a.radius, b.radius))
        }
        let oldPebble = Dictionary(old.pebbles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let oldHollow = Dictionary(old.hollows.map { ($0.id, $0.circle) }, uniquingKeysWith: { a, _ in a })
        let newPebble = Dictionary(pebbles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Where `id` starts: its old centre, else its dispatcher's start; a new chain stays put.
        var starts: [String: CGPoint] = [:]
        func start(_ id: String, depth: Int = 0) -> CGPoint {
            if let s = starts[id] { return s }
            let s: CGPoint
            if let p = oldPebble[id] {
                s = p.center
            } else if let p = newPebble[id], p.parent != PebbleLayout.origin, depth < 64 {
                s = start(p.parent, depth: depth + 1)
            } else {
                s = oldHollow[id]?.center ?? newPebble[id]?.center
                    ?? hollows.first { $0.id == id }?.circle.center ?? .zero
            }
            starts[id] = s
            return s
        }
        var out = self
        for i in out.pebbles.indices {
            let p = out.pebbles[i]
            out.pebbles[i].center = mix(start(p.id), p.center)
            if let o = oldPebble[p.id] { out.pebbles[i].diameter = mix(o.diameter, p.diameter) }
            // An arrival buds out of the wall (0 → 1); a pebble in both keeps easing from its old weight.
            out.pebbles[i].weight = mix(oldPebble[p.id]?.weight ?? 0, p.weight)
        }
        var moved: [(from: PebbleCircle, to: PebbleCircle)] = []
        for i in out.hollows.indices {
            let h = out.hollows[i]
            let from = oldHollow[h.id] ?? PebbleCircle(center: start(h.id), radius: 0)
            out.hollows[i].circle = mix(from, h.circle)
            moved.append((h.circle, out.hollows[i].circle))
        }
        let newHollow = Set(hollows.map(\.id))
        let nowCenter = Dictionary(out.pebbles.map { ($0.id, $0.center) }, uniquingKeysWith: { a, _ in a })
        for h in old.hollows where !newHollow.contains(h.id) {
            // Toward its dispatcher (the group it hung off), else in place.
            let to = oldPebble[h.id].flatMap { nowCenter[$0.parent] } ?? h.circle.center
            var g = h
            g.circle = mix(h.circle, PebbleCircle(center: to, radius: 0))
            g.leaving = max(h.leaving ?? 0, t)
            out.hollows.append(g)
        }
        let nowHollow = Dictionary(out.hollows.map { ($0.id, $0.circle) }, uniquingKeysWith: { a, _ in a })
        for o in old.pebbles where newPebble[o.id] == nil {
            var p = o
            // Into its shelf chip, docked on its hollow's bottom rim as that hollow is now.
            if folded.contains(o.id), let h = nowHollow[o.parent] {
                p.center = mix(o.center, CGPoint(x: h.center.x, y: h.center.y + h.radius))
            }
            p.diameter = mix(o.diameter, 0)
            p.weight = mix(o.weight, 0)
            p.leaving = max(o.leaving ?? 0, t)
            out.pebbles.append(p)
        }
        let oldPad = Dictionary(old.grounds.map { ($0.id, $0.pad) }, uniquingKeysWith: { a, _ in a })
        for i in out.grounds.indices {
            out.grounds[i].hollows = out.grounds[i].hollows.map { c in moved.first { $0.from == c }?.to ?? c }
            if let pad = oldPad[out.grounds[i].id] { out.grounds[i].pad = mix(pad, out.grounds[i].pad) }
        }
        // A leaving ground keeps its old place in the order (outermost first) and closes over its hollows.
        let newGround = Set(grounds.map(\.id))
        for (i, g) in old.grounds.enumerated() where !newGround.contains(g.id) {
            var l = g
            l.hollows = g.hollows.map { c in old.hollows.first { $0.circle == c }.flatMap { nowHollow[$0.id] } ?? c }
            l.pad = mix(g.pad, 0)
            l.leaving = max(g.leaving ?? 0, t)
            out.grounds.insert(l, at: min(i, out.grounds.count))
        }
        let oldKept = Dictionary(old.kept.map { ("\($0.parent)/\($0.id)", $0.center) }, uniquingKeysWith: { a, _ in a })
        for i in out.kept.indices {
            if let c = oldKept["\(out.kept[i].parent)/\(out.kept[i].id)"] { out.kept[i].center = mix(c, out.kept[i].center) }
        }
        return out
    }
}
