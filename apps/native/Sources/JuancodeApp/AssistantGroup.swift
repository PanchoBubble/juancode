import AppKit
import SwiftUI
import JuancodeCore
import JuancodeDesktop
import JuancodeServices

/// Which assistant chat each agent session's work traces back to, by walking
/// `parentSessionId` up to an Oracle session (juancode-i2hv.10).
struct AssistantLineage {
    /// Session id → the chat it descends from. Chats themselves are not keys.
    private(set) var origin: [String: String] = [:]

    init(sessions: [SessionMeta], chats: Set<String>) {
        // Editors also carry a parent (the agent they were opened from); they are not work.
        let parent = Dictionary(
            sessions.compactMap { m in m.kind == .agent ? m.parentSessionId.map { (m.id, $0) } : nil },
            uniquingKeysWith: { a, _ in a })
        for id in parent.keys where !chats.contains(id) {
            var seen: Set<String> = [id]
            var cur = parent[id]
            while let p = cur, seen.insert(p).inserted {
                if chats.contains(p) { origin[id] = p; break }
                cur = parent[p]
            }
        }
    }

    func descendants(of chat: String) -> [String] {
        origin.compactMap { $0.value == chat ? $0.key : nil }
    }
}

/// "5m", "2 h", "yest.", "3 d": a compact last-message age.
func shortAge(_ msEpoch: Int, now: Int = Int(Date().timeIntervalSince1970 * 1000)) -> String {
    let minutes = max(0, now - msEpoch) / 60_000
    if minutes < 1 { return "now" }
    if minutes < 60 { return "\(minutes)m" }
    if minutes < 24 * 60 { return "\(minutes / 60) h" }
    if minutes < 48 * 60 { return "yest." }
    return "\(minutes / (24 * 60)) d"
}

/// Bootstraps the Oracle (its dispatch/ask mailbox loop), keeps the assistant snapshot fresh
/// for the Brief row and chat, and wires the notifier hooks.
/// Invisible; RootView mounts it once so it runs whether or not the sidebar or any panel is up.
struct AssistantPolling: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        Color.clear
            .task {
                oracle.bootstrap()
                oracle.assistant.enableNotifications = { model.agentNotifier.enableNotifications() }
                oracle.assistant.handToAgent = { oracle.receiveAsk($0) }
                model.openApprovalSheet = { oracle.assistant.reviewApproval(id: $0) }
                model.agentNotifier.onApprovalAnswer = { id, decision in
                    Task { await oracle.assistant.answer(id: id, decision: decision) }
                }
                async let pushed: Void = oracle.assistant.followGateEvents(using: model.agentNotifier)
                while !Task.isCancelled {
                    await oracle.assistant.reconcileNotifications(using: model.agentNotifier) {
                        model.openBrief()
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    await Nap.duration(.seconds(15))
                }
                await pushed
            }
    }
}

