import AppKit
import SwiftUI
import JuancodeCore
import JuancodeDesktop
import JuancodeServices

/// The global "Oracle" helper (juancode-wjg / juancode-6sw): a right-docked,
/// full-height side panel. Chat is the whole surface — the Oracle agent's live
/// terminal plus the session rail; its tickets open as the "Oracle" project on the
/// Beads board from a header button.
/// Opened from the top command bar or ⌃Space; it slides in over the right edge
/// with a minimum width so the agent CLI always boots into a usable, stable grid
/// (a fixed drawer avoids the live-reflow fragility of a free-floating panel).
struct OracleDock: View {
    @Environment(OracleModel.self) private var oracle
    @Environment(AppModel.self) private var model
    /// Panel width (drag the left edge), persisted once the user drags it. Nil =
    /// never resized → the screen-size-proportional default applies (juancode-it1).
    /// Floored so the agent CLI never renders into too few columns (which garbles
    /// its TUI).
    @AppStorage("oracle.panel.width") private var storedPanelWidth: Double?
    /// Whether the always-visible Oracle session rail on the window's right edge is
    /// shown. Shared with `RootView` (which mounts the rail) via the same @AppStorage
    /// key so the header toggle and the rail stay in lock-step.
    @AppStorage("oracle.sessionRail.shown") private var sessionRailShown = true
    @State private var showingActivity = false
    @AppStorage(contextHandoffTokensKey) private var handoffTokens = ContextPressure.defaultHandoffTokens
    private static let minWidth: Double = 460

    /// Effective width: the user's persisted width if they ever dragged the edge,
    /// else ~38% of the window, capped at the chat's reading column so the default
    /// never shows empty gutters (the cap bounds the auto default only).
    private var panelWidth: Double {
        storedPanelWidth ?? PanelAutoSize.width(window: model.windowWidth,
                                                fraction: 0.38, min: 600,
                                                max: Double(AssistantChatView.columnWidth) + 32)
    }

