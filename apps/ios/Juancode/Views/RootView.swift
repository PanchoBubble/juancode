import JuancodeWire
import SwiftUI

/// The selected session full-screen, with the action dock floating bottom-right
/// (juancode-3aq8.10). + and Active open as popovers that spring from their button;
/// ☰ opens the chat drawer.
struct RootView: View {
    let core: RemoteCore
    @Binding var selected: String?
    let manageDevices: () -> Void
    @State private var drawer = false
    @State private var panel: Panel?
    @State private var popover: Popover?
    @AppStorage("dockHidden") private var dockCollapsed = true
    // Where the dock was dragged to, from its bottom-right home (press and hold, then drag).
    @AppStorage("dockX") private var dockX = 0.0
    @AppStorage("dockY") private var dockY = 0.0
    @GestureState private var drag = CGSize.zero
    @State private var lifted = false
    @State private var keyboardUp = false

    enum Panel: Hashable, Identifiable {
        case projects, project(String), search, chains, prs, needsYou
        var id: Self { self }
    }
    enum Popover { case new, active, keys }


    private var current: SessionMeta? { core.sessions.first { $0.id == selected } }
    // On the left half the popover opens to the dock's right, so it stays on screen.
    private var flipped: Bool { dockX < -Double(UIScreen.main.bounds.width) / 2 }
    /// Hidden while typing (juancode-3aq8.10), unless the Keys popover was opened on purpose.
    private var dockShown: Bool { !keyboardUp || popover == .keys }

