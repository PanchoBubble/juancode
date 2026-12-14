import Foundation

/// Low-zoom seat compaction for the Agents at work map: one screen-space transform that draw
/// and hit-test share. Design: designs/agents-at-work-low-zoom-pebbles.fig, frames
/// "Low zoom / A · Packed hollows · 18%|25%" and "Spec".
///
/// The map draws world geometry × zoom, so at overview a hollow is a few dozen points across
/// and its pebbles are dots. Below `identityZoom` each hollow instead gets a floor radius that
/// fits its live pebbles at the target sizes: every seat keeps its golden-angle bearing and only
/// its distance from the lead is packed onto rings, and the hollow shrinks to what it draws.
/// Hollows that would touch are pushed apart locally (`centres`) and the whole thing eases into
/// today's geometry by `identityZoom`. The map draws only `freezeZoom`'s geometry at every zoom
/// (juancode-m3mt.43), so the packing is solved from `identityZoom` down to it and no lower.
/// Pure: no SwiftUI, no state, and seats are never touched, so settled and folded seats keep
/// every `PebbleLayout` guarantee.
///
/// Every output is in screen points relative to the world origin: the renderer adds its pan.
public enum MapCompaction {
    /// Where the packing blend starts (`weight` 0): floors and ring membership are measured here.
    /// Nothing draws it; `freezeZoom` is a point on the blend.
    public static let compactZoom = 0.18
    /// Today's geometry exactly, at or above this zoom (in `compact`'s screen-space blend).
    public static let identityZoom = 0.8
    /// The one zoom whose geometry the map draws at every camera zoom (`layout`), so zooming
    /// only magnifies (juancode-m3mt.2, juancode-m3mt.43).
    public static let freezeZoom = 0.5

    /// Target diameters at `compactZoom`, rising to `MapShelf.leadCap` / `workerCap`. A lead's
    /// grows with its `D_o(n_eff)` (`floor(_:)`): this is the smallest dispatcher's.
    public static let leadFloor = 46.0
    public static let workerFloor = 34.0
    /// A member's target diameter at `compactZoom`: a lead's scaled by its world diameter over the
    /// smallest dispatcher's, so a 40-agent lead packs twice a one-worker lead's size.
    public static func floor(_ m: Member) -> Double {
        m.lead ? leadFloor * max(1, m.diameter / PebbleLayout.dispatcher) : workerFloor
    }
    /// Room between two packed pebbles, and between the lead and the first ring.
    public static let pebbleGap = 4.0
    /// How far a packed hollow reaches past its outermost pebble edge.
    public static let rim = 8.0
    /// Least room between two unrelated chains' grounds, past both pads. While packed it grows
    /// to twice the widest link inside a chain (`bridge`), so chains read apart.
    public static let groundGap = 52.0
    /// World height a project territory reserves above its grounds for its badge pill, so the
    /// pill (22 pt, 16 pt down from the frame top at `freezeZoom`, so 27 pt in) clears the header cards docked
    /// above the ground tops (`headerLift + headerHalf`), with 2 pt of air.
    public static let badgeRow = max(30, (27 + 2 + headerLift + headerHalf) / freezeZoom - PebbleLayout.chainGap / 2)
    /// A ground's pad never draws thinner than at this zoom below `identityZoom` (`groundPad`):
    /// 13.4 pt for a chain's.
    public static let padZoom = 0.32
    /// A docked header card (spec §9: 38 pt tall, 4 pt above its ground's top rim) is kept as a
    /// row of circles this wide across its centre line, covering the card and 2 pt of air...
    public static let headerHalf = 21.0
    /// ...with that line this far above the rim, in screen points.
    public static let headerLift = 23.0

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
        /// The hollow it was dispatched from, in its chain; nil for a chain's own.
        public var parent: String?
        /// Its project's territory, when the map frames several; nil takes part in none.
        public var project: String?
        public init(id: String, circle: PebbleCircle, chain: String, pad: Double, members: [Member],
                    header: ClosedRange<Double>? = nil, parent: String? = nil, project: String? = nil) {
            self.id = id
            self.circle = circle
            self.chain = chain
            self.pad = pad
            self.members = members
            self.header = header
            self.parent = parent
            self.project = project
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
        /// The packed cell's centre: its cluster's, not its lead's (anisotropic packing).
        public var center: CGPoint
        public var radius: Double
        public var seats: [Seat]
        /// Where the hollow's lead `c_o` sits, from `center`: what undrawn points carry with.
        public var lead: CGPoint = .zero
    }

    /// 0 at `compactZoom` and below, 1 at `identityZoom` and above, smooth between.
    public static func weight(_ zoom: Double) -> Double {
        let t = min(1, max(0, (zoom - compactZoom) / (identityZoom - compactZoom)))
        return t * t * (3 - 2 * t)
    }

    private static func today(_ m: Member, _ zoom: Double) -> Double {
        MapShelf.cellDiameter(base: m.diameter, fill: m.fill, zoom: zoom, lead: m.lead)
    }

