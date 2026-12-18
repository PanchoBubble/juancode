import SwiftUI

/// The Fable v3 warm work states the sidebar's Assistant rows and the Needs you panel share.
enum AgentMapAssistantPanel {
    static let working = AgentMapStyle.color(.working)
    static let needsYou = AgentMapStyle.color(.needsYou)

    /// Working (#E8C254) and Needs you (#F0965E) counts; nothing when both are zero.
    @ViewBuilder static func dots(working: Int, needsYou: Int) -> some View {
        HStack(spacing: 5) {
            if working > 0 { dot(working, Self.working, "working") }
            if needsYou > 0 { dot(needsYou, Self.needsYou, "need you") }
        }
    }

    private static func dot(_ n: Int, _ color: Color, _ what: String) -> some View {
        HStack(spacing: 2) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(n)").font(.system(size: 10, weight: .semibold).monospacedDigit()).foregroundStyle(color)
        }
        .help("\(n) \(what)")
    }
}
