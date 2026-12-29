import AppKit
import JuancodeClient
import JuancodeWire
import SwiftUI
import Testing
@testable import JuancodeApp
@testable import JuancodeCore

/// Adding to finished work must reach the right session, or leave the owner's text where it was.
@MainActor @Suite(.serialized) struct AddToWorkTests {
    init() { _ = NSApplication.shared }

    private func meta(_ id: String, model: String? = nil) -> SessionMeta {
        var meta = SessionMeta(id: id, provider: .codex, cwd: "/tmp/one", title: id, status: .exited, exitCode: 0,
                               createdAt: 1, updatedAt: 2, cliSessionId: "cli-\(id)", skipPermissions: true, worktreePath: nil, usage: nil)
        meta.pinnedModel = model
        return meta
    }

    private func entry(chain: String?, reply: [String: AttentionItem] = [:]) -> PastWorkEntry {
        func pebble(_ id: String) -> MapSession {
            MapSession(id: id, seatKey: id, title: id, status: MapStatus(state: .done, processGone: true),
                       predecessors: [], children: [], subchains: [])
        }
        let card = DenseMapList.Card(id: "swarm:film", title: "Film", chain: chain, sessions: [pebble("lead"), pebble("worker")],
                                     terminalSessionId: "lead")
        return PastWorkEntry(card: card, facts: WorkFacts(card, metas: [:]), origin: "one", project: "/tmp/one",
                             createdAt: 1, watched: false, updatedAt: 2,
                             replies: reply, prs: [:], status: .done)
    }

    @Test func theSameSessionGetsItOnItsOwnQueue() async throws {
        let core = FakeOracleCore([meta("lead"), meta("worker")], capabilities: ["reopenResult", "queue"])
        let app = AppModel(core: core)
        app.sessions = core.sessions()
        let sent = try await AddToWork.send("Lower the music", to: entry(chain: nil), fresh: false, model: app).get()
        #expect(sent.session == "lead")
        #expect(core.queued.withLock { $0 } == ["lead"])
        #expect(core.created.withLock { $0 }.isEmpty)
    }

    @Test func aNewSessionJoinsTheChainWithTheRequestAndTheHandoffNote() async throws {
        let chain = Chain(slug: "film", name: "Film", members: [ChainMember(kind: .session, ref: "lead", role: "orchestrator")])
        let core = FakeOracleCore([meta("lead", model: "m1"), meta("worker")], chains: [chain], capabilities: ["reopenResult", "chains"])
        let app = AppModel(core: core)
        app.sessions = core.sessions()
        let saved = try JSONDecoder().decode(AttentionItem.self, from: JSONSerialization.data(withJSONObject: [
            "id": "r", "sessionId": "lead", "kind": "completion", "createdAt": 1, "updatedAt": 1, "acknowledged": false, "resolved": true,
            "result": ["session": try JSONSerialization.jsonObject(with: JSONEncoder().encode(meta("lead"))),
                       "messages": [], "output": "Kept the calm voice.", "role": "orchestrator"] as [String: Any]]))
        let savedDefault = app.worktreeDefaultAll
        app.worktreeDefaultAll = false
        defer { app.worktreeDefaultAll = savedDefault }
        let sent = try await AddToWork.send("Lower the music", to: entry(chain: "film", reply: ["lead": saved]), fresh: true, model: app).get()
        let created = try #require(core.created.withLock { $0 }.first)
        #expect(sent.session == created.id && created.provider == .codex && created.skipPermissions)
        #expect(core.sessionChains.withLock { $0[created.id] } == "film")
        let prompt = try #require(core.initialInputs.withLock { $0 }.first ?? nil)
        #expect(prompt.contains("Lower the music") && prompt.contains("Kept the calm voice.") && prompt.contains("<chain>"))
        #expect(core.queued.withLock { $0 }.isEmpty)
    }

    /// Two sessions side by side on the map: both terminals mount, and closing one leaves the other.
    @Test func splitMountsBothTerminalsOnTheMap() async throws {
        var left = meta("left"), right = meta("right")
        left.status = .running
        right.status = .running
        let core = FakeOracleCore([left, right], liveIds: ["left", "right"])
        let app = AppModel(core: core)
        app.sessions = [left, right]
        app.agentMapProject = nil
        app.mapStore.rebuild()
        app.openAgentMap()
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 1440, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentMapView().environment(app).environment(OracleModel(app: app)))
        app.hostWindow = window
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(400)
        app.agentMap(.terminal("left"))
        await Nap.ms(300)
        #expect(terminals(in: host) == ["left"])
        app.splitOnAgentMap("left", with: "right")
        await Nap.ms(500)
        #expect(terminals(in: host) == ["left", "right"])
        #expect(app.agentMapTerminalHost == "left" && app.sessionPair(for: "left")?.partner(of: "left") == "right")
        app.agentMapPanelKeys?.handle(.close)
        await Nap.ms(500)
        #expect(terminals(in: host) == ["right"])
        #expect(app.agentMapTerminalHost == "right")
        #expect(core.liveKillIds.withLock { $0 }.isEmpty)
    }

    /// juancode-wlzn: a click on empty list space keeps the session panel; ⌘W tucks it and never
    /// closes a session. Over GitHub it goes back to the map.
    @Test func commandWOnTheMapTucksThePanelAndNeverKills() async throws {
        _ = NSApplication.shared
        let row = SessionMeta(id: "solo", provider: .claude, cwd: "/tmp/one", title: "Solo",
                              status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                              cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let core = FakeOracleCore([row], liveIds: ["solo"])
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        let savedProject = app.agentMapProject
        defer { app.agentMapProject = savedProject }
        app.sessions = [row]
        app.agentMapProject = nil
        app.mapStore.rebuild()
        app.openAgentMap()
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 1440, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        app.hostWindow = window
        window.contentView = NSHostingView(rootView: AgentMapView().environment(app).environment(oracle))
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(400)
        app.agentMap(.terminal("solo"))
        await Nap.ms(500)
        #expect(app.agentMapTerminalHost == "solo")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: CGPoint(x: 200, y: 200), modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: 1,
                                           pressure: type == .leftMouseDown ? 1 : 0)
            if let event { window.sendEvent(event) }
            await Nap.ms(30)
        }
        await Nap.ms(500)
        #expect(app.agentMapTerminalHost == "solo")
        performShortcut(.closeSession, model: app, oracle: oracle)
        await Nap.ms(500)
        #expect(app.agentMapTerminalHost == nil)
        performShortcut(.closeSession, model: app, oracle: oracle) // nothing open: nothing to close
        #expect(app.showingAgentMap)
        app.showingGitHub = true
        performShortcut(.closeSession, model: app, oracle: oracle)
        #expect(app.showingAgentMap)
        #expect(core.liveKillIds.withLock { $0 }.isEmpty)
    }

    private func terminals(in view: NSView) -> Set<String> {
        var ids = Set(view.subviews.flatMap { terminals(in: $0) })
        if let id = (view as? GhosttyHostView)?.agentSessionID { ids.insert(id) }
        return ids
    }
}
