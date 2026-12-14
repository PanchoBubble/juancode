import Foundation

/// The organic cell wall of the Agents at work map (docs/map-organic-cells-proposal.md §3,
/// juancode-m3mt.33). `OrganicSDF` is a weighted smooth union of discs and capsules:
/// `F(x) = m − λ·ln Σ exp(−(d'_q − m)/λ)` with `d'_q = d_q − λ·ln w_q` and `m = min d'_q`, so
/// `F ≤ 0` inside, `F = 0` on the wall, `|∇F| ≤ 1` everywhere (safe sphere tracing and
/// Lipschitz culling), one member gives its exact circle, and a member whose weight ramps
/// `0 → 1` buds out of the wall instead of popping. `evaluate` is the hit test, `gradient` the
/// wall normal, `trace` docks chrome and stems on the wall. `OrganicContour.build` turns the
/// zero set into one closed loop of cubic Béziers in the SDF's own coordinates (marching squares
/// on a Lipschitz quadtree that skips blocks with `|F| > 0.75·size` and narrows each block to the
/// primitives that can reach it, Ramer–Douglas–Peucker, Newton projection onto `F = 0`,
/// centripetal Catmull–Rom), which the renderer only translates and scales. Pure value types, no
/// CoreGraphics drawing, deterministic: build once per structural change and cache.
public struct OrganicSDF: Sendable {
    /// A disc (`a == b`) or capsule `a → b` of the given radius, weighted `w ∈ (0, 1]`.
    public struct Primitive: Sendable, Equatable {
        public var a: CGPoint
        public var b: CGPoint
        public var radius: Double
        public var weight: Double

        public init(a: CGPoint, b: CGPoint, radius: Double, weight: Double = 1) {
            self.a = a; self.b = b; self.radius = radius; self.weight = weight
        }

        public static func disc(_ center: CGPoint, radius: Double, weight: Double = 1) -> Primitive {
            Primitive(a: center, b: center, radius: radius, weight: weight)
        }

        public static func capsule(_ a: CGPoint, _ b: CGPoint, radius: Double, weight: Double = 1) -> Primitive {
            Primitive(a: a, b: b, radius: radius, weight: weight)
        }
    }

    /// Cell wall pad, blend and neck (§9). `coarseStep` and `epsilon` feed `OrganicContour.build`.
    public struct Params: Sendable, Equatable {
        public var pad: Double
        public var lambda: Double
        public var neck: Double
        public var coarseStep: Double
        public var epsilon: Double

        public init(pad: Double, lambda: Double, neck: Double, coarseStep: Double, epsilon: Double) {
            self.pad = pad; self.lambda = lambda; self.neck = neck
            self.coarseStep = coarseStep; self.epsilon = epsilon
        }

        /// World space (`zoom ≥ 50%`).
        public static let cellWorld = Params(pad: 16, lambda: 12, neck: 10, coarseStep: 24, epsilon: 0.6)
        /// Compact band (`18%…50%`), screen points: world × 0.5, finer simplification.
        public static let cellCompact = Params(pad: 8, lambda: 6, neck: 5, coarseStep: 12, epsilon: 0.35)

