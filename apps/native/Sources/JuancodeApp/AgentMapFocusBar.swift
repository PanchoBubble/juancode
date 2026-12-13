import JuancodeCore
import SwiftUI

/// The FOCUS breadcrumb under the top bar (designs/agents-at-work-v3-fable.fig, 'Chain Focus &
/// Highlight'): "FOCUS | juancode › Astra 6.3 › Epic › Fixes | 11 sessions · ●3 ◯1 | esc clears".
/// A crumb widens the lens to its level; × or Esc clears it. Needs you outside the lens has
/// its chip in the LIVE NOW strip above.
struct AgentMapFocusBar: View {
    let lens: MapFocusResolution
    let pick: (MapFocusScope) -> Void
    let clear: () -> Void

    var body: some View {
        let amber = AgentMapStyle.color(.working), orange = AgentMapStyle.color(.needsYou)
        let n = lens.sessions.count
        HStack(spacing: 10) {
            Text("FOCUS").font(.system(size: 10, weight: .bold)).tracking(0.8).foregroundStyle(AgentMapStyle.labelDim)
            divider
            HStack(spacing: 6) {
                ForEach(Array(lens.crumbs.enumerated()), id: \.offset) { i, crumb in
                    let last = i == lens.crumbs.count - 1
                    if i > 0 { Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(AgentMapStyle.labelDim) }
                    Button { if !last { pick(crumb.scope) } } label: {
                        Text(crumb.title).font(.system(size: 11.5, weight: last ? .semibold : .regular))
                            .foregroundStyle(last ? AgentMapStyle.label : AgentMapStyle.labelDim).lineLimit(1)
                    }
                    .buttonStyle(.plain).disabled(last).clickCursor()
                    .help(last ? "" : "Widen focus to \(crumb.title)")
                }
            }
            divider
            HStack(spacing: 5) {
                Text("\(n) session\(n == 1 ? "" : "s")").foregroundStyle(AgentMapStyle.label)
                if let w = lens.tally[.working], w > 0 {
                    Circle().fill(amber).frame(width: 6, height: 6)
                    Text("\(w)").foregroundStyle(amber)
                }
                if let a = lens.tally[.needsYou], a > 0 {
                    Circle().strokeBorder(orange, lineWidth: 2).frame(width: 6, height: 6)
                    Text("\(a)").foregroundStyle(orange)
                }
            }
            .font(.system(size: 11.5).monospacedDigit())
            divider
            Text("esc clears").font(.system(size: 10, design: .monospaced)).foregroundStyle(AgentMapStyle.labelDim)
            Button(action: clear) { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                .buttonStyle(.plain).foregroundStyle(AgentMapStyle.labelDim).clickCursor()
                .help("Clear focus").accessibilityLabel("Clear focus")
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color(red: 0.15, green: 0.15, blue: 0.16).opacity(0.96)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(AgentMapStyle.leadRing.opacity(0.18)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Focus")
    }

    private var divider: some View { Rectangle().fill(Color.white.opacity(0.12)).frame(width: 1, height: 14) }
}
