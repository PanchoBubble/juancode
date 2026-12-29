import AppKit
import JuancodeCore
import SwiftUI
import Testing
@testable import JuancodeApp

@MainActor @Suite(.serialized) struct ChainOverAgentMapTests {
    private func meta(_ id: String) -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: "/tmp/chain-map", title: id,
                    status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                    cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
    }

    private func model() async -> AppModel {
        _ = NSApplication.shared
        let rows = [meta("before"), meta("member"), meta("outside")]
        let chain = Chain(slug: "swarm", name: "Swarm",
                          members: [ChainMember(kind: .session, ref: "member")])
        let app = AppModel(core: FakeOracleCore(rows, liveIds: Set(rows.map(\.id)), chains: [chain]))
        app.sessions = rows
        for _ in 0..<100 where app.chains["swarm"] == nil { await Nap.ms(10) }
        app.showingAgentMap = true
        app.agentMapLastSession = "before"
        return app
    }

    @Test func chainOpensOverTheMapAndClosingReturnsToThePreviousSession() async {
        let app = await model()
        let selection = app.selection
        app.openChain(slug: "swarm")
        #expect(app.showingAgentMap && app.chainCoversMap)

        app.selectChainMember(ChainMemberRef(kind: .session, ref: "member"))
        #expect(app.showingAgentMap && !app.chainCoversMap)
        #expect(app.chainView?.selected?.ref == "member")
        #expect(app.selection == selection)

        app.agentMapLastSession = "member" // the mounted map does this
        app.exitChain()
        #expect(app.showingAgentMap)
        #expect(app.chainView == nil)
        #expect(app.agentMapLastSession == "before")
    }

    @Test func openingAnotherSessionOrLeavingTheMapClosesTheChain() async {
        let app = await model()
        app.openChain(slug: "swarm")
        app.openOnAgentMap("outside")
        #expect(app.chainView == nil && app.showingAgentMap)

        app.openChain(slug: "swarm")
        app.openAgentMap()
        #expect(app.chainView == nil && app.showingAgentMap)

        app.openChain(slug: "swarm")
        app.selectSidebarSession("outside")
        #expect(app.chainView == nil && app.showingAgentMap)

        // Opened from the terminal view, closing stays on Agents at work.
        app.showTerminalView("outside")
        app.openChain(slug: "swarm")
        app.exitChain()
        #expect(app.showingAgentMap && app.chainView == nil)
    }

    @Test func aPickedMemberLandsInTheMountedMapsPanel() async {
        let app = await model()
        let oracle = OracleModel(app: app)
        let previousProject = app.agentMapProject
        defer { app.agentMapProject = previousProject }
        app.agentMapProject = nil
        app.mapStore.rebuild()
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1200, height: 680),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        app.workspaceWidth = 1200
        window.contentView = NSHostingView(rootView: AgentMapView()
            .environment(app).environment(oracle).environment(Shortcuts()).environment(\.colorScheme, .dark))
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(150)

        app.openChain(slug: "swarm")
        app.selectChainMember(ChainMemberRef(kind: .session, ref: "member"))
        await Nap.ms(250)
        #expect(app.agentMapTerminalHost == "member")
        #expect(app.chainView != nil && !app.chainCoversMap)

        app.exitChain()
        await Nap.ms(250)
        #expect(app.agentMapTerminalHost == "before")
    }
}
