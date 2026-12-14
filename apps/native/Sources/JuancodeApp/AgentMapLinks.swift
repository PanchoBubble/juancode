import JuancodeCore
import JuancodeWire
import SwiftUI

// Map links (juancode-l4im.5): dispatch stems (both group hollows and
// leaf children), task handoffs, context successors and PR watches. Static curves stay on
// the field layer; animated directional flow pulses run on the ticking moving layer so an
// idle map still pauses cleanly and Reduce Motion disables looping particles.

extension AgentMapScene {
    /// A dispatch connector: from a dispatcher to a direct child (either a dispatched group
    /// hollow/pebble outside its rim, or a leaf child sitting inside its hollow), in world coordinates.
    struct Stem: Equatable {
        var fromId: String
        var toId: String
        var from: CGPoint
        /// The dispatcher pebble's radius; it scales with the pebbles, not the zoom.
        var fromRadius: Double
        /// `from` is the centre of the dispatcher's own hollow and `fromRadius` its rim: the stem
        /// leaves from the rim, so it never runs through the dispatcher's own children.
        var fromHollow = false
        var to: CGPoint
        var toRadius: Double
        /// `to` is a hollow's rim, which scales with the zoom like the hollow itself.
        var toHollow: Bool
        /// True for a dispatched sub-group outside the hollow, false for a leaf child inside it.
        var isGroup: Bool
        /// Project key for subtle accent tinting when multiple projects are shown.
        var project: String? = nil
        var crossProject = false
        var worldSized = false
    }

    /// `walls`: cell walls by hollow id; a group stem leaves and lands flush on them (spec §3.5).
    static func stems(_ layout: PebbleLayoutResult, sessions: [String: MapSession],
                      attribution: [String: String] = [:], walls: [String: OrganicPiece] = [:],
                      parents: [String: String]? = nil, diameters: [String: Double] = [:]) -> [Stem] {
        let byId = Dictionary(layout.pebbles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let hollows = Dictionary(layout.hollows.filter { $0.visible && $0.size > 0 }.map { ($0.id, $0.circle) },
                                 uniquingKeysWith: { a, _ in a })
        return layout.pebbles.compactMap { p in
            // Chains on the origin, and members under a chain centre with no pebble, hang off nobody.
            let parent = parents.map { $0[p.id] } ?? (p.parent.isEmpty ? nil : p.parent)
            guard let parent, let d = byId[parent],
                  let fromSession = sessions[d.id], let toSession = sessions[p.id] else { return nil }
            let project = attribution[toSession.id] ?? attribution[fromSession.id]
            if parents != nil {
                var stem = Stem(fromId: fromSession.id, toId: toSession.id,
                                from: d.center, fromRadius: (diameters[d.id] ?? d.diameter) / 2,
                                to: p.center, toRadius: (diameters[p.id] ?? p.diameter) / 2, toHollow: false,
                                isGroup: p.parent != d.id || p.isGroup, project: project)
                stem.worldSized = !diameters.isEmpty
                stem.crossProject = attribution[fromSession.id] != nil && attribution[toSession.id] != nil
                    && attribution[fromSession.id] != attribution[toSession.id]
                return stem
            }
            if p.isGroup {
                let own = hollows[d.id]
                var stem = hollows[p.id].map {
                    Stem(fromId: fromSession.id, toId: toSession.id,
                         from: d.center, fromRadius: d.diameter / 2,
                         to: $0.center, toRadius: $0.radius, toHollow: true,
                         isGroup: true, project: project)
                } ?? Stem(fromId: fromSession.id, toId: toSession.id,
                          from: d.center, fromRadius: d.diameter / 2,
                          to: p.center, toRadius: p.diameter / 2, toHollow: false,
                          isGroup: true, project: project)
                if let own { (stem.from, stem.fromRadius, stem.fromHollow) = (own.center, own.radius, true) }
                let ray = CGVector(dx: p.center.x - d.center.x, dy: p.center.y - d.center.y)
                if let hit = walls[d.id]?.trace(from: p.center, direction: CGVector(dx: -ray.dx, dy: -ray.dy)) {
                    (stem.from, stem.fromRadius, stem.fromHollow) = (hit, 0, true)
                }
                if let hit = walls[p.id]?.trace(from: d.center, direction: ray) {
                    (stem.to, stem.toRadius, stem.toHollow) = (hit, 0, true)
                }
                return stem
            }
            return Stem(fromId: fromSession.id, toId: toSession.id,
                        from: d.center, fromRadius: d.diameter / 2, fromHollow: false,
                        to: p.center, toRadius: p.diameter / 2, toHollow: false,
                        isGroup: false, project: project)
        }
    }

    /// How long a newly sent handoff's dot takes to travel, in ms.
    static let handoffTravel = 1600

    /// When the last dot of a handoff sent within the travel time lands; nil when none is
    /// travelling, so the canvas animates only until then.
    func handoffLanding(after now: Date) -> Date? {
        let ms = Int(now.timeIntervalSince1970 * 1000)
        return links.compactMap { l -> Int? in
            guard case let .handoff(h) = l.kind, h.isOpen, h.delivery == .sent,
                  (0..<Self.handoffTravel).contains(ms - h.updatedAt) else { return nil }
            return h.updatedAt + Self.handoffTravel
        }.max().map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }
}

/// Emphasis and directional pulse plan for every dispatch stem and handoff on the map.
/// Pure and deterministic so tests can verify upstream/downstream highlighting, flow
/// directions, idle pausing, and Reduce Motion directly.
struct LinkFlowPlan: Equatable {
    enum Direction: Equatable { case forward, reverse }
    enum Emphasis: Equatable { case normal, highlighted, dimmed }

