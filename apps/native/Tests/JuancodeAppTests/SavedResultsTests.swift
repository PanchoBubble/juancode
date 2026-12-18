import AppKit
import Foundation
import SwiftUI
import Testing
import JuancodeCore
import JuancodeServices
@testable import JuancodeApp

@MainActor @Suite(.serialized) struct SavedResultsTests {
    private func completion(_ id: String, read: Bool = false, resultID: String? = nil, cliID: String? = nil,
                            worktreePath: String? = nil, createdAt: Int = 1, cwd: String = "/project") throws -> AttentionItem {
        let meta = SessionMeta(id: id, provider: .codex, cwd: cwd, title: id,
                               status: .running, exitCode: 0, createdAt: 1, updatedAt: 2,
                               cliSessionId: cliID, skipPermissions: false, worktreePath: worktreePath, usage: nil)
        let body: [String: Any] = [
            "id": resultID ?? "result-\(id)", "sessionId": id, "kind": "completion", "createdAt": createdAt,
            "updatedAt": 2, "acknowledged": read, "resolved": true,
            "result": ["session": try JSONSerialization.jsonObject(with: JSONEncoder().encode(meta)),
                       "messages": [["seq": 1, "role": "assistant", "text": "Saved \(id)"]],
                       "output": "Saved \(id)", "closedAt": 2, "role": id == "orchestrator" ? "orchestrator" : "solo"],
        ]
        return try JSONDecoder().decode(AttentionItem.self, from: JSONSerialization.data(withJSONObject: body))
    }

    @Test func resultSessionLookupsFollowAttentionSnapshots() async throws {
        _ = NSApplication.shared
        let unread = try completion("archived")
        var archived = try #require(unread.result?.session)
        archived.archived = true
        let core = FakeOracleCore([archived])
        let app = AppModel(core: core)
        let publish = try #require(core.attentionListener.withLock { $0 })
        publish([unread, try completion("read", read: true)])
        for _ in 0..<100 where app.savedResults.count != 2 { await Nap.ms(10) }
        #expect(app.savedResultSessionIds == ["archived", "read"])
        #expect(app.unreadResultSessionIds == ["archived"])
        #expect(app.resultSessions.filter { $0.id == "archived" }.count == 1)
        #expect(app.resultSessions.first { $0.id == "archived" }?.archived == false)
        publish(nil)
        await Nap.ms(20)
        #expect(app.unreadResultSessionIds == ["archived"])
        publish([try completion("archived", read: true)])
        for _ in 0..<100 where !app.unreadResultSessionIds.isEmpty { await Nap.ms(10) }
        #expect(app.unreadResultSessionIds.isEmpty)
        #expect(app.savedResultSessionIds == ["archived"])
        #expect(app.resultSessions.first { $0.id == "archived" }?.archived == true)
        publish([])
        for _ in 0..<100 where !app.savedResults.isEmpty { await Nap.ms(10) }
        #expect(app.savedResultSessionIds.isEmpty)
        #expect(app.resultSessions == app.sessions)
    }

