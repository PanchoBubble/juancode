import AppKit
import JuancodeCore
import SwiftUI

// v3 pebbles (designs/agents-at-work-v3-fable.fig, 'Provider + State Pebbles'): the session's
// own provider mark in warm off-white over a state-tinted dark core, with a ring whose FORM
// and colour both say the state (so it survives monochrome), and a bottom-right state badge.
// Below 16 pt the pebble falls back to a distinct state shape; leads keep their mark and wear
// a second neutral outer ring at every size.

/// One pebble's drawing, shared by the map, the tally, the panels and the Key.
@MainActor enum PebbleArt {
    /// Drawn sizes where the pebble gains its mark + ring + badge, then its full anatomy.
    static let markTier = 16.0, fullTier = 48.0

    /// Seconds per cycle of each looping state's motion.
    static let orbitPeriod = 2.4, haloPeriod = 3.0, ripplePeriod = 3.2, creepPeriod = 12.0, stallPeriod = 4.0

    /// Draws `status` as a pebble of `diameter` at `c`.
    /// - provider: the session's agent, whose mark sits in the core; nil draws the state glyph (tally, Key).
    /// - lead: a chain lead or dispatcher, which wears a second neutral outer ring.
    /// - time: seconds for the looping motion, nil for the still form (Reduce Motion, off-map icons).
    /// - phase: 0…1 offset so sibling pebbles do not move in lockstep.
    /// - shake: 0…1 through a failed pebble's one-shot entry shake.
    static func draw(_ ctx: inout GraphicsContext, status: MapStatus, provider: ProviderId? = nil, lead: Bool = false,
                     at center: CGPoint, diameter d: Double, time: Double? = nil, phase: Double = 0,
                     shake: Double? = nil, marks: [ProviderId: GraphicsContext.ResolvedImage] = [:]) {
        var c = center
        if let k = shake, status.state == .failed { c.x += sin(k * 6 * .pi) * (1 - k) * max(1.5, d * 0.08) }
        let state = status.state, color = AgentMapStyle.color(state), r = d / 2
        func circle(_ rr: Double) -> Path { Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: 2 * rr, height: 2 * rr)) }
        func cycle(_ period: Double) -> Double? { time.map { ($0 / period + phase).truncatingRemainder(dividingBy: 1) } }

        if lead {
            ctx.stroke(circle(r + max(2, d * 0.1)), with: .color(AgentMapStyle.leadRing.opacity(0.6)),
                       lineWidth: max(0.8, d * 0.025))
        }
        if d < markTier, !(lead && provider != nil) {
            dot(&ctx, state, at: c, radius: r)
            return
        }

        // Behind the core: the working halo breathes, needs you sends out two ripples.
        switch state {
        case .working:
            let breathe = cycle(haloPeriod).map { 0.5 - 0.5 * cos($0 * 2 * .pi) } ?? 0.5
            let opacity = d >= fullTier ? 0.09 + 0.07 * breathe : 0.09
            ctx.fill(circle(r * (1.18 + 0.1 * breathe)), with: .color(color.opacity(opacity)))
        case .needsYou:
            for (i, (opacity, width)) in [(0.52, 1.5), (0.22, 1.0)].enumerated() {
                if let p = cycle(ripplePeriod).map({ ($0 + 0.5 * Double(i)).truncatingRemainder(dividingBy: 1) }) {
                    ctx.stroke(circle(r * (1.05 + 0.55 * p)), with: .color(color.opacity(opacity * (1 - p))), lineWidth: width)
                } else {
                    ctx.stroke(circle(r * (1.2 + 0.2 * Double(i))), with: .color(color.opacity(opacity)), lineWidth: width)
                }
            }
        default: break
        }

        // The core: dark, tinted by its state; an exited pebble is only an outline.
        if state != .exited {
            ctx.fill(circle(r), with: .color(state == .needsYou ? AgentMapStyle.needsCore : AgentMapStyle.core))
            ctx.fill(circle(r), with: .color(color.opacity(0.149)))
        }

        ring(&ctx, state, at: c, radius: r, color: color, cycle: cycle)

        // The mark: the provider's own icon, more than half the disc, dimmed when at rest.
        let markOpacity = state == .exited ? 0.4 : state == .idle ? 0.55 : status.processGone ? 0.6 : 1
        if let provider, let resolved = marks[provider] ?? resolveMark(ctx, provider) {
            var mark = ctx
            mark.opacity *= markOpacity
            let m = d * 0.56
            mark.draw(resolved, in: CGRect(x: c.x - m / 2, y: c.y - m / 2, width: m, height: m))
        } else {
            glyph(&ctx, status, at: c, size: d * 0.42, color: color.opacity(markOpacity))
        }

        // The badge, bottom right, outlined in the canvas ink so it lifts off the ring.
        if provider != nil, d >= markTier {
            let b = max(3.5, d * 0.17), bc = CGPoint(x: c.x + r * 0.7, y: c.y + r * 0.7)
            func disc(_ rr: Double) -> Path { Path(ellipseIn: CGRect(x: bc.x - rr, y: bc.y - rr, width: 2 * rr, height: 2 * rr)) }
            ctx.fill(disc(b + 1.5), with: .color(AgentMapStyle.badgeInk))
            ctx.fill(disc(b), with: .color(state == .exited ? color.opacity(0.6) : color))
            glyph(&ctx, status, at: bc, size: b * 1.3, color: AgentMapStyle.badgeInk)
        }
    }

    /// Every provider's mark resolved once, for a frame that draws many pebbles (juancode-m3mt.28).
    static func resolveMarks(_ ctx: GraphicsContext) -> [ProviderId: GraphicsContext.ResolvedImage] {
        Dictionary(uniqueKeysWithValues: ProviderId.allCases.compactMap { p in resolveMark(ctx, p).map { (p, $0) } })
    }

    private static func resolveMark(_ ctx: GraphicsContext, _ provider: ProviderId) -> GraphicsContext.ResolvedImage? {
        guard let image = ProviderIcon.templateImage(for: provider) else { return nil }
        var resolved = ctx.resolve(Image(nsImage: image).renderingMode(.template).interpolation(.high))
        resolved.shading = .color(AgentMapStyle.providerInk)
        return resolved
    }

    /// Each state's ring form: orbiting arc, thick ring, thin ring, creeping dashes, opposed
    /// pulsing arcs, broken dashes, full thin ring, dotted outline. Still forms when `cycle` is nil.
    private static func ring(_ ctx: inout GraphicsContext, _ state: MapState, at c: CGPoint, radius r: Double,
                             color: Color, cycle: (Double) -> Double?) {
        let d = 2 * r
        func circle(_ rr: Double) -> Path { Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: 2 * rr, height: 2 * rr)) }
        func arc(_ rr: Double, mid: Double, span: Double) -> Path {
            var p = Path()
            p.addArc(center: c, radius: rr, startAngle: .radians(mid - span / 2), endAngle: .radians(mid + span / 2), clockwise: false)
            return p
        }
        func dashes(_ rr: Double, count: Double, on: Double) -> [CGFloat] {
            let seg = 2 * .pi * rr / count
            return [seg * on, seg * (1 - on)]
        }
        let top = -Double.pi / 2
        switch state {
        case .working:
            let w = max(1, d * 0.07), rr = r - w / 2
            ctx.stroke(circle(rr), with: .color(color.opacity(0.278)), lineWidth: w)
            let a = top + (cycle(orbitPeriod) ?? 0) * 2 * .pi  // parked at 12 o'clock when still
            ctx.stroke(arc(rr, mid: a, span: .pi * 0.55), with: .color(color), style: StrokeStyle(lineWidth: w, lineCap: .round))
        case .needsYou:
            let w = max(1.5, d * 0.1)
            ctx.stroke(circle(r - w / 2), with: .color(color), lineWidth: w)
        case .idle:
            let w = max(0.8, d * 0.035)
            ctx.stroke(circle(r - w / 2), with: .color(color.opacity(0.8)), lineWidth: w)
        case .starting:
            let w = max(1, d * 0.06), rr = r - w / 2
            let creep = (cycle(creepPeriod) ?? 0) * 2 * .pi * rr
            ctx.stroke(circle(rr), with: .color(color),
                       style: StrokeStyle(lineWidth: w, lineCap: .round, dash: dashes(rr, count: 12, on: 0.5), dashPhase: -creep))
        case .stalled:
            let w = max(1.2, d * 0.08), rr = r - w / 2
            let pulse = cycle(stallPeriod).map { 0.7 + 0.3 * cos($0 * 2 * .pi) } ?? 1
            for mid in [top, top + .pi] {
                ctx.stroke(arc(rr, mid: mid, span: .pi * 0.6), with: .color(color.opacity(pulse)),
                           style: StrokeStyle(lineWidth: w, lineCap: .round))
            }
        case .failed:
            let w = max(1.2, d * 0.07), rr = r - w / 2
            ctx.stroke(circle(rr), with: .color(color), style: StrokeStyle(lineWidth: w, dash: dashes(rr, count: 7, on: 0.72)))
        case .done:
            let w = max(0.8, d * 0.04)
            ctx.stroke(circle(r - w / 2), with: .color(color), lineWidth: w)
        case .exited:
            let w = max(0.8, d * 0.03)
            ctx.stroke(circle(r - w / 2), with: .color(color.opacity(0.55)),
                       style: StrokeStyle(lineWidth: w, lineCap: .round, dash: [0.1, w * 2.6]))
        }
    }

    /// The crowded fallback under 16 pt: one distinct shape per state, still.
    static func dot(_ ctx: inout GraphicsContext, _ state: MapState, at c: CGPoint, radius r: Double) {
        let color = AgentMapStyle.color(state)
        func circle(_ rr: Double) -> Path { Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: 2 * rr, height: 2 * rr)) }
        let w = max(1, r * 0.28)
        switch state {
        case .working: ctx.fill(circle(r), with: .color(color))
        case .needsYou:
            ctx.stroke(circle(r - w / 2), with: .color(color), lineWidth: w)
            ctx.fill(circle(r * 0.35), with: .color(color))
        case .idle: ctx.stroke(circle(r - 0.6), with: .color(color), lineWidth: 1.2)
        case .starting:
            let rr = r - w / 2, seg = 2 * .pi * rr / 6
            ctx.stroke(circle(rr), with: .color(color), style: StrokeStyle(lineWidth: w, dash: [seg * 0.55, seg * 0.45]))
        case .stalled:
            ctx.fill(Path(roundedRect: CGRect(x: c.x - r * 0.9, y: c.y - r * 0.35, width: r * 1.8, height: r * 0.7),
                          cornerRadius: r * 0.2), with: .color(color))
        case .failed:
            var p = Path()
            p.addLines([CGPoint(x: c.x, y: c.y - r), CGPoint(x: c.x + r, y: c.y), CGPoint(x: c.x, y: c.y + r), CGPoint(x: c.x - r, y: c.y)])
            p.closeSubpath()
            ctx.fill(p, with: .color(color))
        case .done: ctx.fill(circle(r * 0.5), with: .color(color))
        case .exited:
            ctx.stroke(circle(r - 0.6), with: .color(color.opacity(0.6)),
                       style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [0.1, 2.4]))
        }
    }

    static func glyph(_ ctx: inout GraphicsContext, _ status: MapStatus, at c: CGPoint, size g: Double, color: Color) {
        func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: c.x + x * g, y: c.y + y * g) }
        func poly(_ pts: [(Double, Double)]) -> Path {
            var p = Path()
            p.addLines(pts.map { pt($0.0, $0.1) })
            p.closeSubpath()
            return p
        }
        let line = max(1, g * 0.16)
        let stroke = StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round)
        switch status.state {
        case .working:
            ctx.fill(poly([(0.12, -0.55), (-0.34, 0.08), (-0.02, 0.08), (-0.12, 0.55), (0.34, -0.1), (0.02, -0.1)]),
                     with: .color(color))
        case .starting:
            ctx.fill(poly([(-0.26, -0.42), (0.42, 0), (-0.26, 0.42)]), with: .color(color))
        case .needsYou where status.terminal:
            var p = Path()
            p.addLines([pt(-0.4, -0.28), pt(-0.1, 0), pt(-0.4, 0.28)])
            p.move(to: pt(0.02, 0.32)); p.addLine(to: pt(0.4, 0.32))
            ctx.stroke(p, with: .color(color), style: stroke)
        case .needsYou:
            var p = Path()
            p.move(to: pt(-0.26, -0.2))
            p.addCurve(to: pt(0.28, -0.22), control1: pt(-0.24, -0.58), control2: pt(0.28, -0.6))
            p.addCurve(to: pt(0, 0.16), control1: pt(0.28, 0.02), control2: pt(0, -0.02))
            ctx.stroke(p, with: .color(color), style: stroke)
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - line * 0.65, y: pt(0, 0.42).y - line * 0.65,
                                            width: line * 1.3, height: line * 1.3)), with: .color(color))
        case .stalled:
            for x in [-0.26, 0.1] {
                ctx.fill(Path(roundedRect: CGRect(x: c.x + x * g, y: c.y - 0.4 * g, width: 0.16 * g, height: 0.8 * g),
                              cornerRadius: 0.04 * g), with: .color(color))
            }
        case .failed:
            var p = Path()
            p.move(to: pt(-0.32, -0.32)); p.addLine(to: pt(0.32, 0.32))
            p.move(to: pt(0.32, -0.32)); p.addLine(to: pt(-0.32, 0.32))
            ctx.stroke(p, with: .color(color), style: stroke)
        case .done:
            var p = Path()
            p.addLines([pt(-0.4, 0.02), pt(-0.12, 0.3), pt(0.42, -0.3)])
            ctx.stroke(p, with: .color(color), style: stroke)
        case .idle:
            var p = Path()
            p.move(to: pt(-0.36, 0)); p.addLine(to: pt(0.36, 0))
            ctx.stroke(p, with: .color(color), style: stroke)
        case .exited:
            // A box with an arrow leaving it.
            let thin = StrokeStyle(lineWidth: max(0.8, g * 0.11), lineCap: .round, lineJoin: .round)
            var p = Path()
            p.addLines([pt(0.05, -0.42), pt(-0.42, -0.42), pt(-0.42, 0.42), pt(0.05, 0.42)])
            p.move(to: pt(-0.12, 0)); p.addLine(to: pt(0.46, 0))
            p.move(to: pt(0.26, -0.2)); p.addLine(to: pt(0.46, 0)); p.addLine(to: pt(0.26, 0.2))
            ctx.stroke(p, with: .color(color), style: thin)
        }
    }

    /// The neutral fork badge a dispatcher carries on its rim; colour stays the state's.
    static func forkBadge(_ ctx: inout GraphicsContext, on c: CGPoint, diameter d: Double) {
        let r = max(4, d * 0.17)
        let b = CGPoint(x: c.x, y: c.y - d / 2 - r * 0.25)
        ctx.fill(Path(ellipseIn: CGRect(x: b.x - r - 1, y: b.y - r - 1, width: 2 * r + 2, height: 2 * r + 2)),
                 with: .color(AgentMapStyle.canvas))
        ctx.fill(Path(ellipseIn: CGRect(x: b.x - r, y: b.y - r, width: 2 * r, height: 2 * r)), with: .color(AgentMapStyle.badge))
        var y = Path()
        y.move(to: CGPoint(x: b.x - r * 0.45, y: b.y - r * 0.45)); y.addLine(to: CGPoint(x: b.x, y: b.y))
        y.addLine(to: CGPoint(x: b.x + r * 0.45, y: b.y - r * 0.45))
        y.move(to: CGPoint(x: b.x, y: b.y)); y.addLine(to: CGPoint(x: b.x, y: b.y + r * 0.5))
        ctx.stroke(y, with: .color(.white.opacity(0.85)), style: StrokeStyle(lineWidth: max(0.8, r * 0.22), lineCap: .round))
    }
}