    /// A pebble's on-screen diameter: the floor at `compactZoom`, rising toward today's size at
    /// `identityZoom`, and never below today's. Nondecreasing in zoom when today's size at
    /// `identityZoom` reaches the floor; when it does not (a hollow whose seat 1 is live has
    /// fill ≈ 1: a 42.7 pt lead, a 33.6 pt worker), it eases down by that shortfall over the
    /// blend so it can land exactly on today's.
    public static func diameter(_ m: Member, zoom: Double) -> Double {
        if zoom >= identityZoom { return today(m, zoom) }
        let lo = floor(m), cap = max(lo, m.lead ? MapShelf.leadCap : MapShelf.workerCap)
        let hi = today(m, identityZoom)
        let t = min(1, max(0, (zoom - compactZoom) / (identityZoom - compactZoom)))
        let target = min(lo + (cap - lo) * t, max(lo, hi))
        let w = weight(zoom)
        return max(today(m, zoom), (1 - w) * target + w * hi)
    }

    /// One hollow at `zoom`: radius and seats around the cell's centre, and its lead's offset from
    /// that centre, before any spread. Packed, the cell is the tight circle round its cluster, so a
    /// lead with one or two workers is a capsule-sized cell, not a ring round the lead.
    static func pack(_ h: Hollow, zoom: Double) -> (radius: Double, seats: [Seat], lead: CGPoint) {
        let c = h.circle.center
        func off(_ m: Member) -> CGPoint { CGPoint(x: m.center.x - c.x, y: m.center.y - c.y) }
        if zoom >= identityZoom {
            return (h.circle.radius * zoom, h.members.map {
                Seat(id: $0.id, offset: CGPoint(x: off($0).x * zoom, y: off($0).y * zoom), diameter: today($0, zoom))
            }, .zero)
        }
        let w = weight(zoom)
        let d = Dictionary(h.members.map { ($0.id, diameter($0, zoom: zoom)) }, uniquingKeysWith: { a, _ in a })
        // The centre piece: the lead, or a bare pebble that is its own hollow.
        func central(_ m: Member, _ o: CGPoint) -> Bool { m.lead || hypot(o.x, o.y) < 1e-9 }
        var lead = 0.0
        var workers: [(m: Member, dist: Double, angle: Double)] = []
        workers.reserveCapacity(h.members.count)
        for m in h.members {
            let o = off(m)
            if central(m, o) {
                lead = max(lead, d[m.id]!)
            } else {
                workers.append((m, hypot(o.x, o.y), atan2(o.y, o.x)))
            }
        }
        // Seat order is distance from the lead (seat radius grows with k), so a ring takes a prefix.
        workers.sort { $0.dist < $1.dist }
        let wide = workers.map { d[$0.m.id]! }.max() ?? 0
        let pitch = wide + pebbleGap
        // Ring membership is decided once at `compactZoom` so a worker never flips rings mid-zoom.
        var leadRef = 0.0, wideRef = 0.0
        for m in h.members {
            let dm = diameter(m, zoom: compactZoom)
            if central(m, off(m)) { leadRef = max(leadRef, dm) } else { wideRef = max(wideRef, dm) }
        }
        let pitchRef = wideRef + pebbleGap
        // The radius at which pebbles of width `step` on these bearings stop touching.
        func fit(_ bearings: [Double], pitch step: Double) -> Double {
            guard bearings.count > 1 else { return 0 }
            let a = bearings.sorted()
            var gap = a[0] + 2 * .pi - a[a.count - 1]
            for i in 1..<a.count { gap = min(gap, a[i] - a[i - 1]) }
            return gap >= .pi ? step / 2 : step / (2 * sin(gap / 2))
        }
        var packed: [String: Double] = [:]
        packed.reserveCapacity(workers.count)
        var base = 0.65 * lead + pebbleGap + wide / 2, i = 0
        var baseRef = 0.65 * leadRef + pebbleGap + wideRef / 2
        var ring: [Double] = []
        ring.reserveCapacity(workers.count)
        while i < workers.count {
            ring.removeAll(keepingCapacity: true)
            ring.append(workers[i].angle)
            var j = i + 1
            // A ring takes seats while it stays no wider than the next ring out would be.
            while j < workers.count {
                ring.append(workers[j].angle)
                if fit(ring, pitch: pitchRef) > baseRef + pitchRef {
                    ring.removeLast()
                    break
                }
                j += 1
            }
            let rRef = max(baseRef, fit(ring, pitch: pitchRef))
            baseRef = rRef + pitchRef
            let r = max(base, fit(ring, pitch: pitch))
            for idx in i..<j { packed[workers[idx].m.id] = r }
            base = r + pitch
            i = j
        }
        var seats: [Seat] = []
        seats.reserveCapacity(h.members.count)
        var edge = 0.0
        var placedWorkers: [(x: Double, y: Double, d: Double)] = []
        placedWorkers.reserveCapacity(workers.count)
        var workerRadius: [String: Double] = [:]
        workerRadius.reserveCapacity(workers.count)
        for item in workers {
            let m = item.m, dm = d[m.id]!
            let world = item.dist * zoom
            let minFromLead = (lead + dm) / 2 + pebbleGap * (1 - w)
            var r = max((1 - w) * packed[m.id]! + w * world, minFromLead)
            let ux = cos(item.angle), uy = sin(item.angle)
            // Keep non-overlapping along the worker's bearing when blended diameters exceed world spacing.
            for prev in placedWorkers {
                let need = (dm + prev.d) / 2 + 1e-6
                let px = r * ux - prev.x, py = r * uy - prev.y
                if px * px + py * py < need * need {
                    let proj = prev.x * ux + prev.y * uy
                    let perp2 = (prev.x * prev.x + prev.y * prev.y) - proj * proj
                    let rem = need * need - perp2
                    if rem > 0 { r = max(r, proj + rem.squareRoot()) }
                }
            }
            placedWorkers.append((r * ux, r * uy, dm))
            workerRadius[m.id] = r
        }
        var box = CGRect.null
        for m in h.members {
            let o = off(m), world = hypot(o.x, o.y) * zoom
            let r = workerRadius[m.id] ?? world
            let u = world > 0 ? r / world * zoom : 0
            let s = Seat(id: m.id, offset: CGPoint(x: o.x * u, y: o.y * u), diameter: d[m.id]!)
            seats.append(s)
            box = box.union(CGRect(x: s.offset.x - s.diameter / 2, y: s.offset.y - s.diameter / 2, width: s.diameter, height: s.diameter))
        }
        // The cluster's tight circle (centred on its discs' bounding box: a point or two off the
        // exact one off-axis), eased onto the lead-centred world one by `identityZoom`.
        let mid = box.isNull ? CGPoint.zero : CGPoint(x: box.midX * (1 - w), y: box.midY * (1 - w))
        for i in seats.indices {
            seats[i].offset.x -= mid.x
            seats[i].offset.y -= mid.y
            edge = max(edge, hypot(seats[i].offset.x, seats[i].offset.y) + seats[i].diameter / 2)
        }
        let today = h.circle.radius * zoom
        // Sized to what it draws, not to today's room for folded seats; today's by `identityZoom`.
        return (max((1 - w) * (edge + rim) + w * today, edge + rim * (1 - w)), seats, CGPoint(x: -mid.x, y: -mid.y))
    }