    struct StemFlow: Equatable {
        var emphasis: Emphasis
        /// Directional travelling pulse along the stem; nil when idle or under Reduce Motion.
        var direction: Direction?
        var period: Double
        var pulses: Int
        /// Optional state colour for the pulse bead; nil uses neutral bright white.
        var state: MapState?
        /// Inside the focus lens: drawn in Fable's flowing amber (juancode-tsoj.5).
        var inLens = false
    }

    struct HandoffFlow: Equatable {
        var emphasis: Emphasis
        var continuous: Bool
        var period: Double
        var pulses: Int
    }

    var stems: [StemFlow]
    var handoffs: [String: HandoffFlow]
    var hasLoopingFlow: Bool

    private struct Edge: Hashable { let from: String; let to: String }

    static func build(scene: AgentMapScene, focusId: String?, chainFocus: Set<String>?,
                      recentlyFinished: Set<String>, animate: Bool) -> LinkFlowPlan {
        let byId = Dictionary(scene.pebbles.map { ($0.session.id, $0) }, uniquingKeysWith: { a, _ in a })
        var parentOf: [String: String] = [:]
        var childrenOf: [String: [String]] = [:]
        for st in scene.stems {
            parentOf[st.toId] = st.fromId
            childrenOf[st.fromId, default: []].append(st.toId)
        }

        var highlighted = Set<Edge>()
        if let focusId {
            // Upstream dispatcher chain.
            var cur = focusId
            var seenUp: Set<String> = [focusId]
            while let p = parentOf[cur], seenUp.insert(p).inserted {
                highlighted.insert(Edge(from: p, to: cur))
                cur = p
            }
            // Downstream dispatched children (full subtree).
            var queue = [focusId]
            var seenDown: Set<String> = [focusId]
            while !queue.isEmpty {
                let node = queue.removeFirst()
                for child in childrenOf[node] ?? [] where seenDown.insert(child).inserted {
                    highlighted.insert(Edge(from: node, to: child))
                    queue.append(child)
                }
            }
        }
        // The lens's own stems stay lit alongside a selection inside it.
        var lensEdges = Set<Edge>()
        if let chainFocus {
            for st in scene.stems where chainFocus.contains(st.fromId) && chainFocus.contains(st.toId) {
                lensEdges.insert(Edge(from: st.fromId, to: st.toId))
            }
        }
        if focusId == nil || chainFocus?.contains(focusId!) == true { highlighted.formUnion(lensEdges) }

        let hasFocus = focusId != nil || chainFocus != nil
        var anyLoop = false

        let stemFlows: [StemFlow] = scene.stems.map { st in
            let isHighlighted = highlighted.contains(Edge(from: st.fromId, to: st.toId))
            let inLens = lensEdges.contains(Edge(from: st.fromId, to: st.toId))
            // Outside the lens, pulses pause: focused work is the only motion.
            let paused = chainFocus != nil && !inLens && !isHighlighted
            let emphasis: Emphasis = isHighlighted ? .highlighted : (hasFocus ? .dimmed : .normal)
            let childState = byId[st.toId]?.session.status.state

            var dir: Direction?
            var period = 2.6
            var tint: MapState?
            switch childState {
            case .working:
                dir = .forward; period = 2.6; tint = .working
            case .starting:
                dir = .forward; period = 1.8; tint = .starting
            case .needsYou:
                dir = .reverse; period = 2.2; tint = .needsYou
            default:
                if recentlyFinished.contains(st.toId) {
                    dir = .reverse; period = 2.4; tint = .done
                }
            }

            if isHighlighted && dir == nil {
                // Highlighted incident links show clear directional flow even when the endpoint is idle/done.
                dir = childState == .done ? .reverse : .forward
                period = 2.2
                tint = childState == .done ? .done : nil
            }

            if paused { dir = nil }
            let pulses = dir == nil ? 0 : (isHighlighted ? 2 : 1)
            if !animate {
                return StemFlow(emphasis: emphasis, direction: nil, period: period, pulses: 0, state: tint, inLens: inLens)
            }
            if dir != nil { anyLoop = true }
            return StemFlow(emphasis: emphasis, direction: dir, period: period, pulses: pulses, state: tint, inLens: inLens)
        }

        var handoffFlows: [String: HandoffFlow] = [:]
        for l in scene.links {
            guard case let .handoff(h) = l.kind else { continue }
            let incident = focusId.map { l.from == $0 || l.to == $0 }
                ?? (chainFocus.map { $0.contains(l.from) && $0.contains(l.to) } ?? false)
            let emphasis: Emphasis = incident ? .highlighted : (hasFocus ? .dimmed : .normal)
            let continuous = animate && h.isOpen && (h.delivery == .sent || incident) && (chainFocus == nil || incident)
            let pulses = continuous ? (incident ? 2 : 1) : 0
            let period = incident ? 2.2 : 3.0
            if continuous { anyLoop = true }
            handoffFlows[h.id] = HandoffFlow(emphasis: emphasis, continuous: continuous, period: period, pulses: pulses)
        }

        return LinkFlowPlan(stems: stemFlows, handoffs: handoffFlows, hasLoopingFlow: anyLoop)
    }