    var body: some View {
        NavigationStack {
            Group {
                if let id = selected {
                    SessionView(core: core, sessionId: id, manageDevices: manageDevices,
                                openChains: { popover = nil; panel = .chains },
                                compact: keyboardUp).id(id)
                        // A session past the Mac's load limit (juancode-bknf), opened by id.
                        .task(id: id) { await core.ensureSession(id) }
                } else {
                    ContentUnavailableView {
                        Label("No session", systemImage: "terminal")
                    } description: {
                        Text(core.lastError ?? "Tap ⌃ for actions, then ☰ or ⚡︎.")
                    }
                }
            }
            .toolbar {
                // With a session open, SessionView draws its own header around the line.
                if selected == nil {
                    ToolbarItem(placement: .topBarLeading) { StatusLine(core: core, sessionId: nil, manageDevices: manageDevices) }
                        .hidingSharedBackground()
                }
            }
        }
        .overlay {
            // The keypad leaves the terminal visible and live, so you can watch what the keys do.
            if popover != nil, popover != .keys {
                Color.black.opacity(0.4).ignoresSafeArea()
                    .onTapGesture { withAnimation(.spring(duration: 0.3)) { popover = nil } }
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if dockShown {
                VStack(alignment: flipped ? .leading : .trailing, spacing: 8) {
                    HStack(alignment: .bottom, spacing: 10) {
                        if !flipped, let popover { popoverCard(popover) }
                        // The drag lives on the dock, not the card: on the card it ate taps on the provider picker.
                        ActionDock(core: core, popover: popover, hasSession: selected != nil,
                                   expanded: !dockCollapsed) { tap($0) }
                            .simultaneousGesture(moveDock)
                        if flipped, let popover { popoverCard(popover) }
                    }
                    dockToggle.simultaneousGesture(moveDock)
                }
                .padding(.trailing, 12)
                .padding(.bottom, 72) // clear the input bar
                .scaleEffect(lifted ? 1.04 : 1)
                .offset(x: dockX + drag.width, y: dockY + drag.height)
                .sensoryFeedback(.impact, trigger: lifted) { _, up in up }
                .transition(.opacity)
            }
        }
        .accessibilityHidden(drawer)
        .overlay(alignment: .leading) {
            if drawer {
                Color.black.opacity(0.45).ignoresSafeArea()
                    .onTapGesture { closeDrawer() }
                    .accessibilityHidden(true)
                    .transition(.opacity)
                SessionDrawer(core: core, selected: selected, open: open,
                              newAssistant: { closeDrawer(); core.openAssistant(open) },
                              openProject: { closeDrawer(); panel = .project($0) },
                              newChat: { closeDrawer(); tap(.new) },
                              allProjects: { closeDrawer(); panel = .projects })
                    .containerRelativeFrame(.horizontal) { width, _ in min(330, width * 0.85) }
                    .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { value in
                        if value.translation.width < -40 { closeDrawer() }
                    })
                    .accessibilityAction(.escape) { closeDrawer() }
                    .transition(.move(edge: .leading))
            } else if popover == nil {
                Color.clear.frame(width: 16).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 12).onEnded { value in
                        if value.translation.width > 40 { tap(.projects) }
                    })
            }
        }
        .sheet(item: $panel) { p in
            Group {
                switch p {
                case .project(let path): NavigationStack { ProjectSessionsView(core: core, path: path, open: open) }
                case .projects: ProjectsView(core: core, open: open)
                case .search: SearchView(core: core, open: open)
                case .chains: ChainsView(core: core, open: open)
                case .prs: NavigationStack { PrListView(core: core, open: open).navigationTitle("PRs") }
                case .needsYou:
                    NavigationStack {
                        NeedsYouView(core: core, open: open)
                            .navigationTitle("Needs you")
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
        .preferredColorScheme(.dark)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            withAnimation(.snappy) {
                keyboardUp = true
                if popover != .keys { popover = nil }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(.snappy) { keyboardUp = false }
        }
        .task { core.start() }
    }

    private var moveDock: some Gesture {
        LongPressGesture(minimumDuration: 0.35)
            .sequenced(before: DragGesture(coordinateSpace: .global))
            .updating($drag) { value, state, _ in
                if case .second(true, let d?) = value { state = d.translation }
            }
            .onChanged { value in
                if case .second(true, _) = value, !lifted { withAnimation(.snappy) { lifted = true } }
            }
            .onEnded { value in
                withAnimation(.snappy) { lifted = false }
                guard case .second(true, let d?) = value else { return }
                // shortcut: clamps to the screen size, not the safe area; good enough for a phone.
                let b = UIScreen.main.bounds
                dockX = min(0, max(-Double(b.width) + 80, dockX + d.translation.width))
                dockY = min(0, max(-Double(b.height) + 260, dockY + d.translation.height))
            }
    }

    /// Always on screen so the dock can come back; a dot stands in for the hidden waiting badge.
    private var dockToggle: some View {
        let waiting = dockCollapsed && core.sessions.contains(where: core.isWaiting)
        return Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { popover = nil; dockCollapsed.toggle() }
        } label: {
            // Stays put: the items do the moving. Just a quiet symbol swap.
            Image(systemName: dockCollapsed ? "chevron.up" : "chevron.down")
                .font(.system(size: 15, weight: .bold)).foregroundStyle(Tok.text)
                .contentTransition(.symbolEffect(.replace.downUp))
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(Tok.surface2))
                .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
                .overlay(alignment: .topTrailing) {
                    if waiting { Circle().fill(Tok.waiting).frame(width: 10, height: 10) }
                }
                .frame(width: 52) // centred under the + button
        }
        .accessibilityLabel(dockCollapsed ? "Show actions" : "Hide actions")
    }

    private func tap(_ item: ActionDock.Item) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            switch item {
            case .new: popover = popover == .new ? nil : .new
            case .active: popover = popover == .active ? nil : .active
            case .keys: popover = popover == .keys ? nil : .keys
            case .projects: popover = nil; drawer = true
            case .search: popover = nil; panel = .search
            case .chains: popover = nil; panel = .chains
            case .prs: popover = nil; panel = .prs
            case .needsYou: popover = nil; panel = .needsYou
            }
        }
    }

    private func closeDrawer() {
        withAnimation(.snappy) { drawer = false }
    }

    private func open(_ id: String) {
        closeDrawer()
        withAnimation(.spring(duration: 0.3)) { popover = nil }
        panel = nil
        if selected == id { core.take(id) }
        selected = id
    }

    @ViewBuilder private func popoverCard(_ p: Popover) -> some View {
        Group {
            switch p {
            case .new:
                NewSessionCard(core: core, cwd: current?.projectPath ?? ProjectGroup.group(core.sessions).first?.path,
                               open: open, openOracle: { core.openAssistant(open) })
            case .active:
                ActiveList(core: core, open: open)
            case .keys:
                if let selected { KeyPad(core: core, sessionId: selected) }
            }
        }
        .padding(14)
        .frame(width: 290)
        .background(Tok.bg2, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Tok.surface2))
        // Springs out of the dock: scale+opacity anchored at the dock's corner.
        .transition(.scale(scale: 0.2, anchor: .bottomTrailing).combined(with: .opacity))
    }
}