    /// Manual-drag ceiling: scales with the window (70%, up to 1400) but never
    /// below the historical 1100 so existing wide setups don't get clamped down.
    private var maxWidth: Double {
        max(1100, min(Double(model.windowWidth) * 0.7, 1400))
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            // The scrim only dims: clicks and scrolls go straight through to the app
            // behind it, and `OutsideClickCollapser` closes the dock on that same click,
            // so hitting "+" outside the panel is one action, not dismiss-then-click.
            if oracle.expanded {
                Color.black.opacity(0.28)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            // The panel stays mounted across toggles and slides off the right edge when
            // collapsed, rather than being inserted/removed. Tearing it down rebuilt the
            // terminal surface and replayed scrollback on every open — a visible flicker.
            // Sliding keeps the live grid intact, so reopening is instant and clean.
            panel
                .offset(x: oracle.expanded ? 0 : hiddenOffset)
                .allowsHitTesting(oracle.expanded)
        }
        // Always fill the window AND pin the content to the trailing edge. When
        // collapsed there's no full-width scrim, so the ZStack shrinks to the
        // panel's own width; a plain fill frame would center that narrow box,
        // leaving the panel ~half the window from the right edge and `hiddenOffset`
        // only sliding it partway off (a visible strip stays). Aligning to
        // `.trailing` keeps the panel flush against the real right edge in both
        // states, so the slide-off-screen geometry is correct.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        // The overlay covers the split view only — the always-visible Oracle rail
        // sits to its right in RootView's HStack. Clip so the collapsed/sliding
        // drawer tucks behind the rail's left edge instead of gliding over it.
        .clipped()
        // Gate the WHOLE overlay's hit testing on `expanded`. This overlay covers the
        // entire window (RootView), so any hittable shape inside it (the scrim, or a
        // scrim still fading out under the removal transition) would swallow every
        // click meant for the app behind it. The scrim's `.transition(.opacity)` keeps
        // it briefly mounted after collapse, and SwiftUI can leave that fading view
        // intercepting hits until the next render — which is why clicks only came back
        // after reopening the dock. Flipping the entire overlay click-through the
        // instant it collapses makes the underlying app immediately clickable again.
        .allowsHitTesting(oracle.expanded)
        // Duration lives in `PanelSettle`: the model holds the terminal-disturbing
        // work (spawns, bootstrap IO, chat repointing) for exactly this slide plus a
        // quiet beat, so the two must not drift apart.
        .animation(.timingCurve(0.22, 1, 0.36, 1, duration: Double(PanelSettle.slideMs) / 1000), value: oracle.expanded)
        // Open the app into the Oracle chat (juancode-8n0): chat is the main surface,
        // so the dock auto-presents on the chat tab at first launch. A one-shot inside
        // `presentChatAtLaunch`, so it won't re-open after the user closes it.
        .onAppear { oracle.presentChatAtLaunch() }
        .task {
            oracle.assistant.enableNotifications = { model.agentNotifier.enableNotifications() }
            oracle.assistant.handToAgent = { oracle.receiveAsk($0) }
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
        // An open dock is always focused on its terminal, whatever surfaced it —
        // a keyboard toggle, a rail tap, a remote ask from the sidecar, or the agent
        // session finally coming up after an async spawn. `focusChat` no-ops when the
        // panel is shut, so these are safe blanket hooks.
        .onChange(of: oracle.expanded) { _, open in if open { oracle.focusChat() } }
        .onChange(of: oracle.oracleSessionId) { _, _ in oracle.focusChat() }
    }

    /// How far to push the collapsed panel past the right edge so nothing (incl. its
    /// shadow + drag handle) peeks back in.
    private var hiddenOffset: Double {
        min(maxWidth, max(Self.minWidth, panelWidth)) + 60
    }

    private var panel: some View {
        let w = min(maxWidth, max(Self.minWidth, panelWidth))
        return HStack(spacing: 0) {
            // Drag the left edge to widen/narrow the drawer (drag left grows it). A
            // preview-only drag: the CLI's full-screen TUI garbles if it repaints at
            // every intermediate width, so we show a guide line and commit the new
            // width once on release — a single clean reflow. Writing through the
            // binding persists the width — manual wins over the auto default.
            DragResizeHandle(axis: .vertical,
                             value: Binding(get: { panelWidth },
                                            set: { storedPanelWidth = $0 }),
                             min: Self.minWidth, max: maxWidth, invert: true,
                             previewOnly: true)
            VStack(spacing: 0) {
                header
                Divider()
                content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .frame(width: w)
        }
        .frame(maxHeight: .infinity)
        // The shadow hangs off a plain shape, not the panel: shadowing the panel made
        // every slide frame re-render the live terminal into the shadow pass.
        .background(Rectangle().fill(Color.appPanel).shadow(radius: 24, x: -6))
        .overlay(alignment: .leading) {
            Rectangle().fill(Color.appDivider).frame(width: 1)
        }
        // Esc closes it (the close button mirrors this). Only while expanded — the
        // panel is always mounted now, and an always-live cancelAction would swallow
        // Esc app-wide even when the dock is closed.
        .background(OutsideClickCollapser(oracle: oracle))
        .background {
            if oracle.expanded {
                Button("") { oracle.collapse() }
                    .keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0)
            }
        }
    }

    /// One header toolbar: title on the left, then the actions and the close button on
    /// the right, all the same borderless icon-button styling.
    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles").foregroundStyle(.tint).padding(.leading, 12)
            Text("Assistant").font(.system(size: 13, weight: .semibold))
            if let id = oracle.oracleSessionId,
               let usage = model.sessions.first(where: { $0.id == id })?.usage,
               let label = SessionUsageFormat.context(usage.contextPercent) ?? usage.badgeLabel {
                Text(label)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(pressureTint(usage.contextPressure(handoffTokens: handoffTokens)))
                    .lineLimit(1)
                    .help((usage.badgeLabel ?? label)
                        + (SessionHandoff.hint(usage, handoffTokens: handoffTokens)
                            .map { "\n" + $0 } ?? ""))
            }
            Spacer()
            headerButton("list.bullet.rectangle", help: "Activity: the Assistant's recent tool calls") {
                showingActivity.toggle()
            }
            .popover(isPresented: $showingActivity) { AssistantActivityView(assistant: oracle.assistant) }
            headerButton("square.and.pencil", help: "New chat") {
                oracle.newOracle()
            }
            headerButton(sessionRailShown ? "sidebar.right" : "sidebar.squares.right",
                         help: sessionRailShown ? "Hide the chat list" : "Show the chat list") {
                sessionRailShown.toggle()
            }
            Menu {
                Button("Tickets on the Beads board") { model.openOracleBeads() }
                if oracle.session != nil {
                    Divider()
                    Button("Repaint the terminal") { oracle.refreshChat(); oracle.focusChat() }
                    Button("Restart the assistant") { oracle.restartAgent(); oracle.focusChat() }
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("More").accessibilityLabel("More")
            headerButton("chevron.right", help: "Close (⌃Space)") { oracle.collapse() }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        // Clicking the chrome (not a button) must not park focus on the header —
        // the chat has one input and an open dock always types into it.
        .contentShape(Rectangle())
        .onTapGesture { oracle.focusChat() }
    }

    /// A header action: a borderless icon button with a tooltip and the click cursor,
    /// so every control in the header shares one look.
    private func headerButton(_ icon: String, help: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon) }
            .buttonStyle(.borderless)
            .help(help)
            .accessibilityLabel(help)
            .clickCursor()
    }