    /// True when at least one looping flow intersects `visible`, so off-screen flows never wake the timeline.
    func hasVisibleLoopingFlow(scene: AgentMapScene, camera cam: AgentMapCamera, visible: CGRect) -> Bool {
        guard hasLoopingFlow else { return false }
        for (st, flow) in zip(scene.stems, stems) where flow.direction != nil && flow.pulses > 0 {
            let a = cam.toScreen(st.from), b = cam.toScreen(st.to)
            let box = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
                .insetBy(dx: -40, dy: -40)
            if visible.intersects(box) { return true }
        }
        guard !handoffs.isEmpty else { return false }
        let at = Dictionary(scene.pebbles.map { ($0.session.id, $0) }, uniquingKeysWith: { a, _ in a })
        for l in scene.links {
            guard case let .handoff(h) = l.kind, handoffs[h.id]?.continuous == true,
                  let pa = at[l.from], let pb = at[l.to] else { continue }
            let a = cam.toScreen(pa.center), b = cam.toScreen(pb.center)
            let box = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
                .insetBy(dx: -40, dy: -40)
            if visible.intersects(box) { return true }
        }
        return false
    }
}

extension AgentMapView {
    static let linkInk = Color.white.opacity(0.55)

    private struct ArcRoute {
        var path: Path
        var a: CGPoint
        var k: CGPoint
        var b: CGPoint

        func at(_ t: Double) -> CGPoint {
            let u = 1 - t
            return CGPoint(x: u * u * a.x + 2 * u * t * k.x + t * t * b.x,
                           y: u * u * a.y + 2 * u * t * k.y + t * t * b.y)
        }

        func tangent(_ t: Double) -> CGVector {
            let dx = 2 * (1 - t) * (k.x - a.x) + 2 * t * (b.x - k.x)
            let dy = 2 * (1 - t) * (k.y - a.y) + 2 * t * (b.y - k.y)
            let len = max(hypot(dx, dy), 0.001)
            return CGVector(dx: dx / len, dy: dy / len)
        }

