import SwiftUI
import JuancodeCore
import JuancodeDesktop

// Decision 7 of the right panel (docs/design/right-panel/): every row links back. A
// session row selects that session in the sidebar and opens it in the main pane; a
// chain tag or the chat icon opens the assistant chat that started the chain; hovering
// a row shows reveal-in-sidebar and open-dispatching-chat. Chains, PRs and Tickets rows
// share the hover pair through `panelRowLinks`.

extension AppModel {
    /// The assistant chat that started `chain`: its orchestrator, else its assistant session.
    func dispatchingChat(of chain: Chain) -> String? {
        let sessions = chain.members.filter { $0.kind == .session }
        return sessions.first { $0.role == "orchestrator" }?.ref
            ?? sessions.first { isOracleSession($0.ref) }?.ref
    }

    /// A panel click on a session: selected in the sidebar and open in the main pane; an
    /// assistant chat opens as the chat.
    func openFromPanel(session id: String) {
        if isOracleSession(id) {
            openAssistantChat?(id)
        } else {
            selectSidebarSession(id)
            focusTerminal()
        }
    }

    /// Reveal in sidebar: show the sidebar and select the row; the sidebar scrolls to it
    /// and expands its folder on the selection change or on `sidebarRevealToken`, so an
    /// already-selected session reveals too.
    func revealInSidebar(_ id: String) {
        projectsSidebarVisible = true
        openFromPanel(session: id)
        sidebarRevealToken += 1
    }

    /// Open the chat that started `chain` in the main pane, if it has one.
    func openDispatchingChat(of chain: Chain) {
        if let chat = dispatchingChat(of: chain) { openFromPanel(session: chat) }
    }

    /// A ticket's detail in Beads, with its actions.
    func openTicket(_ id: String, cwd: String) {
        beadsBoard.openProject(cwd)
        beadsBoard.ticket = id
        openBeads()
    }
}

/// The hover pair on a right-panel row: reveal `session` in the sidebar, and open the
/// chat that dispatched it (from `chain`, else the session's own chain). Floats over the
/// row's trailing edge like the sidebar's `RowHoverActions`; hidden when the row links
/// to nothing. Pass `hovering` when the row already tracks it (the pill then sits on a
/// part of the row, the PR title, and must follow the whole row's hover). `actions` are
/// the row's own tiles (a PR's start-session / fix-comments), drawn before the pair; the
/// pair is left out when it would link to nothing.
private struct PanelRowLinks: ViewModifier {
    @Environment(AppModel.self) private var model
    let session: String?
    let chain: Chain?
    let hovering: Bool?
    let actions: [RowHoverLink]
    @State private var ownHover = false
    @State private var menu = false

    func body(content: Content) -> some View {
        let chat = (chain ?? session.flatMap(model.chain(forSession:))).flatMap(model.dispatchingChat(of:))
        content
            .overlay(alignment: .trailing) {
                let linked = session != nil || chat != nil
                if hovering ?? ownHover, linked || !actions.isEmpty {
                    RowHoverActions(menuContent: nil, menuHelp: "", showingMenu: $menu, links: actions + (!linked ? [] : [
                        RowHoverLink(symbol: "sidebar.left", help: "Reveal in sidebar",
                                     enabled: session != nil) {
                            if let session { model.revealInSidebar(session) }
                        },
                        RowHoverLink(symbol: "bubble.left", help: "Open the chat that dispatched it",
                                     enabled: chat != nil) {
                            if let chat { model.openFromPanel(session: chat) }
                        },
                    ]))
                }
            }
            .onHover { if hovering == nil { ownHover = $0 } }
    }
}

extension View {
    func panelRowLinks(session: String?, chain: Chain? = nil, hovering: Bool? = nil,
                       actions: [RowHoverLink] = []) -> some View {
        modifier(PanelRowLinks(session: session, chain: chain, hovering: hovering, actions: actions))
    }
}
