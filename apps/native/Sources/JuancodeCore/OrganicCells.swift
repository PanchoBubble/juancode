import Foundation

// Organic cell walls and grounds from a layout (docs/map-organic-cells-proposal.md §3.2, §3.3,
// §4.2; juancode-m3mt.36). Each drawn hollow becomes an `OrganicShape`: its primitives relative
// to its lead, quantized, so the shape is the contour cache key. A cell that only translates
// (pan, a neighbour's re-pack, a tween moving it whole) has the same key and reuses its
// contour; only a cell whose members move against its lead, or whose weights ease, rebuilds.

extension OrganicSDF.Params {
    /// Root chain ground (§9 rev 2): `p_ground = 28`, `λ = 16`, `r_bridge = 42` (in `neck`).
    public static let groundWorld = Self(pad: 28, lambda: 16, neck: 42, coarseStep: 36, epsilon: 0.6)
    /// Nested sub-group ground: `p_sub = 16`, `λ = 14`, `r_bridge = 30`.
    public static let subGroundWorld = Self(pad: 16, lambda: 14, neck: 30, coarseStep: 36, epsilon: 0.6)
}

/// A wall's primitives relative to its origin, quantized: equal for a rigidly translated wall,
/// so it is the contour cache key (its hash is the geometry hash).
public struct OrganicShape: Hashable, Sendable {
    /// Per primitive: a.x, a.y, b.x, b.y, radius in 1/16 pt, weight in 1/1024.
    let q: [Int32]
    let lambda: Int32
    let coarseStep: Int32
    let epsilon: Int32

    static let unit = 16.0, weightUnit = 1024.0

    public init(_ primitives: [OrganicSDF.Primitive], origin: CGPoint, params: OrganicSDF.Params) {
        func i(_ v: Double, _ u: Double = Self.unit) -> Int32 { Int32(clamping: Int((v * u).rounded())) }
        var q: [Int32] = []
        q.reserveCapacity(primitives.count * 6)
        for p in primitives where p.weight > OrganicSDF.minWeight {
            q += [i(p.a.x - origin.x), i(p.a.y - origin.y), i(p.b.x - origin.x), i(p.b.y - origin.y),
                  i(p.radius), i(min(p.weight, 1), Self.weightUnit)]
        }
        self.q = q
        lambda = i(params.lambda)
        coarseStep = i(params.coarseStep)
        epsilon = i(params.epsilon)
    }

    public var isEmpty: Bool { q.isEmpty }

    /// The SDF the key stands for, around the origin.
    public var sdf: OrganicSDF {
        var prims: [OrganicSDF.Primitive] = []
        prims.reserveCapacity(q.count / 6)
        for k in stride(from: 0, to: q.count, by: 6) {
            func d(_ j: Int) -> Double { Double(q[k + j]) / Self.unit }
            prims.append(.init(a: CGPoint(x: d(0), y: d(1)), b: CGPoint(x: d(2), y: d(3)), radius: d(4),
                               weight: Double(q[k + 5]) / Self.weightUnit))
        }
        return OrganicSDF(primitives: prims, lambda: Double(lambda) / Self.unit)
    }

    public func contour(_ sdf: OrganicSDF, tiles: OrganicTileCache? = nil) -> OrganicContour {
        OrganicContour.build(sdf, coarseStep: Double(coarseStep) / Self.unit, epsilon: Double(epsilon) / Self.unit,
                             tiles: tiles)
    }
}

/// A built wall placed at `origin`: hit test, docking and drawing in layout (world) coordinates.
public struct OrganicPiece: Sendable {
    public let origin: CGPoint
    /// Around the origin, as cached.
    public let sdf: OrganicSDF
    public let contour: OrganicContour

    /// The drawn wall's bounds, placed.
    public var bounds: CGRect { contour.bounds.offsetBy(dx: origin.x, dy: origin.y) }

    private func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - origin.x, y: p.y - origin.y) }
    private func placed(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + origin.x, y: p.y + origin.y) }

    /// `F(p) ≤ 0`: inside the wall (spec §6). Rejects on the bounds first.
    public func contains(_ p: CGPoint) -> Bool {
        let l = local(p)
        return sdf.bounds.contains(l) && sdf.evaluate(l) <= 0
    }

    /// Whether `rect` reaches inside the wall, to within `tolerance` (chrome sliding off walls).
    /// `|∇F| ≤ 1`, so a box whose centre has `F` above its half-diagonal is clear; otherwise it
    /// splits in four until it is `tolerance` small, where it counts as touching.
    public func overlaps(_ rect: CGRect, tolerance: Double = 1) -> Bool {
        let r = rect.offsetBy(dx: -origin.x, dy: -origin.y)
        guard r.intersects(sdf.bounds) else { return false }
        func hit(_ b: CGRect) -> Bool {
            let half = hypot(b.width, b.height) / 2
            let f = sdf.evaluate(CGPoint(x: b.midX, y: b.midY))
            if f > half { return false }
            if f <= 0 || half <= tolerance { return true }
            let w = b.width / 2, h = b.height / 2
            return hit(CGRect(x: b.minX, y: b.minY, width: w, height: h)) || hit(CGRect(x: b.midX, y: b.minY, width: w, height: h))
                || hit(CGRect(x: b.minX, y: b.midY, width: w, height: h)) || hit(CGRect(x: b.midX, y: b.midY, width: w, height: h))
        }
        return hit(r)
    }

    /// Where a ray from `p` along `direction` meets the wall (stems, §3.5).
    public func trace(from p: CGPoint, direction: CGVector) -> CGPoint? {
        sdf.trace(from: local(p), direction: direction).map(placed)
    }

    /// The top (or bottom) rim point at column `x` (rim tabs, shelf chips, §3.5).
    public func dock(x: Double, top: Bool) -> CGPoint? {
        contour.dock(on: sdf, x: x - origin.x, top: top).map(placed)
    }
}