        var bounds: CGRect {
            CGRect(x: min(a.x, k.x, b.x), y: min(a.y, k.y, b.y),
                   width: max(a.x, k.x, b.x) - min(a.x, k.x, b.x),
                   height: max(a.y, k.y, b.y) - min(a.y, k.y, b.y))
        }
    }

    /// A gentle arc from `a` to `b`; `bow` is the sideways bulge as a share of the length.
    private static func arc(_ a: CGPoint, _ b: CGPoint, bow: Double) -> ArcRoute {
        let dx = b.x - a.x, dy = b.y - a.y
        let k = CGPoint(x: (a.x + b.x) / 2 - dy * bow, y: (a.y + b.y) / 2 + dx * bow)
        var p = Path()
        p.move(to: a)
        p.addQuadCurve(to: b, control: k)
        return ArcRoute(path: p, a: a, k: k, b: b)
    }

    private static func dot(_ ctx: inout GraphicsContext, _ c: CGPoint, r: Double,
                            color: Color = .white.opacity(0.85), filled: Bool = true) {
        let rect = CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
        if filled {
            ctx.fill(Path(ellipseIn: rect), with: .color(color))
        } else {
            ctx.fill(Path(ellipseIn: rect), with: .color(AgentMapStyle.canvas))
            ctx.stroke(Path(ellipseIn: rect), with: .color(color), lineWidth: 1)
        }
    }