        /// `compact` at `t = 0`, `world` at `t = 1` (feed `MapCompaction`'s weight).
        public static func blend(_ compact: Params, _ world: Params, _ t: Double) -> Params {
            let t = min(max(t, 0), 1)
            func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * t }
            return Params(pad: mix(compact.pad, world.pad), lambda: mix(compact.lambda, world.lambda),
                          neck: mix(compact.neck, world.neck), coarseStep: mix(compact.coarseStep, world.coarseStep),
                          epsilon: mix(compact.epsilon, world.epsilon))
        }
    }

    /// One cell member: a worker pebble (or daughter nucleus) and its tween weight.
    public struct Member: Sendable, Equatable {
        public var center: CGPoint
        public var radius: Double
        public var weight: Double

        public init(center: CGPoint, radius: Double, weight: Double = 1) {
            self.center = center; self.radius = radius; self.weight = weight
        }
    }

    /// Primitives with `w ≤ 1e-4` are dropped; they would sit ~110 pt inside the wall anyway.
    public static let minWeight = 1e-4
    /// Terms further than this many `λ` above the minimum are skipped.
    static let cutoff = 6.0
    public let primitives: [Primitive]
    public let lambda: Double
    /// Contains every point with `F ≤ 0`, with room for one marching-squares step.
    public let bounds: CGRect
    /// `λ·ln w` per primitive, aligned with `primitives`.
    private let bias: [Double]

    public init(primitives: [Primitive], lambda: Double) {
        let kept = primitives.filter { $0.weight > Self.minWeight && $0.radius.isFinite }
        let lambda = max(lambda, 1e-6)
        self.primitives = kept
        self.lambda = lambda
        bias = kept.map { lambda * log(min($0.weight, 1)) }
        // F ≥ min d' − λ·ln n, so past `λ(2 + ln n)` from every primitive F is strictly positive.
        let reach = lambda * (2 + log(Double(max(kept.count, 1))))
        var box = CGRect.null
        for q in kept {
            let r = q.radius + reach
            box = box.union(CGRect(x: min(q.a.x, q.b.x) - r, y: min(q.a.y, q.b.y) - r,
                                   width: abs(q.a.x - q.b.x) + 2 * r, height: abs(q.a.y - q.b.y) + 2 * r))
        }
        bounds = box
    }

    /// A cell wall around `lead` (radius `leadRadius` before padding): lead disc, one padded
    /// disc per member and a neck capsule from the lead to it, so the cell is one piece (§3.2).
    public static func cell(lead: CGPoint, leadRadius: Double, members: [Member], params: Params) -> OrganicSDF {
        var q = [Primitive.disc(lead, radius: leadRadius + params.pad)]
        for m in members {
            q.append(.disc(m.center, radius: m.radius + params.pad, weight: m.weight))
            q.append(.capsule(lead, m.center, radius: params.neck, weight: m.weight))
        }
        return OrganicSDF(primitives: q, lambda: params.lambda)
    }

    /// `F(p)`: negative inside, zero on the wall. `+∞` with no primitives.
    public func evaluate(_ p: CGPoint) -> Double { field(p, wantGradient: false).value }

    /// `∇F(p)`: the softmax-weighted average of the primitives' unit normals (length ≤ 1).
    public func gradient(_ p: CGPoint) -> CGVector { field(p, wantGradient: true).gradient }

    /// `F` and `∇F` in one pass.
    public func evaluateWithGradient(_ p: CGPoint) -> (value: Double, gradient: CGVector) {
        field(p, wantGradient: true)
    }

    /// Sphere-traces from `origin` along `direction` to the wall: the first point with
    /// `F ≤ tolerance`, or nil when the ray misses within `maxDistance`. Never overshoots,
    /// because `|∇F| ≤ 1`; `origin` is returned when it is already inside.
    public func trace(from origin: CGPoint, direction: CGVector, maxDistance: Double = .infinity,
                      maxSteps: Int = 64, tolerance: Double = 0.01) -> CGPoint? {
        let len = hypot(direction.dx, direction.dy)
        guard len > 0, !primitives.isEmpty else { return nil }
        let ux = direction.dx / len, uy = direction.dy / len
        // Start where the ray enters `bounds` so a far origin costs no extra steps.
        var t = max(0, entry(origin, ux, uy) ?? .infinity)
        guard t.isFinite else { return nil }
        for _ in 0..<maxSteps {
            guard t <= maxDistance else { return nil }
            let p = CGPoint(x: origin.x + ux * t, y: origin.y + uy * t)
            let f = evaluate(p)
            if f <= tolerance { return p }
            t += f
        }
        return nil
    }

    /// Ray parameter where `origin + t·u` enters `bounds` (slab test), nil if it never does.
    private func entry(_ o: CGPoint, _ ux: Double, _ uy: Double) -> Double? {
        var lo = -Double.infinity, hi = Double.infinity
        for (oc, u, mn, mx) in [(o.x, ux, bounds.minX, bounds.maxX), (o.y, uy, bounds.minY, bounds.maxY)] {
            if abs(u) < 1e-12 {
                if oc < mn || oc > mx { return nil }
            } else {
                let t1 = (mn - oc) / u, t2 = (mx - oc) / u
                lo = max(lo, min(t1, t2)); hi = min(hi, max(t1, t2))
            }
        }
        return lo <= hi && hi >= 0 ? lo : nil
    }

    /// Two passes over a stack buffer: distances and the minimum, then the LogSumExp around it.
    /// Terms more than `cutoff·λ` above the final minimum are skipped (`e⁻⁶ ≈ 0.0025`, so the
    /// wall moves under 0.03 pt); measuring from the final minimum keeps `F` order-independent.
    /// `d'_q(p)` and the unit vector from primitive `i`'s closest point to `p`.
    @inline(__always)
    private func term(_ p: CGPoint, _ i: Int) -> (d: Double, nx: Double, ny: Double) {
        let q = primitives[i]
        // Closest point on segment a→b (a disc when a == b).
        let ex = q.b.x - q.a.x, ey = q.b.y - q.a.y
        let ll = ex * ex + ey * ey
        let s = ll > 0 ? min(max(((p.x - q.a.x) * ex + (p.y - q.a.y) * ey) / ll, 0), 1) : 0
        let vx = p.x - (q.a.x + ex * s), vy = p.y - (q.a.y + ey * s)
        let dist = hypot(vx, vy)
        return (dist - q.radius - bias[i], dist > 0 ? vx / dist : 0, dist > 0 ? vy / dist : 0)
    }

    /// The primitives of `subset` (all when nil) that `field` can keep anywhere within `radius`
    /// of `p`. `d'_q` is 1-Lipschitz, so a term over `min + 2·radius + cutoff·λ` at `p` is past
    /// the cutoff at every point of that disc: `field(x, subset:)` there equals `field(x)`.
    func relevant(near p: CGPoint, radius: Double, among subset: [Int]? = nil) -> [Int] {
        let ids = subset ?? Array(primitives.indices)
        let d = ids.map { term(p, $0).d }
        guard let m = d.min() else { return [] }
        let limit = m + 2 * radius + Self.cutoff * lambda
        return ids.indices.filter { d[$0] <= limit }.map { ids[$0] }
    }

    /// `F` (and `∇F`) at `p` over `subset`, or every primitive when nil.
    func field(_ p: CGPoint, wantGradient: Bool, subset: [Int]? = nil) -> (value: Double, gradient: CGVector) {
        let n = subset?.count ?? primitives.count
        guard n > 0 else { return (.infinity, CGVector(dx: 0, dy: 0)) }
        return withUnsafeTemporaryAllocation(of: (d: Double, nx: Double, ny: Double).self, capacity: n) { buf in
            var m = Double.infinity
            for k in 0..<n {
                buf[k] = term(p, subset?[k] ?? k)
                m = min(m, buf[k].d)
            }
            let limit = m + Self.cutoff * lambda
            var sum = 0.0, gx = 0.0, gy = 0.0
            for i in 0..<n where buf[i].d <= limit {
                let e = exp((m - buf[i].d) / lambda)
                sum += e
                if wantGradient { gx += e * buf[i].nx; gy += e * buf[i].ny }
            }
            return (m - lambda * log(sum), CGVector(dx: gx / sum, dy: gy / sum))
        }
    }
}

