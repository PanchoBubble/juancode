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
    /// Where a chain member's title starts: one elbow column (which eats `rowPadX`) past `titleInset`.
    static let memberTitleInset: CGFloat = titleInset + levelIndent - rowPadX + rowSpacing

    // Projects redesign (designs/sidebar-projects.fig "Projects · proposed"; juancode-v68m).
    static let projectHeaderHeight: CGFloat = 28
    static let idleProjectHeight: CGFloat = 26
    static let chainHeaderHeight: CGFloat = 26
    static let memberRowHeight: CGFloat = 22
    static let sessionRowHeight: CGFloat = 24
    static let moreRowHeight: CGFloat = 20
    /// The rail sits this far in from the header's leading edge; content starts `railContentInset` past it.
    static let railIndent: CGFloat = 12
    static let railContentInset: CGFloat = 8
    static let railTopPad: CGFloat = 6
    static let railGap: CGFloat = 6
    static let memberPadLeading: CGFloat = 16
    static let nestedMemberPadLeading: CGFloat = 22

    // Colours.
    static let surface = tone(0x141416, light: NSColor(calibratedWhite: 0.97, alpha: 1))
    /// The titlebar's icon buttons (sidebar-titlebar.fig "Titlebar · proposed"): glyph, hovered glyph, hover fill.
    static let titlebarGlyph = tone(0xA1A1A6, light: NSColor(calibratedWhite: 0.45, alpha: 1))
    static let titlebarGlyphHover = tone(0xF2F2F2, light: .labelColor)
    static let titlebarHover = tone(0x2A2A2D, light: NSColor(calibratedWhite: 0, alpha: 0.08))
    /// The 1pt line between the sidebar column and the content column.
    static let columnDivider = tone(0x232326, light: NSColor(calibratedWhite: 0, alpha: 0.1))
    static let headerOpen = tone(0x1C1C1E, light: NSColor(calibratedWhite: 0, alpha: 0.05))
    /// The selected row (sidebar-projects.fig "Session · selected"), with a semibold title.
    static let selection = tone(0x33264D, light: NSColor.controlAccentColor.withAlphaComponent(0.14))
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

    // Projects redesign colours (juancode-v68m).
    static let projectName = tone(0xF2F2F2, light: .labelColor)
    static let projectChevron = tone(0x8E8E93, light: NSColor(calibratedWhite: 0.45, alpha: 1))
    static let projectPlus = tone(0x6E6E73, light: NSColor(calibratedWhite: 0.5, alpha: 1))
    static let idleChevron = tone(0x48484A, light: NSColor(calibratedWhite: 0.7, alpha: 1))
    static let idleFolder = tone(0x6E6E73, light: NSColor(calibratedWhite: 0.55, alpha: 1))
    static let idleName = tone(0x8E8E93, light: NSColor(calibratedWhite: 0.45, alpha: 1))
    static let workingPill = tone(0x3A3210, light: NSColor(srgbRed: 1, green: 0.84, blue: 0.04, alpha: 0.18))
    static let rail = tone(0x2C2C2E, light: NSColor(calibratedWhite: 0, alpha: 0.1))
    static let projectDivider = tone(0x222224, light: NSColor(calibratedWhite: 0, alpha: 0.07))
    static let sectionLabel = tone(0x6E6E73, light: NSColor(calibratedWhite: 0.5, alpha: 1))
    /// Chains: light blue, never the Assistant's purple.
    static let chainBlue = hex(0x64D2FF)
    static let chainFill = chainBlue.opacity(0.08)
    static let chainBorder = chainBlue.opacity(0.2)
    static let chainTitle = tone(0xF2F2F2, light: .labelColor)
    static let chainTitleQuiet = tone(0xD1D9DE, light: NSColor(calibratedWhite: 0.25, alpha: 1))
    static let chainMeta = tone(0xA1B4BF, light: NSColor(calibratedWhite: 0.45, alpha: 1))
    static let chainTrack = tone(0x36586B, light: NSColor(srgbRed: 0.39, green: 0.82, blue: 1, alpha: 0.25))
    static let chainDone = hex(0x30D158)
    static let elbow = tone(0x6F8A99, light: NSColor(calibratedWhite: 0.55, alpha: 1))
    static let roleChipFill = tone(0x2A4757, light: NSColor(srgbRed: 0.39, green: 0.82, blue: 1, alpha: 0.2))
    static let roleChipText = tone(0x9FDDF7, light: NSColor(srgbRed: 0.1, green: 0.4, blue: 0.55, alpha: 1))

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
}