    @Test func oracleLookupCoversLivePersistedAndSavedResultSessions() async throws {
        _ = NSApplication.shared
        let control = OraclePaths.controlDir
        func row(_ id: String, _ cwd: String) -> SessionMeta {
            SessionMeta(id: id, provider: .claude, cwd: cwd, title: id, status: .running, exitCode: nil,
                        createdAt: 1, updatedAt: 1, cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        }
        let core = FakeOracleCore([row("live-oracle", control), row("kept-oracle", control), row("work", "/project")],
                                  liveIds: ["live-oracle"])
        let app = AppModel(core: core)
        for _ in 0..<100 where app.sessions.count != 3 { await Nap.ms(10) }
        #expect(app.isOracleSession("live-oracle"))
        #expect(app.isOracleSession("kept-oracle"))
        #expect(!app.isOracleSession("work"))
        #expect(!app.isOracleSession("saved-oracle"))
        #expect(app.sessionProjects == ["/project"])
        let publish = try #require(core.attentionListener.withLock { $0 })
        publish([try completion("saved-oracle", cwd: control)])
        for _ in 0..<100 where app.savedResults.isEmpty { await Nap.ms(10) }
        #expect(app.isOracleSession("saved-oracle"))
        #expect(app.resultSessions.contains { $0.id == "saved-oracle" })
        #expect(app.sessionProjects == ["/project"])
        publish([])
        for _ in 0..<100 where !app.savedResults.isEmpty { await Nap.ms(10) }
        #expect(!app.isOracleSession("saved-oracle"))
    }

    private final class FocusWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    @Test func focusingMapTerminalReadsOnlyItsCompletionsIncludingNewArrivals() async throws {
        _ = NSApplication.shared
        let core = FakeOracleCore([])
        let app = AppModel(core: core)
        let window = FocusWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        let terminal = CopyOnSelectTerminalView(frame: window.contentView!.bounds)
        let host = TerminalHostView(terminal: terminal)
        host.agentSessionID = "solo"
        window.contentView = host
        defer { window.contentView = nil }
        app.hostWindow = window
        app.selection = "other"
        app.showingAgentMap = true
        app.agentMapTerminalHost = "solo"
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        let first = try completion("solo"), other = try completion("other")
        let publish = try #require(core.attentionListener.withLock { $0 })
        func waitFor(_ condition: () -> Bool) async {
            let deadline = Date().addingTimeInterval(2)
            while !condition(), Date() < deadline { await Nap.ms(10) }
        }
        publish([first, other])
        await waitFor { app.unreadResultCount == 2 }
        #expect(app.unreadResultCount == 2)
        #expect(core.acknowledgedAttention.withLock { $0 }.isEmpty)
        #expect(window.makeFirstResponder(terminal))
        await waitFor { core.acknowledgedAttention.withLock { !$0.isEmpty } }
        #expect(core.acknowledgedAttention.withLock { $0 } == [first.id])
        let next = try completion("solo", resultID: "later")
        publish([try completion("solo", read: true), other, next])
        await waitFor { core.acknowledgedAttention.withLock { $0.count >= 2 } }
        let acknowledged = core.acknowledgedAttention.withLock { $0 }
        #expect(acknowledged == [first.id, next.id])
    }

    @Test func viewingSelectionAndReconnectKeepResultsUntilIndividualAcknowledgment() async throws {
        _ = NSApplication.shared
        let core = FakeOracleCore([])
        let app = AppModel(core: core)
        let first = try completion("solo"), second = try completion("orchestrator")
        let publish = try #require(core.attentionListener.withLock { $0 })
        publish([first, second])
        await Nap.ms(10)
        #expect(app.unreadResultCount == 2)
        #expect(app.sessions.isEmpty)
        app.selection = "solo"
        app.showingAgentMap = true
        let project = app.agentMapProject
        defer { app.agentMapProject = project }
        app.agentMapProject = "/unrelated-project"
        #expect(app.result(id: first.id)?.result?.output == "Saved solo")
        app.hoverOnAgentMap("orchestrator")
        app.focusTerminal()
        #expect(app.unreadResultCount == 2)
        #expect(core.acknowledgedAttention.withLock { $0 }.isEmpty)
        publish(nil)
        await Nap.ms(10)
        #expect(app.unreadResultCount == 2)
        publish([first, second])
        await Nap.ms(10)
        #expect(app.unreadResultCount == 2)
        try await app.markResultRead(id: first.id)
        #expect(core.acknowledgedAttention.withLock { $0 } == [first.id])
        publish([try completion("solo", read: true), second])
        await Nap.ms(10)
        #expect(app.unreadResults.map(\.id) == [second.id])
        #expect(app.result(id: first.id)?.result?.output == "Saved solo")
    }
    @Test(arguments: [true, false])
    func mapClickResumesClosedSessionOnceEvenWithSavedOutput(stored: Bool) async throws {
        _ = NSApplication.shared
        let item = try completion("closed", cliID: UUID().uuidString)
        var session = try #require(item.result?.session)
        session.status = .exited
        let core = FakeOracleCore(stored ? [session] : [])
        let app = AppModel(core: core)
        let publish = try #require(core.attentionListener.withLock { $0 })
        publish([item])
        for _ in 0..<100 where app.savedResults.isEmpty { await Nap.ms(10) }
        app.mapStore.rebuild()
        app.showingAgentMap = true
        #expect(app.canOpenMapTerminal(session.id))
        app.openSessionFromMap(session.id)
        #expect(app.agentMapCommand == .terminal(session.id))
        try #require(app.openClosedResult(sessionId: session.id))
        #expect(app.openMapSession(session.id))
        #expect(app.openMapSession(session.id))
        #expect(app.savedOutputId == nil)
        for _ in 0..<100 where app.isActivating(session.id) { await Nap.ms(10) }
        #expect(core.resumedIds.withLock { $0 } == (stored ? [session.id] : []))
        #expect(core.reopenedIds.withLock { $0 } == (stored ? [] : [session.id]))
        #expect(core.created.withLock { $0 }.isEmpty)
    }

    @Test(arguments: [true, false])
    func denseCardHintOpensOrchestratorInsteadOfNewerWorkerOutput(finished: Bool) async throws {
        _ = NSApplication.shared
        let leadResult = try completion("orchestrator", cliID: UUID().uuidString)
        let workerResult = try completion("worker", createdAt: 10)
        var lead = try #require(leadResult.result?.session)
        var worker = try #require(workerResult.result?.session)
        lead.status = finished ? .exited : .running
        worker.status = lead.status
        let chain = Chain(slug: "swarm", members: [ChainMember(kind: .session, ref: worker.id),
                                                  ChainMember(kind: .session, ref: lead.id, role: "orchestrator")])
        let core = FakeOracleCore([worker, lead], chains: [chain])
        let app = AppModel(core: core)
        app.sessions = [worker, lead]
        let publish = try #require(core.attentionListener.withLock { $0 })
        publish([leadResult, workerResult])
        for _ in 0..<100 where app.savedResults.count != 2 { await Nap.ms(10) }
        let map = AgentMap.build(sessions: [worker, lead], activities: finished ? [:] : [lead.id: .busy, worker.id: .busy],
                                 chains: ChainBook([chain]), handoffs: [], trackedPrs: [], questionAskers: [],
                                 pinned: [lead.id, worker.id])
        var opened: [String] = []
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 432, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentMapDenseList(map: map, groups: [], selected: nil, openSession: { id in
            if app.openMapSession(id) { opened.append(id) }
        }).environment(app))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(150)
        host.layoutSubtreeIfNeeded()
        // The card header is the first registered control below the History button.
        let targets = HintRegistry.shared.targets(in: window)
        let header = try #require(targets.dropFirst().first)
        app.openSavedOutput(id: workerResult.id)
        header.activate()
        header.activate()
        #expect(opened == [lead.id, lead.id])
        #expect(app.savedOutputId == nil)
        for _ in 0..<100 where app.isActivating(lead.id) { await Nap.ms(10) }
        #expect(core.resumedIds.withLock { $0 } == (finished ? [lead.id] : []))
        #expect(core.reopenedIds.withLock { $0 }.isEmpty)
        #expect(core.created.withLock { $0 }.isEmpty)
        if !finished {
            // The Inbox preview opens the swarm's orchestrator, like the card title, not the saved transcript.
            let output = try #require(targets.dropFirst(2).first)
            output.activate()
            #expect(opened == [lead.id, lead.id, lead.id])
            #expect(app.savedOutputId == nil)
        }
    }