/// The zero set of an `OrganicSDF` as one closed, `C¹` loop of cubic Béziers. See `OrganicSDF`.
public struct OrganicContour: Sendable, Equatable {
    /// One cubic segment from the previous segment's end (or `start`) to `to`.
    public struct Curve: Sendable, Equatable {
        public var control1: CGPoint
        public var control2: CGPoint
        public var to: CGPoint
    }

    /// Simplified wall vertices, each within Newton tolerance of `F = 0`, positive shoelace area.
    public let vertices: [CGPoint]
    /// One curve per vertex; curve `i` runs from `vertices[i]` to `vertices[(i + 1) % n]`.
    public let curves: [Curve]
    /// Vertices and control points: contains the drawn wall.
    public let bounds: CGRect

    public var start: CGPoint? { vertices.first }
    public var isEmpty: Bool { curves.isEmpty }

    public static let empty = OrganicContour(vertices: [], curves: [], bounds: .null)

    /// Extracts the outer wall of `sdf` (the loop enclosing the most area). `coarseStep` is the
    /// culling grid; contour cells are half of it. `epsilon` is the simplification tolerance.
    public static func build(_ sdf: OrganicSDF, coarseStep: Double, epsilon: Double) -> OrganicContour {
        guard !sdf.primitives.isEmpty, coarseStep > 0 else { return .empty }
        let raw = Self.march(sdf, coarseStep: coarseStep)
        guard raw.count >= 3 else { return .empty }
        // Project after simplifying: only the kept vertices pay for Newton steps.
        let loop = Self.simplify(raw, epsilon: epsilon).map { Self.project(sdf, $0) }
        guard loop.count >= 3 else { return .empty }
        let curves = Self.catmullRom(loop)
        var box = CGRect.null
        for p in loop + curves.flatMap({ [$0.control1, $0.control2] }) {
            box = box.union(CGRect(origin: p, size: .zero))
        }
        return OrganicContour(vertices: loop, curves: curves, bounds: box)
    }

