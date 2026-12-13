import SwiftUI

// Building blocks of the redesigned sidebar Projects list (designs/sidebar-projects.fig,
// frame "Projects · proposed"; juancode-v68m.3). Visuals only: the wiring tickets place them.
// The sidebar is a List, one row per line, so the rail and the chain card come as
// per-row segments that join up between adjacent rows.

/// The yellow "working right now" pill on a project header: spinner + count.
struct WorkingPill: View {
    let count: Int

    var body: some View {
        HStack(spacing: 3) {
            WorkingSpinner(size: 9)
            Text("\(count)")
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(SidebarStyle.working)
        }
        .padding(.horizontal, 5).padding(.vertical, 1)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(SidebarStyle.workingPill))
        .fixedSize()
        .help("\(count) session\(count == 1 ? "" : "s") working")
    }
}

/// Puts a row behind its project's rail: a 1 pt line `railIndent` in, the content
/// `railContentInset` past it. `top` adds the body's top padding (the first row under the header).
struct ProjectRail: ViewModifier {
    var top = false

    func body(content: Content) -> some View {
        content
            .padding(.leading, SidebarStyle.railIndent + 1 + SidebarStyle.railContentInset)
            .padding(.top, top ? SidebarStyle.railTopPad : 0)
            .background(alignment: .leading) {
                Rectangle().fill(SidebarStyle.rail).frame(width: 1)
                    .padding(.leading, SidebarStyle.railIndent)
            }
    }
}

extension View {
    func projectRail(top: Bool = false) -> some View { modifier(ProjectRail(top: top)) }
}

/// A whole project body in one container (outside a List): rail + content with the design's gap.
struct ProjectRailBody<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: SidebarStyle.railGap, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .projectRail(top: true)
    }
}

/// The hairline between one project and the next.
struct ProjectDivider: View {
    var body: some View {
        Rectangle().fill(SidebarStyle.projectDivider).frame(height: 1).accessibilityHidden(true)
    }
}

/// Which part of a chain card a row is: a card spans its header row and its member rows.
enum ChainCardPart {
    case whole, top, middle, bottom
}

/// A chain card's tint and 1 pt border for one segment: rounded at the ends it owns,
/// the border left open where it continues into the next row.
struct ChainCardSegment: ViewModifier {
    let part: ChainCardPart

    func body(content: Content) -> some View {
        let r = SidebarStyle.cornerRadius
        let topR: CGFloat = part == .whole || part == .top ? r : 0
        let bottomR: CGFloat = part == .whole || part == .bottom ? r : 0
        content
            // The card's bottom padding (design pb 4) belongs to its last segment.
            .padding(.bottom, part == .bottom ? 4 : 0)
            .background {
                UnevenRoundedRectangle(topLeadingRadius: topR, bottomLeadingRadius: bottomR,
                                       bottomTrailingRadius: bottomR, topTrailingRadius: topR,
                                       style: .continuous)
                    .fill(SidebarStyle.chainFill)
                CardEdge(part: part, radius: r).stroke(SidebarStyle.chainBorder, lineWidth: 1)
            }
    }
}

extension View {
    func chainCard(_ part: ChainCardPart) -> some View { modifier(ChainCardSegment(part: part)) }

    /// A nested chain's card inside its parent's (juancode-l4im.53): inset, wrapped in the
    /// parent card's `outer` segment. Nil leaves the row as it is.
    @ViewBuilder func nestedCard(_ outer: ChainCardPart?) -> some View {
        if let outer { padding(.horizontal, 5).chainCard(outer) } else { self }
    }
}