    /// A ground's on-screen pad at `zoom` for its world `pad`: floored at `padZoom`'s below
    /// `identityZoom`, eased to today's by it like `diameter`.
    public static func groundPad(_ pad: Double, zoom: Double) -> Double {
        if zoom >= identityZoom { return pad * zoom }
        let w = weight(zoom)
        return pad * max(zoom, (1 - w) * padZoom + w * zoom)
    }

    /// The widest a dispatch link inside a chain opens while packed, past both hollows: a point
    /// under twice the chain's ground pad, so its fillet joins them instead of a thread.
    public static func bridge(zoom: Double) -> Double {
        2 * groundPad(PebbleLayout.chainGround, zoom: zoom) - 1
    }

    /// The room two hollows must keep at `zoom` past both radii. For unrelated chains whose
    /// natural 80% clearance is below `groundGap` (e.g. crowded bare solos), eases smoothly to
    /// that natural clearance so crossing `identityZoom` never snaps. Inside a chain it is a
    /// pebble's gap, well within what the chain's ground bridges.
    private static func gap(_ a: Hollow, _ b: Hollow, zoom: Double) -> Double {
        let w = weight(zoom)
        if a.chain != b.chain {
            let worldDist = hypot(a.circle.center.x - b.circle.center.x, a.circle.center.y - b.circle.center.y)
            let naturalAtIdentity = (worldDist - a.circle.radius - b.circle.radius - a.pad - b.pad) * identityZoom
            let packed = max(groundGap, 2 * bridge(zoom: zoom))
            let end = naturalAtIdentity > 0 ? min(groundGap, naturalAtIdentity) : groundGap
            let fade = max(0, (w - 0.7) / 0.3)
            let g = (1 - fade) * packed + fade * end
            return g + groundPad(a.pad, zoom: zoom) + groundPad(b.pad, zoom: zoom)
        }
        return pebbleGap * (1 - w)
    }

    /// Smooth C¹ hold for headers: 1.0 through mid-zoom (0.50) so packed headers keep clear of
    /// neighbouring grounds, then easing smoothly to 0 by `identityZoom` with no slope kink.
    private static func headerHold(_ zoom: Double) -> Double {
        let t = min(1, max(0, (zoom - 0.50) / (identityZoom - 0.50)))
        return 1 - t * t * (3 - 2 * t)
    }

    private struct AcrossRule {
        var i: Int, j: Int
        var ga: Int, gb: Int
        var axLo: Double, axHi: Double, ay: Double
        var need: Double, needSq: Double
        var kaWeight: Double, kbWeight: Double
        /// Holds them within `need` instead of apart.
        var pull = false
    }

