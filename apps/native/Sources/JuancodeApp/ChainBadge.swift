import SwiftUI
import JuancodeCore

/// The chain an item is in. In lists (tracked PRs, beads, Linear tickets) it is a
/// quiet grey tag (`tag` / `compact`); the sidebar groups sessions under a chain row
/// instead. The coloured pill is for the chain views, where it labels the graph.
/// Clicking it opens the chain's graph.
///
/// The pill's color comes from `ChainPalette`. A closed chain draws grey: it keeps
/// its members, but is no longer what you are working on.
struct ChainBadge: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    /// The item this badge labels. Opening the badge always shows the graph.
    var member: ChainMemberRef? = nil
    /// A list row's quiet tag (docs/design/chains, option A): grey link glyph and
    /// 10 pt name, no fill and no hue, capped in width so the row's title keeps its room.
    var tag = false
    /// Just a grey link glyph, for rows with no room for the name.
    var compact = false
    /// Run before the chain opens, for a surface that has to get out of the way
    /// (a popover that would otherwise sit on top of the chain view).
    var willOpen: (() -> Void)? = nil
    /// False where the badge only labels the chain already open (the strip).
    var opens = true
    /// Point size of the slug; the glyph follows it.
    var size: CGFloat = 9
    /// Sessions running in the chain, drawn after the name ("brief · 3").
    var count: Int? = nil
    /// The labelled member's loop role, drawn after the name ("brief · implementer").
    var role: String? = nil
    /// Replaces opening the chain graph (a session row's tag jumps to its chat).
    var onOpen: (() -> Void)? = nil

    var body: some View {
        if opens {
            Button {
                willOpen?()
                if let onOpen { onOpen() } else { model.openChain(slug: chain.slug) }
            } label: {
                label
            }
            .buttonStyle(.plain)
            .clickCursor()
        } else {
            label
        }
    }

    @ViewBuilder private var label: some View {
        if tag {
            HStack(spacing: 3) {
                Image(systemName: "link").font(.system(size: 8, weight: .semibold))
                Text(chain.name + (count.map { " · \($0)" } ?? ""))
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(SidebarStyle.textDim)
            .frame(maxWidth: 76, alignment: .leading)
            .help(help)
        } else if compact {
            Image(systemName: "link")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(SidebarStyle.textDim)
                .help(help)
        } else {
            HStack(spacing: size / 3) {
                Image(systemName: "link").font(.system(size: size - 1, weight: .semibold))
                    .foregroundStyle(glyph)
                Text(chain.name + (count.map { " · \($0)" } ?? "") + (role.map { " · \($0)" } ?? "")).font(.system(size: size, weight: .semibold)).lineLimit(1)
            }
            .padding(.horizontal, size * 0.55).padding(.vertical, size / 9)
            .background(Capsule().fill(fill))
            .foregroundStyle(tint)
            .help(help)
        }
    }

    private var tint: Color {
        chain.isActive ? Self.color(for: chain.slug) : .secondary
    }

    private var accent: Color {
        chain.isActive ? Self.accentColor(for: chain.slug) : .secondary
    }

    /// Two-tone: the main hue fading into the accent, so chains sharing a main hue
    /// still look different at a glance.
    private var fill: LinearGradient {
        LinearGradient(colors: [tint.opacity(0.22), accent.opacity(0.22)],
                       startPoint: .leading, endPoint: .trailing)
    }

    /// The pill's link glyph in both hues.
    private var glyph: LinearGradient {
        LinearGradient(colors: [tint, accent], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var help: String {
        let what = chain.isActive ? "Chain \(chain.name)" : "Chain \(chain.name) (closed)"
        return opens ? what + " — click to open it" : what
    }

    /// The slug's color, resolved per appearance so it follows a theme switch live.
    static func color(for slug: String) -> Color {
        adaptive { ChainPalette.tone(for: slug, dark: $0) }
    }

    static func accentColor(for slug: String) -> Color {
        adaptive { ChainPalette.accentTone(for: slug, dark: $0) }
    }

    private static func adaptive(_ tone: (Bool) -> ChainPalette.Tone) -> Color {
        func ns(_ dark: Bool) -> NSColor {
            let t = tone(dark)
            return NSColor(calibratedHue: t.hue, saturation: t.saturation,
                           brightness: t.brightness, alpha: 1)
        }
        return Color(nsColor: .appAdaptive(light: ns(false), dark: ns(true)))
    }
}
