import JuancodeCore
import JuancodeWire
import SwiftUI

// Map links (juancode-l4im.5): dispatch stems, task handoffs, context successors and PR
// watches, all neutral so anything coloured is a session. None of them moves a pebble: a
// successor already sits in its predecessor's seat (MapSession.seatKey) and a handoff is
// only a route between two seats. Design: 'Dispatch and handoff', 'Lead handover',
// 'States and motion' in designs/pebbles-v2-fable.fig.

extension AgentMapScene {
    /// A dispatch stem: from a dispatcher's pebble to the rim of a group it dispatched
    /// (or to the group's pebble when it has no leaf hollow), in world coordinates.
    struct Stem {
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
    }

    static func stems(_ layout: PebbleLayoutResult) -> [Stem] {
        let byId = Dictionary(layout.pebbles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let hollows = Dictionary(layout.hollows.filter { $0.visible && $0.size > 0 }.map { ($0.id, $0.circle) },
                                 uniquingKeysWith: { a, _ in a })
        return layout.pebbles.compactMap { g in
            // Chains on the origin, and groups under a chain centre with no pebble, hang off nobody.
            guard g.isGroup, g.parent != PebbleLayout.origin, let d = byId[g.parent] else { return nil }
            let own = hollows[d.id]
            var stem = hollows[g.id].map { Stem(from: d.center, fromRadius: d.diameter / 2, to: $0.center, toRadius: $0.radius, toHollow: true) }
                ?? Stem(from: d.center, fromRadius: d.diameter / 2, to: g.center, toRadius: g.diameter / 2, toHollow: false)
            if let own { (stem.from, stem.fromRadius, stem.fromHollow) = (own.center, own.radius, true) }
            return stem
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

extension AgentMapView {
    private static let linkInk = Color.white.opacity(0.55)

    /// A gentle arc from `a` to `b`; `bow` is the sideways bulge as a share of the length.
    private static func arc(_ a: CGPoint, _ b: CGPoint, bow: Double) -> (path: Path, at: (Double) -> CGPoint) {
        let dx = b.x - a.x, dy = b.y - a.y
        let k = CGPoint(x: (a.x + b.x) / 2 - dy * bow, y: (a.y + b.y) / 2 + dx * bow)
        var p = Path()
        p.move(to: a)
        p.addQuadCurve(to: b, control: k)
        return (p, { t in
            let u = 1 - t
            return CGPoint(x: u * u * a.x + 2 * u * t * k.x + t * t * b.x, y: u * u * a.y + 2 * u * t * k.y + t * t * b.y)
        })
    }

    private static func dot(_ ctx: inout GraphicsContext, _ c: CGPoint, r: Double, filled: Bool = true) {
        let rect = CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
        if filled {
            ctx.fill(Path(ellipseIn: rect), with: .color(.white.opacity(0.85)))
        } else {
            ctx.fill(Path(ellipseIn: rect), with: .color(AgentMapStyle.canvas))
            ctx.stroke(Path(ellipseIn: rect), with: .color(.white.opacity(0.7)), lineWidth: 1)
        }
    }

    /// `from` moved `by` toward `to`.
    private static func toward(_ from: CGPoint, _ to: CGPoint, by r: Double) -> CGPoint {
        let len = max(hypot(to.x - from.x, to.y - from.y), 0.001)
        return CGPoint(x: from.x + (to.x - from.x) / len * r, y: from.y + (to.y - from.y) / len * r)
    }

    /// Dispatch stems and task handoffs, over the hollows and under the pebbles.
    static func drawLinks(_ ctx: inout GraphicsContext, scene: AgentMapScene, camera cam: AgentMapCamera,
                          time: Double?, selected: String?) {
        let s = cam.pebbleScale
        for st in scene.stems {
            let a = cam.toScreen(st.from), b = cam.toScreen(st.to)
            let start = toward(a, b, by: st.fromHollow ? st.fromRadius * cam.zoom : st.fromRadius * s)
            let end = toward(b, a, by: st.toHollow ? st.toRadius * cam.zoom : st.toRadius * s)
            guard hypot(end.x - start.x, end.y - start.y) > 4 else { continue }
            ctx.stroke(arc(start, end, bow: 0.06).path, with: .color(linkInk), lineWidth: 1)
            dot(&ctx, end, r: max(1.5, 2.5 * s))
        }

        let at = Dictionary(scene.pebbles.map { ($0.session.id, $0) }, uniquingKeysWith: { a, _ in a })
        let nowMs = time.map { Int(Date(timeIntervalSinceReferenceDate: $0).timeIntervalSince1970 * 1000) }
        for l in scene.links {
            guard case let .handoff(h) = l.kind, let pa = at[l.from], let pb = at[l.to] else { continue }
            // Closed handoffs are history: only for the selection, faded.
            if !h.isOpen, selected != l.from, selected != l.to { continue }
            let a = cam.toScreen(pa.center), b = cam.toScreen(pb.center)
            let start = toward(a, b, by: pa.diameter * s / 2 + 3), end = toward(b, a, by: pb.diameter * s / 2 + 3)
            guard hypot(end.x - start.x, end.y - start.y) > 6 else { continue }
            var lctx = ctx
            if !h.isOpen { lctx.opacity = 0.3 }
            let route = arc(start, end, bow: 0.15)
            lctx.stroke(route.path, with: .color(linkInk), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
            guard h.isOpen else { continue }
            // The dot travels once on send, then rests mid-route; unsent stays outlined.
            var t = 0.5
            if h.delivery == .sent, let nowMs, case let age = nowMs - h.updatedAt,
               (0..<AgentMapScene.handoffTravel).contains(age) {
                t = Double(age) / Double(AgentMapScene.handoffTravel)
            }
            dot(&lctx, route.at(t), r: max(2, 3 * s), filled: h.delivery == .sent)
        }
    }

    /// A successor's docked shell: the session it took the seat from, with chevrons.
    static func dockedShell(_ ctx: inout GraphicsContext, on c: CGPoint, diameter d: Double, scale s: Double) {
        let shell = PebbleLayout.rim * s
        guard shell >= 7 else { return }
        let sc = CGPoint(x: c.x - d / 2 - shell * 0.2, y: c.y + d * 0.24)
        PebbleArt.draw(&ctx, status: MapStatus(state: .exited, processGone: true), at: sc, diameter: shell, pulse: nil)
        ctx.draw(Text("»").font(.system(size: 13 * s, weight: .semibold)).foregroundColor(AgentMapStyle.label),
                 at: CGPoint(x: sc.x - shell * 0.15, y: c.y - d * 0.2), anchor: .center)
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