/// The Key: every state's shape and colour together, as a pebble and as its crowded dot.
struct AgentMapPebbleKey: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Shape + colour together").font(.system(size: 11, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
            ForEach(MapState.allCases, id: \.self) { s in
                HStack(spacing: 10) {
                    Canvas { ctx, size in
                        PebbleArt.draw(&ctx, status: MapStatus(state: s, processGone: s == .exited), provider: .claude,
                                       at: CGPoint(x: size.width / 2, y: size.height / 2), diameter: 26)
                    }
                    .frame(width: 34, height: 34)
                    Canvas { ctx, size in
                        PebbleArt.dot(&ctx, s, at: CGPoint(x: size.width / 2, y: size.height / 2), radius: 5)
                    }
                    .frame(width: 14, height: 14)
                    Text(AgentMapStyle.name(s)).font(.system(size: 11.5)).foregroundStyle(AgentMapStyle.label)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(AgentMapStyle.name(s)): \(Self.form(s))")
            }
        }
        .padding(12)
        .background(AgentMapStyle.canvas)
    }

    static func form(_ s: MapState) -> String {
        switch s {
        case .working: "orbiting arc"
        case .needsYou: "thick ring with ripples"
        case .idle: "thin still ring"
        case .starting: "creeping dashed ring"
        case .stalled: "two pulsing arcs"
        case .failed: "broken dashed ring"
        case .done: "full thin ring with a check"
        case .exited: "dotted outline"
        }
    }
}