    /// Precomputed continuation table from `identityZoom` down to `freezeZoom` for a fixed set
    /// of hollows. Solving backward from the overlap-free 80% world geometry keeps every
    /// chain in a single continuous topological basin (zero bifurcation flips mid-zoom), while
    /// zoom ticks interpolate the table in O(N) instead of re-solving 400 passes per frame.
    public struct Plan: Sendable {
        let hollows: [Hollow]
        private let group: [Int]
        private let groupMembers: [[Int]]
        private let mass: [Double]
        private let anchor: String?
        /// Each project's hollows, when two or more projects are framed (`separateProjects`).
        private let projects: [[Int]]
        /// Uniform zoom grid from `freezeZoom` (index 0) to `identityZoom` (index `steps`).
        private static let steps = 15  // 0.02 zoom per step across [0.50, 0.80]
        private let keyframes: [[CGPoint]]

        public init(hollows: [Hollow], previous: Plan? = nil, frameProjects: Bool = true, anchor: String? = nil) {
            self.hollows = hollows
            let anchor = hollows.first { h in h.id == anchor || h.members.contains { $0.id == anchor } }?.id
            self.anchor = anchor
            var chainGroup: [String: Int] = [:]
            var groupChain: [String] = []
            var groupMembers: [[Int]] = []
            var group = [Int](repeating: 0, count: hollows.count)
            for (i, h) in hollows.enumerated() {
                let g: Int
                if let existing = chainGroup[h.chain] {
                    g = existing
                } else {
                    g = groupChain.count
                    chainGroup[h.chain] = g
                    groupChain.append(h.chain)
                    groupMembers.append([])
                }
                group[i] = g
                groupMembers[g].append(i)
            }
            self.group = group
            self.groupMembers = groupMembers
            // A new chain should yield to its settled neighbours.
            let settledIDs = Set(previous?.hollows.map(\.id) ?? [])
            self.mass = groupMembers.map { members in
                // A finite pin weight holds the selected cell while neighbours make room.
                if members.contains(where: { hollows[$0].id == anchor }) { return 1e12 }
                return Double(members.count) * (members.contains { settledIDs.contains(hollows[$0].id) } ? 12 : 1)
            }
            var byProject: [String: [Int]] = [:]
            for (i, h) in hollows.enumerated() { if let p = h.project { byProject[p, default: []].append(i) } }
            let projects = frameProjects && byProject.count > 1 ? byProject.sorted { $0.key < $1.key }.map(\.value) : []
            self.projects = projects

            let solos = groupMembers.filter { $0.count > 1 && hollows[$0[0]].pad == 0 }
            let n = Self.steps
            var frames = Array(repeating: [CGPoint](), count: n + 1)
            // Start at `identityZoom`: exact world geometry, overlap-free but for project territories.
            frames[n] = hollows.map { CGPoint(x: $0.circle.center.x * identityZoom, y: $0.circle.center.y * identityZoom) }
            Self.separateProjects(&frames[n], hollows: hollows, radii: hollows.map { MapCompaction.pack($0, zoom: identityZoom).radius },
                                  projects: projects, zoom: identityZoom)
            // Walk backward from `identityZoom` to `freezeZoom`, warm-starting each step from the
            // scaled previous step so chains ease apart smoothly without ever crossing a neighbour
            // or flipping across a header line.
            for idx in stride(from: n - 1, through: 0, by: -1) {
                let z = freezeZoom + (identityZoom - freezeZoom) * Double(idx) / Double(n)
                let zPrev = freezeZoom + (identityZoom - freezeZoom) * Double(idx + 1) / Double(n)
                let scale = z / zPrev
                var c = frames[idx + 1].map { CGPoint(x: $0.x * scale, y: $0.y * scale) }
                // Bring solo seats toward their centre before resolving collisions at each step.
                for ids in solos {
                    let x = ids.reduce(0.0) { $0 + c[$1].x } / Double(ids.count)
                    let y = ids.reduce(0.0) { $0 + c[$1].y } / Double(ids.count)
                    for i in ids {
                        c[i].x += (x - c[i].x) / 6
                        c[i].y += (y - c[i].y) / 6
                    }
                }
                // At the displayed zoom, keep surviving cells where they landed. The same
                // collision and header passes below make room for arrivals and growing cells.
                if idx == 0, let previous {
                    let settled = Dictionary(uniqueKeysWithValues: previous.hollows.enumerated().map { i, h in
                        let offset = MapCompaction.pack(h, zoom: z).lead
                        let center = previous.keyframes[0][i]
                        return (h.id, CGPoint(x: center.x + offset.x, y: center.y + offset.y))
                    })
                    for (i, h) in hollows.enumerated() {
                        if let lead = settled[h.id] {
                            let offset = MapCompaction.pack(h, zoom: z).lead
                            c[i] = CGPoint(x: lead.x - offset.x, y: lead.y - offset.y)
                        }
                    }
                }
                let radii = hollows.map { MapCompaction.pack($0, zoom: z).radius }
                Self.enforceWithin(&c, hollows: hollows, radii: radii,
                                   group: group, groupMembers: groupMembers, zoom: z, maxIterations: 200, anchor: anchor)
                let hollowRules = Self.buildAcrossRules(hollows: hollows, radii: radii, group: group,
                                                        mass: self.mass, zoom: z, includeHeaders: false)
                Self.relax(&c, rules: hollowRules, hollows: hollows, groupMembers: groupMembers, maxIterations: 200)
                let allRules = Self.buildAcrossRules(hollows: hollows, radii: radii, group: group,
                                                     mass: self.mass, zoom: z, includeHeaders: true)
                // shortcut: Gauss–Seidel push-apart, capped; a pathological crowd could stop short of
                // every gap. Upgrade to a constraint solver if a map ever shows overlapping chains.
                Self.relax(&c, rules: allRules, hollows: hollows, groupMembers: groupMembers, maxIterations: 300)
                Self.separateProjects(&c, hollows: hollows, radii: radii, projects: projects, zoom: z)
                frames[idx] = c
            }
            self.keyframes = frames
        }