/// Built contours by shape. Scenes are rebuilt per layout change and per tween frame; a shape seen
/// before (a cell that only moved) costs a dictionary lookup, and a new shape rebuilds only the
/// tiles its changed primitives reach (`tiles`), so one member moving in a nested chain does not
/// re-march the whole root ground (juancode-588r).
public final class OrganicContourCache: @unchecked Sendable {
    public static let shared = OrganicContourCache()
    private let lock = NSLock()
    private var built: [OrganicShape: (OrganicSDF, OrganicContour)] = [:]
    /// Contours extracted (cache misses), for tests and perf notes.
    public private(set) var builds = 0
    public let tiles = OrganicTileCache()
    // shortcut: drops everything when full instead of LRU; raise or go LRU if a big map thrashes.
    static let limit = 4096

    public init() {}

    public func piece(_ shape: OrganicShape, at origin: CGPoint) -> OrganicPiece {
        lock.lock()
        if let (s, c) = built[shape] { lock.unlock(); return OrganicPiece(origin: origin, sdf: s, contour: c) }
        lock.unlock()
        let s = shape.sdf, c = shape.contour(s, tiles: tiles)
        lock.lock()
        if built.count >= Self.limit { built.removeAll(keepingCapacity: true) }
        built[shape] = (s, c)
        builds += 1
        lock.unlock()
        return OrganicPiece(origin: origin, sdf: s, contour: c)
    }
}

/// The cell walls and grounds of a layout, keyed by hollow / ground id.
public struct OrganicShapes: Sendable {
    public var cells: [String: (origin: CGPoint, shape: OrganicShape)] = [:]
    public var grounds: [String: (origin: CGPoint, shape: OrganicShape)] = [:]

    /// `layout` may be a tween frame: arriving and leaving pebbles carry their `weight`, and
    /// leaving hollows and grounds are included. `diameters` are drawn diameters in layout
    /// units (`MapCompaction.layout`); a pebble without one uses its own.
    public init(_ layout: PebbleLayoutResult, diameters: [String: Double] = [:]) {
        let cell = OrganicSDF.Params.cellWorld
        let byId = Dictionary(layout.pebbles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var leaves: [String: [PebblePlacement]] = [:], groups: [String: [PebblePlacement]] = [:]
        for p in layout.pebbles where p.id != p.parent {
            if p.isGroup { groups[p.parent, default: []].append(p) } else { leaves[p.parent, default: []].append(p) }
        }
        var kept: [String: [PebblePlacement]] = [:]
        for k in layout.kept { kept[k.parent, default: []].append(k) }
        func radius(_ p: PebblePlacement) -> Double { (diameters[p.id] ?? p.diameter) / 2 }
        func lead(_ id: String) -> (center: CGPoint, radius: Double, weight: Double)? {
            if let p = byId[id] { return (p.center, radius(p), p.weight) }
            return layout.hollows.first { $0.id == id }.map { ($0.circle.center, PebbleLayout.dispatcher / 2, 1) }
        }
        // §3.2: lead disc, then per member a padded disc and a neck from the lead; kept seats pocketed.
        // A pure coordinator (size 0) is its nucleus alone: the lead disc, `nucleusPad` round it (§1).
        var cellPrims: [String: [OrganicSDF.Primitive]] = [:]
        for h in layout.hollows where h.visible {
            guard let o = lead(h.id) else { continue }
            let pad = h.size > 0 ? cell.pad : PebbleLayout.nucleusPad
            var q = [OrganicSDF.Primitive.disc(o.center, radius: o.radius + pad, weight: o.weight)]
            for m in leaves[h.id] ?? [] {
                q.append(.disc(m.center, radius: radius(m) + cell.pad, weight: m.weight))
                q.append(.capsule(o.center, m.center, radius: cell.neck, weight: m.weight))
            }
            for k in kept[h.id] ?? [] {
                q.append(.disc(k.center, radius: 8 + cell.pad / 2, weight: 0.65))
                q.append(.capsule(o.center, k.center, radius: 6, weight: 0.65))
            }
            cellPrims[h.id] = q
            cells[h.id] = (o.center, OrganicShape(q, origin: o.center, params: cell))
        }
        // §4.2: every cell of the ground's dispatch tree grown by the ground pad, bridged by its stems.
        // A dispatcher with no visible hollow stands in as a nucleus disc.
        for g in layout.grounds {
            guard let o = lead(g.id) else { continue }
            let gp = g.isChain ? OrganicSDF.Params.groundWorld : .subGroundWorld
            var q: [OrganicSDF.Primitive] = []
            func add(_ id: String, depth: Int) {
                guard depth < 64, let l = lead(id) else { return }
                if let c = cellPrims[id] {
                    q += c.map { var p = $0; p.radius += gp.pad; return p }
                } else {
                    q.append(.disc(l.center, radius: l.radius + PebbleLayout.nucleusPad + gp.pad, weight: l.weight))
                }
                for child in groups[id] ?? [] {
                    q.append(.capsule(l.center, child.center, radius: gp.neck, weight: min(l.weight, child.weight)))
                    add(child.id, depth: depth + 1)
                }
            }
            add(g.id, depth: 0)
            grounds[g.id] = (o.center, OrganicShape(q, origin: o.center, params: gp))
        }
    }
}
