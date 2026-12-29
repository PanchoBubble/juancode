import SwiftUI
import JuancodeCore
import JuancodeServices
import JuancodeDesktop

/// The bottom shell-terminal panel for ONE workdir, VS Code-style: a tab strip of
/// plain shell terminals plus the active tab's pane(s). Scope is PER-WORKDIR — the
/// panel is keyed by folder `cwd` in `AppModel`, so every session in a folder shares
/// the same terminals and a session switch within the folder shows them unchanged.
///
/// The pure tab/pane layout lives in `TerminalPanelModel`; this view stays thin,
/// rendering the model and routing tab/split/close actions back to `AppModel`. Each
/// pane is backed by a live `EphemeralPty` (a `$SHELL -i` spawned in `cwd`) rendered
/// by `SwiftTermEphemeral`.
struct BottomTerminalPanel: View {
    @Environment(AppModel.self) private var model
    let cwd: String
    /// True while the panel is kept mounted but collapsed to zero height (the
    /// keep-alive toggle, juancode-it1). Threaded into each pane's terminal wrapper,
    /// which freezes pty sizing and pauses surface rendering until re-shown.
    var hidden: Bool = false
    /// On Agents at work: adds the folder menu and the hide button.
    var onMap = false

    private var panel: TerminalPanelModel { model.terminalPanel(cwd) }

    var body: some View {
        VStack(spacing: 0) {
            tabStrip
            Divider()
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.appSurface)
        // Seed the folder's first shell whenever the panel is actually visible. The
        // panel is shown globally but terminals are per-folder, so a relaunch (shown
        // persisted true) or a switch to another folder would otherwise show an empty
        // "No terminal" panel — the toggle alone only covers the folder selected at
        // toggle time (juancode).
        .onAppear { seedIfVisible() }
        .onChange(of: cwd) { _, _ in seedIfVisible() }
        .onChange(of: hidden) { _, _ in seedIfVisible() }
    }

    /// Open a shell for this folder if the panel is on-screen (not the collapsed
    /// keep-alive state) and has no terminals yet.
    private func seedIfVisible() {
        guard !hidden else { return }
        model.ensureTerminal(cwd: cwd)
    }

