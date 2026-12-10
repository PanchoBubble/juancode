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
struct AgentWorkMotion<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    let working: Bool
    @ViewBuilder var content: (Double?) -> Content

    var body: some View {
        if working && !reduceMotion && scenePhase == .active {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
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
    var size: CGFloat = 10
    /// Yellow for sessions; My tasks draws its working tasks in blue (juancode-tcpa).
    var color: Color = SidebarStyle.working

    var body: some View {
        AgentWorkMotion(working: true) { phase in
            let line = size * 0.2
            ZStack {
                Circle().stroke(color.opacity(phase == nil ? 1 : 0.22), lineWidth: line)
                if let phase {
                    Circle()
                        .trim(from: 0, to: 110.0 / 360)
                        .stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                        .rotationEffect(.degrees(phase * 360 - 90))
                } else {
                    Circle().fill(color).frame(width: size * 0.4, height: size * 0.4)
                }
            }
            .padding(line / 2)
            .frame(width: size, height: size)
        }
        .accessibilityLabel("Working")
    }
}

/// The working halo around a session glyph (juancode-cd1v.8): the same arc as
/// `WorkingSpinner`, thinner, over a faint ring that stays as the still mark under
/// Reduce Motion or an inactive window (no centre dot: the glyph is there).
struct WorkingRing: View {
    var size: CGFloat = SidebarStyle.iconSize

    var body: some View {
        AgentWorkMotion(working: true) { phase in
            let line: CGFloat = 1.2
            ZStack {
                Circle().stroke(SidebarStyle.working.opacity(phase == nil ? 0.6 : 0.22), lineWidth: line)
                if let phase {
                    Circle()
                        .trim(from: 0, to: 110.0 / 360)
                        .stroke(SidebarStyle.working, style: StrokeStyle(lineWidth: line, lineCap: .round))
                        .rotationEffect(.degrees(phase * 360 - 90))
                }
            }
            .padding(line / 2)
            .frame(width: size, height: size)
        }
        .accessibilityHidden(true)
    }
}