    @ViewBuilder private var content: some View {
        if let err = oracle.setupError {
            centered("The assistant can't start:\n\(err)")
        } else if !oracle.ready {
            // Same copy as the chat's own starting state: bootstrap and a spawn are
            // both "the agent is on its way", and swapping between two wordings as
            // one hands off to the other reads as a flicker.
            centered("Starting the assistant…")
        } else {
            OracleTerminalView()
        }
    }

    private func centered(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).padding(.horizontal, 16)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The Oracle agent's live chat terminal, or a starting affordance when the agent
/// isn't up. The session rail moved out of the drawer to the window's right edge
/// (`OracleGlobalRail`, mounted by RootView) so it's visible even with the dock
/// collapsed — the chat is the drawer's whole surface.
struct OracleTerminalView: View {
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        terminal
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var terminal: some View {
        if let session = oracle.session {
            // Same pattern as the main session pane (which resizes correctly): a
            // plain fill. `sizeThatFits` makes the bridged view take the proposed size.
            // GhosttyKit by default; JUANCODE_SWIFTTERM=1 falls back to SwiftTerm.
            // The resizable dock is the key glitch test case.
            Group {
                // `.id` folds in `chatRefreshToken`: the Refresh button bumps it,
                // recreating the view so it replays scrollback and repaints clean.
                if TerminalBackend.shared.useGhostty {
                    GhosttyLive(session: session, remembersSize: false,
                                focusToken: oracle.chatFocusToken,
                                onGrid: { cols, rows in oracle.rememberDockGrid(cols: cols, rows: rows) })
                        .id(TerminalIdentity(session: session, refresh: oracle.chatRefreshToken))
                } else {
                    SwiftTermLive(session: session, remembersSize: false, focusToken: oracle.chatFocusToken,
                                  onGrid: { cols, rows in oracle.rememberDockGrid(cols: cols, rows: rows) })
                        .id(TerminalIdentity(session: session, refresh: oracle.chatRefreshToken))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if case let .start(resume) = oracle.chatState {
            VStack(spacing: 8) {
                Spacer()
                Text(resume ? "This chat is paused." : "The assistant isn't running.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Button(resume ? "Resume" : "Start") { oracle.startAgent() }
                    .controlSize(.small).clickCursor()
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // A spawn/revive is in flight. The dock opens on demand whatever the agent
            // is doing, so this is the state you land in when you open over a booting
            // Oracle — a quiet placeholder, not a CTA that would start a second one.
            VStack(spacing: 8) {
                Spacer()
                ProgressView().controlSize(.small)
                Text("Starting the assistant…").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The Oracle rail's extras: the live count and the "+" that starts another Oracle,
/// at the end of the filter row.
struct OracleRailAccessory: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        let sessions = oracle.oracleSessions
        let live = sessions.filter { model.isLive($0.id) }.count
        if live == 0 {
            Text("\(sessions.count)").font(.system(size: 11)).foregroundStyle(.secondary)
        } else {
            // A live count reads at a glance; the total is in the tooltip.
            Text("\(live) live")
                .font(.system(size: 9, weight: .semibold))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Color.accentColor.opacity(0.2))
                .foregroundStyle(Color.accentColor)
                .clipShape(Capsule())
                .help("\(live) of \(sessions.count) chats running")
        }
        Menu {
            ForEach(ProviderId.allCases, id: \.self) { p in
                Button(Providers.spec(for: p).label) {
                    oracle.reveal()
                    oracle.newOracle(provider: p)
                }
            }
        } label: {
            Image(systemName: "plus")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("New chat on Claude, Codex or opencode")
        .clickCursor()
    }
}

/// A compact rail listing the running Oracle agents (you can spin up several in
/// parallel; they all live in the control dir), docked ALWAYS-VISIBLE on the
/// window's right edge (mounted by RootView, toggled from the dock header). Each
/// row shows a status-colored provider icon, status rail and title; tapping reveals
/// the chat drawer (sliding in from this edge) on that Oracle, and the "+" starts a
/// new one (juancode-cwa).
/// Only Oracle sessions appear here — never project/dispatched work.
struct OracleGlobalRail: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    /// The Oracle awaiting delete confirmation (drives the alert). Set from the
    /// row's hover ✕ and the menus' Delete — an .alert, matching the sidebar's
    /// close confirmation (dialogs don't present from context menus, juancode-05u).
    @State private var confirmingDelete: SessionMeta?
    /// The Oracle being renamed (drives the rename alert).
    @State private var renaming: SessionMeta?
    @State private var renameText = ""
    /// Free-text filter over Oracle titles (and their "Oracle N" numbers).
    @State private var query = ""
    /// Whether resting (not-live) Oracles are folded away. The rail answers "who is
    /// working right now", so idle conversations start hidden behind the footer's
    /// "Show N more" — they're still one tap away, they just don't cost a screen.
    @State private var showIdle = false
    /// Extra rows revealed past the fitted budget, one page per "Show N more" tap.
    @State private var revealed = 0
    /// Measured height of the row area. The row budget derives from it, so the rail
    /// only builds the rows that can actually be on screen instead of all of them.
    @State private var listHeight: Double = 0
    /// Approximate rendered height of one row (glyph line + subtitle + padding) —
    /// what the fitted budget divides the measured height by.
    private static let rowHeight: Double = 44

    /// The running Oracles, most-recent first (see `OracleModel.oracleSessions`).
    private var sessions: [SessionMeta] { oracle.oracleSessions }

    /// The CLI choices for a new Oracle. Which one you pick is more than a terminal:
    /// the dispatches that Oracle makes inherit it, so its agents run on the same CLI
    /// unless the dispatch names another (`OracleDispatch.resolvedProvider(default:)`).
    @ViewBuilder private var newOracleItems: some View {
        ForEach(ProviderId.allCases, id: \.self) { p in
            Button(Providers.spec(for: p).label) {
                oracle.reveal()
                oracle.newOracle(provider: p)
            }
        }
    }

    /// One rail entry: an Oracle plus the live state its row and its ordering read.
    private struct Entry: Identifiable {
        let meta: SessionMeta
        let number: Int
        let live: Bool
        let activity: SessionActivity?
        /// The user pinned this Oracle — it is never
        /// folded away with the idle ones.
        let pinned: Bool
        var id: String { meta.id }
    }

    /// Number before filtering so an Oracle keeps its spawn-order number.
    /// Pins lead the rail; sessions within each band stay newest-first.
    private func entries() -> [Entry] {
        let all = sessions
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return all.enumerated().compactMap { idx, meta in
            let number = all.count - idx
            guard q.isEmpty
                || meta.title.lowercased().contains(q)
                || "oracle \(number)".contains(q) else { return nil }
            return Entry(meta: meta, number: number,
                         live: model.isLive(meta.id), activity: model.activity(meta.id),
                         pinned: model.isPinned(meta.id))
        }.sorted {
            sessionPinnedPrecedes($0.meta, $1.meta, pinned: model.pinnedSessions)
        }
    }

    var body: some View {
        let all = entries()
        // Rows that are never folded away: the live ones, plus anything pinned — a
        // pin is a promise the row stays put, so an idle pinned Oracle must not
        // disappear behind "Show N more".
        let kept = all.filter { $0.live || $0.pinned }
        // Never fewer than 3 rows, even mid-launch before the height is measured.
        let fitted = max(3, Int(listHeight / Self.rowHeight))
        let budget = max(fitted, kept.count) + revealed
        let searching = !query.trimmingCharacters(in: .whitespaces).isEmpty
        // While filtering, every match shows — the user asked for exactly these.
        // Otherwise resting rows only join the pool once idle is revealed (or when
        // nothing is kept, so the rail is never pointlessly empty).
        let pool = (searching || showIdle || kept.isEmpty) ? all : kept
        let shown = searching ? pool : Array(pool.prefix(budget))
        let hidden = all.count - shown.count
        return VStack(spacing: 0) {
            // The panel's own header already names this ("Oracles"); the live count and
            // the "+" ride the filter row instead of a title row of their own.
            if !sessions.isEmpty {
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(.system(size: 10))
                            .foregroundStyle(query.isEmpty ? Color.secondary : Color.accentColor)
                        TextField("Filter chats…", text: $query)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11))
                            .onKeyPress(.escape) {
                                guard !query.isEmpty else { return .ignored }
                                query = ""
                                return .handled
                            }
                        if !query.isEmpty {
                            Button { query = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Clear filter (Esc)")
                            .clickCursor()
                        }
                    }
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(query.isEmpty ? Color.secondary.opacity(0.25) : Color.accentColor,
                                      lineWidth: 1))
                    OracleRailAccessory()
                }
                .padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 6)
            }
            Divider()
            if sessions.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text("No chats yet.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Menu("New chat") { newOracleItems }
                        .menuStyle(.borderlessButton)
                        .controlSize(.small)
                        .fixedSize()
                        .clickCursor()
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if all.isEmpty {
                VStack {
                    Spacer()
                    Text("No matching chats")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            // Pinned rows get their own band above Active — an idle
                            // Oracle sitting over the working ones needs to say why.
                            let groups = [
                                ("Pinned", shown.filter(\.pinned)),
                                ("Active", shown.filter { $0.live && !$0.pinned }),
                                ("Idle", shown.filter { !$0.live && !$0.pinned }),
                            ].filter { !$0.1.isEmpty }
                            // Only label the bands when more than one is on screen — with
                            // a single kind showing, a header is noise.
                            ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                                if groups.count > 1 { groupLabel(group.0) }
                                ForEach(group.1) { row($0) }
                            }
                            if hidden > 0 {
                                footerButton("Show \(hidden) more") {
                                    showIdle = true
                                    revealed += fitted
                                }
                                .id("oracle-more").panelRowFocus(.oracles, id: "oracle-more")
                            }
                            if shown.count > max(fitted, kept.count) {
                                footerButton("Show less") {
                                    showIdle = false
                                    revealed = 0
                                }
                                .id("oracle-less").panelRowFocus(.oracles, id: "oracle-less")
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .panelNavigationRows(navigationRows(shown, hidden: hidden, fitted: fitted,
                                                         canFold: shown.count > max(fitted, kept.count)))
                    .panelNavigationScroll(.oracles, proxy: proxy)
                    // The row budget follows the rail's real height, so resizing the
                    // window (or dragging the rail's edge) refits it.
                    .onGeometryChange(for: Double.self) { $0.size.height } action: { listHeight = $0 }
                }
            }
        }
        .frame(maxHeight: .infinity)
        // Match the window/terminal black (dark) instead of the old elevated gray, so
        // the rail and the top strip above it read as one surface (user: "the top
        // section should match the black bg on dark mode").
        .background(Color.appSurface)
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
        .alert("Delete \"\(confirmingDelete?.title ?? "chat")\"?", isPresented: Binding(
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

    private func navigationRows(_ shown: [Entry], hidden: Int, fitted: Int,
                                canFold: Bool) -> [PanelNavigationRow] {
        // Match the rendered Pinned / Active / Idle bands, not the pre-grouped pool.
        let ordered = shown.filter(\.pinned) + shown.filter { $0.live && !$0.pinned }
            + shown.filter { !$0.live && !$0.pinned }
        var rows = ordered.map { entry in
            let meta = entry.meta
            var actions = [
                PanelRowAction(id: "pin", label: entry.pinned ? "Unpin" : "Pin",
                               perform: { model.togglePinned(meta.id) }),
                PanelRowAction(id: "rename", label: "Rename", perform: { renameText = meta.title; renaming = meta })
            ]
            if entry.live {
                actions.append(PanelRowAction(id: "kill", label: "Kill Agent", perform: { model.killSession(meta.id) }))
            }
            actions.append(PanelRowAction(id: "delete", label: "Delete", perform: { confirmingDelete = meta }))
            return PanelNavigationRow(id: meta.id, actions: actions,
                                      isInitial: oracle.oracleSessionId == meta.id,
                                      open: { oracle.reveal(); oracle.selectOracle(meta.id); oracle.focusChat() })
        }
        if hidden > 0 {
            rows.append(PanelNavigationRow(id: "oracle-more", open: { showIdle = true; revealed += fitted }))
        }
        if canFold {
            rows.append(PanelNavigationRow(id: "oracle-less", open: { showIdle = false; revealed = 0 }))
        }
        return rows
    }

    /// A session row leads with its auto-derived title — the CLI's own model-written
    /// conversation title, picked up by the title poll (SessionTitle.swift) — so the
    /// rail reads as a list of conversations, not anonymous "Oracle N" slots. Until
    /// the CLI writes one the title is still the spawn placeholder ("<agent> · <dir>",
    /// identical for every Oracle since they share the control dir), so we fall back
    /// to the spawn-order number (oldest = 1) to keep rows distinct.
    private func row(_ entry: Entry) -> some View {
        let meta = entry.meta
        return OracleRailRow(
            meta: meta, number: entry.number,
            selected: oracle.oracleSessionId == meta.id,
            live: entry.live,
            activity: entry.activity,
            unread: model.unreadSessions.contains(meta.id),
            unseenDone: model.unseenCompletions.contains(meta.id),
            pinned: entry.pinned,
            chain: model.chain(forSession: meta.id),
            onTogglePin: { model.togglePinned(meta.id) },
            // Reveal first: tapping a row with the drawer closed slides the chat in
            // from this edge; with it open, it just switches the active Oracle.
            onSelect: { oracle.reveal(); oracle.selectOracle(meta.id) },
            onKill: model.isLive(meta.id) ? { model.killSession(meta.id) } : nil,
            onRename: { renameText = meta.title; renaming = meta },
            onDeleteRequested: { confirmingDelete = meta },
            onOpenInMain: { oracle.openAssistantChat(meta.id) })
            .id(meta.id).panelRowFocus(.oracles, id: meta.id)
    }

    /// Tiny uppercase divider between the Active and Idle groups.
    private func groupLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .textCase(.uppercase).tracking(0.5)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The list footer's paging control ("Show N more" / "Show less").
    private func footerButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickCursor()
    }
}

/// One Oracle rail row: a rounded card with the provider icon and activity-colored
/// status rail used by the sidebar, the conversation title and a compact meta line,
/// plus the same hover affordances as the sidebar's session rows — an ellipsis action
/// menu and a ✕ that deletes after confirmation (the right-click menu mirrors the
/// ellipsis).
private struct OracleRailRow: View {
    @Environment(AppModel.self) private var model
    let meta: SessionMeta
    let number: Int
    let selected: Bool
    let live: Bool
    let activity: SessionActivity?
    /// A turn-end notification is still pending for this Oracle — bolds the title.
    let unread: Bool
    /// It finished a turn while you were looking elsewhere — green until viewed.
    let unseenDone: Bool
    /// Pinned — kept visible in the rail — a pin ornament at rest, and the hover chip's
    /// pin flips to "unpin".
    let pinned: Bool
    /// The chain this Oracle is in, if any — a badge under the subtitle.
    let chain: Chain?
    let onTogglePin: () -> Void
    let onSelect: () -> Void
    /// Stop the running agent but keep the conversation in the rail (kill ≠ delete);
    /// nil when the session isn't live.
    let onKill: (() -> Void)?
    let onRename: () -> Void
    /// Ask to delete this Oracle — the caller owns the confirmation alert.
    let onDeleteRequested: () -> Void
    var onOpenInMain: (() -> Void)?
    @State private var hovering = false
    @State private var showingActionsMenu = false

    var body: some View {
        let placeholder = meta.title.hasPrefix(Providers.spec(for: meta.provider).label + " ·")
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            ProviderIcon(provider: meta.provider, tint: meta.provider.brandColor,
                         working: live && activity == .busy)
                .alignmentGuide(.firstTextBaseline) {
                    $0[VerticalAlignment.center] + NSFont.systemFont(ofSize: 13).capHeight / 2
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(placeholder ? "Chat \(number)" : meta.title)
                    .font(.system(size: 13, weight: unread ? .semibold : .regular))
                    .lineLimit(1)
                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                // A chain named after its Oracle would just repeat the title above.
                if let chain, chain.name != (placeholder ? "Chat \(number)" : meta.title) {
                    ChainBadge(chain: chain, member: ChainMemberRef(kind: .session, ref: meta.id))
                }
            }
            Spacer(minLength: 0)
            // A pinned row says so at rest — the hover chip carries the state the
            // rest of the time, and a row sitting on top for no visible reason
            // reads as a bug.
            if pinned, !hovering, !model.panelNavigation.isFocused(.oracles, row: meta.id) {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .padding(.top, 3)
                    .help("Pinned — kept visible in the rail")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Floated, not laid out — same reason as the sidebar rows: inline they stole
        // width from the title, so it re-truncated the moment the pointer arrived.
        .overlay(alignment: .trailing) { hoverActions }
        .background(RoundedRectangle(cornerRadius: 7).fill(rowFill))
        .overlay(alignment: .leading) {
            AgentWorkRail(working: live && activity == .busy, tint: statusRailColor)
                .frame(width: 3)
                .help(statusRailHelp)
                .accessibilityLabel(statusRailHelp)
        }
        .overlay(RoundedRectangle(cornerRadius: 7)
            .strokeBorder(selected ? Color.accentColor.opacity(0.5) : Color.clear, lineWidth: 1))
        .opacity(live ? 1 : 0.62)
        .padding(.horizontal, 6).padding(.vertical, 1.5)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        // Wheel button = stop this Oracle's agent, same as the sidebar rows
        // (browser-tab style). The kill, never the delete: a stray middle click
        // costs a resume, not the session or its history. Inert with no live agent.
        .onMiddleClick(enabled: onKill != nil) { onKill?() }
        .onHover { hovering = $0 }
        .contextMenu { menuItems }
        .help(meta.title)
        .clickCursor()
    }

    private var rowFill: Color {
        if selected { return Color.accentColor.opacity(0.2) }
        return hovering ? Color.appHairline(0.07) : Color.clear
    }

    private var statusRailColor: Color {
        SessionStatusAppearance.color(live: live, activity: activity, unread: unread, unseenDone: unseenDone)
    }

    private var statusRailHelp: String {
        SessionStatusAppearance.help(live: live, activity: activity, unread: unread, unseenDone: unseenDone)
    }

    /// Meta line under the title: when it started and its usage rollup once the CLI
    /// reports one — the same vocabulary as sidebar rows. No "Oracle N": the title
    /// already carries it until the CLI writes a real one, and it cost the context
    /// figure its room.
    private var subtitle: String {
        var parts = [SessionDateFormat.compact(msSinceEpoch: meta.createdAt)]
        // Only non-default CLIs are named: with every Oracle on claude the badge would
        // be noise, and the rail's width is the scarce thing here.
        if meta.provider != .claude { parts.insert(Providers.spec(for: meta.provider).label, at: 0) }
        if let label = meta.usage?.badgeLabel { parts.append(label) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var hoverActions: some View {
        if HintController.shared.isActive || hovering || showingActionsMenu
            || model.panelNavigation.isFocused(.oracles, row: meta.id) {
            RowHoverActions(menuContent: { AnyView(menuItems) },
                            menuHelp: "Chat actions",
                            showingMenu: $showingActionsMenu,
                            onTogglePin: onTogglePin,
                            pinned: pinned,
                            onKill: onKill,
                            glyphSize: 11)
        }
    }

    @ViewBuilder private var menuItems: some View {
        if let onOpenInMain { Button("Open in Main Pane", action: onOpenInMain) }
        Button("Rename…", action: onRename)
        Button(pinned ? "Unpin" : "Pin", action: onTogglePin)
        if let onKill {
            // Stop a stuck/looping Oracle without discarding its conversation —
            // it stays in the rail and can be resumed by selecting it.
            Button("Kill Agent", role: .destructive, action: onKill)
        }
        // Routed through the confirm alert.
        Button("Delete", role: .destructive, action: onDeleteRequested)
    }
}

/// Collapses the dock on a left click anywhere left of the panel, without consuming
/// the click. Only an NSEvent monitor sees the press before its target does, which is
/// what lets the click both close the dock and land on what was under it. Clicks to
/// the panel's right (the Oracle rail) are left alone: the rail drives the dock.
private struct OutsideClickCollapser: NSViewRepresentable {
    let oracle: OracleModel

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak v] event in
            MainActor.assumeIsolated {
                guard oracle.expanded, let v, let window = v.window,
                      event.window === window, window.attachedSheet == nil else { return }
                let panel = v.convert(v.bounds, to: nil)
                if event.locationInWindow.x < panel.minX { oracle.collapse() }
            }
            return event
        }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let m = coordinator.monitor { NSEvent.removeMonitor(m) }
        coordinator.monitor = nil
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator { var monitor: Any? }
}