/// The border of one card segment: sides always, the top edge on `.top`/`.whole`, the bottom on `.bottom`/`.whole`.
private struct CardEdge: Shape {
    let part: ChainCardPart
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: 0.5, dy: 0.5)
        let closesTop = part == .whole || part == .top
        let closesBottom = part == .whole || part == .bottom
        if closesTop && closesBottom {
            return Path(roundedRect: r, cornerRadius: radius, style: .continuous)
        }
        var p = Path()
        let rad = min(radius, r.height / 2)
        if closesTop {
            p.move(to: CGPoint(x: r.minX, y: rect.maxY))
            p.addLine(to: CGPoint(x: r.minX, y: r.minY + rad))
            p.addQuadCurve(to: CGPoint(x: r.minX + rad, y: r.minY), control: CGPoint(x: r.minX, y: r.minY))
            p.addLine(to: CGPoint(x: r.maxX - rad, y: r.minY))
            p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY + rad), control: CGPoint(x: r.maxX, y: r.minY))
            p.addLine(to: CGPoint(x: r.maxX, y: rect.maxY))
        } else if closesBottom {
            p.move(to: CGPoint(x: r.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: r.minX, y: r.maxY - rad))
            p.addQuadCurve(to: CGPoint(x: r.minX + rad, y: r.maxY), control: CGPoint(x: r.minX, y: r.maxY))
            p.addLine(to: CGPoint(x: r.maxX - rad, y: r.maxY))
            p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.maxY - rad), control: CGPoint(x: r.maxX, y: r.maxY))
            p.addLine(to: CGPoint(x: r.maxX, y: rect.minY))
        } else {
            p.move(to: CGPoint(x: r.minX, y: rect.minY)); p.addLine(to: CGPoint(x: r.minX, y: rect.maxY))
            p.move(to: CGPoint(x: r.maxX, y: rect.minY)); p.addLine(to: CGPoint(x: r.maxX, y: rect.maxY))
        }
        return p
    }
}

/// A chain's thin progress bar: blue, green once every ticket is done.
struct ChainCardProgress: View {
    let done: Int
    let total: Int

    var body: some View {
        let frac = total > 0 ? CGFloat(min(done, total)) / CGFloat(total) : 0
        Capsule().fill(SidebarStyle.chainTrack)
            .frame(width: 28, height: 3)
            .overlay(alignment: .leading) {
                Capsule().fill(done >= total && total > 0 ? SidebarStyle.chainDone : SidebarStyle.chainBlue)
                    .frame(width: 28 * frac, height: 3)
            }
            .accessibilityHidden(true)
    }
}

/// A chain member's role tag (tests, impl, orch) in place of a "role ·" title prefix.
struct RoleChip: View {
    let role: String

    var body: some View {
        Text(role)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(SidebarStyle.roleChipText)
            .lineLimit(1)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 3, style: .continuous).fill(SidebarStyle.roleChipFill))
            .fixedSize()
    }
}

/// The dim ↳ in front of a member another member dispatched.
struct NestedElbow: View {
    var body: some View {
        Image(systemName: "arrow.turn.down.right")
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(SidebarStyle.elbow)
            .frame(width: 10, height: 10)
            .accessibilityHidden(true)
    }
}

extension View {
    /// A chain member's line: 22 pt, 16 pt in (22 when nested), 8 pt trailing.
    func chainMemberRow(nested: Bool = false) -> some View {
        padding(.leading, nested ? SidebarStyle.nestedMemberPadLeading : SidebarStyle.memberPadLeading)
            .padding(.trailing, 8)
            .frame(height: SidebarStyle.memberRowHeight)
    }
}

/// A row's context mark from 60%: a 10 pt ring that fills with the %, orange to 85, red above.
/// Shared by Assistant chats, chain members and session rows.
struct ContextRing: View {
    let pct: Int
    let live: Bool

    var body: some View {
        let color = SidebarStyle.contextColor(pct, live: live)
        ZStack {
            Circle().stroke(color.opacity(0.25), lineWidth: 1.6)
            Circle().trim(from: 0, to: CGFloat(min(pct, 100)) / 100)
                .stroke(color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 10, height: 10)
    }
}

/// "SESSIONS · N" over a project's loose sessions.
struct SessionsLabel: View {
    let count: Int

    var body: some View {
        Text("SESSIONS · \(count)")
            .font(.system(size: 9, weight: .semibold))
            .tracking(0.8)
            .foregroundStyle(SidebarStyle.sectionLabel)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The centred "N more" line that pages a project's loose sessions.
struct MoreRow: View {
    let count: Int
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text("\(count) more")
                .font(.system(size: 10))
                .foregroundStyle(SidebarStyle.waiting.opacity(hovering ? 1 : 0.9))
                .underline(hovering)
                .frame(maxWidth: .infinity)
                .frame(height: SidebarStyle.moreRowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .onHover { hovering = $0 }
        .help("Show \(count) more session\(count == 1 ? "" : "s")")
    }
}
