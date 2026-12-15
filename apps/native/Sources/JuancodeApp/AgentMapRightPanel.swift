import JuancodeCore
import SwiftUI

// The map's right panel (juancode-l4im.41, .42, .46). Design: designs/pebbles-v2-fable.fig,
// frames 'PRs open', 'Designs open' and 'Assistant open'. One header with a tab per panel,
// the active one filled, so the owner switches panels in place; Tickets (juancode-l4im.45)
// has no frame and follows the PRs panel.

enum MapPanelTab: CaseIterable, Hashable {
    case prs, designs, assistant, tickets
}

/// The tab strip every right panel opens with: the panels, then esc and close.
struct AgentMapPanelTabs: View {
    let active: MapPanelTab
    let prs: Int
    var unseenDesigns: Int = 0
    let pick: (MapPanelTab) -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(MapPanelTab.allCases, id: \.self) { t in
                        let on = t == active
                        let badge = t == .designs && unseenDesigns > 0
                        Button { pick(t) } label: {
                            HStack(spacing: 5) {
                                if badge {
                                    Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                                }
                                Text(Self.title(t, prs: prs, unseenDesigns: unseenDesigns))
                                    .font(.system(size: 12, weight: on || badge ? .semibold : .regular))
                                    .lineLimit(1).fixedSize()
                                    .foregroundStyle(badge && !on ? Color.accentColor : (on ? AgentMapStyle.label : AgentMapStyle.labelDim))
                            }
                            .padding(.horizontal, 11).frame(height: 26)
                            .background(RoundedRectangle(cornerRadius: 6).fill(badge && !on ? Color.accentColor.opacity(0.12) : Color.white.opacity(on ? 0.1 : 0)))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(badge && !on ? Color.accentColor.opacity(0.35) : Color.white.opacity(on ? 0.12 : 0)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).clickCursor()
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            }
            HStack(spacing: 4) {
                Text("esc").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim).fixedSize()
                MapCloseButton(action: close).foregroundStyle(AgentMapStyle.labelDim).clickCursor()
                    .help("Close the panel (Esc)").accessibilityLabel("Close the panel")
            }
        }
        .padding(.horizontal, 12).frame(height: 52)
        .overlay(alignment: .bottom) { Rectangle().fill(AgentMapStyle.groundEdge).frame(height: 1) }
    }

    static func title(_ t: MapPanelTab, prs: Int, unseenDesigns: Int = 0) -> String {
        switch t {
        case .prs: "PRs \(prs)"
        case .designs: unseenDesigns > 0 ? "Designs \(unseenDesigns)" : "Designs"
        case .assistant: "Assistant"
        case .tickets: "Tickets"
        }
    }
}

/// The map's × button. A `.plain` button hit-tests only the glyph's opaque strokes, so a bare
/// `xmark` missed most clicks (juancode-map-designs-close); this one takes the whole square.
struct MapCloseButton: View {
    var glyph: CGFloat = 11
    var side: CGFloat = 26
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: glyph, weight: .semibold))
                .frame(width: side, height: side)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(hover ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hover = $0 }
    }
}

/// A scope chip as the right panels draw them: filled when on.
struct MapScopeChip: View {
    let title: String
    let on: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: on ? .semibold : .regular)).lineLimit(1)
                .foregroundStyle(on ? AgentMapStyle.label : AgentMapStyle.labelDim)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(on ? Color.white.opacity(0.14) : .clear))
                .overlay(Capsule().strokeBorder(Color.white.opacity(on ? 0.2 : 0.1)))
        }
        .buttonStyle(.plain).clickCursor()
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
