import AppKit
import SwiftUI

/// Gently breathe the provider logo while working, without changing row layout.
struct AgentWorkPulse: ViewModifier {
    let working: Bool

    func body(content: Content) -> some View {
        AgentWorkMotion(working: working) { phase in
            content.scaleEffect(phase.map { 1 + 0.08 * sin($0 * 2 * .pi) } ?? 1)
        }
    }
}

/// Drive motion with time rather than implicit animation transactions from the
/// surrounding List. Idle, inactive and Reduce Motion rows schedule no frames.
/// 10 fps: what is left here are slow opacity/scale breaths (the pending-CI ring),
/// and each frame re-runs the body on main; the spinners use `SpinningArc` instead.
struct AgentWorkMotion<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    let working: Bool
    @ViewBuilder var content: (Double?) -> Content

    var body: some View {
        if working && !reduceMotion && scenePhase == .active {
            TimelineView(.animation(minimumInterval: 1.0 / 10)) { context in
                content(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2) / 1.2)
            }
        } else {
            content(nil)
        }
    }
}

/// The working mark (juancode-cjfb, docs/design/chains "Status marks"): a yellow
/// 110° arc orbiting a faint ring, one turn per 1.2 s on the shared clock so every
/// spinner points the same way. Reduce Motion or an inactive window: a still ring
/// with a centre dot, which no other state draws.
struct WorkingSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    var size: CGFloat = 10
    /// Yellow for sessions; My tasks draws its working tasks in blue (juancode-tcpa).
    var color: Color = SidebarStyle.working

    var body: some View {
        let line = size * 0.2
        let moving = !reduceMotion && scenePhase == .active
        ZStack {
            Circle().stroke(color.opacity(moving ? 0.22 : 1), lineWidth: line)
            if moving {
                SpinningArc(color: color, lineWidth: line)
            } else {
                Circle().fill(color).frame(width: size * 0.4, height: size * 0.4)
            }
        }
        .padding(line / 2)
        .frame(width: size, height: size)
        .accessibilityLabel("Working")
    }
}

/// The working halo around a session glyph (juancode-cd1v.8): the same arc as
/// `WorkingSpinner`, thinner, over a faint ring that stays as the still mark under
/// Reduce Motion or an inactive window (no centre dot: the glyph is there).
struct WorkingRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    var size: CGFloat = SidebarStyle.iconSize

    var body: some View {
        let line: CGFloat = 1.2
        let moving = !reduceMotion && scenePhase == .active
        ZStack {
            Circle().stroke(SidebarStyle.working.opacity(moving ? 0.22 : 0.6), lineWidth: line)
            if moving { SpinningArc(color: SidebarStyle.working, lineWidth: line) }
        }
        .padding(line / 2)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The spinners' 110° arc, turned by a Core Animation rotation the render server runs:
/// no SwiftUI body or display-list update per frame. A 30 fps `TimelineView` per
/// working row held ~15% of the main thread and dropped sidebar scroll frames
/// (juancode-kelq.2). The arc is centred on the frame's inscribed circle.
private struct SpinningArc: NSViewRepresentable {
    var color: Color
    var lineWidth: CGFloat

    func makeNSView(context: Context) -> SpinningArcView { SpinningArcView() }

    func updateNSView(_ view: SpinningArcView, context: Context) {
        view.color = NSColor(color)
        view.lineWidth = lineWidth
    }
}

final class SpinningArcView: NSView {
    private static let period: CFTimeInterval = 1.2
    private let arc = CAShapeLayer()

    var color: NSColor = .systemYellow { didSet { applyColor() } }
    var lineWidth: CGFloat = 1 { didSet { if lineWidth != oldValue { needsLayout = true } } }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        arc.fillColor = nil
        arc.lineCap = .round
        layer?.addSublayer(arc)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.frame = bounds
        arc.lineWidth = lineWidth
        let r = min(bounds.width, bounds.height) / 2
        // Layer space is y-up: start at 12 o'clock and sweep 110° clockwise.
        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: bounds.midX, y: bounds.midY), radius: r,
                    startAngle: .pi / 2, endAngle: .pi / 2 - 110 * .pi / 180, clockwise: true)
        arc.path = path
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, arc.animation(forKey: "spin") == nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = -2 * Double.pi // clockwise in y-up layer space
        spin.duration = Self.period
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        // The shared clock: every arc's phase is media time mod the period.
        spin.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: Self.period)
        arc.add(spin, forKey: "spin")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    private func applyColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance { arc.strokeColor = color.cgColor }
    }
}
