import SwiftUI
import JuancodeCore
import JuancodeClient
import JuancodeWire

// The session panel on the Agents at work map (juancode-l4im.7): selecting a pebble opens
// its session at the right, at one of three snap widths. Design: designs/pebbles-v2-fable.fig,
// frames 'Inspect terminal', 'Inspect transcript', 'Session work width', 'Session focus' and
// 'Solo session'.
//
// juancode-l4im.20 added the design's ⌘[ ⌘] ⌘↑ ⌘\ keys (routed by the window key monitor, so a
// focused terminal cannot swallow them) and Hand off, which calls the sidecar's handoff
// through `handOffSession`.
//
// The terminal is the Sessions view's own `GhosttyLive` on the same live session, so every
// keystroke takes the one input path the Sessions view uses. While the panel hosts it,
// `AppModel.agentMapTerminalHost` hides that session's pooled pane underneath, so one
// session never has two live surfaces driving its grid. Pop out (juancode-l4im.25) moves the
// terminal to its own window (`SessionPopOuts`) and leaves a 'Bring back' placeholder here.

/// The panel's two snap widths (no Peek, owner 2026-12-13).
enum AgentMapPanelWidth: CaseIterable {
    /// Typing goes to the pty; the list keeps its one-column 424, or the owner drags the divider to any width.
    case work
    /// Full terminal width, available through the existing keyboard shortcut.
    case focus

    static let peekWidth = 521.0
    static let mapAtWork = 424.0

    func width(in total: Double) -> Double {
        switch self {
        case .work: max(min(Self.peekWidth, total), total - Self.mapAtWork)
        case .focus: total
        }
    }

    var name: String {
        switch self {
        case .work: "Work"
        case .focus: "Focus"
        }
    }

    /// The width a drag released at `width` snaps to.
    static func snap(_ width: Double, in total: Double) -> AgentMapPanelWidth {
        allCases.min { abs($0.width(in: total) - width) < abs($1.width(in: total) - width) } ?? .work
    }

    /// The narrowest free width: about 60 columns of terminal plus the panel's padding.
    static let minFree = 480.0
    /// The narrowest map a free width leaves; wider than that, the drag is Focus.
    static let mapStrip = 240.0
    /// How close a release must come to Work or Focus to snap to it.
    static let snapDistance = 28.0

    /// Where a divider drag released at `width` lands (juancode-l4im.37): a snap width
    /// when it comes near one, else a free width, which is Work at that size.
    static func settle(_ width: Double, in total: Double) -> (mode: AgentMapPanelWidth, free: Double?) {
        let w = min(max(width, min(minFree, total)), total)
        let near = snap(w, in: total)
        if abs(near.width(in: total) - w) <= snapDistance { return (near, nil) }
        if total - w < mapStrip { return (.focus, nil) }
        return (.work, w)
    }

    /// The panel's width: Work at the owner's free width when there is one, kept within
    /// the limits as the window changes size.
    func width(in total: Double, free: Double) -> Double {
        guard self == .work, free > 0 else { return width(in: total) }
        return min(max(free, min(Self.minFree, total)), max(min(Self.minFree, total), total - Self.mapStrip))
    }

    /// The panel's width beside a PRs or Tickets panel `side` wide (juancode-l4im.61): it sizes
    /// within what the side panel leaves, and takes all of that, the map collapsed, when the map
    /// would be narrower than its strip.
    func width(in total: Double, free: Double, beside side: Double) -> Double {
        let room = max(0, total - side)
        let w = width(in: room, free: free)
        return room - w < Self.mapStrip ? room : w
    }

    /// The narrowest usable width for the PRs panel.
    static let minPrsWidth = 320.0

    /// The allowed width range for the PRs panel in a window `total` wide:
    /// down to `minPrsWidth` (clamped to `total`) and up to `total` when alone,
    /// or leaving `minFree` for an open beside session panel.
    static func prsWidthBounds(in total: Double, besideSession: Bool) -> ClosedRange<Double> {
        let safeTotal = max(0, total.isFinite ? total : 0)
        let lower = min(minPrsWidth, safeTotal)
        let upper = besideSession ? max(lower, safeTotal - minFree) : safeTotal
        return lower...upper
    }

