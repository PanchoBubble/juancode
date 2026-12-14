import CoreGraphics
import Foundation

extension PebbleLayoutResult {
    /// The layout `t` of the way from `old` to this one (0 is `old` for what both hold, 1 is
    /// exactly this), so a layout change eases instead of jumping. Entering pebbles and hollows
    /// leave their dispatcher's old centre (a hollow from radius 0); a new top-level chain grows
    /// in place. Leaving items are already gone. Ground circles follow the hollow they are.
    public func interpolated(from old: PebbleLayoutResult, t: Double) -> PebbleLayoutResult {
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
        }
        var moved: [(from: PebbleCircle, to: PebbleCircle)] = []
        for i in out.hollows.indices {
            let h = out.hollows[i]
            let from = oldHollow[h.id] ?? PebbleCircle(center: start(h.id), radius: 0)
            out.hollows[i].circle = mix(from, h.circle)
            moved.append((h.circle, out.hollows[i].circle))
        }
        let oldPad = Dictionary(old.grounds.map { ($0.id, $0.pad) }, uniquingKeysWith: { a, _ in a })
        for i in out.grounds.indices {
            out.grounds[i].hollows = out.grounds[i].hollows.map { c in moved.first { $0.from == c }?.to ?? c }
            if let pad = oldPad[out.grounds[i].id] { out.grounds[i].pad = mix(pad, out.grounds[i].pad) }
        }
        let oldKept = Dictionary(old.kept.map { ("\($0.parent)/\($0.id)", $0.center) }, uniquingKeysWith: { a, _ in a })
        for i in out.kept.indices {
            if let c = oldKept["\(out.kept[i].parent)/\(out.kept[i].id)"] { out.kept[i].center = mix(c, out.kept[i].center) }
        }
        return out
    }
}