        /// Within-chain room: each pair of a chain's hollows, and each hollow off a sibling's header,
        /// parted locally (the lighter hollow moves further). Parting the pair alone keeps one
        /// crowded hollow from swelling its whole chain about the root (the owner saw a chain's
        /// dispatcher flung far below the rest). Each hollow is also held within `bridge` of the
        /// one it was dispatched from, easing to today's distance from 50% to `identityZoom`.
        private static func enforceWithin(_ c: inout [CGPoint], hollows: [Hollow], radii: [Double],
                                          group: [Int], groupMembers: [[Int]],
                                          zoom: Double, maxIterations: Int, anchor: String? = nil) {
            let hold = headerHold(zoom)
            let ground = hollows.indices.map { radii[$0] + groundPad(hollows[$0].pad, zoom: zoom) }
            let mass = hollows.map { $0.id == anchor ? 1e12 : Double(max(1, $0.members.count)) }
            let index = Dictionary(hollows.indices.map { (hollows[$0].id, $0) }, uniquingKeysWith: { a, _ in a })
            var headerRules: [AcrossRule] = [], tethers: [AcrossRule] = [], pairRules: [AcrossRule] = []
            let link = bridge(zoom: zoom)
            for (j, h) in hollows.enumerated() {
                guard let i = h.parent.flatMap({ index[$0] }), hollows[i].chain == h.chain else { continue }
                let p = hollows[i].circle
                let world = (hypot(h.circle.center.x - p.center.x, h.circle.center.y - p.center.y) - h.circle.radius - p.radius) * zoom
                let need = radii[i] + radii[j] + hold * link + (1 - hold) * max(0, world)
                let kaw = mass[j] / (mass[i] + mass[j]), kbw = mass[i] / (mass[i] + mass[j])
                tethers.append(AcrossRule(i: i, j: j, ga: i, gb: j, axLo: 0, axHi: 0, ay: 0, need: need, needSq: need * need,
                                          kaWeight: kaw, kbWeight: kbw, pull: true))
            }
            for members in groupMembers where members.count > 1 {
                for i in members {
                    let hi = hollows[i]
                    let span = hold > 0
                        ? hi.header.map { (lo: $0.lowerBound + 8, hi: max($0.lowerBound + 8, $0.upperBound - 8), y: -ground[i] - headerLift) }
                        : nil
                    for j in members where j != i {
                        let kaw = mass[j] / (mass[i] + mass[j]), kbw = mass[i] / (mass[i] + mass[j])
                        if j > i {
                            let need = radii[i] + radii[j] + gap(hi, hollows[j], zoom: zoom)
                            pairRules.append(AcrossRule(i: i, j: j, ga: i, gb: j, axLo: 0, axHi: 0, ay: 0,
                                                        need: need, needSq: need * need, kaWeight: kaw, kbWeight: kbw))
                        }
                        if let span {
                            // A linked pair only keeps its hollow off the header card, by a point:
                            // the ground under it is the chain's own.
                            let linked = hollows[j].parent == hi.id || hi.parent == hollows[j].id
                            let need = hold * (linked ? min(headerHalf + ground[j], radii[j] + 12) : headerHalf + ground[j])
                            headerRules.append(AcrossRule(i: i, j: j, ga: i, gb: j, axLo: span.lo, axHi: span.hi, ay: span.y,
                                                          need: need, needSq: need * need, kaWeight: kaw, kbWeight: kbw))
                        }
                    }
                }
            }
            let links = tethers + pairRules
            guard !links.isEmpty else { return }
            let alone = hollows.indices.map { [$0] }
            relax(&c, rules: headerRules + links, hollows: hollows, groupMembers: alone, maxIterations: maxIterations)
            // Where a header and a link cannot both hold, the link does.
            if !headerRules.isEmpty, !tethers.isEmpty {
                relax(&c, rules: links, hollows: hollows, groupMembers: alone, maxIterations: maxIterations)
            }
        }