/// The sidebar's Assistant group (design column H): a tinted card with one row per
/// assistant chat, most recent first, the rest folded behind "N older chats · Show".
struct AssistantGroup: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showOlder = false
    // Folded like a project header; remembered across launches.
    @AppStorage("sidebar.assistantCollapsed") private var collapsed = false
    @State private var olderQuery = ""
    @State private var choosingProvider = false
    @State private var showingActivity = false
    @State private var hoveredChat: String?
    @State private var menuChat: String?
    @State private var dropTarget: String?
    @State private var renaming: SessionMeta?
    @State private var renameText = ""
    @State private var confirmingDelete: SessionMeta?
    let maxChatHeight: CGFloat
    @AppStorage("sidebar.oracleChatHeight") private var savedHeight = 0.0
    private var chatHeight: CGFloat {
        min(maxChatHeight, savedHeight > 0 ? savedHeight : (showOlder ? 125 : 75))
    }
    private static let rowHeight: CGFloat = 24

    private static let cardFill = Color(nsColor: .appAdaptive(
        light: NSColor(calibratedRed: 0.95, green: 0.93, blue: 0.99, alpha: 1),
        dark: NSColor(calibratedRed: 0x18 / 255.0, green: 0x15 / 255.0, blue: 0x1F / 255.0, alpha: 1)))
    private static let cardStroke = Color(nsColor: .appAdaptive(
        light: NSColor(calibratedRed: 0.84, green: 0.80, blue: 0.93, alpha: 1),
        dark: NSColor(calibratedRed: 0x2E / 255.0, green: 0x26 / 255.0, blue: 0x40 / 255.0, alpha: 1)))
    private static let badgeStroke = Color(red: 0x7C / 255.0, green: 0x5C / 255.0, blue: 0xFF / 255.0)
    /// Row hover fill, a lighter step of the card, and the hovered button's lift.
    private static let rowHover = Color(nsColor: .appAdaptive(
        light: NSColor(calibratedRed: 0.90, green: 0.87, blue: 0.97, alpha: 1),
        dark: NSColor(calibratedRed: 0x25 / 255.0, green: 0x1F / 255.0, blue: 0x31 / 255.0, alpha: 1)))
    static let buttonLift = Color(nsColor: .appAdaptive(
        light: NSColor(calibratedRed: 0.82, green: 0.78, blue: 0.92, alpha: 1),
        dark: NSColor(calibratedRed: 0x3D / 255.0, green: 0x34 / 255.0, blue: 0x50 / 255.0, alpha: 1)))
    private static let sparkle = LinearGradient(colors: [.purple, .blue],
                                                startPoint: .topLeading, endPoint: .bottomTrailing)

    var body: some View {
        let chats = oracle.orderedChats
        let live = chats.count { $0.status == .running && !$0.dormant }
        let lineage = AssistantLineage(sessions: model.sessions, chats: Set(chats.map(\.id)))
        // What each chat started, with live counts (juancode-tsoj.8); skipped while no chat dispatched anything.
        let work: [String: AssistantWorkRollup] = lineage.origin.isEmpty ? [:] : {
            return AssistantWorkRollup.byChat(map: model.mapStore.map, groups: model.mapStore.groups)
        }()
        // Open questions from dispatched sessions, counted against the chat they came from.
        var asks: [String: Int] = [:]
        for q in model.assistantQuestions {
            if let asker = q.source.sessionId, let chat = lineage.origin[asker] { asks[chat, default: 0] += 1 }
        }
        // Pinned chats stay above the recent unpinned chats.
        // Both bands keep the order the chats were dragged into (`orderedChats`).
        let pinned = chats.filter { model.pinnedSessions.contains($0.id) }
        let unpinned = chats.filter { !model.pinnedSessions.contains($0.id) }
        let limit = savedHeight > 0 ? max(2, Int(ceil(chatHeight / (Self.rowHeight + 1)))) : 2
        let recent = pinned + unpinned.prefix(limit)
        let olderChats = unpinned.dropFirst(limit)
        let older = olderChats.count
        return VStack(alignment: .leading, spacing: 1) {
            if !collapsed && !chats.isEmpty {
                DragResizeHandle(axis: .horizontal, value: Binding(get: { chatHeight }, set: { savedHeight = $0 }),
                                 min: Self.rowHeight, max: maxChatHeight, showsRailGrip: true)
                    .help("Drag to resize Oracle chats")
            } else {
                Divider()
            }
            briefRow
            HStack(spacing: 6) {
                Button { withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { collapsed.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(WorkspaceTheme.secondary)
                        Text("Oracle").font(.system(size: 12, weight: .semibold))
                        WorkspaceBadge(text: "\(live)", accessibilityLabel: "\(live) open Oracle chats")
                            .help("\(live) open · \(chats.count) saved chats")
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(collapsed ? "Show assistant chats" : "Hide assistant chats")
                .pointerCursor()
                Button { showingActivity.toggle() } label: { ChatRowButton(icon: "list.bullet.rectangle") }
                    .buttonStyle(.plain)
                    .help("Activity: the Assistant's recent tool calls")
                    .accessibilityLabel("Activity")
                    .clickCursor()
                    .popover(isPresented: $showingActivity, arrowEdge: .trailing) {
                        AssistantActivityView(assistant: oracle.assistant)
                            .fixesPopoverFirstClick()
                    }
                Button { choosingProvider = true } label: {
                    Text("+ Chat").font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.purple.opacity(0.22)))
                }
                .buttonStyle(.plain)
                .help("Start a new assistant chat on Claude, Codex or opencode")
                .clickCursor()
                .popover(isPresented: $choosingProvider, arrowEdge: .bottom) {
                    ProviderChooserView(title: "New Chat", caption: "Assistant",
                                        initial: oracle.oracleProvider,
                                        providers: OracleModel.chatProviders,
                                        warning: { await oracle.gateWarning($0, nil) }) { oracle.newAssistantChat(provider: $0) }
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 3)
            if !collapsed {
                VStack(alignment: .leading, spacing: 1) {
                    if !showOlder || older == 0 {
                        chatRows(recent, lineage: lineage, asks: asks, work: work)
                    }
                    if older > 0 {
                        HStack(spacing: 8) {
                            Text(showOlder ? "All chats" : "\(older) older chat\(older == 1 ? "" : "s")")
                                .foregroundStyle(.secondary)
                            Button { showOlder.toggle(); olderQuery = "" } label: { ShowPill(text: showOlder ? "Back" : "Show") }
                                .buttonStyle(.plain)
                                .clickCursor()
                        }
                        .frame(maxWidth: .infinity)
                        .font(.system(size: 10))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        if showOlder { chatRows(chats, lineage: lineage, asks: asks, work: work) }
                    }
                }
                .clipped()
                // Rows slide out from under the header; Reduce Motion keeps a plain fade.
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .foregroundStyle(WorkspaceTheme.text)
        .alert("Rename chat", isPresented: Binding(
            get: { renaming != nil },
            set: { if !$0 { renaming = nil } }
        )) {
            TextField("Title", text: $renameText)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Rename") {
                if let target = renaming { model.rename(target.id, to: renameText) }
                renaming = nil
            }
        }
        .alert("Delete \"\(confirmingDelete.map { $0.title.isEmpty ? "New chat" : $0.title } ?? "chat")\"?", isPresented: Binding(
            get: { confirmingDelete != nil },
            set: { if !$0 { confirmingDelete = nil } }
        ), presenting: confirmingDelete) { meta in
            Button("Cancel", role: .cancel) { confirmingDelete = nil }
            Button("Delete chat", role: .destructive) {
                oracle.deleteOracle(meta.id)
                confirmingDelete = nil
            }
        } message: { meta in
            Text(model.isLive(meta.id)
                 ? "This will terminate the running agent and discard the conversation and its scrollback for good."
                 : "This will discard the conversation and its scrollback for good.")
        }
    }

    /// Keep the header and search visible while the chat list scrolls.
    @ViewBuilder
    private func chatRows(_ chats: [SessionMeta], lineage: AssistantLineage, asks: [String: Int],
                          work: [String: AssistantWorkRollup]) -> some View {
        let capped = showOlder && chats.count > SidebarStyle.foldCap
        let query = olderQuery.trimmingCharacters(in: .whitespaces)
        let shown = !capped || query.isEmpty ? chats : chats.filter { $0.title.localizedCaseInsensitiveContains(query) }
        if capped {
            TextField("Filter \(chats.count) chats…", text: $olderQuery)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
                .padding(.horizontal, 8).padding(.vertical, 4)
        }
        ContainedScroll(maxHeight: chatHeight) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(shown, id: \.id) { chat in
                    row(chat, asks: asks[chat.id] ?? 0, kids: lineage.descendants(of: chat.id), work: work[chat.id])
                }
            }
        }
    }

    /// The pinned Assistant row (juancode-i2hv.11, juancode-la7e): always first; opens the Assistant panel.
    private var briefRow: some View {
        let assistant = oracle.assistant
        let selected = model.showingBrief || (model.showingAgentMap && model.agentMapActivePanel == .assistant)
        return HStack(spacing: 6) {
            Button { oracle.showAssistant() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "waveform").font(.system(size: 10, weight: .semibold)).foregroundStyle(Self.amber)
                    Text("Assistant").font(.system(size: 12, weight: .bold)).lineLimit(1)
                }.frame(height: 24).contentShape(Rectangle())
            }.help("Open the Assistant")
            Button { oracle.showAssistant(.brief) } label: {
                HStack(spacing: 6) {
                    Text("Daily brief").font(.system(size: 10)).foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    if let at = Self.briefStatus(assistant.snapshot).at {
                        Text(at).font(.system(size: 10).monospacedDigit()).foregroundStyle(SidebarStyle.textDim)
                    }
                }.frame(height: 24).contentShape(Rectangle())
            }.help("Open today's brief")
            if assistant.unreadNotificationCount > 0 {
                Button {
                    oracle.showAssistant(.inbox)
                } label: {
                    Text("\(assistant.unreadNotificationCount) unread")
                        .font(.system(size: 9, weight: .bold).monospacedDigit())
                        .foregroundStyle(AgentMapStyle.badgeInk)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Capsule().fill(Self.amber)).fixedSize()
                }.help("Open Assistant inbox")
            }
        }
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 5).fill(Self.amber.opacity(selected ? 0.18 : 0.071)))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Self.amber.opacity(selected ? 0.55 : 0.333), lineWidth: 1))
        .buttonStyle(.plain)
        .padding(.horizontal, 2).padding(.bottom, 2)
        .clickCursor()
        .task { if assistant.snapshot == nil { await assistant.load() } }
    }

    /// Fable v3 warm amber (#E8C254), the brief's and Working's colour.
    static let amber = AgentMapStyle.color(.working)

    /// The brief's untriaged item count and, when it landed today, its time.
    static func briefStatus(_ snapshot: AssistantSnapshot?, now: Date = .now) -> (new: Int, at: String?) {
        guard let snapshot, let brief = snapshot.brief else { return (0, nil) }
        let inbox = Set(snapshot.items.filter(\.inInbox).map(\.id))
        let new = brief.itemIds.filter(inbox.contains).count
        let at = AssistantModel.date(brief.generatedAt)
            .flatMap { Calendar.current.isDate($0, inSameDayAs: now) ? $0.formatted(date: .omitted, time: .shortened) : nil }
        return (new, at)
    }

    private func row(_ chat: SessionMeta, asks: Int, kids: [String], work: AssistantWorkRollup?) -> some View {
        let selected = model.showingAgentMap
            ? model.agentMapSelection.contains(chat.id)
            : model.selection.map(model.isOracleSession) == true && oracle.oracleSessionId == chat.id && !model.showingBrief
        let running = kids.filter { model.isLive($0) }.count
        // The chat's own chain, else the chain its dispatches joined.
        let chain = model.chain(forSession: chat.id) ?? kids.lazy.compactMap { model.chain(forSession: $0) }.first
        let live = model.isLive(chat.id)
        let activity = model.activityBox(chat.id)?.activity
        let failed = !live && (chat.exitCode ?? 0) != 0
        let pinned = model.pinnedSessions.contains(chat.id)
        let unread = model.unreadSessions.contains(chat.id)
        // Frame E: compacting keeps the ring and swaps the % for a fold glyph; once done the
        // slot stays empty until a later turn reports a real % (the sidecar clears `.done` then).
        let compaction = live ? oracle.compaction[chat.id]?.state : nil
        let contextSlot = AssistantRowContextSlot.resolve(
            live: live, compaction: compaction, usagePercent: chat.usage?.contextPercent)
        let compacting = contextSlot == .compacting
        let activeHover = hoveredChat == chat.id || menuChat == chat.id
        let menuEntries = AssistantChatMenuEntry.entries(live: live, pinned: pinned)
        let work = work?.isEmpty == false ? work : nil
        return Button {
            oracle.openAssistantChat(chat.id)
            // On the map the chat opens in its Assistant panel and what it started lights up.
            if model.showingAgentMap, work != nil { model.agentMapFocusScope = .origin(chat.id) }
        } label: {
          VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Group {
                    if live, activity == .busy || compacting {
                        WorkingSpinner()
                    } else {
                        Circle().fill(failed ? SidebarStyle.danger : sessionDotColor(live: live, activity: activity))
                            .frame(width: SidebarStyle.dotSize, height: SidebarStyle.dotSize)
                    }
                }
                .frame(width: SidebarStyle.statusSlot, height: SidebarStyle.statusSlot)
                Text(chat.title.isEmpty ? "New chat" : chat.title)
                    .font(.system(size: 12, weight: selected || unread ? .semibold : .regular))
                    .lineLimit(1).truncationMode(.tail)
                if pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 9)).foregroundStyle(SidebarStyle.textDim)
                }
                Spacer(minLength: 4)
                if activeHover {
                    // The exact context figure, labelled by colour; the tooltip explains it.
                    switch contextSlot {
                    case .compacting:
                        compactingGlyph
                    case let .percent(pct):
                        Text("\(pct)%")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(SidebarStyle.contextColor(pct, live: live))
                            .lineLimit(1)
                    case .empty:
                        EmptyView()
                    }
                    rowButton(pinned ? "pin.slash" : "pin", pinned ? "Unpin chat" : "Pin chat") {
                        model.togglePinned(chat.id)
                    }
                    rowButton("xmark", "Close chat (⌘W): stops it, keeps its history") {
                        oracle.closeAssistantChat(chat.id)
                    }
                    Button { menuChat = chat.id } label: { ChatRowButton(icon: "ellipsis") }
                        .buttonStyle(.plain)
                        .help("Chat actions")
                        .accessibilityLabel("Chat actions")
                        .clickCursor()
                        .popover(isPresented: Binding(
                            get: { menuChat == chat.id },
                            set: { if !$0, menuChat == chat.id { menuChat = nil } }
                        ), arrowEdge: .trailing) {
                            chatMenuPopover(entries: menuEntries, chat: chat)
                        }
                } else if asks > 0 {
                    // One trailing mark, by priority: open questions › chain › context ring.
                    Text("\(asks)")
                        .font(.system(size: 9, weight: .bold).monospacedDigit())
                        .foregroundStyle(.black)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(Circle().fill(Color.orange))
                        .help("\(asks) open question\(asks == 1 ? "" : "s") from work this chat dispatched")
                } else if let chain {
                    // Grey link + running count, no hue (docs/design/chains, option B).
                    Button { model.openChain(slug: chain.slug) } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "link").font(.system(size: 9, weight: .semibold))
                            if running > 0 { Text("\(running)").font(.system(size: 10).monospacedDigit()) }
                        }
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .clickCursor()
                    .help("Chain \(chain.name)" + (running > 0 ? " · \(running) running" : "") + " — click to open it")
                } else if running > 0 {
                    Text("\(running) running").font(.system(size: 9)).foregroundStyle(.secondary)
                } else if case .compacting = contextSlot {
                    compactingGlyph
                } else if case let .percent(pct) = contextSlot, pct >= 60 {
                    // Below 60% the slot stays empty: a number never appears without meaning.
                    ContextRing(pct: pct, live: live)
                        .padding(.trailing, 2)
                }
            }
            if let work { workLine(work) }
          }
            .help(Self.rowHelp(chat, live: live, activity: activity, failed: failed, unread: unread,
                               chain: chain, asks: asks, compaction: compaction))
            .padding(.horizontal, 8)
            .frame(height: work == nil ? Self.rowHeight : Self.rowHeight + 14)
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(selected ? Color.purple.opacity(0.22) : activeHover ? Self.rowHover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 2)
        .clickCursor()
        .onHover { hoveredChat = $0 ? chat.id : (hoveredChat == chat.id ? nil : hoveredChat) }
        // Per-chat AppKit right-click menu: SwiftUI `.contextMenu` collapses onto the
        // single enclosing List row, so every chat's menu used to hit the same chat.
        .overlay(ChatRowContextMenu(entries: menuEntries) { action in
            perform(action, on: chat)
        })
        // Drag a chat onto another to reorder (persisted), like project headers.
        .overlay(alignment: .top) {
            Rectangle().fill(Color.accentColor).frame(height: 2).opacity(dropTarget == chat.id ? 1 : 0)
        }
        .draggable(chat.id) {
            Text(chat.title.isEmpty ? "New chat" : chat.title)
                .font(.system(size: 12))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.appSurface.opacity(0.8))
        }
        .dropDestination(for: String.self) { items, _ in
            dropTarget = nil
            guard let dragged = items.first else { return false }
            oracle.moveChat(dragged, onto: chat.id)
            return true
        } isTargeted: { hovering in
            dropTarget = hovering ? chat.id : (dropTarget == chat.id ? nil : dropTarget)
        }
    }

    /// "● juancode · 2 chains · 5 sessions" under a chat that started work, with its live counts.
    private func workLine(_ work: AssistantWorkRollup) -> some View {
        HStack(spacing: 4) {
            Circle().fill(work.repos.first.map(AgentMapStyle.project) ?? SidebarStyle.textDim).frame(width: 5, height: 5)
            Text(work.subline).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            AgentMapAssistantPanel.dots(working: work.working, needsYou: work.needsYou)
        }
        .font(.system(size: 10))
        .foregroundStyle(SidebarStyle.textDim)
        .padding(.leading, SidebarStyle.statusSlot + 6)
    }

    private func chatMenuPopover(entries: [AssistantChatMenuEntry], chat: SessionMeta) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                switch entry {
                case let .item(title, action, destructive):
                    Button(title, role: destructive ? .destructive : nil) {
                        perform(action, on: chat, fromPopover: true)
                    }
                case .separator:
                    Divider().padding(.vertical, 2)
                }
            }
        }
        .buttonStyle(ChatMenuItemStyle { menuChat = nil })
        .frame(minWidth: 180)
        .padding(4)
        .fixesPopoverFirstClick()
    }

    private func perform(_ action: AssistantChatAction, on chat: SessionMeta, fromPopover: Bool = false) {
        switch action {
        case .rename:
            renameText = chat.title
            renaming = chat
        case .togglePin:
            model.togglePinned(chat.id)
        case .restart:
            oracle.restartAgent(chat.id)
        case .kill:
            model.killSession(chat.id)
        case .activity:
            if fromPopover {
                // Let the ⋯ popover finish dismissing before presenting the Activity popover.
                DispatchQueue.main.async { showingActivity = true }
            } else {
                showingActivity = true
            }
        case .close:
            oracle.closeAssistantChat(chat.id)
        case .delete:
            confirmingDelete = chat
        }
    }

    /// Frame E: compacting swaps the context mark for a fold glyph.
    private var compactingGlyph: some View {
        Image(systemName: "arrow.down.right.and.arrow.up.left")
            .font(.system(size: 10, weight: .semibold)).foregroundStyle(SidebarStyle.warn)
            .help("Compacting this chat's context")
            .accessibilityLabel("Compacting context")
    }

    private func rowButton(_ icon: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { ChatRowButton(icon: icon) }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .clickCursor()
    }

    /// Status · last message age, then chain and open questions, then context (design pki4 E).
    static func rowHelp(_ chat: SessionMeta, live: Bool, activity: SessionActivity?, failed: Bool,
                        unread: Bool, chain: Chain?, asks: Int,
                        compaction: ChatCompaction.State? = nil) -> String {
        let effectiveCompaction = live ? compaction : nil
        let status = failed
            ? "Exited with code \(chat.exitCode ?? 0)"
            : effectiveCompaction == .running
            ? "Compacting context"
            : SessionStatusAppearance.help(live: live, activity: activity, unread: unread, unseenDone: false)
        let age = shortAge(chat.updatedAt)
        let when = age == "now" ? "just now" : age == "yest." ? "yesterday" : "\(age) ago"
        var lines = ["\(status) · last message \(when)"]
        var work: [String] = []
        if let chain { work.append("Chain \(chain.name)") }
        if asks > 0 { work.append("\(asks) open question\(asks == 1 ? "" : "s")") }
        if !work.isEmpty { lines.append(work.joined(separator: " · ")) }
        if effectiveCompaction == .done {
            lines.append("Context compacted")
        } else if let u = chat.usage, let pct = u.contextPercent {
            var ctx = "Context \(pct)%"
            if let t = u.contextTokens, let w = u.contextWindow {
                ctx += " · \(SessionUsageFormat.tokens(t)) of \(SessionUsageFormat.tokens(w))"
            }
            if let m = u.model { ctx += " · \(m)" }
            lines.append(ctx)
            lines.append("Ring: shown from 60% · orange to 85% · red above")
        }
        return lines.joined(separator: "\n")
    }
}

