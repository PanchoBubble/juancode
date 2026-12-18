import SwiftUI
import JuancodeCore

/// A chain's card header in a project (design "Projects · proposed", juancode-v68m.3): a
/// light-blue tinted, bordered card (never the Assistant's purple) with a blue link glyph,
/// the title, and a progress bar + done/total. Open, the title is bold and the card goes
/// on into the member rows (`cardPart: .top`, members use `.chainCard(.middle/.bottom)`);
/// folded, it is one 26 pt line with a glyph strip of running members, the title bold
/// over a waiting one. A click anywhere folds or opens it (juancode-dq1p); the context
/// menu opens the chain view.
struct SidebarChainRow: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    /// The chain row's fold, bold and strip (`ChainFold.fold`).
    let node: ChainFold.Node<SessionMeta>
    /// Precomputed once per sidebar render pass so row bodies never rebuild `rightPanelLive`.
    let progress: ChainProgress?
    let toggle: () -> Void
    /// Set in the Pinned section, where chains from every project meet.
    var project: String? = nil
    /// Shown instead of `chain.name` (`ChainFold.displayName`).
    var displayName: String? = nil
    /// Which segment of the card this header row is; `.whole` when members are drawn elsewhere.
    var cardPart: ChainCardPart = .whole
    /// A nested chain's card: the parent card's segment around this row (juancode-l4im.53).
    var outer: ChainCardPart? = nil
    @State private var hovering = false
    @State private var renameDraft: String?

    private var open: Bool {
        if case .folded = node.fold { return false }
        return true
    }

    /// Fold or open as ever; with the map open a click flies it to this chain instead (never
    /// folding the card away), and a double-click opens the chain overview (juancode-l4im.12).
    private func click() {
        if model.showingAgentMap {
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 { model.openChain(slug: chain.slug); return }
            if model.pickOnAgentMap(.chain(chain.slug)) {
                if !open { toggle() }
                return
            }
        }
        if node.fold != .forced { toggle() }
    }

    /// Members (nested chains included) asking the owner, by the map's own states, so the card
    /// and the map's Needs you rail agree (juancode-l4im.53, frame 'Chains in sidebar').
    private var needsYouCount: Int {
        let map = model.agentMap
        let members = MapNavigation.members(ofChain: chain.slug, in: map)
        guard !members.isEmpty else { return 0 }
        return map.sessions.filter { members.contains($0.id) && $0.status.state == .needsYou }.count
    }

    var body: some View {
        let name = displayName ?? chain.name
        let asks = needsYouCount
        // Not `.disabled` when held open: that would grey the name.
        VStack(spacing: 0) {
        HStack(spacing: 0) {
        Button(action: toggle) {
            Image(systemName: open ? "chevron.down" : "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(WorkspaceTheme.secondary)
                .frame(width: 20, height: SidebarStyle.chainHeaderHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(node.fold == .forced)
        .accessibilityLabel("\(open ? "Collapse" : "Expand") chain \(name)")
        .help(node.fold == .forced ? "Held open: a member is selected" : "\(open ? "Collapse" : "Expand") chain")
        .pointerCursor()
        Button(action: click) {
            HStack(spacing: 6) {
                Image(systemName: "link")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(SidebarStyle.chainBlue)
                    .frame(width: 11, height: 11)
                Text(name)
                    .font(.system(size: 12, weight: open || node.bold ? .semibold : .regular))
                    .foregroundStyle(open || node.bold || hovering ? SidebarStyle.chainTitle : SidebarStyle.chainTitleQuiet)
                    .lineLimit(1).truncationMode(.tail)
                    .layoutPriority(1)
                if let project {
                    Text(project)
                        .font(.system(size: 11))
                        .foregroundStyle(SidebarStyle.textFaint)
                        .lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 0)
                ChainNamingStatus(slug: chain.slug)
                if !open { FoldStrip(strip: node.strip) }
                if asks > 0 { NeedsYouCount(count: asks) }
                if let progress, progress.total > 0 {
                    WorkspaceProgressRing(value: Double(progress.done) / Double(progress.total),
                                          label: progress.caption, size: 16)
                    Text("\(progress.done)/\(progress.total)")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(SidebarStyle.chainMeta)
                        .fixedSize()
                        .help(progress.caption)
                }
            }
            .padding(.trailing, 8)
            .frame(height: SidebarStyle.chainHeaderHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hintTarget(toggle)
        .pointerCursor()
        .help(node.fold == .forced ? "Held open: a member is selected" : "Chain \(name) — click to \(open ? "fold" : "open") it")
        // A click still starts a session; the menu adds a task for the lead (juancode-tsoj.6).
        Menu {
            Button("Add task for the lead…") { model.openMapComposer(.addTask(chain: chain.slug, selected: nil)) }
            Button("New session in this chain…") { model.openNewSessionInChain(slug: chain.slug) }
            Button("Show on map") {
                if !model.showingAgentMap { model.openAgentMap() }
                _ = model.pickOnAgentMap(.chain(chain.slug))
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(SidebarStyle.chainBlue)
                .frame(width: 20, height: 18)
                .background(RoundedRectangle(cornerRadius: 4).fill(SidebarStyle.chainBlue.opacity(hovering ? 0.18 : 0.08)))
                .contentShape(Rectangle())
        } primaryAction: {
            model.openNewSessionInChain(slug: chain.slug)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .pointerCursor()
        .disabled(!chain.isActive)
        .help("Start a new session in this chain; hold for Add task for the lead")
        .accessibilityLabel("New session in chain \(name)")
        .padding(.trailing, 2)
        // juancode-hd99.2: the chain view is one click away, not buried in the context menu.
        Button { model.openChain(slug: chain.slug) } label: {
            Image(systemName: "arrow.up.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(SidebarStyle.chainBlue)
                .frame(width: 20, height: 18)
                .background(RoundedRectangle(cornerRadius: 4).fill(SidebarStyle.chainBlue.opacity(hovering ? 0.18 : 0.08)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .help("Open the chain overview")
        .accessibilityLabel("Open chain \(name)")
        .padding(.trailing, 4)
        }
        .background(RoundedRectangle(cornerRadius: SidebarStyle.cornerRadius)
            .fill(hovering ? SidebarStyle.hover : .clear))
        // The map's focus lens lights this chain (juancode-tsoj.5): a crisp warm-neutral outline.
        .overlay {
            if model.showingAgentMap, model.agentMapFocusChains.contains(chain.slug) {
                RoundedRectangle(cornerRadius: SidebarStyle.cornerRadius).strokeBorder(AgentMapStyle.leadRing.opacity(0.85), lineWidth: 1)
            }
        }
        // Open into its members, it fills the List's row so the card has no gap below it.
        .frame(maxHeight: open && cardPart != .whole ? .infinity : nil)
        .chainCard(cardPart)
        // A nested card keeps a little air above it inside its parent's.
        .padding(.top, outer == nil ? 0 : 3)
        .nestedCard(outer)
        .padding(.horizontal, SidebarStyle.margin)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Open Chain View") { model.openChain(slug: chain.slug) }
            Button("New Session in This Chain") { model.openNewSessionInChain(slug: chain.slug) }
                .disabled(!chain.isActive)
            Button("Add Task for the Lead…") { model.openMapComposer(.addTask(chain: chain.slug, selected: nil)) }
                .disabled(!chain.isActive)
            Button(chain.pinnedAt == nil ? "Pin" : "Unpin") {
                Task { await model.setChainPinned(chain.slug, chain.pinnedAt == nil) }
            }
            Divider()
            Button("Rename…") { renameDraft = chain.name }
            Button("Suggest a Name with Sonnet") { Task { await model.autoNameChain(chain.slug) } }
                .disabled(model.chainsNaming.contains(chain.slug))
        }
        .modifier(ChainRenameAlert(chain: chain, draft: $renameDraft))
        SidebarQueuedTickets(chain: chain.slug)
            .padding(.horizontal, SidebarStyle.margin)
        }
    }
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

/// A chain card's count of members asking the owner: an amber dot and the number.
private struct NeedsYouCount: View {
    let count: Int

    var body: some View {
        let amber = AgentMapStyle.color(.needsYou)
        HStack(spacing: 3) {
            Circle().fill(amber).frame(width: 6, height: 6)
            Text("\(count)").font(.system(size: 10, weight: .semibold).monospacedDigit()).foregroundStyle(amber)
        }
        .padding(.horizontal, 5).frame(height: 15)
        .background(Capsule().fill(amber.opacity(0.16)))
        .fixedSize()
        .help("\(count) waiting for you")
        .accessibilityLabel("\(count) waiting for you")
    }
}