/// Vertical pill: chains, search, active (badge = waiting for input), projects, then +.
struct ActionDock: View {
    let core: RemoteCore
    let popover: RootView.Popover?
    let hasSession: Bool
    let expanded: Bool
    let tap: (Item) -> Void

    enum Item { case needsYou, chains, prs, search, active, projects, keys, new }

    var body: some View {
        let waiting = core.sessions.filter(core.isWaiting).count
        let prAlerts = core.trackedPrs.filter(\.needsAttention).count
        let asks = core.needsYouCount
        let n = hasSession ? 6 : 5 // pill items below Needs you; stagger order counts up from the + button
        VStack(spacing: 10) {
            VStack(spacing: 4) {
                button(.needsYou, "hand.raised", "Needs you, \(asks) waiting")
                    .overlay(alignment: .topTrailing) {
                        if asks > 0 {
                            Text("\(asks)").font(.caption2.bold()).foregroundStyle(.black)
                                .padding(.horizontal, 5).background(Color.orange, in: Capsule())
                                .offset(x: 4, y: -2)
                        }
                    }
                    .emerge(expanded, order: n + 1, travel: 44)
                button(.chains, "link", "Chains").emerge(expanded, order: n, travel: 44)
                button(.prs, "arrow.triangle.pull", "PRs, \(prAlerts) tracked need attention")
                    .overlay(alignment: .topTrailing) {
                        if prAlerts > 0 {
                            Text("\(prAlerts)").font(.caption2.bold()).foregroundStyle(.black)
                                .padding(.horizontal, 5).background(Tok.waiting, in: Capsule())
                                .offset(x: 4, y: -2)
                        }
                    }
                    .emerge(expanded, order: n - 1, travel: 44)
                button(.search, "magnifyingglass", "Search").emerge(expanded, order: n - 2, travel: 44)
                button(.active, "bolt.fill", "Active sessions, \(waiting) waiting for input", selected: popover == .active)
                    .overlay(alignment: .topTrailing) {
                        if waiting > 0 {
                            Text("\(waiting)").font(.caption2.bold()).foregroundStyle(.black)
                                .padding(.horizontal, 5).background(Tok.waiting, in: Capsule())
                                .offset(x: 4, y: -2)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .animation(.spring, value: waiting)
                    .emerge(expanded, order: n - 3, travel: 44)
                button(.projects, "line.3.horizontal", "Chats and projects").emerge(expanded, order: n - 4, travel: 44)
                if hasSession {
                    button(.keys, "command", "Keys", selected: popover == .keys).emerge(expanded, order: 1, travel: 44)
                }
            }
            .padding(4)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Tok.surface2))
            .emerge(expanded, order: 1, travel: 30, scale: 0.85)
            Button { tap(.new) } label: {
                Image(systemName: "plus").font(.title2.weight(.semibold)).foregroundStyle(.white)
                    .rotationEffect(.degrees(popover == .new ? 45 : 0))
                    .frame(width: 52, height: 52)
                    .background(popover == .new ? Tok.surface2 : Tok.blue, in: Circle())
                    .shadow(color: .black.opacity(0.4), radius: 8, y: 3)
            }
            .accessibilityLabel(popover == .new ? "Close" : "New session")
            .emerge(expanded, order: 0, travel: 40)
        }
        .allowsHitTesting(expanded)
        .accessibilityHidden(!expanded)
    }