/// What a sidebar Assistant chat row shows in its context % slot (pki4 frame E).
enum AssistantRowContextSlot: Equatable {
    case compacting
    case percent(Int)
    case empty

    static func resolve(live: Bool, compaction: ChatCompaction.State?, usagePercent: Int?) -> Self {
        switch live ? compaction : nil {
        case .running: .compacting
        case .done: .empty
        case .queued, .failed, nil: usagePercent.map(Self.percent) ?? .empty
        }
    }
}

/// Pin / Close on a hovered chat row: 18x18, the one under the pointer lifts.
private struct ChatRowButton: View {
    let icon: String
    @State private var hovering = false

    var body: some View {
        Image(systemName: icon).font(.system(size: 10, weight: .semibold))
            .foregroundStyle(hovering ? Color.primary : Color.secondary)
            .frame(width: 18, height: 18)
            .background(RoundedRectangle(cornerRadius: 4).fill(hovering ? AssistantGroup.buttonLift : Color.clear))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// The older-chats footer's Show link: gets a pill on hover.
private struct ShowPill: View {
    let text: String
    @State private var hovering = false

    var body: some View {
        Text(text).fontWeight(.medium)
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(Color.accentColor.opacity(hovering ? 0.18 : 0)))
            .contentShape(Capsule())
            .onHover { hovering = $0 }
    }
}

/// Actions offered for one Assistant chat row (right-click context menu and hover ⋯ popover).
enum AssistantChatAction: Equatable {
    case rename
    case togglePin
    case restart
    case kill
    case activity
    case close
    case delete
}

/// One row of an Assistant chat's menu. Pure so both the AppKit right-click menu and the
/// hover ⋯ popover render the exact same items and tests can verify them directly.
enum AssistantChatMenuEntry: Equatable {
    case item(title: String, action: AssistantChatAction, destructive: Bool = false)
    case separator

