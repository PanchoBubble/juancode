import SwiftUI
import JuancodeCore

/// A chain's row in a project (docs/design/chains, option B): chevron, a grey link
/// glyph, the name and tickets done/total. Its kept sessions hang under it, so they
/// carry no chain tag. Folded, it shows one status mark for the chain: the most
/// urgent state of those sessions (waiting, then working, then idle), with how many
/// are in it when more than one. The chevron folds; the rest of the row opens the chain.
struct SidebarChainRow: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    let members: [SessionMeta]
    let open: Bool
    let toggle: () -> Void
    /// Set in the Pinned section, where chains from every project meet.
    var project: String? = nil
    @State private var hovering = false

    private var mark: (ChainMark, Int) { model.chainMark(members) }

    var body: some View {
        let progress = chainPanelRow(chain, live: model.rightPanelLive).progress
        HStack(spacing: 6) {
            Button(action: toggle) {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(hovering ? SidebarStyle.text : SidebarStyle.textFaint)
                    .frame(width: SidebarStyle.iconSize, height: SidebarStyle.iconSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hintTarget(toggle)
            .pointerCursor()
            .help(open ? "Fold \(chain.name)" : "Show the sessions in \(chain.name)")
            Button { model.openChain(slug: chain.slug) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "link")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(mark.0.tint ?? SidebarStyle.textDim)
                    Text(chain.name)
                        // Medium grey (design A): a label for a group, not a thing you open.
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(hovering ? SidebarStyle.text : SidebarStyle.textDim)
                        .lineLimit(1).truncationMode(.tail)
                        .layoutPriority(1)
                    if let project {
                        Text(project)
                            .font(.system(size: 11))
                            .foregroundStyle(SidebarStyle.textFaint)
                            .lineLimit(1).truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                    if !open { statusMark }
                    if progress.total > 0 {
                        Text("\(progress.done)/\(progress.total)")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(SidebarStyle.textDim)
                            // Never cut off ("34/…"): at least the context column, wider if needed.
                            .frame(minWidth: SidebarStyle.contextWidth, alignment: .trailing)
                            .fixedSize()
                            .help(progress.caption)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .help("Chain \(chain.name) — click to open it")
        }
        .padding(.horizontal, SidebarStyle.rowPadX)
        .frame(height: SidebarStyle.rowHeight)
        .background(RoundedRectangle(cornerRadius: SidebarStyle.cornerRadius)
            .fill(hovering ? SidebarStyle.hover : .clear))
        .padding(.horizontal, SidebarStyle.margin)
        .onHover { hovering = $0 }
        .contextMenu {
            Button(chain.pinnedAt == nil ? "Pin" : "Unpin") {
                Task { await model.setChainPinned(chain.slug, chain.pinnedAt == nil) }
            }
        }
    }

    @ViewBuilder private var statusMark: some View {
        let (mark, count) = mark
        HStack(spacing: 4) {
            Group {
                switch mark {
                case .working: WorkingSpinner()
                case .waiting: Circle().fill(SidebarStyle.waiting).frame(width: SidebarStyle.dotSize, height: SidebarStyle.dotSize)
                case .idle: Circle().fill(SidebarStyle.textFaint).frame(width: SidebarStyle.dotSize, height: SidebarStyle.dotSize)
                }
            }
            .frame(width: SidebarStyle.statusSlot, height: SidebarStyle.statusSlot)
            if count > 1 {
                Text("\(count)").font(.system(size: 10).monospacedDigit()).foregroundStyle(SidebarStyle.textDim)
            }
        }
        .help(mark == .waiting ? "\(count) waiting for you" : mark == .working ? "\(count) working" : "Nothing running")
    }
}

/// A chain's most urgent state (waiting, then working, then idle). Tints its link glyph
/// and its members' elbows (design E1, juancode-4gvt).
enum ChainMark {
    case waiting, working, idle

    /// nil when idle: the caller keeps its own grey.
    var tint: Color? {
        switch self {
        case .waiting: SidebarStyle.waiting
        case .working: SidebarStyle.working
        case .idle: nil
        }
    }
}

extension AppModel {
    /// The chain's mark and how many live members share it.
    func chainMark(_ members: [SessionMeta]) -> (ChainMark, Int) {
        let live = members.filter { isLive($0.id) }
        let waiting = live.filter { activity($0.id) == .waitingInput }.count
        if waiting > 0 { return (.waiting, waiting) }
        let working = live.filter { activity($0.id) == .busy }.count
        if working > 0 { return (.working, working) }
        return (.idle, 0)
    }
}