    private func button(_ item: Item, _ icon: String, _ label: String, selected: Bool = false) -> some View {
        Button { tap(item) } label: {
            Image(systemName: icon).font(.system(size: 17)).foregroundStyle(selected ? Tok.blue : Tok.text)
                .frame(width: 40, height: 40)
                .background(selected ? Tok.surface2 : .clear, in: Circle())
        }
        .accessibilityLabel(label)
    }
}

/// Keys the soft keyboard lacks, for the open session. Stays open so arrows can be pressed repeatedly.
struct KeyPad: View {
    let core: RemoteCore
    let sessionId: String

    private static let keys: [(label: String, keys: [String]?, text: String?)] = [
        ("Esc", ["Escape"], nil), ("↑", ["Up"], nil), ("^C", ["C-c"], nil), ("Tab", ["Tab"], nil),
        ("←", ["Left"], nil), ("↓", ["Down"], nil), ("→", ["Right"], nil), ("⏎", ["Enter"], nil),
        ("y", nil, "y"), ("n", nil, "n"),
    ]

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
            ForEach(Self.keys, id: \.label) { k in
                Button {
                    if let keys = k.keys { core.keys(sessionId, keys) }
                    if let text = k.text { core.input(sessionId, text) }
                } label: {
                    Text(k.label).font(.body.weight(.medium)).foregroundStyle(Tok.text)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Tok.surface, in: RoundedRectangle(cornerRadius: 10))
                }
                .accessibilityLabel(k.keys?.first ?? k.label)
            }
        }
    }
}

private extension View {
    /// The dock's open/close motion: each piece rises out of the chevron, staggered from the
    /// + button up on the way in and from the top down on the way out, on one soft spring.
    func emerge(_ shown: Bool, order: Int, travel: CGFloat, scale: CGFloat = 0.6) -> some View {
        scaleEffect(shown ? 1 : scale, anchor: .bottom)
            .offset(y: shown ? 0 : travel)
            .opacity(shown ? 1 : 0)
            .animation(.spring(response: 0.38, dampingFraction: 0.82)
                .delay(shown ? Double(order) * 0.03 : Double(max(0, 5 - order)) * 0.02), value: shown)
    }
}

/// Connection, then the open session's activity, as one coloured line; its menu holds the
/// connection state, the dock reset and device picker.
struct StatusLine: View {
    let core: RemoteCore
    let sessionId: String?
    let manageDevices: () -> Void
    @AppStorage("dockX") private var dockX = 0.0
    @AppStorage("dockY") private var dockY = 0.0

    private var color: Color {
        guard core.connected else { return .red }
        guard let s = core.sessions.first(where: { $0.id == sessionId }), s.status == .running else { return .green }
        switch core.liveActivity(s) {
        case .busy: return Tok.blue
        case .waitingInput: return Tok.waiting
        default: return .green
        }
    }

    var body: some View {
        Menu {
            Text(core.connected ? "Connected" : core.lastError ?? "Disconnected")
            if dockX != 0 || dockY != 0 {
                Button("Reset actions position", systemImage: "arrow.down.right.and.arrow.up.left") {
                    withAnimation(.snappy) { dockX = 0; dockY = 0 }
                }
            }
            Text(core.pairing.server.host() ?? core.pairing.server.absoluteString)
            Button("Devices…", systemImage: "desktopcomputer", action: manageDevices)
        } label: {
            Capsule().fill(color).frame(width: 4, height: 22)
                .frame(width: 20, height: 44) // a thumb-sized target around a thin line
        }
        .accessibilityLabel(core.connected ? "Connected" : "Disconnected")
        .accessibilityHint("Opens connection settings and saved devices")
    }
}

private extension ToolbarContent {
    /// Just the status line, without the iOS 26 glass circle around toolbar items.
    @ToolbarContentBuilder func hidingSharedBackground() -> some ToolbarContent {
        if #available(iOS 26, *) { sharedBackgroundVisibility(.hidden) } else { self }
    }
}