    /// Clamps a preferred PRs panel width into `prsWidthBounds(in:besideSession:)`,
    /// falling back to `peekWidth` when the stored width is non-positive or non-finite.
    static func prsWidth(_ preferred: Double, in total: Double, besideSession: Bool) -> Double {
        let bounds = prsWidthBounds(in: total, besideSession: besideSession)
        let value = preferred.isFinite && preferred > 0 ? preferred : peekWidth
        return min(max(value, bounds.lowerBound), bounds.upperBound)
    }

    /// ⌘\ toggles Work and Focus.
    var next: AgentMapPanelWidth { self == .work ? .focus : .work }
}

/// The panel keys the design names (juancode-l4im.20): ⌘[ ⌘] siblings, ⌘↑ the dispatcher,
/// ⌘\ the panel width. Nothing else is taken from the terminal.
enum AgentMapPanelKey: Equatable {
    case previousSibling, nextSibling, dispatcher, cycleWidth, close, focusTerminal

    init?(command: Bool, otherModifiers: Bool, key: String?, upArrow: Bool) {
        guard command, !otherModifiers else { return nil }
        if upArrow { self = .dispatcher; return }
        switch key {
        case "[": self = .previousSibling
        case "]": self = .nextSibling
        case "\\": self = .cycleWidth
        case "w": self = .close
        default: return nil
        }
    }

    init?(_ event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .shift, .control, .option])
        self.init(command: mods.contains(.command), otherModifiers: mods != .command,
                  key: event.charactersIgnoringModifiers, upArrow: event.keyCode == 126)
    }
}

struct AgentMapSessionPanel: View {
    enum Tab: CaseIterable { case terminal, transcript, details }

    @Environment(AppModel.self) private var model
    let session: MapSession
    let crumb: [String]
    /// The pebble that dispatched this one, for ⌘↑.
    let dispatcher: String?
    /// No chain and no dispatcher: the panel says so and offers to start a chain (juancode-l4im.39).
    let unchained: Bool
    /// Pebbles around the same dispatcher, this one included, for Focus's list.
    let siblings: [MapSession]
    let siblingsTitle: String
    @Binding var width: AgentMapPanelWidth
    /// Owned by the map so a tucked session resumes on the tab it was left on.
    @Binding var tab: Tab
    let select: (String) -> Void
    /// '‹ Map': hand the keyboard back to the map.
    let backToMap: () -> Void
    /// ⌘W, ⌘. and 'Tuck ›': slide the panel to the map's edge; the session keeps running.
    let tuck: () -> Void
    /// 'x': close it for real, off the edge too.
    let close: () -> Void
    /// True while the enclosing map panel is animating a width/height change.
    var deferResize: Bool = false

    /// Bumped to move the keyboard into the terminal when returning to Terminal or switching sessions.
    @State private var focusTerminal = 0
    @State private var confirmingHandoff = false
    @State private var startingChain = false
    @State private var keysOwner = UUID()
    @State private var fontPoints = TerminalFontZoom.points(forLevel: TerminalZoom.shared.level)