    @Test func closedSnapshotsStayInActiveAndHistoryWithoutChangingTerminalOrRespawning() async throws {
        _ = NSApplication.shared
        let core = FakeOracleCore([])
        let app = AppModel(core: core)
        let solo = try completion("solo"), lead = try completion("orchestrator")
        let publish = try #require(core.attentionListener.withLock { $0 })
        publish([solo, lead])
        await Nap.ms(20)
        app.mapStore.rebuild()
        app.selection = "selected-terminal"
        app.showingAgentMap = true
        app.agentMapSelection = ["selected-map-terminal"]
        #expect(Set(app.sidebarUniverse.map(\.id)) == ["solo", "orchestrator"])
        #expect(Set(app.agentMap.sessions.map(\.id)) == ["solo", "orchestrator"])
        #expect(app.agentMap.sessions.first { $0.id == "orchestrator" }?.role == "orchestrator")
        #expect(app.agentMap.sessions.allSatisfy { $0.status.state == .done && $0.status.processGone })
        let active = AgentMapGeometry.active(app.agentMap, keeping: app.unreadResultSessionIds)
        #expect(Set(active.sessions.map(\.id)) == ["solo", "orchestrator"])
        let groups = app.mapStore.groups
        #expect(MapProjects.showing(app.agentMap, groups: groups, project: "/other", origin: nil).sessions.isEmpty)
        #expect(MapProjects.showing(app.agentMap, groups: groups, project: nil, origin: .assistant("other")).sessions.isEmpty)
        #expect(MapProjects.showing(app.agentMap, groups: groups, project: nil, origin: .byHand).sessions.count == 2)
        app.openSavedOutput(id: solo.id)
        #expect(app.savedOutput?.result?.output == "Saved solo")
        app.closeSavedOutput()
        app.selectSidebarSession("solo")
        #expect(app.savedOutputId == solo.id)
        #expect(app.selection == "selected-terminal")
        #expect(app.agentMapSelection == ["selected-map-terminal"])
        #expect(core.created.withLock { $0 }.isEmpty)
        #expect(core.acknowledgedAttention.withLock { $0 }.isEmpty)
        try await app.markResultRead(id: solo.id)
        publish([try completion("solo", read: true), lead])
        await Nap.ms(20)
        app.closeSavedOutput()
        #expect(app.unreadResults.map(\.id) == [lead.id])
        #expect(app.sidebarUniverse.contains { $0.id == "solo" })
        #expect(!app.canOpenMapTerminal("solo"))
        #expect(!app.openMapSession("solo"))
        #expect(app.savedOutput?.result?.output == "Saved solo")
        #expect(core.acknowledgedAttention.withLock { $0 } == [solo.id])
        #expect(app.sessions.isEmpty)
        #expect(app.selection == "selected-terminal")
    }

