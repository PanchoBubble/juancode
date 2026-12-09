import AppKit
import JuancodeCore
import SwiftUI

/// The sidebar's metrics and colours, taken from the approved OpenPencil frame
/// ("assistant" › "4 · Needs you panel (sidebar)", columns A–H; juancode-42ku).
/// Dark values are the frame's fills; light values are the nearest system greys.
enum SidebarStyle {
    // Metrics (pt).
    static let margin: CGFloat = 12          // column padding: row fills start here
    static let rowPadX: CGFloat = 2          // inside a row's fill
    static let rowHeight: CGFloat = 26
    static let headerHeight: CGFloat = 25
    static let rowGap: CGFloat = 1           // between rows
    static let rowSpacing: CGFloat = 7       // between a row's parts
    static let headerSpacing: CGFloat = 6
    static let iconSize: CGFloat = 16
    static let levelIndent: CGFloat = 14     // one chain-elbow column per level
    static let dotSize: CGFloat = 6
    /// The status column: wide enough for `WorkingSpinner`, the dot centred in it.
    static let statusSlot: CGFloat = 10
    static let contextWidth: CGFloat = 28
    static let cornerRadius: CGFloat = 6
    /// Opened fold rows past this many scroll inside a capped box with a filter field
    /// (design F): a project's idle and done sessions, the Assistant's older chats.
    static let foldCap = 8
    /// In a capped box, each opened section (IDLE, DONE) scrolls past this many rows.
    static let foldSectionCap = 5
    /// Settings key and default for the per-project floor of rows (design B·2).
    static let floorKey = "sidebar.floor"
    static let defaultFloor = 3
    /// Where a row's title starts: titles, the fold line and group labels share it.
    static let titleInset: CGFloat = margin + rowPadX + iconSize + rowSpacing

    // Colours.
    static let surface = tone(0x141416, light: NSColor(calibratedWhite: 0.97, alpha: 1))
    static let headerOpen = tone(0x1C1C1E, light: NSColor(calibratedWhite: 0, alpha: 0.05))
    static let selection = tone(0x1E2433, light: NSColor.controlAccentColor.withAlphaComponent(0.14))
    static let hover = Color.appHairline(0.05)
    static let plusFill = tone(0x2C2C2E, light: NSColor(calibratedWhite: 0, alpha: 0.08))
    /// The folder tile before a project name (design E1), so projects read as a different kind of row.
    static let projectTile = tone(0x2A2D35, light: NSColor(calibratedWhite: 0, alpha: 0.07))
    static let textStrong = tone(0xF2F2F7, light: .labelColor)
    static let text = tone(0xAEAEB2, light: NSColor(calibratedWhite: 0.25, alpha: 1))
    static let textDim = tone(0x8E8E93, light: NSColor(calibratedWhite: 0.45, alpha: 1))
    static let textFaint = tone(0x636366, light: NSColor(calibratedWhite: 0.6, alpha: 1))
    static let idleDot = tone(0x3A3A3C, light: NSColor(calibratedWhite: 0.78, alpha: 1))
    // Yellow, drawn as `WorkingSpinner`: a still green dot read as "online" (juancode-cjfb).
    static let working = hex(0xFFD60A)
    static let waiting = hex(0x4C8DFF)
    /// A live idle session's glyph, and an exited one's (design "3 · Glyph shows status").
    static let glyphIdle = tone(0xA1A1AA, light: NSColor(calibratedWhite: 0.45, alpha: 1))
    static let glyphStopped = tone(0x5A5A62, light: NSColor(calibratedWhite: 0.7, alpha: 1))
    static let warn = hex(0xFF9F0A)
    static let danger = hex(0xFF453A)
    static let uncommitted = hex(0xFFD60A)

    /// Context % colour: grey under 60, orange to 85, red above; dimmer when not live.
    static func contextColor(_ pct: Int, live: Bool) -> Color {
        pct > 85 ? danger : pct >= 60 ? warn : live ? text : textFaint
    }

    private static func hex(_ v: Int) -> Color { Color(nsColor: ns(v)) }

    private static func ns(_ v: Int) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    private static func tone(_ dark: Int, light: NSColor) -> Color {
        Color(nsColor: .appAdaptive(light: light, dark: ns(dark)))
    }
}

/// The provider mark as the design draws it: a 16 pt rounded tile in the brand
/// colour with the glyph knocked out in white (Codex: white tile, black glyph).
struct ProviderTile: View {
    let provider: ProviderId

    private var colors: (tile: Color, glyph: Color) {
        switch provider {
        case .codex, .cursor: (SidebarStyle.textStrong, .black)
        case .opencode: (SidebarStyle.idleDot, SidebarStyle.textStrong)
        default: (provider.brandColor, .white)
        }
    }

    var body: some View {
        ProviderIcon(provider: provider, size: 10, tint: colors.glyph)
            .frame(width: SidebarStyle.iconSize, height: SidebarStyle.iconSize)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(colors.tile))
    }
}

/// A session row's icon (design "3 · Glyph shows status"): the bare provider glyph,
/// tinted by state: yellow inside a spinning ring while working (a still ring under Reduce Motion), blue
/// waiting, grey idle, dimmer grey stopped. `size` is 14 in rows, 11 in folded-chain
/// strips. It sits in a square slot of `SidebarStyle.iconSize` so titles line up.
struct SessionGlyph: View {
    let provider: ProviderId
    let live: Bool
    let activity: SessionActivity?
    var activating = false
    var size: CGFloat = 14
    var help: String? = nil