    static func entries(live: Bool, pinned: Bool) -> [AssistantChatMenuEntry] {
        var out: [AssistantChatMenuEntry] = [
            .item(title: "Rename…", action: .rename),
            .item(title: pinned ? "Unpin" : "Pin", action: .togglePin),
        ]
        if live {
            out.append(.item(title: "Restart Agent", action: .restart))
            out.append(.item(title: "Kill Agent", action: .kill, destructive: true))
        }
        out.append(.separator)
        out.append(.item(title: "Activity…", action: .activity))
        out.append(.separator)
        out.append(.item(title: "Close (keep history)", action: .close))
        out.append(.item(title: "Delete…", action: .delete, destructive: true))
        return out
    }
}

private struct ChatMenuItemStyle: PrimitiveButtonStyle {
    let dismiss: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) {
            dismiss()
            configuration.trigger()
        } label: {
            configuration.label
                .foregroundStyle(configuration.role == .destructive ? Color.red : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickCursor()
    }
}

/// Transparent AppKit right-click (and Control-click) catcher that pops up a per-chat
/// `NSMenu` directly on this row. Necessary because `AssistantGroup` is one row of the
/// sidebar `List`, and SwiftUI `.contextMenu` collapses onto that single `NSTableRowView`.
/// Claims hit-testing only for right-mouse / Control-left-mouse events so clicks, hovers,
/// and drag-reorder pass straight through untouched.
private struct ChatRowContextMenu: NSViewRepresentable {
    let entries: [AssistantChatMenuEntry]
    let onSelect: (AssistantChatAction) -> Void

