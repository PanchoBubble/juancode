import JuancodeClient
import JuancodeCore
import JuancodeWire
import SwiftUI

/// Two sessions side by side in the session panel's place (designs/list-view-split.fig,
/// 'Split open'). The pair is the Sessions view's own `SessionPairs`, so it reads the same there.
/// The active pane is the map's selected session: it has the keyboard and the orange border.
struct AgentMapSplitPanes: View {
    let pair: SessionPair
    let first: MapSession
    let second: MapSession
    let active: String
    /// Makes a pane the selected session, from a click into its terminal.
    let activate: (String) -> Void
    /// Back to one pane, showing this session.
    let keep: (String) -> Void
    let tuck: () -> Void
    var deferResize = false
    let backCount: Int?
    let back: () -> Void

    @Environment(AppModel.self) private var model
    @State private var focusTerminal = 0
    @State private var keysOwner = UUID()

    var body: some View {
        AgentMapShellStack { GeometryReader { geometry in
            let width = geometry.size.width
            let minimum = max(SessionPaneLayout.fractionRange.lowerBound, 340 / max(1, width - SessionSplitFrames.gap))
            let single = backCount != nil || minimum > 0.5
            let fraction = max(minimum, min(pair.fraction, 1 - minimum))
            let frames = SessionPairFrames.layout(size: geometry.size, fraction: fraction, bottomInset: 0)
            ZStack(alignment: .topLeading) {
                pane(first, isFirst: true, hidden: single && active != first.id)
                    .frame(width: single ? width : frames.first.width)
                pane(second, isFirst: false, hidden: single && active != second.id)
                    .frame(width: single ? width : frames.second.width).offset(x: single ? 0 : frames.second.minX)
                if !single {
                    DragResizeHandle(axis: .vertical,
                                     value: Binding(get: { frames.first.width },
                                                    set: { model.setSessionPairFraction($0 / max(1, geometry.size.width), for: pair.first) }),
                                     min: width * minimum, max: width * (1 - minimum),
                                     invert: false, previewOnly: true)
                        .frame(height: geometry.size.height).offset(x: frames.divider.midX - 7)
                }
            }
        } }
        .padding(10)
        .background(AgentMapStyle.canvas)
        .overlay(alignment: .leading) { Rectangle().fill(AgentMapStyle.groundEdge).frame(width: 1) }
        .background {
            Button("Tuck the panes", action: tuck).keyboardShortcut(".", modifiers: .command)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .onAppear {
            for id in [first.id, second.id] { model.attachRunningMapSession(id) }
            model.noteLivePaneVisible(active)
            model.agentMapPanelKeys = (active, handle)
            model.agentMapPanelKeysOwner = keysOwner
            if !model.suppressTerminalAutoFocus, !model.shellFocusPending { focusTerminal &+= 1 }
        }
        .onDisappear { if model.agentMapPanelKeysOwner == keysOwner { model.agentMapPanelKeys = nil } }
        .onChange(of: active) { _, id in
            model.agentMapPanelKeys = (id, handle)
            focusTerminal &+= 1
        }
    }

    private func handle(_ key: AgentMapPanelKey) {
        let other = active == first.id ? second.id : first.id
        switch key {
        case .previousSibling, .nextSibling: activate(other)
        case .close: keep(other)
        case .cycleWidth: keep(active)
        case .focusTerminal: focusTerminal &+= 1
        case .dispatcher: break
        }
    }

    private func pane(_ session: MapSession, isFirst: Bool, hidden: Bool) -> some View {
        let isActive = session.id == active
        return VStack(spacing: 0) {
            if let backCount {
                Button("‹  Active  \(backCount)", action: back).buttonStyle(.plain).clickCursor()
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            header(session, isFirst: isFirst)
            Group {
                if model.sessionPopOuts.poppedOut.contains(session.id) {
                    PoppedOutPlaceholder(sessionId: session.id)
                } else {
                    AgentMapTerminal(sessionId: session.id, focusToken: isActive ? focusTerminal : 0, deferResize: deferResize || hidden,
                                     active: isActive, split: true, onFocused: { if !isActive { activate(session.id) } })
                }
            }.padding(6)
        }
        .background(AgentMapStyle.core)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7)
            .strokeBorder(isActive ? WorkspaceTheme.accent : WorkStyle.cardEdge, lineWidth: isActive ? 1.5 : 1).allowsHitTesting(false))
        .opacity(hidden ? 0 : 1).allowsHitTesting(!hidden).accessibilityHidden(hidden)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(isFirst ? "Left" : "Right") pane, \(session.title)")
    }

    private func header(_ session: MapSession, isFirst: Bool) -> some View {
        let meta = model.resultSessionsById[session.id]
        let project = meta.map { model.repoRoot(forSession: $0) }
        let facts = [project.map(MapProjects.name), meta?.worktreePath.map { ($0 as NSString).lastPathComponent },
                     AgentMapStyle.name(session.status.state), meta.map { shortAge($0.updatedAt) }].compactMap { $0 }
        return HStack(spacing: 8) {
            PaneBadge(first: isFirst)
            AgentMapListSessionIcon(session: session, size: 22, interactive: false, open: {})
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                HStack(spacing: 5) {
                    if let project { Circle().fill(AgentMapStyle.project(project)).frame(width: 6, height: 6) }
                    Text(facts.joined(separator: " · ")).font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                }
            }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            WorkspaceIconButton(label: "Swap panes", systemImage: "arrow.left.arrow.right") { model.swapSessionSplit(session.id) }
            WorkspaceIconButton(label: "Show only this session", systemImage: "arrow.up.left.and.arrow.down.right") { keep(session.id) }
            WorkspaceIconButton(label: "Close this pane", systemImage: "xmark") { keep(isFirst ? second.id : first.id) }
        }
        .padding(.horizontal, 9).frame(height: 44).background(WorkStyle.cardFill)
        .contentShape(Rectangle()).onTapGesture { activate(session.id) }
    }
}