    private var tabStrip: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(panel.tabs) { tab in
                        tabChip(tab)
                    }
                }
                .padding(.horizontal, 6)
            }
            Spacer(minLength: 0)
            Button {
                model.splitActiveTerminal(cwd: cwd)
            } label: {
                Image(systemName: "rectangle.split.2x1")
            }
            .buttonStyle(.borderless)
            .help("Split the active terminal into two panes")
            .disabled(splitDisabled)
            .clickCursor()
            Button {
                model.openTerminalTab(cwd: cwd)
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .help("New terminal")
            .padding(.trailing, onMap ? 0 : 6)
            .clickCursor()
            if onMap { mapControls }
        }
        .frame(height: 30)
    }

    @ViewBuilder private var mapControls: some View {
        let folders = model.mapShellFolders
        if folders.contains(where: { $0 != cwd }) {
            Menu {
                ForEach(folders, id: \.self) { folder in
                    Button("\((folder as NSString).abbreviatingWithTildeInPath) (\(model.terminalPanel(folder).tabs.count))") {
                        model.showMapShell(folder: folder)
                    }
                }
            } label: {
                Label((cwd as NSString).lastPathComponent, systemImage: "folder").font(.system(size: 11))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Terminals in \(cwd). Pick another folder with open terminals.")
        }
        Button { model.toggleBottomTerminal() } label: { Image(systemName: "chevron.down") }
            .buttonStyle(.borderless)
            .help("Hide the terminals; they keep running (⌃T)")
            .accessibilityLabel("Hide terminals")
            .padding(.trailing, 6)
            .clickCursor()
    }

    private var splitDisabled: Bool {
        guard let active = panel.activeTab else { return true }
        return active.isSplit
    }

    private func tabChip(_ tab: TerminalTab) -> some View {
        let active = tab.id == panel.activeTabID
        return HStack(spacing: 5) {
            Image(systemName: "terminal").font(.system(size: 10))
            Text(tab.title).font(.system(size: 11)).lineLimit(1)
            Button {
                model.closeTerminalTab(cwd: cwd, tab: tab.id)
            } label: {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
            }
            .buttonStyle(.borderless)
            .help("Close terminal")
            .clickCursor()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(active ? Color.accentColor.opacity(0.18) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onTapGesture { model.selectTerminalTab(cwd: cwd, tab: tab.id) }
        // Wheel button closes the tab without aiming for its ✕, as in a browser.
        .onMiddleClick { model.closeTerminalTab(cwd: cwd, tab: tab.id) }
    }

    @ViewBuilder
    private var content: some View {
        if let tab = panel.activeTab {
            if tab.isSplit {
                HStack(spacing: 0) {
                    paneView(tab.panes[0], focusToken: model.shellFocusToken)
                    Divider()
                    paneView(tab.panes[1])
                }
            } else {
                paneView(tab.panes[0], focusToken: model.shellFocusToken)
            }
        } else {
            ContentUnavailableView {
                Label("No terminal", systemImage: "terminal")
            } description: {
                Text("Open a shell terminal in this folder with +.")
            }
        }
    }

    /// One shell pane. Keyed by pane id so each pty binds to a stable view; if the
    /// pty has exited (or failed to spawn) we show a placeholder rather than crash.
    /// `focusToken` is threaded only into the primary pane so re-showing the panel
    /// pulls focus back into the shell (juancode).
    @ViewBuilder
    private func paneView(_ pane: TerminalPaneID, focusToken: Int = 0) -> some View {
        if let pty = model.shellPty(pane) {
            VStack(spacing: 0) {
                ProgramStatusBadge(feed: pty.programStatus, source: pty.id)
                if TerminalBackend.shared.useGhostty {
                    GhosttyEphemeral(pty: pty, hidden: hidden, focusToken: focusToken,
                                     focusOnAppear: model.shellFocusPending, isEditor: false,
                                     onFocused: { model.shellFocusPending = false },
                                     onOpenPath: { model.openEditorOverlay(model.currentSessionId, file: $0,
                                                                           line: $1, root: cwd) },
                                     onExit: {})
                } else {
                    SwiftTermEphemeral(pty: pty, hidden: hidden, focusToken: focusToken,
                                       focusOnAppear: model.shellFocusPending, isEditor: false,
                                       onFocused: { model.shellFocusPending = false }, onExit: {})
                }
            }
            .background(Color.black)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .id(pane)
        } else {
            Color.appSurface
                .overlay(Text("Shell exited").font(.system(size: 11)).foregroundStyle(.secondary))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(pane)
        }
    }
}

/// The shell area on Agents at work: the open session's folder's terminals under `content`.
struct AgentMapShellStack<Content: View>: View {
    @Environment(AppModel.self) private var model
    @ViewBuilder let content: Content

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                if model.bottomTerminalShown, let cwd = model.mapShellCwd {
                    AgentMapShellArea(cwd: cwd, available: geo.size.height)
                }
            }
        }
    }
}

struct AgentMapShellArea: View {
    /// The height the terminal view's panel uses too.
    @AppStorage("session.bottomPanel.height") private var stored = 240.0
    let cwd: String
    let available: Double

    /// Leaves the agent's terminal (or the list) at least 160 points.
    static func height(_ stored: Double, available: Double) -> Double {
        min(max(stored, 120), max(120, available - 160))
    }

    var body: some View {
        let height = Self.height(stored, available: available)
        VStack(spacing: 0) {
            DragResizeHandle(axis: .horizontal,
                             value: Binding(get: { height }, set: {
                                 LayoutTransitionGate.shared.begin()
                                 stored = $0
                             }),
                             min: 120, max: max(120, available - 160), previewOnly: true)
            BottomTerminalPanel(cwd: cwd, onMap: true)
        }
        .frame(height: height)
    }
}