    @Test func denseCardOnClosedUnreopenableOrchestratorKeepsTerminalPanelOverSavedOutput() async throws {
        _ = NSApplication.shared
        let core = FakeOracleCore([])
        let app = AppModel(core: core)
        let publish = try #require(core.attentionListener.withLock { $0 })
        publish([try completion("orchestrator")])
        for _ in 0..<100 where app.savedResults.isEmpty { await Nap.ms(10) }
        #expect(app.openMapSession("orchestrator", savedOutput: false))
        #expect(app.savedOutputId == nil)
        #expect(core.resumedIds.withLock { $0 }.isEmpty)
        #expect(core.reopenedIds.withLock { $0 }.isEmpty)
        #expect(core.created.withLock { $0 }.isEmpty)
        // Other map opens still show the saved output.
        #expect(!app.openMapSession("orchestrator"))
        #expect(app.savedOutputId != nil)
    }

    @Test func closedReadResultReopensOffMapAndFallsBackWhenWorktreeWasReleased() async throws {
        _ = NSApplication.shared
        let releasedWorktree = try completion("wt-closed", read: true, cliID: "cli-wt", worktreePath: "/worktrees/slot-18")
        let storedRead = try completion("stored-read", read: true, cliID: nil)
        var storedMeta = try #require(storedRead.result?.session)
        storedMeta.status = .exited
        let reopenableOnly = try completion("reopenable-only", read: true, cliID: "cli-solo")

        let core = FakeOracleCore([storedMeta])
        let app = AppModel(core: core)
        let publish = try #require(core.attentionListener.withLock { $0 })
        publish([releasedWorktree, storedRead, reopenableOnly])
        for _ in 0..<100 where app.savedResults.count != 3 { await Nap.ms(10) }
        app.mapStore.rebuild()

        // Released worktree snapshot without a daemon row cannot be reopened; on-map click falls back to SavedResultViewer.
        app.showingAgentMap = true
        #expect(!app.canOpenMapTerminal("wt-closed"))
        #expect(!app.canReopenSession("wt-closed"))
        #expect(!app.openMapSession("wt-closed"))
        #expect(app.savedOutputId == releasedWorktree.id)
        #expect(core.reopenedIds.withLock { $0 }.isEmpty)

        // Stored closed session with ✓ Read whose resume fails falls back to saved output on the map.
        #expect(app.pickOnAgentMap(.session("stored-read")))
        #expect(app.openMapSession("stored-read"))
        for _ in 0..<100 where app.isActivating("stored-read") { await Nap.ms(10) }
        #expect(app.savedOutputId == storedRead.id)

        // Off-map: clicking a closed ✓ Read session shows SavedResultViewer, and "Open terminal" reopens it.
        app.showingAgentMap = false
        app.closeSavedOutput()
        app.selectSidebarSession("stored-read")
        #expect(app.savedOutputId == storedRead.id)
        #expect(app.canReopenSession("stored-read"))
        let tokenBefore = app.paneOpenToken
        app.reopenSavedResultSession("stored-read")
        #expect(app.savedOutputId == nil)
        #expect(app.selection == "stored-read")
        #expect(app.isActivating("stored-read"))
        #expect(app.paneOpenToken == tokenBefore + 1)

        // Off-map saved-result-only session: canReopenSession is true and failed reopenResult restores SavedResultViewer.
        app.selectSidebarSession("reopenable-only")
        #expect(app.savedOutputId == reopenableOnly.id)
        #expect(app.canReopenSession("reopenable-only"))
        app.reopenSavedResultSession("reopenable-only")
        for _ in 0..<100 where app.isActivating("reopenable-only") { await Nap.ms(10) }
        #expect(core.reopenedIds.withLock { $0 } == ["reopenable-only"])
        #expect(app.savedOutputId == reopenableOnly.id)
    }
}