        /// Project territories never overlap (juancode-m3mt.32): the golden-angle field interleaves
        /// projects, so their frames would. Each project moves whole, by just the overlap along its
        /// shorter axis (the lighter project further), so nothing inside a project changes. The
        /// frame is the scene's (`AgentMapChrome.territories`): grounds and docked headers, padded,
        /// with the badge row on top, plus `groundGap` of air for the badge running past its frame.
        static func separateProjects(_ c: inout [CGPoint], hollows: [Hollow], radii: [Double],
                                     projects: [[Int]], zoom: Double) {
            guard projects.count > 1 else { return }
            let pad = PebbleLayout.chainGap / 2 * zoom, air = groundGap / 2, row = badgeRow * zoom
            let boxes = projects.map { members -> CGRect in
                var r = CGRect.null
                for i in members {
                    let g = radii[i] + groundPad(hollows[i].pad, zoom: zoom), p = c[i]
                    r = r.union(CGRect(x: p.x - g, y: p.y - g, width: 2 * g, height: 2 * g))
                    if let h = hollows[i].header {
                        r = r.union(CGRect(x: p.x + h.lowerBound, y: p.y - g - headerLift - headerHalf,
                                          width: h.upperBound - h.lowerBound, height: 2 * headerHalf))
                    }
                }
                return CGRect(x: r.minX - pad - air, y: r.minY - pad - row - air,
                              width: r.width + 2 * (pad + air), height: r.height + 2 * (pad + air) + row)
            }
            let mass = projects.map { Double($0.count) }
            var shift = Array(repeating: CGPoint.zero, count: projects.count)
            // shortcut: pairwise push-apart, capped; a pathological crowd could stop short. Upgrade to
            // a packing pass if a map ever shows overlapping territories again.
            for _ in 0..<100 {
                var moved = false
                for a in projects.indices {
                    for b in projects.indices where b > a {
                        let ra = boxes[a].offsetBy(dx: shift[a].x, dy: shift[a].y)
                        let rb = boxes[b].offsetBy(dx: shift[b].x, dy: shift[b].y)
                        let ox = min(ra.maxX, rb.maxX) - max(ra.minX, rb.minX)
                        let oy = min(ra.maxY, rb.maxY) - max(ra.minY, rb.minY)
                        guard ox > 0, oy > 0 else { continue }
                        let wa = mass[b] / (mass[a] + mass[b]), wb = 1 - wa
                        if ox <= oy {
                            let s: Double = ra.midX <= rb.midX ? 1 : -1, d = ox + 1e-6
                            shift[a].x -= s * d * wa; shift[b].x += s * d * wb
                        } else {
                            let s: Double = ra.midY <= rb.midY ? 1 : -1, d = oy + 1e-6
                            shift[a].y -= s * d * wa; shift[b].y += s * d * wb
                        }
                        moved = true
                    }
                }
                if !moved { break }
            }
            for (p, members) in projects.enumerated() {
                for m in members { c[m].x += shift[p].x; c[m].y += shift[p].y }
            }
        }

        private static func relax(_ c: inout [CGPoint], rules: [AcrossRule], hollows: [Hollow],
                                  groupMembers: [[Int]], maxIterations: Int) {
            for _ in 0..<maxIterations {
                var moved = false
                for r in rules {
                    let ci = c[r.i], cj = c[r.j]
                    let ax = min(max(cj.x - ci.x, r.axLo), r.axHi)
                    let dx = cj.x - (ci.x + ax), dy = cj.y - (ci.y + r.ay)
                    let d2 = dx * dx + dy * dy
                    if r.pull ? d2 <= r.needSq : d2 >= r.needSq { continue }
                    let d = d2.squareRoot()
                    let deficit = r.need - d
                    guard abs(deficit) > 1e-9 else { continue }
                    // Coincident points part along their hollows' world offset, or sideways.
                    var ux = 1.0, uy = 0.0
                    if d > 1e-9 {
                        ux = dx / d; uy = dy / d
                    } else {
                        let wx = hollows[r.j].circle.center.x - hollows[r.i].circle.center.x
                        let wy = hollows[r.j].circle.center.y - hollows[r.i].circle.center.y
                        let wd = (wx * wx + wy * wy).squareRoot()
                        if wd > 1e-9 { ux = wx / wd; uy = wy / wd }
                    }
                    let step = r.pull ? deficit - 1e-6 : deficit + 1e-6
                    // The lighter chain moves further: a solo gives way to a big chain.
                    let dxa = ux * step * r.kaWeight, dya = uy * step * r.kaWeight
                    let dxb = ux * step * r.kbWeight, dyb = uy * step * r.kbWeight
                    for m in groupMembers[r.ga] { c[m].x -= dxa; c[m].y -= dya }
                    for m in groupMembers[r.gb] { c[m].x += dxb; c[m].y += dyb }
                    moved = true
                }
                if !moved { break }
            }
        }