/// A project header's line (design A/H): folder (closed/open), name, the main checkout's branch,
/// the active count and, when wanted, "+". Layout only; `FolderHeader` owns the
/// state, popovers and menus around it.
struct ProjectHeaderBar<Badge: View>: View {
    let name: String
    var nameHelp: String = ""
    let branch: String?
    /// Running sessions in this project; nothing is drawn at 0.
    var activeCount = 0
    let collapsed: Bool
    var showsPlus = false
    var plusHelp = ""
    var toggle: () -> Void = {}
    var onPlus: () -> Void = {}
    /// Open sessions, drawn grey after the name. Passing it (or `idle`) selects the
    /// redesigned header (juancode-v68m); left nil, the header looks as before.
    var openCount: Int? = nil
    /// Sessions working right now: the yellow pill, hidden at 0 (redesign only).
    var workingCount = 0
    /// A project with no sessions: the dim, unfilled 26 pt row (redesign).
    var idle = false
    @ViewBuilder var badge: () -> Badge
    @State private var plusHovering = false

    var body: some View {
        if idle || openCount != nil { redesigned } else { legacy }
    }

    /// Design "Projects · proposed": chevron, folder, bold name, grey open count, yellow
    /// working pill, spacer, bare "+". Idle: chevron-right, closed folder, grey regular name.
    private var redesigned: some View {
        HStack(spacing: 7) {
            Button(action: toggle) {
                HStack(spacing: 7) {
                    Image(systemName: collapsed || idle ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(idle ? SidebarStyle.idleChevron : SidebarStyle.projectChevron)
                        .frame(width: 11, height: 11)
                    Image(systemName: collapsed || idle ? "folder" : "folder.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(idle ? SidebarStyle.idleFolder : SidebarStyle.projectName)
                        .frame(width: 13, height: 13)
                    Text(name)
                        .font(.system(size: 13, weight: idle ? .regular : .bold))
                        .foregroundStyle(idle ? SidebarStyle.idleName : SidebarStyle.projectName)
                        .lineLimit(1)
                        .help(nameHelp)
                        .layoutPriority(1)
                    if !idle, let openCount, openCount > 0 {
                        Text("\(openCount)")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(SidebarStyle.projectChevron)
                            .help("\(openCount) open session\(openCount == 1 ? "" : "s")")
                    }
                    if !idle, workingCount > 0 {
                        WorkingPill(count: workingCount)
                    }
                    if let branch { branchLabel(branch) }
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
                Button(action: onPlus) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(plusHovering ? SidebarStyle.textStrong : SidebarStyle.projectPlus)
                        .frame(width: 16, height: 16)
                        .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(plusHovering ? SidebarStyle.plusFill : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(plusHelp)
                .hintTarget(onPlus)
                .clickCursor()
                .onHover { plusHovering = $0 }
            }
        }
        .padding(.horizontal, 6)
        .frame(height: idle ? SidebarStyle.idleProjectHeight : SidebarStyle.projectHeaderHeight)
        .background(RoundedRectangle(cornerRadius: SidebarStyle.cornerRadius, style: .continuous)
            .fill(collapsed || idle ? Color.clear : SidebarStyle.headerOpen))
    }

    private func branchLabel(_ branch: String) -> some View {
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

    private var legacy: some View {
        HStack(spacing: SidebarStyle.headerSpacing) {
            Button(action: toggle) {
                HStack(spacing: SidebarStyle.headerSpacing) {
                    // The folder is the disclosure: outline closed, filled open.
                    Image(systemName: collapsed ? "folder" : "folder.fill")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(collapsed ? SidebarStyle.textDim : SidebarStyle.textStrong)
                        .frame(width: 20, height: 20)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(SidebarStyle.projectTile))
                    Text(name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(collapsed ? SidebarStyle.text : SidebarStyle.textStrong)
                        .lineLimit(1)
                        .help(nameHelp)
                        .layoutPriority(1)
                    if activeCount > 0 {
                        Text("\(activeCount)")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(SidebarStyle.textStrong)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(SidebarStyle.plusFill))
                            .help("\(activeCount) active session\(activeCount == 1 ? "" : "s")")
                    }
                    // The caller passes it only off the default branch.
                    if let branch { branchLabel(branch) }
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
                            .fill(plusHovering ? SidebarStyle.titlebarHover : SidebarStyle.plusFill))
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