    public static func build(_ sdf: OrganicSDF, params: OrganicSDF.Params) -> OrganicContour {
        build(sdf, coarseStep: params.coarseStep, epsilon: params.epsilon)
    }

    /// Where chrome docks on the top (`top: true`, smallest y) or bottom rim at column `x`:
    /// sphere-traced vertically from outside `bounds`. When the hit sinks more than `0.3·height`
    /// into a notch between lobes, or misses, the extreme vertex stands in (§3.5).
    public func dock(on sdf: OrganicSDF, x: Double, top: Bool) -> CGPoint? {
        guard !vertices.isEmpty else { return nil }
        let edge = top ? bounds.minY - 1 : bounds.maxY + 1
        let extreme = top ? vertices.min { $0.y < $1.y }! : vertices.max { $0.y < $1.y }!
        guard let hit = sdf.trace(from: CGPoint(x: x, y: edge), direction: CGVector(dx: 0, dy: top ? 1 : -1))
        else { return extreme }
        return abs(hit.y - edge) > 0.3 * bounds.height ? extreme : hit
    }

    // MARK: - Marching squares

    /// The largest zero loop of `sdf` (edge-interpolated, not yet projected), positive shoelace area.
    static func march(_ sdf: OrganicSDF, coarseStep h0: Double) -> [CGPoint] {
        let box = sdf.bounds
        let h = h0 / 2
        let cx = max(1, Int((box.width / h0).rounded(.up))), cy = max(1, Int((box.height / h0).rounded(.up)))
        let nx = cx * 2, ny = cy * 2 // fine cells
        let stride = nx + 1
        var corner = [Double](repeating: .nan, count: stride * (ny + 1))
        var near: [Int] = [] // primitives that matter inside the coarse cell being refined
        func eval(_ p: CGPoint) -> Double { sdf.field(p, wantGradient: false, subset: near).value }
        func value(_ i: Int, _ j: Int) -> Double {
            let k = j * stride + i
            if corner[k].isNaN { corner[k] = eval(CGPoint(x: box.minX + Double(i) * h, y: box.minY + Double(j) * h)) }
            return corner[k]
        }
        // Edge key: horizontal edge (i,j)→(i+1,j) is 2k, vertical (i,j)→(i,j+1) is 2k+1.
        var links: [Int: (Int, Int)] = [:]
        func link(_ a: Int, _ b: Int) {
            links[a] = links[a].map { ($0.0, b) } ?? (b, -1)
            links[b] = links[b].map { ($0.0, a) } ?? (a, -1)
        }
        func fineCell(_ i: Int, _ j: Int) {
            let ins = [value(i, j) < 0, value(i + 1, j) < 0, value(i + 1, j + 1) < 0, value(i, j + 1) < 0]
            // Corner k sits between edges (k+3)%4 and k: bottom, right, top, left.
            let keys = [2 * (j * stride + i), 2 * (j * stride + i + 1) + 1,
                        2 * ((j + 1) * stride + i), 2 * (j * stride + i) + 1]
            var crossing = (-1, -1), count = 0
            for k in 0..<4 where ins[k] != ins[(k + 1) % 4] {
                if count == 0 { crossing.0 = k } else if count == 1 { crossing.1 = k }
                count += 1
            }
            if count == 2 {
                link(keys[crossing.0], keys[crossing.1])
            } else if count == 4 {
                // Saddle: cut off the corners whose sign differs from the cell centre.
                let mid = eval(CGPoint(x: box.minX + (Double(i) + 0.5) * h, y: box.minY + (Double(j) + 0.5) * h)) < 0
                for k in 0..<4 where ins[k] != mid { link(keys[(k + 3) % 4], keys[k]) }
            }
        }
        // Lipschitz quadtree over coarse cells: |∇F| ≤ 1, so a block whose centre has
        // |F| > 0.75·size (over half its diagonal) holds no wall; only the band is visited.
        // Each block also narrows the primitive list to those that can matter inside it.
        func visit(_ I: Int, _ J: Int, _ span: Int, _ subset: [Int]?) {
            guard I < cx, J < cy else { return }
            let size = Double(span) * h0
            let centre = CGPoint(x: box.minX + Double(I) * h0 + size / 2, y: box.minY + Double(J) * h0 + size / 2)
            if abs(sdf.field(centre, wantGradient: false, subset: subset).value) > 0.75 * size { return }
            let inner = sdf.relevant(near: centre, radius: size * 0.7072, among: subset)
            if span == 1 {
                near = inner
                for j in (2 * J)...(2 * J + 1) { for i in (2 * I)...(2 * I + 1) { fineCell(i, j) } }
                return
            }
            let s = span / 2
            visit(I, J, s, inner); visit(I + s, J, s, inner); visit(I, J + s, s, inner); visit(I + s, J + s, s, inner)
        }
        var top = 1
        while top < max(cx, cy) { top *= 2 }
        visit(0, 0, top, nil)
        func lerp(_ key: Int) -> CGPoint {
            let k = key / 2, i = k % stride, j = k / stride
            let (i2, j2) = key % 2 == 0 ? (i + 1, j) : (i, j + 1)
            let a = value(i, j), b = value(i2, j2)
            let t = a == b ? 0.5 : min(max(a / (a - b), 0), 1)
            let p = CGPoint(x: box.minX + (Double(i) + t * Double(i2 - i)) * h,
                            y: box.minY + (Double(j) + t * Double(j2 - j)) * h)
            return p
        }
        // Walk every loop; keep the one enclosing the most area.
        var seen = Set<Int>()
        var best: [CGPoint] = [], bestArea = 0.0
        for startKey in links.keys.sorted() where !seen.contains(startKey) { // sorted: same input, same loop start
            var loop = [startKey], prev = -1, cur = startKey
            seen.insert(startKey)
            while let (a, b) = links[cur] {
                let next = a == prev ? b : a
                if next < 0 || next == startKey || seen.contains(next) { break }
                seen.insert(next); loop.append(next); prev = cur; cur = next
            }
            guard loop.count >= 3 else { continue }
            let pts = loop.map(lerp)
            let area = abs(shoelace(pts))
            if area > bestArea { bestArea = area; best = pts }
        }
        if shoelace(best) < 0 { best.reverse() }
        return best
    }