    /// A small directional chevron on a highlighted curve (stays readable under Reduce Motion).
    private static func chevron(_ ctx: inout GraphicsContext, on route: ArcRoute, at t: Double,
                                forward: Bool, size: Double, color: Color) {
        let p = route.at(t)
        let dir = route.tangent(t)
        let fx = forward ? dir.dx : -dir.dx
        let fy = forward ? dir.dy : -dir.dy
        let nx = -fy, ny = fx
        var path = Path()
        path.move(to: CGPoint(x: p.x - fx * size + nx * size * 0.72, y: p.y - fy * size + ny * size * 0.72))
        path.addLine(to: CGPoint(x: p.x + fx * size * 0.35, y: p.y + fy * size * 0.35))
        path.addLine(to: CGPoint(x: p.x - fx * size - nx * size * 0.72, y: p.y - fy * size - ny * size * 0.72))
        ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))
    }

    /// A soft glowing pulse bead with a short comet tail travelling along `route`.
    private static func drawPulse(_ ctx: inout GraphicsContext, on route: ArcRoute, at t: Double,
                                  forward: Bool, radius r: Double, color: Color, brightness: Double) {
        let edge = min(1.0, min(t, 1 - t) * 5.0)
        guard edge > 0.02 else { return }
        let step = forward ? -0.045 : 0.045
        // Short fading tail behind the bead.
        for (idx, alpha) in [(2, 0.22), (1, 0.45)] {
            let tt = t + step * Double(idx)
            guard tt > 0.01 && tt < 0.99 else { continue }
            let tr = r * (idx == 1 ? 0.78 : 0.54)
            let tp = route.at(tt)
            ctx.fill(Path(ellipseIn: CGRect(x: tp.x - tr, y: tp.y - tr, width: 2 * tr, height: 2 * tr)),
                     with: .color(color.opacity(alpha * edge * brightness)))
        }
        let head = route.at(t)
        let glowR = r * 2.2
        ctx.fill(Path(ellipseIn: CGRect(x: head.x - glowR, y: head.y - glowR, width: 2 * glowR, height: 2 * glowR)),
                 with: .color(color.opacity(0.24 * edge * brightness)))
        ctx.fill(Path(ellipseIn: CGRect(x: head.x - r, y: head.y - r, width: 2 * r, height: 2 * r)),
                 with: .color(color.opacity(0.95 * edge * brightness)))
        let coreR = r * 0.48
        ctx.fill(Path(ellipseIn: CGRect(x: head.x - coreR, y: head.y - coreR, width: 2 * coreR, height: 2 * coreR)),
                 with: .color(.white.opacity(0.85 * edge * brightness)))
    }

    /// `from` moved `by` toward `to`.
    private static func toward(_ from: CGPoint, _ to: CGPoint, by r: Double) -> CGPoint {
        let len = max(hypot(to.x - from.x, to.y - from.y), 0.001)
        return CGPoint(x: from.x + (to.x - from.x) / len * r, y: from.y + (to.y - from.y) / len * r)
    }

    private static func stemRoute(_ st: AgentMapScene.Stem, camera cam: AgentMapCamera) -> ArcRoute? {
        let s = st.worldSized ? cam.zoom : cam.pebbleScale
        let a = cam.toScreen(st.from), b = cam.toScreen(st.to)
        let pad = st.isGroup ? 0.0 : 2.0 * s
        let rFrom = st.fromHollow ? st.fromRadius * cam.zoom : st.fromRadius * s + pad
        let rTo = st.toHollow ? st.toRadius * cam.zoom : st.toRadius * s + pad
        let dist = hypot(b.x - a.x, b.y - a.y)
        guard dist > rFrom + rTo + 3 else { return nil }
        let start = toward(a, b, by: rFrom)
        let end = toward(b, a, by: rTo)
        return arc(start, end, bow: st.isGroup ? 0.06 : 0.11)
    }

    private static func handoffRoute(_ pa: AgentMapScene.Pebble, _ pb: AgentMapScene.Pebble,
                                     camera cam: AgentMapCamera) -> ArcRoute? {
        let s = cam.pebbleScale
        let a = cam.toScreen(pa.center), b = cam.toScreen(pb.center)
        let rA = pa.diameter * s / 2 + 3 * s
        let rB = pb.diameter * s / 2 + 3 * s
        guard hypot(b.x - a.x, b.y - a.y) > rA + rB + 4 else { return nil }
        return arc(toward(a, b, by: rA), toward(b, a, by: rB), bow: 0.15)
    }

    /// Deterministic per-link phase offset in 0..<1 so sibling pulses move organically.
    private static func phaseOffset(_ a: String, _ b: String) -> Double {
        var h: UInt64 = 14695981039346656037
        for byte in a.utf8 { h = (h ^ UInt64(byte)) &* 1099511628211 }
        h = (h ^ 0x3A) &* 1099511628211
        for byte in b.utf8 { h = (h ^ UInt64(byte)) &* 1099511628211 }
        return Double(h % 1000) / 1000.0
    }

    /// Static dispatch connectors (group stems + leaf children) and handoff arcs, drawn on the
    /// field layer over hollows and under pebbles.
    static func drawLinks(_ ctx: inout GraphicsContext, scene: AgentMapScene, camera cam: AgentMapCamera,
                          selected: String?, hovered: String? = nil, flowPlan: LinkFlowPlan,
                          animated: Bool = true, view: CGRect? = nil) {
        let s = cam.pebbleScale
        let focus = hovered ?? selected

        for (st, flow) in zip(scene.stems, flowPlan.stems) {
            guard let route = stemRoute(st, camera: cam) else { continue }
            if let view, !view.intersects(route.bounds.insetBy(dx: -12, dy: -12)) { continue }

            let baseColor: Color = {
                if flow.emphasis == .highlighted {
                    if let state = flow.state { return AgentMapStyle.color(state) }
                    if let project = st.project { return AgentMapStyle.project(project) }
                    return .white
                }
                if let project = st.project { return AgentMapStyle.project(project) }
                if let state = flow.state { return AgentMapStyle.color(state) }
                return .white
            }()

            let strokeOpacity: Double
            let lineWidth: Double
            switch flow.emphasis {
            case .highlighted:
                strokeOpacity = st.isGroup ? 0.85 : 0.78
                lineWidth = st.isGroup ? 1.7 : 1.4
            case .normal:
                let active = flow.state != nil
                strokeOpacity = st.isGroup ? (active ? 0.52 : 0.40) : (active ? 0.34 : 0.20)
                lineWidth = st.isGroup ? 1.1 : 0.95
            case .dimmed:
                strokeOpacity = st.isGroup ? 0.16 : 0.09
                lineWidth = st.isGroup ? 1.0 : 0.85
            }

            if flow.inLens, flow.emphasis == .highlighted {
                // Fable's flowing amber inside the lens: #E8C254 @ 0.69, 1.5 pt, dash [5, 4].
                ctx.stroke(route.path, with: .color(AgentMapStyle.color(.working).opacity(0.69)),
                           style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [5, 4]))
            } else {
                ctx.stroke(route.path, with: .color(baseColor.opacity(strokeOpacity)),
                           style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            }

            // Beads on every link read as noise at low zoom (juancode-m3mt.7): only the highlighted link keeps its end bead.
            if flow.emphasis == .highlighted {
                dot(&ctx, route.b, r: max(1.4, 2.8 * s), color: baseColor.opacity(0.95))
            }

            if flow.emphasis != .dimmed {
                chevron(&ctx, on: route, at: 0.56, forward: true,
                        size: max(3.5, 5.0 * s), color: baseColor.opacity(flow.emphasis == .highlighted ? 0.9 : 0.4))
            }
        }

        guard !flowPlan.handoffs.isEmpty else { return }
        let at = Dictionary(scene.pebbles.map { ($0.session.id, $0) }, uniquingKeysWith: { a, _ in a })
        for l in scene.links {
            guard case let .handoff(h) = l.kind, let pa = at[l.from], let pb = at[l.to] else { continue }
            // Closed handoffs are history: only for the selection/hover, faded.
            if !h.isOpen, focus != l.from, focus != l.to, selected != l.from, selected != l.to { continue }
            guard let route = handoffRoute(pa, pb, camera: cam) else { continue }
            if let view, !view.intersects(route.bounds.insetBy(dx: -12, dy: -12)) { continue }

            let hf = flowPlan.handoffs[h.id]
            let emphasis = hf?.emphasis ?? .normal
            var lctx = ctx
            if !h.isOpen {
                lctx.opacity = 0.3
            } else if emphasis == .dimmed {
                lctx.opacity = 0.28
            }
            let strokeColor: Color = emphasis == .highlighted ? .white.opacity(0.88) : linkInk
            let lineWidth: Double = emphasis == .highlighted ? 1.6 : 1.2
            lctx.stroke(route.path, with: .color(strokeColor), style: StrokeStyle(lineWidth: lineWidth, dash: [5, 4]))

            guard h.isOpen else { continue }
            if emphasis == .highlighted {
                chevron(&lctx, on: route, at: 0.56, forward: true, size: max(3.5, 5.0 * s), color: strokeColor)
            }
            // Unsent handoffs show an outlined resting dot; under Reduce Motion sent handoffs rest at midpoint.
            if emphasis == .highlighted, h.delivery != .sent || !animated {
                dot(&lctx, route.at(0.5), r: max(2, 3 * s), color: strokeColor, filled: h.delivery == .sent)
            }
        }
    }

    /// Animated directional flow pulses along active stems and open handoffs, drawn on the
    /// ticking moving layer so the static field layer stays paused while pulses run.
    static func drawLinkFlows(_ ctx: inout GraphicsContext, scene: AgentMapScene, camera cam: AgentMapCamera,
                              time: Double, flowPlan: LinkFlowPlan,
                              view: CGRect? = nil) {
        let s = cam.pebbleScale

        for (st, flow) in zip(scene.stems, flowPlan.stems) {
            guard let dir = flow.direction, flow.pulses > 0, flow.period > 0 else { continue }
            guard let route = stemRoute(st, camera: cam) else { continue }
            if let view, !view.intersects(route.bounds.insetBy(dx: -16, dy: -16)) { continue }

            let color: Color = flow.state.map(AgentMapStyle.color)
                ?? (st.project.map(AgentMapStyle.project) ?? .white)
            let brightness: Double = switch flow.emphasis {
            case .highlighted: 1.0
            case .normal: st.isGroup ? 0.85 : 0.72
            case .dimmed: 0.30
            }
            let r = max(1.6, (flow.emphasis == .highlighted ? 3.1 : (st.isGroup ? 2.5 : 2.1)) * s)
            let basePhase = phaseOffset(st.fromId, st.toId)

            for i in 0..<flow.pulses {
                let raw = (time / flow.period + basePhase + Double(i) / Double(flow.pulses))
                    .truncatingRemainder(dividingBy: 1)
                let p = raw < 0 ? raw + 1 : raw
                let t = dir == .forward ? p : 1 - p
                drawPulse(&ctx, on: route, at: t, forward: dir == .forward, radius: r, color: color, brightness: brightness)
            }
        }

        guard !flowPlan.handoffs.isEmpty else { return }
        let at = Dictionary(scene.pebbles.map { ($0.session.id, $0) }, uniquingKeysWith: { a, _ in a })
        let nowMs = Int(Date(timeIntervalSinceReferenceDate: time).timeIntervalSince1970 * 1000)
        for l in scene.links {
            guard case let .handoff(h) = l.kind, h.isOpen, let pa = at[l.from], let pb = at[l.to] else { continue }
            guard let route = handoffRoute(pa, pb, camera: cam) else { continue }
            if let view, !view.intersects(route.bounds.insetBy(dx: -16, dy: -16)) { continue }

            let hf = flowPlan.handoffs[h.id]
            let emphasis = hf?.emphasis ?? .normal
            let brightness = emphasis == .highlighted ? 1.0 : (emphasis == .dimmed ? 0.3 : 0.85)

            if h.delivery == .sent, case let age = nowMs - h.updatedAt,
               (0..<AgentMapScene.handoffTravel).contains(age) {
                let t = Double(age) / Double(AgentMapScene.handoffTravel)
                drawPulse(&ctx, on: route, at: t, forward: true, radius: max(2.2, 3.2 * s),
                          color: .white, brightness: brightness)
            } else if let hf, hf.continuous, hf.pulses > 0, hf.period > 0 {
                let basePhase = phaseOffset(l.from, l.to)
                let r = max(1.8, (emphasis == .highlighted ? 3.0 : 2.4) * s)
                for i in 0..<hf.pulses {
                    let raw = (time / hf.period + basePhase + Double(i) / Double(hf.pulses))
                        .truncatingRemainder(dividingBy: 1)
                    let p = raw < 0 ? raw + 1 : raw
                    drawPulse(&ctx, on: route, at: p, forward: true, radius: r, color: .white, brightness: brightness)
                }
            }
        }
    }

    /// A successor's docked shell: the session it took the seat from, with chevrons.
    static func dockedShell(_ ctx: inout GraphicsContext, on c: CGPoint, diameter d: Double, scale s: Double) {
        let shell = PebbleLayout.rim * s
        guard shell >= 7 else { return }
        let sc = shellCenter(on: c, diameter: d, shell: shell)
        PebbleArt.draw(&ctx, status: MapStatus(state: .exited, processGone: true), at: sc, diameter: shell)
        chevrons(&ctx, at: CGPoint(x: sc.x - shell * 0.15, y: c.y - d * 0.2), size: 13 * s)
    }

    /// Where a successor's docked shell sits beside a pebble at `c` of diameter `d`.
    static func shellCenter(on c: CGPoint, diameter d: Double, shell: Double) -> CGPoint {
        CGPoint(x: c.x - d / 2 - shell * 0.2, y: c.y + d * 0.24)
    }

    /// The bud of a handoff split `k` of the way (juancode-m3mt.26): it leaves the seat at full
    /// size and shrinks to the shell's spot. Nil where no docked shell would draw.
    static func splitBud(on c: CGPoint, diameter d: Double, scale s: Double, progress k: Double)
        -> (center: CGPoint, diameter: Double)? {
        let shell = PebbleLayout.rim * s
        guard shell >= 7 else { return nil }
        let end = shellCenter(on: c, diameter: d, shell: shell)
        return (CGPoint(x: c.x + (end.x - c.x) * k, y: c.y + (end.y - c.y) * k), d + (shell - d) * k)
    }

    /// One membrane around the seat and the bud: a smooth union of two discs, one blob while
    /// they overlap that necks and pinches apart as the bud leaves, fading as it lands. Built
    /// per frame for this one pebble only, while its split runs (two primitives, no cache).
    static func splitMembrane(_ ctx: inout GraphicsContext, on c: CGPoint, diameter d: Double, scale s: Double,
                              progress k: Double) {
        guard let bud = splitBud(on: c, diameter: d, scale: s, progress: k) else { return }
        let pad = 3 * s
        let sdf = OrganicSDF(primitives: [.disc(c, radius: d / 2 + pad), .disc(bud.center, radius: bud.diameter / 2 + pad)],
                             lambda: max(1.5, d * 0.14))
        let wall = OrganicContour.build(sdf, coarseStep: max(2, d / 8), epsilon: 0.4)
        guard let start = wall.start else { return }
        var path = Path()
        path.move(to: start)
        for q in wall.curves { path.addCurve(to: q.to, control1: q.control1, control2: q.control2) }
        path.closeSubpath()
        var g = ctx
        g.opacity *= 1 - k
        g.fill(path, with: .color(AgentMapStyle.hollow))
        g.stroke(path, with: .color(AgentMapStyle.cellEdge), lineWidth: 1)
    }

    /// The source budding off: its handoff-time look dims into the sleeping shell, chevrons last.
    static func splitBud(_ ctx: inout GraphicsContext, on c: CGPoint, diameter d: Double, scale s: Double, from: MapStatus,
                         provider: ProviderId, progress k: Double, marks: [ProviderId: GraphicsContext.ResolvedImage]) {
        guard let bud = splitBud(on: c, diameter: d, scale: s, progress: k) else { return }
        var old = ctx, shell = ctx
        old.opacity *= 1 - k
        shell.opacity *= k
        PebbleArt.draw(&old, status: from, provider: provider, at: bud.center, diameter: bud.diameter, marks: marks)
        PebbleArt.draw(&shell, status: MapStatus(state: .exited, processGone: true), at: bud.center, diameter: bud.diameter)
    }

    /// A vector "»" matching a `size` pt semibold glyph centred on `c`: no Text to resolve per frame (juancode-m3mt.28).
    static func chevrons(_ ctx: inout GraphicsContext, at c: CGPoint, size: Double) {
        // Measured against the SF semibold glyph: two slanted bars meeting at a point, sat at x-height.
        let w = size * 0.29, h = size * 0.205, t = size * 0.13, y = c.y + size * 0.11
        var p = Path()
        for x0 in [c.x - size * 0.12 - w / 2, c.x + size * 0.12 - w / 2] {
            p.addLines([CGPoint(x: x0, y: y - h), CGPoint(x: x0 + t, y: y - h), CGPoint(x: x0 + w, y: y),
                        CGPoint(x: x0 + t, y: y + h), CGPoint(x: x0, y: y + h), CGPoint(x: x0 + w - t, y: y)])
            p.closeSubpath()
        }
        ctx.fill(p, with: .color(AgentMapStyle.label))
    }

    /// From the watcher's ring to a PR chip.
    static let prChipGap = 44.0

    /// Dotted PR watch links, only while the watcher is selected: one chip per tracked PR.
    static func drawPrWatch(_ ctx: inout GraphicsContext, scene: AgentMapScene, camera cam: AgentMapCamera, selected: String?,
                            only: String? = nil) {
        guard let selected, let p = scene.pebbles.first(where: { $0.session.id == selected }) else { return }
        let prs = scene.links.compactMap { l -> Int? in
            guard l.from == selected, case let .prWatch(key, number) = l.kind, only == nil || key == only else { return nil }
            return number
        }
        guard !prs.isEmpty else { return }
        let c = cam.toScreen(p.center), r = p.diameter * cam.pebbleScale / 2 + 8
        for (i, n) in prs.enumerated() {
            let y = c.y + (Double(i) - Double(prs.count - 1) / 2) * 28
            let chip = CGRect(x: c.x + r + prChipGap, y: y - 11, width: 52, height: 22)
            var line = Path()
            line.move(to: toward(c, CGPoint(x: chip.minX, y: y), by: r))
            line.addLine(to: CGPoint(x: chip.minX - 4, y: y))
            ctx.stroke(line, with: .color(linkInk), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [0.1, 4]))
            // A picked PR's chip is a SwiftUI view with its title and x (`selectedPrChip`).
            if only != nil { continue }
            let shape = Path(roundedRect: chip, cornerRadius: 6)
            ctx.fill(shape, with: .color(AgentMapStyle.canvas))
            ctx.stroke(shape, with: .color(.white.opacity(0.45)), lineWidth: 1)
            ctx.draw(Text("#\(n)").font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundColor(AgentMapStyle.label), at: CGPoint(x: chip.midX, y: chip.midY))
        }
    }
}
