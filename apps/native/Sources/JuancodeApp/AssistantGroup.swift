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
                        model.openToday()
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
    @State private var showOlder = false
    // Folded like a project header; remembered across launches.
    @AppStorage("sidebar.assistantCollapsed") private var collapsed = false
    @State private var olderQuery = ""
    @State private var choosingProvider = false
    @State private var hoveredChat: String?
    @State private var dropTarget: String?
    private static let recent = 5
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
        let lineage = AssistantLineage(sessions: model.sessions, chats: Set(chats.map(\.id)))
        // Open questions from dispatched sessions, counted against the chat they came from.
        var asks: [String: Int] = [:]
        for q in model.assistantQuestions {
            if let asker = q.source.sessionId, let chat = lineage.origin[asker] { asks[chat, default: 0] += 1 }
        }
        // Pinned chats sit under Today, never fold and don't count against the recent five.
        // Both bands keep the order the chats were dragged into (`orderedChats`).
        let pinned = chats.filter { model.pinnedSessions.contains($0.id) }
        let unpinned = chats.filter { !model.pinnedSessions.contains($0.id) }
        let recent = pinned + unpinned.prefix(Self.recent)
        let olderChats = unpinned.dropFirst(Self.recent)
        let older = olderChats.count
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Button { withAnimation(.easeInOut(duration: 0.2)) { collapsed.toggle() } } label: {
                    HStack(spacing: 6) {
                        // No chevron: the badge is the disclosure, filled when open and
                        // outlined when collapsed, like the Projects folder icons.
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(collapsed ? Self.badgeStroke : .white)
                            .frame(width: 16, height: 16)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Self.sparkle).opacity(collapsed ? 0 : 1))
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Self.badgeStroke, lineWidth: 1)
                                .opacity(collapsed ? 1 : 0))
                        Text("Assistant").font(.system(size: 12, weight: .semibold))
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(collapsed ? "Show assistant chats" : "Hide assistant chats")
                .pointerCursor()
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
                                        providers: OracleModel.chatProviders) { oracle.newAssistantChat(provider: $0) }
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            if !collapsed {
                briefRow
                ForEach(recent, id: \.id) { chat in
                    row(chat, asks: asks[chat.id] ?? 0, kids: lineage.descendants(of: chat.id))
                }
            }
            if !collapsed, older > 0 {
                HStack(spacing: 8) {
                    Text("\(older) older chat\(older == 1 ? "" : "s")")
                        .foregroundStyle(.secondary)
                    Button { showOlder.toggle(); olderQuery = "" } label: { ShowPill(text: showOlder ? "Show less" : "Show") }
                        .buttonStyle(.plain)
                        .clickCursor()
                }
                .frame(maxWidth: .infinity)
                .font(.system(size: 10))
                .padding(.horizontal, 8).padding(.vertical, 4)
                if showOlder { olderBox(Array(olderChats), lineage: lineage, asks: asks) }
            }
        }
        .padding(.bottom, 4)
        .background(RoundedRectangle(cornerRadius: 8).fill(Self.cardFill))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Self.cardStroke, lineWidth: 1))
    }

    /// The opened older chats, capped and filtered like a project's opened fold (design F).
    @ViewBuilder
    private func olderBox(_ chats: [SessionMeta], lineage: AssistantLineage, asks: [String: Int]) -> some View {
        let capped = chats.count > SidebarStyle.foldCap
        let query = olderQuery.trimmingCharacters(in: .whitespaces)
        let shown = query.isEmpty ? chats : chats.filter { $0.title.localizedCaseInsensitiveContains(query) }
        if capped {
            TextField("Filter \(chats.count) older…", text: $olderQuery)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
                .padding(.horizontal, 8).padding(.vertical, 4)
        }
        ContainedScroll(maxHeight: capped ? CGFloat(SidebarStyle.foldCap) * (Self.rowHeight + 1) : .greatestFiniteMagnitude) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(shown, id: \.id) { chat in
                    row(chat, asks: asks[chat.id] ?? 0, kids: lineage.descendants(of: chat.id))
                }
            }
        }
    }

    /// The pinned Today chat (juancode-i2hv.11, juancode-la7e): always first.
    private var briefRow: some View {
        let assistant = oracle.assistant
        let selected = model.showingToday && !assistant.showBoard
        let needsYou = assistant.inbox.count
        let date = AssistantModel.date(assistant.todaysBrief?.generatedAt) ?? .now
        return Button {
            assistant.showBoard = false
            model.showingToday = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "sun.max")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.orange)
                // A pinned entry, not a chat: bold label, muted date, amber tint.
                (Text("Today").fontWeight(.bold)
                    + Text(" · \(date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))")
                        .foregroundColor(.secondary))
                    .font(.system(size: 12))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if needsYou > 0 {
                    Text("\(needsYou)")
                        .font(.system(size: 9, weight: .bold).monospacedDigit())
                        .foregroundStyle(.black)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(Circle().fill(Color.orange))
                        .help("\(needsYou) new in Today to make a task or ignore")
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.orange.opacity(selected ? 0.2 : 0.1)))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.orange.opacity(selected ? 0.5 : 0.28), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 2).padding(.bottom, 2)
        .clickCursor()
        .task { if assistant.snapshot == nil { await assistant.load() } }
    }

    private func row(_ chat: SessionMeta, asks: Int, kids: [String]) -> some View {
        let selected = model.selection == chat.id && !model.showingToday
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
        let compacting = compaction == .running
        let pct = compaction == .done ? nil : chat.usage?.contextPercent
        return Button { oracle.openAssistantChat(chat.id) } label: {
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
                if hoveredChat == chat.id {
                    // The exact context figure, labelled by colour; the tooltip explains it.
                    if compacting {
                        compactingGlyph
                    } else if let pct {
                        Text("\(pct)%")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(SidebarStyle.contextColor(pct, live: live))
                            .lineLimit(1)
                    }
                    // Buttons, not a context menu: the whole group is ONE List row, and
                    // AppKit gives a row one menu, so every chat's menu hit the same chat.
                    rowButton(pinned ? "pin.slash" : "pin", pinned ? "Unpin chat" : "Pin chat") {
                        model.togglePinned(chat.id)
                    }
                    rowButton("xmark", "Close chat (⌘W): stops it, keeps its history") {
                        oracle.closeAssistantChat(chat.id)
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
                } else if compacting {
                    compactingGlyph
                } else if let pct, pct >= 60 {
                    // Below 60% the slot stays empty: a number never appears without meaning.
                    ContextRing(pct: pct, live: live)
                        .padding(.trailing, 2)
                }
            }
            .help(rowHelp(chat, live: live, activity: activity, failed: failed, unread: unread,
                          chain: chain, asks: asks))
            .padding(.horizontal, 8)
            .frame(height: Self.rowHeight)
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(selected ? Color.purple.opacity(0.22) : hoveredChat == chat.id ? Self.rowHover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 2)
        .clickCursor()
        .onHover { hoveredChat = $0 ? chat.id : (hoveredChat == chat.id ? nil : hoveredChat) }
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

    /// Frame E: compacting swaps the context mark for a fold glyph.
    private var compactingGlyph: some View {
        Image(systemName: "arrow.down.right.and.arrow.up.left")
            .font(.system(size: 10, weight: .semibold)).foregroundStyle(SidebarStyle.warn)
            .help("Compacting this chat's context")
    }

    private func rowButton(_ icon: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { ChatRowButton(icon: icon) }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .clickCursor()
    }

    /// Status · last message age, then chain and open questions, then context (design pki4 E).
    private func rowHelp(_ chat: SessionMeta, live: Bool, activity: SessionActivity?, failed: Bool,
                         unread: Bool, chain: Chain?, asks: Int) -> String {
        let status = failed
            ? "Exited with code \(chat.exitCode ?? 0)"
            : SessionStatusAppearance.help(live: live, activity: activity, unread: unread, unseenDone: false)
        let age = shortAge(chat.updatedAt)
        let when = age == "now" ? "just now" : age == "yest." ? "yesterday" : "\(age) ago"
        var lines = ["\(status) · last message \(when)"]
        var work: [String] = []
        if let chain { work.append("Chain \(chain.name)") }
        if asks > 0 { work.append("\(asks) open question\(asks == 1 ? "" : "s")") }
        if !work.isEmpty { lines.append(work.joined(separator: " · ")) }
        if let u = chat.usage, let pct = u.contextPercent {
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

/// A chat row's context mark from 60%: a 10 pt ring that fills with the %, orange to 85, red above.
private struct ContextRing: View {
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