    /// Newton steps along `∇F` until `|F| < 1e-3` (one step usually lands within 0.05 pt).
    static func project(_ sdf: OrganicSDF, _ start: CGPoint) -> CGPoint {
        var p = start
        for _ in 0..<4 {
            let (f, g) = sdf.evaluateWithGradient(p)
            let gg = g.dx * g.dx + g.dy * g.dy
            if abs(f) < 1e-3 || gg < 1e-12 { break }
            p = CGPoint(x: p.x - f / gg * g.dx, y: p.y - f / gg * g.dy)
        }
        return p
    }

    static func shoelace(_ p: [CGPoint]) -> Double {
        guard p.count >= 3 else { return 0 }
        var s = 0.0
        for i in p.indices {
            let a = p[i], b = p[(i + 1) % p.count]
            s += a.x * b.y - b.x * a.y
        }
        return s / 2
    }

    // MARK: - Simplify and smooth

    /// Closed-loop Ramer–Douglas–Peucker, split at vertex 0 and the vertex farthest from it.
    static func simplify(_ p: [CGPoint], epsilon: Double) -> [CGPoint] {
        guard p.count > 3 else { return p }
        let far = p.indices.max { hypot(p[$0].x - p[0].x, p[$0].y - p[0].y) < hypot(p[$1].x - p[0].x, p[$1].y - p[0].y) }!
        guard far > 0 else { return [p[0]] }
        var keep = [Bool](repeating: false, count: p.count)
        keep[0] = true; keep[far] = true
        func rdp(_ lo: Int, _ hi: Int) { // hi may be p.count (wraps to 0)
            guard hi - lo > 1 else { return }
            let a = p[lo], b = p[hi % p.count]
            let ex = b.x - a.x, ey = b.y - a.y, len = hypot(ex, ey)
            var worst = -1.0, at = lo
            for k in (lo + 1)..<hi {
                let d = len > 0 ? abs((p[k].x - a.x) * ey - (p[k].y - a.y) * ex) / len : hypot(p[k].x - a.x, p[k].y - a.y)
                if d > worst { worst = d; at = k }
            }
            guard worst > epsilon else { return }
            keep[at] = true
            rdp(lo, at); rdp(at, hi)
        }
        rdp(0, far); rdp(far, p.count)
        return p.indices.filter { keep[$0] }.map { p[$0] }
    }