    private var meta: SessionMeta? { model.sessions.first { $0.id == session.id } }
    private var poppedOut: Bool { model.sessionPopOuts.poppedOut.contains(session.id) }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                header
                tabs
                AgentMapShellStack {
                    content.padding(.horizontal, 16).padding(.bottom, 8)
                        .overlay(alignment: .bottomTrailing) { if let meta { HandoffStatusCard(meta: meta) } }
                }
                footer
            }
        }
        .background(AgentMapStyle.canvas)
        .overlay(alignment: .leading) { Rectangle().fill(AgentMapStyle.groundEdge).frame(width: 1) }
        .clipped()
        .background {
            // ⌘. tucks the panel and returns to the map; Esc stays with the CLI.
            Button("Tuck the panel", action: tuck).keyboardShortcut(".", modifiers: .command)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .onAppear {
            model.attachRunningMapSession(session.id)
            model.noteLivePaneVisible(session.id)
            model.agentMapPanelKeys = (session.id, handle)
            model.agentMapPanelKeysOwner = keysOwner
            if tab == .terminal, !model.suppressTerminalAutoFocus, !model.shellFocusPending { focusTerminal &+= 1 }
        }
        .onDisappear { if model.agentMapPanelKeysOwner == keysOwner { model.agentMapPanelKeys = nil } }
        .onChange(of: tab) { _, new in
            if new == .terminal { focusTerminal &+= 1 }
        }
        .onChange(of: session.id) { _, id in
            model.agentMapPanelKeys = (id, handle)
            if tab == .terminal { focusTerminal &+= 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: TerminalZoom.didChange)) { _ in
            fontPoints = TerminalFontZoom.points(forLevel: TerminalZoom.shared.level)
        }
    }

    private func handle(_ key: AgentMapPanelKey) {
        switch key {
        case .previousSibling, .nextSibling:
            guard let i = siblings.firstIndex(where: { $0.id == session.id }), siblings.count > 1 else { return }
            let step = key == .nextSibling ? 1 : -1
            select(siblings[(i + step + siblings.count) % siblings.count].id)
        case .dispatcher: dispatcher.map(select)
        case .focusTerminal:
            tab = .terminal
            focusTerminal &+= 1
        case .cycleWidth: width = width.next
        case .close: tuck()
        }
    }

    // MARK: Header

    private var header: some View {
        return VStack(alignment: .leading, spacing: 10) {
            if let cwd = meta?.cwd, !cwd.isEmpty {
                Text((cwd as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(AgentMapStyle.labelDim)
                    .lineLimit(1).truncationMode(.middle).help(cwd)
            }
            HStack(alignment: .center, spacing: 10) {
                Canvas { ctx, size in
                    PebbleArt.draw(&ctx, status: session.status, provider: session.provider, at: CGPoint(x: size.width / 2, y: size.height / 2),
                                   diameter: 26)
                }
                .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                        .lineLimit(1)
                    Text(facts).font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
                    if let meta, let chain = model.chain(forSession: session.id),
                       let ticket = chain.members.first(where: { $0.kind == .session && $0.ref == session.id })?.ticket ?? chain.epic {
                        Button("\(ticket) ↗") {
                            model.openBeads(project: meta.cwd)
                            model.beadsBoard.ticket = ticket
                        }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.accent)
                    }
                    if !crumb.isEmpty {
                        Text(crumb.joined(separator: " › ")).font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Button(action: tuck) {
                    Text("Tuck ›").font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).stroke(AgentMapStyle.groundEdge))
                }
                .buttonStyle(.plain).clickCursor()
                .help("Tuck it to the map's edge; it keeps running (⌘W or ⌘.)")
                MapCloseButton(action: close)
                    .foregroundStyle(AgentMapStyle.labelDim).clickCursor()
                    .help("Close the panel")
            }
        }
        .padding(16)
    }

    private var soloNote: some View {
        let started = meta.map { Date(timeIntervalSince1970: Double($0.createdAt) / 1000) }
        return VStack(alignment: .leading, spacing: 2) {
            Text("No chain. No dispatcher.").font(.system(size: 12, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
            if let started {
                Text("Started by you \(Calendar.current.isDateInToday(started) ? "at" : "on") "
                     + started.formatted(date: Calendar.current.isDateInToday(started) ? .omitted : .abbreviated, time: .shortened) + ".")
                    .font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7).stroke(AgentMapStyle.groundEdge))
    }

    @ViewBuilder private var startChainButton: some View {
        if unchained, let meta {
            VStack(spacing: 6) {
                Button {
                    startingChain = true
                    Task { await model.startChain(fromSession: meta); startingChain = false }
                } label: {
                    Text(startingChain ? "Starting a chain…" : "Start a chain from this session")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                        .frame(maxWidth: .infinity).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 7).stroke(AgentMapStyle.groundEdge))
                }
                .buttonStyle(.plain).clickCursor().disabled(startingChain)
                .help("Make a chain named after this session, with it as the lead")
                Text("It stays a bare pebble until it dispatches someone.")
                    .font(.system(size: 10.5)).foregroundStyle(AgentMapStyle.labelDim)
            }
        }
    }

    private var facts: String {
        var parts = [session.role?.capitalized, AgentMapStyle.name(session.status.state)].compactMap { $0 }
        if let meta {
            parts.append(meta.provider.rawValue)
            if let m = meta.usage?.model ?? meta.pinnedModel { parts.append(m) }
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var contextBar: some View {
        if let usage = meta?.usage, let f = usage.contextFraction, let window = usage.contextWindow {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("CONTEXT").font(.system(size: 9, weight: .semibold)).foregroundStyle(AgentMapStyle.labelDim)
                    Spacer()
                    Text("\(Int((f * 100).rounded()))% · \(Self.k(usage.contextTokens ?? 0)) of \(Self.k(window))")
                        .font(.system(size: 10).monospacedDigit()).foregroundStyle(AgentMapStyle.label)
                }
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.1))
                        Capsule().fill(Color.white.opacity(0.75)).frame(width: g.size.width * min(1, f))
                    }
                }
                .frame(height: 3)
            }
        }
    }

    private static func k(_ n: Int) -> String { n >= 1000 ? "\(n / 1000)k" : "\(n)" }

    // MARK: Tabs

    private var tabs: some View {
        HStack(spacing: 4) {
            ForEach(Tab.allCases, id: \.self) { t in
                Button {
                    if t == .terminal {
                        model.suppressTerminalAutoFocus = false
                        if tab == .terminal { focusTerminal &+= 1 }
                    }
                    if tab != t { LocalAnalytics.track("map.sessionTab.\(t)") }
                    tab = t
                } label: {
                    Text(Self.tabName(t)).font(.system(size: 12, weight: t == tab ? .semibold : .regular))
                        .foregroundStyle(t == tab ? AgentMapStyle.label : AgentMapStyle.labelDim)
                        .padding(.horizontal, 11).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(t == tab ? Color.white.opacity(0.1) : .clear))
                }
                .buttonStyle(.plain).clickCursor()
            }
            Spacer()
            if tab == .terminal, !poppedOut, model.liveSession(session.id) != nil {
                HStack(spacing: 5) {
                    let state = session.status.state
                    if state.isRunning {
                        WorkingSpinner(color: AgentMapStyle.color(state))
                    } else {
                        Circle().fill(AgentMapStyle.color(.done)).frame(width: 6, height: 6)
                    }
                    Text(state.isRunning ? AgentMapStyle.name(state) : "Live").font(.system(size: 11))
                        .foregroundStyle(AgentMapStyle.labelDim)
                }
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 8)
    }

    private static func tabName(_ t: Tab) -> String {
        switch t {
        case .terminal: "Terminal"
        case .transcript: "Transcript"
        case .details: "Details"
        }
    }

    @ViewBuilder private var content: some View {
        switch tab {
        case .terminal:
            Group {
                if poppedOut {
                    PoppedOutPlaceholder(sessionId: session.id)
                } else {
                    AgentMapTerminal(sessionId: session.id, focusToken: focusTerminal, deferResize: deferResize)
                }
            }
                // The terminal's own host takes file drops; this catches the ones that land on
                // the panel around it instead, with the same result.
                .dropDestination(for: URL.self) { urls, _ in dropFiles(urls) }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.white.opacity(0.35)))
        case .transcript:
            AgentMapTranscript(sessionId: session.id)
        case .details:
            details
        }
    }

    private func dropFiles(_ urls: [URL]) -> Bool {
        let paths = urls.filter(\.isFileURL).map(\.path)
        guard !poppedOut, !paths.isEmpty, let live = model.liveSession(session.id) else { return false }
        live.write(terminalDropText(paths))
        return true
    }

    private var details: some View {
        let rows: [(String, String?)] = [
            ("Title", meta?.title), ("Role", session.role), ("State", AgentMapStyle.name(session.status.state)),
            ("Provider", meta?.provider.rawValue), ("Model", meta?.usage?.model ?? meta?.pinnedModel),
            ("Directory", meta?.effectiveCwd), ("Where", crumb.isEmpty ? "Unchained" : crumb.joined(separator: " › ")),
            ("Dispatched by", meta?.parentSessionId.flatMap { p in model.sessions.first { $0.id == p }?.title ?? p }),
            ("Earlier sessions", session.predecessors.isEmpty ? nil : "\(session.predecessors.count)"),
            ("Session", session.id),
        ]
        return ScrollView {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 8) {
                ForEach(rows.filter { $0.1 != nil }, id: \.0) { row in
                    GridRow {
                        Text(row.0).foregroundStyle(AgentMapStyle.labelDim)
                        Text(row.1 ?? "").foregroundStyle(AgentMapStyle.label).textSelection(.enabled)
                    }
                }
            }
            .font(.system(size: 12))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button("Open session ↗") { model.openSessionFromMap(session.id) }
                Spacer(minLength: 4)
                Menu("Session") {
                    if TerminalBackend.shared.useGhostty, model.isLive(session.id) {
                        Button("Refresh Terminal") { model.mapStore.refreshTerminal(session.id) }
                        Button("Deep Refresh (restart and resume)") { Task { await model.deepRefresh(session.id) } }
                            .disabled(model.isActivating(session.id))
                    }
                    if !poppedOut, TerminalBackend.shared.useGhostty, model.liveSession(session.id) != nil {
                        Button("Pop out") {
                            let id = session.id, title = session.title
                            model.sessionPopOuts.popOut(id) { SessionPopOuts.window(for: id, title: title, model: model) }
                        }
                    }
                    if meta?.kind == .agent, model.isLive(session.id) {
                        Button(model.handoffsInFlight.contains(session.id) ? "Handing off…" : "Hand off…") {
                            confirmingHandoff = true
                        }.disabled(model.handoffsInFlight.contains(session.id))
                    }
                    if unchained, let meta {
                        Button(startingChain ? "Starting a chain…" : "Start a chain") {
                            startingChain = true
                            Task { await model.startChain(fromSession: meta); startingChain = false }
                        }.disabled(startingChain)
                    }
                    Button("Toggle terminal width (⌘\\)") { width = width.next }
                    Button("Tuck to map (⌘.)", action: tuck)
                }.fixedSize()
            }
            HStack {
                Text("⌘[ ⌘] siblings · ⌘↑ dispatcher · ⌘+ ⌘− text size · ⌘\\ width · ⌘. map")
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                Text("\(Int(fontPoints)) pt")
            }.font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
        }
        .font(.system(size: 11)).padding(.horizontal, 16).padding(.bottom, 12)
        .confirmationDialog("Hand off “\(session.title)” to a fresh session?",
                            isPresented: $confirmingHandoff, titleVisibility: .visible) {
            Button("Hand Off") { model.handOffSession(session.id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It writes a short note first, which can take up to 15 minutes. The new session "
                 + "starts in the same checkout with the note, then this one goes to sleep.")
        }
    }

}

