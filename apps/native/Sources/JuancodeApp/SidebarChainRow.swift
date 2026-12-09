import SwiftUI
import JuancodeCore

/// A chain's row in a project (design 3): chevron, a grey link glyph, the name in
/// medium grey and tickets done/total. The row has no status of its own: open, its
/// members show it; folded, it shows an 11 pt glyph per running member in its state
/// colour, and a bold title over a waiting one. A click anywhere folds or opens it
/// (juancode-dq1p); the context menu opens the chain view.
struct SidebarChainRow: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    /// The chain row's fold, bold and strip (`ChainFold.fold`).
    let node: ChainFold.Node<SessionMeta>
    let toggle: () -> Void
    /// Set in the Pinned section, where chains from every project meet.
    var project: String? = nil
    @State private var hovering = false

    private var open: Bool {
        if case .folded = node.fold { return false }
        return true
    }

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
            .help(node.fold == .forced ? "Held open: a member is selected" : open ? "Fold \(chain.name)" : "Show the sessions in \(chain.name)")
            // Not `.disabled` when held open: that would grey the name.
            Button { if node.fold != .forced { toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "link")
                        .font(.system(size: 10, weight: .semibold))
                        // Never coloured: colour in the sidebar belongs to sessions.
                        .foregroundStyle(SidebarStyle.textDim)
                    Text(chain.name)
                        // Medium grey: a label for a group; bold like a waiting row when
                        // folded over a waiting member, so it still pulls the eye.
                        .font(.system(size: 12, weight: node.bold ? .semibold : .medium))
                        .foregroundStyle(hovering || node.bold ? SidebarStyle.text : SidebarStyle.textDim)
                        .lineLimit(1).truncationMode(.tail)
                        .layoutPriority(1)
                    if let project {
                        Text(project)
                            .font(.system(size: 11))
                            .foregroundStyle(SidebarStyle.textFaint)
                            .lineLimit(1).truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                    if !open { strip }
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
            .help(node.fold == .forced ? "Held open: a member is selected" : "Chain \(chain.name) — click to \(open ? "fold" : "open") it, right-click to open the chain view")
        }
        .padding(.horizontal, SidebarStyle.rowPadX)
        .frame(height: SidebarStyle.rowHeight)
        .background(RoundedRectangle(cornerRadius: SidebarStyle.cornerRadius)
            .fill(hovering ? SidebarStyle.hover : .clear))
        .padding(.horizontal, SidebarStyle.margin)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Open Chain View") { model.openChain(slug: chain.slug) }
            Button(chain.pinnedAt == nil ? "Pin" : "Unpin") {
                Task { await model.setChainPinned(chain.slug, chain.pinnedAt == nil) }
            }
        }
    }

    /// One small glyph per running member, before the count.
    private var strip: some View { FoldStrip(strip: node.strip) }
}

/// A folded row's glyphs (the chain row's or a dispatcher's): one 11 pt glyph per
/// running session below it in its state colour, "+N" past the strip's cap.
struct FoldStrip: View {
    @Environment(AppModel.self) private var model
    let strip: ChainFold.Strip<SessionMeta>

    var body: some View {
        if !strip.items.isEmpty {
            HStack(spacing: 2) {
                ForEach(strip.items, id: \.id) { meta in
                    ProviderIcon(provider: meta.provider, size: 11,
                                 tint: SessionGlyph.tint(live: true, activity: model.activity(meta.id)),
                                 help: meta.title)
                }
                if strip.overflow > 0 {
                    Text("+\(strip.overflow)")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(SidebarStyle.textDim)
                }
            }
            .fixedSize()
        }
    }
}