        private static func buildAcrossRules(hollows: [Hollow], radii: [Double], group: [Int],
                                             mass: [Double], zoom: Double, includeHeaders: Bool) -> [AcrossRule] {
            let ground = hollows.indices.map { radii[$0] + groundPad(hollows[$0].pad, zoom: zoom) }
            let hold = includeHeaders ? headerHold(zoom) : 0
            var rules: [AcrossRule] = []
            rules.reserveCapacity(hollows.count * hollows.count)
            for i in hollows.indices {
                let ga = group[i], hi = hollows[i]
                let headerSpan: (lo: Double, hi: Double, y: Double)? = hold > 0
                    ? hi.header.map { (lo: $0.lowerBound + 8, hi: max($0.lowerBound + 8, $0.upperBound - 8), y: -ground[i] - headerLift) }
                    : nil
                for j in hollows.indices {
                    let gb = group[j]
                    if ga == gb { continue }
                    let total = mass[ga] + mass[gb]
                    let kaw = mass[gb] / total, kbw = mass[ga] / total
                    if j > i {
                        let need = radii[i] + radii[j] + gap(hi, hollows[j], zoom: zoom)
                        rules.append(AcrossRule(i: i, j: j, ga: ga, gb: gb, axLo: 0, axHi: 0, ay: 0,
                                                need: need, needSq: need * need, kaWeight: kaw, kbWeight: kbw))
                    }
                    if let span = headerSpan {
                        let need = hold * (headerHalf + ground[j])
                        rules.append(AcrossRule(i: i, j: j, ga: ga, gb: gb, axLo: span.lo, axHi: span.hi, ay: span.y,
                                                need: need, needSq: need * need, kaWeight: kaw, kbWeight: kbw))
                    }
                }
            }
            return rules
        }

        /// Every hollow's on-screen centre, radius and live seats at `zoom` (at least `freezeZoom`).
        /// Below `identityZoom`, interpolates the continuation keyframes and trims any tiny
        /// chord-sag deficit so every gap holds without a single bifurcation flip.
        public func compact(zoom: Double) -> [Placed] {
            precondition(zoom >= freezeZoom, "the map solves no packing below freezeZoom")
            let packs = hollows.map { MapCompaction.pack($0, zoom: zoom) }
            if zoom >= identityZoom {
                return zip(hollows, packs).map { h, pk in
                    Placed(id: h.id, center: CGPoint(x: h.circle.center.x * zoom, y: h.circle.center.y * zoom),
                           radius: pk.radius, seats: pk.seats)
                }
            }
            let pos = (zoom - freezeZoom) / (identityZoom - freezeZoom) * Double(Self.steps)
            let lo = min(max(Int(pos.rounded(.down)), 0), Self.steps - 1)
            let t = pos - Double(lo)
            let a = keyframes[lo], b = keyframes[lo + 1]
            var c = hollows.indices.map { i in
                CGPoint(x: a[i].x + (b[i].x - a[i].x) * t, y: a[i].y + (b[i].y - a[i].y) * t)
            }
            let radii = packs.map(\.radius)
            Self.enforceWithin(&c, hollows: hollows, radii: radii,
                               group: group, groupMembers: groupMembers, zoom: zoom, maxIterations: 32, anchor: anchor)
            let rules = Self.buildAcrossRules(hollows: hollows, radii: radii, group: group,
                                              mass: mass, zoom: zoom, includeHeaders: true)
            Self.relax(&c, rules: rules, hollows: hollows, groupMembers: groupMembers, maxIterations: 32)
            Self.separateProjects(&c, hollows: hollows, radii: radii, projects: projects, zoom: zoom)
            return zip(hollows, zip(c, packs)).map { h, cp in
                Placed(id: h.id, center: cp.0, radius: cp.1.radius, seats: cp.1.seats, lead: cp.1.lead)
            }
        }
    }

    /// Every hollow's on-screen centre, radius and live seats at `zoom` (at least `freezeZoom`).
    public static func compact(_ hollows: [Hollow], zoom: Double) -> [Placed] {
        if zoom >= identityZoom {
            return hollows.map { h in
                let pk = pack(h, zoom: zoom)
                return Placed(id: h.id, center: CGPoint(x: h.circle.center.x * zoom, y: h.circle.center.y * zoom),
                              radius: pk.radius, seats: pk.seats)
            }
        }
        return Plan(hollows: hollows).compact(zoom: zoom)
    }