/// The session's live terminal: the Sessions view's `GhosttyLive` on the same session, so
/// input takes the same path. Registers itself as the host so the pooled pane steps aside.
struct AgentMapTerminal: View {
    @Environment(AppModel.self) private var model
    let sessionId: String
    let focusToken: Int
    var deferResize: Bool = false
    /// False for the split pane without the keyboard: it renders but never takes focus itself.
    var active = true
    /// One half of two panes side by side.
    var split = false
    var onFocused: (() -> Void)?
    @State private var owner = UUID()

    private func host() {
        model.agentMapTerminalHost = sessionId
        model.agentMapTerminalHostOwner = owner
    }

    var body: some View {
        // The terminal view's own state views (juancode-givn.8), as overlays so the grid never resizes.
        let meta = model.sessions.first { $0.id == sessionId }
        content(meta)
            .overlay(alignment: .topLeading) { SessionRestoredBadges(id: sessionId) }
            .overlay { if let meta { SessionBootingOverlay(meta: meta) } }
            .overlay(alignment: .topTrailing) {
                if let stat = model.changeBadge(sessionId) {
                    ChangeReviewBanner(counts: stat.counts) { model.openChanges(for: sessionId) }
                        .hintTarget { model.openChanges(for: sessionId) }
                        .padding(10)
                }
            }
    }