    private var working: Bool { live && activity == .busy }

    private var tint: Color { Self.tint(live: live, activity: activity) }

    /// The state colour, also used by a folded chain's glyph strip.
    static func tint(live: Bool, activity: SessionActivity?) -> Color {
        guard live else { return SidebarStyle.glyphStopped }
        switch activity {
        case .busy: return SidebarStyle.working
        case .waitingInput: return SidebarStyle.waiting
        case .idle, .none: return SidebarStyle.glyphIdle
        }
    }

    var body: some View {
        Group {
            if activating {
                ProgressView().progressViewStyle(.circular).controlSize(.small).scaleEffect(0.5)
            } else {
                // Working: the glyph steps inside a spinning ring instead of pulsing, so a
                // row runs one timeline, not two. The slot never changes size.
                ProviderIcon(provider: provider, size: working ? size * 0.72 : size, tint: tint, help: help)
                    .overlay { if working { WorkingRing(size: SidebarStyle.iconSize).fixedSize() } }
            }
        }
        .frame(width: SidebarStyle.iconSize, height: SidebarStyle.iconSize)
    }
}

/// The tree guide in front of a nested row (design G, option 3): one 14 pt column per
/// level, always grey (colour belongs to sessions). `continues[l]` says whether level l+1 has a later
/// sibling, which draws its line on through this row; the last level is the elbow.
struct ChainElbows: View {
    let continues: [Bool]
    let color: Color

    var body: some View {
        HStack(spacing: 0) {
            ForEach(continues.indices, id: \.self) { level in
                let last = level == continues.count - 1
                let goesOn = continues[level]
                Canvas { ctx, size in
                    let x = size.width / 2, mid = size.height / 2
                    var p = Path()
                    if last || goesOn {
                        p.move(to: CGPoint(x: x, y: 0))
                        p.addLine(to: CGPoint(x: x, y: goesOn ? size.height : mid))
                    }
                    if last {
                        p.move(to: CGPoint(x: x, y: mid))
                        p.addLine(to: CGPoint(x: size.width, y: mid))
                    }
                    ctx.stroke(p, with: .color(color.opacity(0.7)), lineWidth: 1.2)
                }
                .frame(width: SidebarStyle.levelIndent, height: SidebarStyle.rowHeight)
            }
        }
        .accessibilityHidden(true)
    }

    /// For each nested row of `rows` (in display order), whether each of its levels
    /// continues below it: a level does when the next row at that depth or shallower
    /// is at exactly that depth.
    static func guides(_ rows: [String], depth: [String: Int]) -> [String: [Bool]] {
        var out: [String: [Bool]] = [:]
        for (i, id) in rows.enumerated() {
            let d = depth[id] ?? 0
            guard d > 0 else { continue }
            out[id] = (1...d).map { level in
                rows[(i + 1)...].first { (depth[$0] ?? 0) <= level }.map { (depth[$0] ?? 0) == level } ?? false
            }
        }
        return out
    }
}

/// A project header's line (design A/H): chevron, name, the main checkout's branch,
/// the active count and, when wanted, "+". Layout only; `FolderHeader` owns the
/// state, popovers and menus around it.
struct ProjectHeaderBar<Badge: View>: View {
    let name: String
    var nameHelp: String = ""
    let branch: String?
    let collapsed: Bool
    var showsPlus = false
    var plusHelp = ""
    var toggle: () -> Void = {}
    var onPlus: () -> Void = {}
    @ViewBuilder var badge: () -> Badge
    @State private var plusHovering = false

    var body: some View {
        HStack(spacing: SidebarStyle.headerSpacing) {
            Button(action: toggle) {
                HStack(spacing: SidebarStyle.headerSpacing) {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(SidebarStyle.textFaint)
                        .frame(width: 8)
                    Image(systemName: "folder")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SidebarStyle.textDim)
                        .frame(width: 20, height: 20)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(SidebarStyle.projectTile))
                    Text(name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(collapsed ? SidebarStyle.text : SidebarStyle.textStrong)
                        .lineLimit(1)
                        .help(nameHelp)
                        .layoutPriority(1)
                    // The caller passes it only off the default branch.
                    if let branch {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 9))
                                .foregroundStyle(SidebarStyle.textFaint)
                            Text(branch)
                                .font(.system(size: 11))
                                .foregroundStyle(SidebarStyle.textDim)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .help("Current branch on the main checkout")
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .hintTarget(toggle)
            .pointerCursor()
            badge()
            if showsPlus {
                // A popover (opened by the owner), not a native Menu, so each agent
                // option is a real SwiftUI button with a reliable first click.
                Button(action: onPlus) {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(SidebarStyle.textStrong)
                        .frame(width: 18, height: 18)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(plusHovering ? SidebarStyle.selection : SidebarStyle.plusFill))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(plusHelp)
                .hintTarget(onPlus)
                .clickCursor()
                .onHover { plusHovering = $0 }
            }
        }
        .padding(.horizontal, SidebarStyle.rowPadX)
        .frame(height: SidebarStyle.headerHeight)
        .background(RoundedRectangle(cornerRadius: SidebarStyle.cornerRadius, style: .continuous)
            .fill(collapsed ? Color.clear : SidebarStyle.headerOpen))
    }
}