    /// The compaction's input from a layout, the way the map groups it: every hollow but the
    /// origin's holds its dispatcher and leaves (with `MapShelf.fillScale`), and each bare
    /// unchained pebble is a lone hollow of its own. `drawn` drops pebbles the map does not
    /// draw (a chain centred on itself has no session at its centre); nil keeps all.
    /// `headers`: each hollow's docked header extent (`Hollow.header`), by hollow id.
    /// `project`: a top-level group's project, by its id, for the territories (`Hollow.project`).
    public static func hollows(from layout: PebbleLayoutResult, drawn: Set<String>? = nil,
                               headers: [String: ClosedRange<Double>] = [:],
                               project: (String) -> String? = { _ in nil }) -> [Hollow] {
        let byId = Dictionary(layout.pebbles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var leavesByParent: [String: [PebblePlacement]] = [:]
        for p in layout.pebbles where !p.isGroup {
            leavesByParent[p.parent, default: []].append(p)
        }
        func chain(_ id: String) -> String {
            var id = id
            while let p = byId[id], p.parent != PebbleLayout.origin { id = p.parent }
            return id
        }
        func member(_ p: PebblePlacement, fill: Double) -> Member {
            Member(id: p.id, center: p.center, diameter: p.diameter, lead: p.diameter > PebbleLayout.pebble, fill: fill)
        }
        var out: [Hollow] = []
        out.reserveCapacity(layout.hollows.count + (leavesByParent[PebbleLayout.origin]?.count ?? 0))
        for h in layout.hollows where h.id != PebbleLayout.origin {
            var pebbles: [PebblePlacement] = []
            if let center = byId[h.id] { pebbles.append(center) }
            if let leaves = leavesByParent[h.id] {
                for p in leaves where p.id != h.id { pebbles.append(p) }
            }
            let fill = h.visible && h.size > 0
                ? MapShelf.fillScale(hollow: h.circle, members: pebbles.map { PebbleCircle(center: $0.center, radius: $0.diameter / 2) })
                : 1
            out.append(Hollow(id: h.id, circle: h.circle, chain: chain(h.id), pad: PebbleLayout.chainGround,
                              members: pebbles.filter { drawn?.contains($0.id) ?? true }.map { member($0, fill: fill) },
                              header: headers[h.id],
                              parent: byId[h.id].map(\.parent).flatMap { $0 == PebbleLayout.origin ? nil : $0 },
                              project: project(chain(h.id))))
        }
        // Pack bare solos together per project regardless of activity so starting work
        // never moves the map. Saved seats and dispatch relationships stay independent.
        var soloGroups: [String?: String] = [:]
        for p in leavesByParent[PebbleLayout.origin] ?? [] where drawn?.contains(p.id) ?? true {
            let key = project(p.id)
            let group = soloGroups[key] ?? p.id
            soloGroups[key] = group
            out.append(Hollow(id: p.id, circle: PebbleCircle(center: p.center, radius: p.diameter / 2), chain: group, pad: 0,
                              members: [member(p, fill: 1)], project: key))
        }
        return out
    }
}

extension MapCompaction {
    /// `layout` as `compact` places it at `freezeZoom`, in that zoom's world units (screen points
    /// over `freezeZoom`): the one geometry the map draws, hit-tests and docks chrome on at every
    /// camera zoom. `diameters` is each drawn pebble's on-screen diameter over `freezeZoom`.
    /// Seats nobody sits in and undrawn centres move with their hollow, and grounds take their
    /// compacted pad (`groundPad`).
    public static func layout(_ layout: PebbleLayoutResult, drawn: Set<String>? = nil,
                              headers: [String: ClosedRange<Double>] = [:]) -> (layout: PebbleLayoutResult, diameters: [String: Double]) {
        Self.layout(layout, hollows: hollows(from: layout, drawn: drawn, headers: headers))
    }

    /// Same as `layout(_:drawn:headers:)` using precomputed `hollows`.
    public static func layout(_ layout: PebbleLayoutResult, hollows input: [Hollow]) -> (layout: PebbleLayoutResult, diameters: [String: Double]) {
        Self.layout(layout, plan: Plan(hollows: input))
    }

    /// Same as `layout(_:hollows:)` using a precomputed `Plan`.
    public static func layout(_ layout: PebbleLayoutResult, plan: Plan) -> (layout: PebbleLayoutResult, diameters: [String: Double]) {
        let z = freezeZoom
        let input = plan.hollows
        let placed = plan.compact(zoom: z)
        var circle: [String: (from: PebbleCircle, to: PebbleCircle, lead: CGPoint)] = [:]
        circle.reserveCapacity(input.count)
        var center: [String: CGPoint] = [:], diameters: [String: Double] = [:]
        for (h, p) in zip(input, placed) {
            let c = CGPoint(x: p.center.x / z, y: p.center.y / z)
            circle[h.id] = (h.circle, PebbleCircle(center: c, radius: p.radius / z),
                            CGPoint(x: c.x + p.lead.x / z, y: c.y + p.lead.y / z))
            for s in p.seats {
                center[s.id] = CGPoint(x: c.x + s.offset.x / z, y: c.y + s.offset.y / z)
                diameters[s.id] = s.diameter / z
            }
        }
        // A point of hollow `id`: moved with its lead, its offset grown as the hollow grew.
        func carry(_ pt: CGPoint, in id: String) -> CGPoint {
            guard let (from, to, lead) = circle[id] else { return pt }
            let u = from.radius > 0 ? to.radius / from.radius : 1
            return CGPoint(x: lead.x + (pt.x - from.center.x) * u, y: lead.y + (pt.y - from.center.y) * u)
        }
        var out = layout
        for i in out.pebbles.indices {
            let p = out.pebbles[i]
            out.pebbles[i].center = center[p.id] ?? circle[p.id]?.lead ?? carry(p.center, in: p.parent)
        }
        for i in out.hollows.indices { if let c = circle[out.hollows[i].id] { out.hollows[i].circle = c.to } }
        let moved = circle.values
        for i in out.grounds.indices {
            out.grounds[i].hollows = out.grounds[i].hollows.map { c in moved.first { $0.from == c }?.to ?? c }
            out.grounds[i].pad = groundPad(out.grounds[i].pad, zoom: z) / z
        }
        for i in out.kept.indices { out.kept[i].center = carry(out.kept[i].center, in: out.kept[i].parent) }
        return (out, diameters)
    }
}