    /// Closed centripetal (α = ½) Catmull–Rom through `p`, as cubic Béziers (Yuksel et al.).
    static func catmullRom(_ p: [CGPoint]) -> [Curve] {
        let n = p.count
        func knot(_ a: CGPoint, _ b: CGPoint) -> Double { max(sqrt(hypot(b.x - a.x, b.y - a.y)), 1e-6) }
        return (0..<n).map { i in
            let p0 = p[(i + n - 1) % n], p1 = p[i], p2 = p[(i + 1) % n], p3 = p[(i + 2) % n]
            let t01 = knot(p0, p1), t12 = knot(p1, p2), t23 = knot(p2, p3)
            // Tangents scaled to the p1→p2 span.
            let m1x = (p2.x - p1.x) + t12 * ((p1.x - p0.x) / t01 - (p2.x - p0.x) / (t01 + t12))
            let m1y = (p2.y - p1.y) + t12 * ((p1.y - p0.y) / t01 - (p2.y - p0.y) / (t01 + t12))
            let m2x = (p2.x - p1.x) + t12 * ((p3.x - p2.x) / t23 - (p3.x - p1.x) / (t12 + t23))
            let m2y = (p2.y - p1.y) + t12 * ((p3.y - p2.y) / t23 - (p3.y - p1.y) / (t12 + t23))
            return Curve(control1: CGPoint(x: p1.x + m1x / 3, y: p1.y + m1y / 3),
                         control2: CGPoint(x: p2.x - m2x / 3, y: p2.y - m2y / 3), to: p2)
        }
    }
}