    @ViewBuilder private func content(_ meta: SessionMeta?) -> some View {
        let _ = model.activityBox(sessionId)?.activity
        // Read while live too, so a kill or a revive redraws this pane.
        let _ = model.panePhase(sessionId)
        if TerminalBackend.shared.useGhostty, let session = model.liveSession(sessionId) {
            // New sessions spawn at the settled panel's size, never at a split half's, a mid-slide one
            // or the shorter one above open shells.
            MapLiveTerminal(session: session, sessionId: sessionId, focusToken: focusToken,
                        remembersSize: !split && !deferResize && !model.bottomTerminalShown,
                        autoFocusOnAppear: active && !model.suppressTerminalAutoFocus && !model.shellFocusPending,
                        deferResize: deferResize, passive: !active, onFocused: onFocused)
                // A reactivation mints a new live session behind the same id: a new surface.
                .id(ObjectIdentifier(session))
                // ⌘F on the map finds here (juancode-l4im.63), as it does over the Sessions view's pane.
                .overlay(alignment: .top) {
                    if active, model.showingFindBar { TerminalFindBar(sessionId: sessionId) }
                }
                .onAppear {
                    model.noteLivePaneVisible(sessionId)
                    if active { host() }
                }
                .onChange(of: active) { _, on in if on { host() } }
                .onChange(of: ObjectIdentifier(session)) { _, _ in
                    model.noteLivePaneVisible(sessionId)
                }
                .onDisappear {
                    if model.agentMapTerminalHostOwner == owner { model.agentMapTerminalHost = nil }
                    if active { model.showingFindBar = false }
                }
        } else if let meta {
            NonLiveSessionPane(meta: meta) { unavailable }
        } else {
            unavailable
        }
    }

