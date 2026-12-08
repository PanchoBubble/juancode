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
private struct AgentWorkMotion<Content: View>: View {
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