    func makeNSView(context: Context) -> CatcherView {
        CatcherView(entries: entries, onSelect: onSelect)
    }

    func updateNSView(_ nsView: CatcherView, context: Context) {
        nsView.entries = entries
        nsView.onSelect = onSelect
    }

    final class CatcherView: NSView {
        var entries: [AssistantChatMenuEntry]
        var onSelect: (AssistantChatAction) -> Void
        private var pendingActions: [AssistantChatAction] = []

        init(entries: [AssistantChatMenuEntry], onSelect: @escaping (AssistantChatAction) -> Void) {
            self.entries = entries
            self.onSelect = onSelect
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used from a nib") }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            let isContext = event.type == .rightMouseDown
                || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            guard isContext else { return nil }
            return super.hitTest(point)
        }

        override func rightMouseDown(with event: NSEvent) {
            presentMenu(with: event)
        }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) {
                presentMenu(with: event)
            } else {
                super.mouseDown(with: event)
            }
        }

        private func presentMenu(with event: NSEvent) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            pendingActions = []
            for entry in entries {
                switch entry {
                case let .item(title, action, _):
                    let item = NSMenuItem(title: title, action: #selector(invoke(_:)), keyEquivalent: "")
                    item.target = self
                    item.tag = pendingActions.count
                    item.isEnabled = true
                    pendingActions.append(action)
                    menu.addItem(item)
                case .separator:
                    menu.addItem(.separator())
                }
            }
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }

        @objc private func invoke(_ sender: NSMenuItem) {
            guard pendingActions.indices.contains(sender.tag) else { return }
            onSelect(pendingActions[sender.tag])
        }
    }
}