    private var unavailable: some View {
        VStack(spacing: 10) {
            Text(model.liveSession(sessionId) == nil ? "This session is not running." : "The map hosts Ghostty terminals only.")
                .font(.system(size: 12)).foregroundStyle(AgentMapStyle.labelDim)
            Button("Open session") { model.openSessionFromMap(sessionId) }.controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.25))
    }
}

/// A read-only chat projection of the session (`/messages`), re-read while shown.
private struct AgentMapTranscript: View {
    let sessionId: String
    @State private var messages: [ChatTranscript.Message] = []
    @State private var loaded = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(messages) { m in row(m) }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.vertical, 8)
            }
            .onChange(of: messages.last?.seq) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
        }
        .overlay {
            if loaded && messages.isEmpty {
                Text("No transcript for this session").font(.system(size: 12)).foregroundStyle(AgentMapStyle.labelDim)
            }
        }
        .task(id: sessionId) { await follow() }
    }

    @ViewBuilder private func row(_ m: ChatTranscript.Message) -> some View {
        switch m.role {
        case "user":
            Text(m.text).font(.system(size: 12)).foregroundStyle(AgentMapStyle.label).textSelection(.enabled)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.07)))
        case "assistant":
            Text(m.text).font(.system(size: 12)).foregroundStyle(AgentMapStyle.label).textSelection(.enabled)
        default:
            Text([m.tool, m.text.split(separator: "\n").first.map(String.init)].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
        }
    }

    private func follow() async {
        messages = []; loaded = false
        guard let url = URL(string: "\(Config.rustCoreBaseURL)/api/sessions/\(sessionId)/messages?limit=200") else { return }
        while !Task.isCancelled {
            if let (data, response) = try? await URLSession.shared.data(from: url),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let body = try? JSONDecoder().decode(ChatTranscript.Page.self, from: data) {
                if body.messages != messages { messages = body.messages }
                loaded = true
            }
            await Nap.duration(.seconds(3))
        }
    }
}

/// Rebuild + replay on explicit refresh, otherwise reuses the pooled Ghostty surface.
struct MapLiveTerminal: View {
    @Environment(AppModel.self) private var model
    let session: any LiveSession
    let sessionId: String
    let focusToken: Int
    var remembersSize = false
    var autoFocusOnAppear: Bool = true
    var deferResize: Bool = false
    var passive = false
    var onFocused: (() -> Void)?
    @State private var resync = 0
    @State private var refreshResyncTask: Task<Void, Never>?

    var body: some View {
        let refresh = model.mapStore.terminalRefresh[sessionId, default: 0]
        let pool = GhosttySurfacePool.forModel(model)
        let poolKey = GhosttySurfacePool.key(for: session, sessionId: sessionId, in: model)
        GhosttyLive(session: session, remembersSize: remembersSize, focusToken: focusToken,
                    resyncToken: model.terminalResyncToken &+ resync,
                    autoFocusOnAppear: autoFocusOnAppear, passive: passive, onFocused: onFocused,
                    onOpenRef: { model.openTerminalRef($0) },
                    onOpenPath: { model.openEditorOverlay(sessionId, file: $0, line: $1) }, deferResize: deferResize,
                    pool: pool, poolKey: poolKey, signpostOpen: true)
            .id(poolKey)
            .onChange(of: refresh) { _, newRefresh in
                guard newRefresh > 0 else { return }
                refreshResyncTask?.cancel()
                refreshResyncTask = Task { @MainActor in
                    // Let the replacement surface attach and replay before requesting a redraw.
                    await Nap.ms(600)
                    guard !Task.isCancelled else { return }
                    resync &+= 1
                }
            }
            .onDisappear {
                refreshResyncTask?.cancel()
                refreshResyncTask = nil
            }
    }
}
