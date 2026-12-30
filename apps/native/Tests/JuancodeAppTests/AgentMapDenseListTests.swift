import AppKit
import SwiftUI
import Testing
import JuancodeWire
@testable import JuancodeCore
@testable import JuancodeApp

@MainActor @Suite(.serialized) struct AgentMapDenseListTests {
    /// juancode-jx9m.16: list cards read the chain status model; a crash the chain moved past is a
    /// grey ended-early shell (the card can close), one nothing took over stays Blocked.
    /// juancode-vbsb: a sidebar chain focus scrolls the list to that chain's card.
    @Test func chainFocusNamesItsCard() {
        let cards = [DenseMapList.Card(id: "solo", title: "solo", sessions: []),
                     DenseMapList.Card(id: "chain:b", title: "b", chain: "b", sessions: [])]
        #expect(AgentMapDenseList.focusedCard(.chains(["b"]), cards: cards, groups: []) == "chain:b")
        #expect(AgentMapDenseList.focusedCard(.chains(["x"]), cards: cards, groups: []) == nil)
        #expect(AgentMapDenseList.focusedCard(nil, cards: cards, groups: []) == nil)
    }

    @Test func cardsFoldSupersededCrashesAndKeepBlockedOnes() {
        func s(_ id: String, _ state: MapState, exit: Int? = nil) -> MapSession {
            MapSession(id: id, seatKey: id, title: id, status: MapStatus(state: state, processGone: true),
                       predecessors: [], children: [], subchains: [], exitCode: exit)
        }
        var lead = s("lead", .done)
        lead.children = [s("crashed", .failed, exit: 1), s("retry", .done)]
        let map = AgentMap(chains: [MapChain(slug: "c", name: "c", roots: [lead], subchains: [])],
                           unchained: [s("solo", .failed, exit: 2)], links: [])
        let raw = DenseMapList.Layout(live: DenseMapList.cards(map), older: [], totalOlder: 0)
        let layout = AgentMapDenseList.settled(raw, statuses: ChainStatus.all(in: map))
        let chain = try! #require(layout.live.first { $0.chain == "c" })
        #expect(chain.sessions.first { $0.id == "crashed" }?.status.state == .exited)
        #expect(AgentMapDenseList.status(chain) == .stopped)
        #expect(DenseMapList.isCompleted(chain))
        let solo = try! #require(layout.live.first { $0.id == "session:solo" })
        #expect(AgentMapDenseList.status(solo)?.reason?.contains("exit 2") == true)
    }

    /// juancode-givn.18: the row label and the Needs you count the toolbar and Inbox read agree.
    @Test func rowLabelAndNeedsYouCountAgree() throws {
        let meta = SessionMeta(id: "a", provider: .claude, cwd: "/tmp", title: "a", status: .running, exitCode: nil,
                               createdAt: 1, updatedAt: 1, cliSessionId: nil, skipPermissions: false,
                               worktreePath: nil, usage: nil)
        func read(_ activity: SessionActivity, stuck: Set<String>) throws -> (row: ChainStatus?, count: Int) {
            let map = AgentMap.build(sessions: [meta], activities: ["a": activity], chains: ChainBook(), handoffs: [],
                                     trackedPrs: [], questionAskers: [], stuck: stuck)
            let card = try #require(DenseMapList.cards(map).first)
            let needs = WorkspaceNeedsYou(pending: [], requests: MapAttention.requests(map), prose: [:], replies: .shared)
            return (AgentMapDenseList.status(card), needs.count)
        }
        let stalled = try read(.idle, stuck: ["a"])
        #expect(stalled.row?.label == "Blocked")
        #expect(stalled.count == 0)
        let asking = try read(.waitingInput, stuck: [])
        #expect(asking.row == .needsYou)
        #expect(asking.count == 1)
    }

    /// juancode-givn.18: a saved result reaches the row through the map, as Done and its line.
    @Test func anExitedSessionWithASavedResultIsDone() throws {
        let meta = SessionMeta(id: "a", provider: .claude, cwd: "/tmp", title: "a", status: .exited, exitCode: 0,
                               createdAt: 1, updatedAt: 1, cliSessionId: nil, skipPermissions: false,
                               worktreePath: nil, usage: nil)
        let body: [String: Any] = ["id": "r", "sessionId": "a", "kind": "completion", "createdAt": 1, "updatedAt": 1,
            "acknowledged": false, "resolved": true,
            "result": ["session": try JSONSerialization.jsonObject(with: JSONEncoder().encode(meta)),
                       "messages": [], "output": "Exported the logo."] as [String: Any]]
        let item = try JSONDecoder().decode(AttentionItem.self, from: JSONSerialization.data(withJSONObject: body))
        let map = AgentMap.build(sessions: [meta], activities: [:], chains: ChainBook(), handoffs: [],
                                 trackedPrs: [], questionAskers: [], pinned: ["a"], results: [item])
        let card = try #require(DenseMapList.cards(map).first)
        let row = try #require(WorkRow.of(card.sessions))
        #expect(row.status == .done)
        #expect(row.line == "Exported the logo.")
    }

    /// juancode-jx9m.17: an Older card is a settled chain; its crash reads ended early, not Blocked.
    @Test func olderCardsAreNeverBlocked() {
        let crashed = MapSession(id: "a", seatKey: "a", title: "a", status: MapStatus(state: .failed, processGone: true),
                                 predecessors: [], children: [], subchains: [], exitCode: 1)
        let card = DenseMapList.Card(id: "session:a", title: "a", sessions: [crashed])
        let layout = AgentMapDenseList.settled(DenseMapList.Layout(live: [], older: [card], totalOlder: 1), statuses: [:])
        #expect(AgentMapDenseList.status(layout.older[0]) == .stopped)
        #expect(layout.older[0].sessions[0].status.state == .exited)
    }

    /// juancode-znj8.5: origin labels come from one pass over the groups; the first group naming the lead wins.
    @Test func originsLabelEachCardByItsLeadsGroup() {
        func s(_ id: String) -> MapSession {
            MapSession(id: id, seatKey: id, title: id, status: MapStatus(state: .done, processGone: true),
                       predecessors: [], children: [], subchains: [])
        }
        let groups = [
            MapProjects.Group(project: "/w/juancode", sessions: ["lead", "f1"], origin: MapAssistantOrigin(id: "chat", title: "Chat"),
                              isChain: true, chainSlug: "epic"),
            MapProjects.Group(project: "/w/juancode", sessions: ["solo", "lead"]),
            MapProjects.Group(project: "/w/relay-kit", sessions: ["r1"]),
        ]
        let projects = ["lead": "/w/juancode", "f1": "/w/relay-kit", "solo": "/w/juancode", "r1": "/w/relay-kit"]
        let cards = [DenseMapList.Card(id: "epic", title: "epic", chain: "epic", sessions: [s("lead"), s("f1")]),
                     DenseMapList.Card(id: "solo", title: "solo", sessions: [s("solo")]),
                     DenseMapList.Card(id: "r1", title: "r1", sessions: [s("r1")]),
                     DenseMapList.Card(id: "stray", title: "stray", sessions: [s("stray")]),
                     DenseMapList.Card(id: "empty", title: "empty", sessions: [])]
        #expect(AgentMapDenseList.origins(cards, groups: groups, projects: projects) == [
            "epic": "Oracle · 2 projects", "solo": "juancode", "r1": "relay-kit", "stray": "", "empty": "",
        ])
    }

    @Test func tooltipUsesRetainedMetadataWithLivePrecedence() async throws {
        _ = NSApplication.shared
        var saved = SessionMeta(id: "saved", provider: .codex, cwd: "/tmp", title: "Saved task",
                                status: .exited, exitCode: 0, createdAt: 1, updatedAt: 2,
                                cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        saved.pinnedModel = "pinned-model"
        saved.usage = SessionUsage(inputTokens: 1, outputTokens: 1, cacheReadTokens: 0,
                                   cacheWriteTokens: 0, totalTokens: 2, costUsd: nil, model: "saved-model")
        let snapshot = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved))
        let item = try JSONDecoder().decode(AttentionItem.self, from: JSONSerialization.data(withJSONObject: [
            "id": "result-saved", "sessionId": "saved", "kind": "completion", "createdAt": 1,
            "updatedAt": 2, "acknowledged": false, "resolved": true,
            "result": ["session": snapshot, "messages": [], "output": "Done", "closedAt": 2, "role": "solo"],
        ]))
        let core = FakeOracleCore([])
        let model = AppModel(core: core)
        let publish = try #require(core.attentionListener.withLock { $0 })
        publish([item])
        for _ in 0..<100 where model.savedResults.isEmpty { await Nap.ms(10) }
        let session = MapSession(id: "saved", seatKey: "saved", title: "Saved task",
                                 status: MapStatus(state: .done, processGone: true),
                                 predecessors: [], children: [], subchains: [])
        let base = "\(Providers.spec(for: session.provider).label)"
        let suffix = " · \(AgentMapStyle.name(session.status.state))\nSaved task"
        #expect(AgentMapListSessionIcon.tooltip(session, meta: model.resultSessionsById["saved"]) == base + " · saved-model" + suffix)
        #expect(model.sessions.isEmpty)
        var live = saved
        live.usage?.model = "live-model"
        model.sessions = [live]
        #expect(AgentMapListSessionIcon.tooltip(session, meta: model.resultSessionsById["saved"]) == base + " · live-model" + suffix)
        saved.usage = nil
        #expect(AgentMapListSessionIcon.tooltip(session, meta: saved) == base + " · pinned-model" + suffix)
        saved.pinnedModel = nil
        #expect(AgentMapListSessionIcon.tooltip(session, meta: saved) == base + suffix)
        #expect(AgentMapListSessionIcon.tooltip(session, meta: nil) == base + suffix)
    }

    @Test func newestQuestionStaysScopedToTheCardAndFollowsTheSessionLineage() throws {
        let session = MapSession(id: "new", seatKey: "old", title: "Work", status: MapStatus(state: .needsYou, processGone: false),
                                 predecessors: ["old"], children: [], subchains: [])
        let card = try #require(DenseMapList.cards(AgentMap(chains: [], unchained: [session], links: [])).first)
        let handoffs = [
            ChainHandoff(id: "earlier", chainSlug: "c", source: .session("old"), target: .human, summary: "Earlier question", createdAt: 1),
            ChainHandoff(id: "latest", chainSlug: "c", source: .session("new"), target: .human, summary: "Latest question", createdAt: 2),
            ChainHandoff(id: "unrelated", chainSlug: "other", source: .session("other"), target: .human, summary: "Other swarm question", createdAt: 3),
        ]
        let latest = AgentMapDenseList.latestQuestion(card, handoffs: handoffs, prose: [:])
        #expect(latest?.id == "latest")
        #expect(latest?.text == "Latest question")
        #expect(AgentMapDenseList.latestQuestion(card, handoffs: [handoffs[0]], prose: [:])?.sessionId == "old")
        #expect(AgentMapDenseList.latestQuestion(card, handoffs: [handoffs[2]], prose: [:]) == nil)
    }

    @Test func individualSessionHintRoutesOnlyToThatSession() async throws {
        _ = NSApplication.shared
        let updatedAt = Int(Date.now.timeIntervalSince1970 * 1000) - 240_000
        let rows = (0..<21).map { index in
            SessionMeta(id: "dense-\(index)", provider: index.isMultiple(of: 2) ? .codex : .claude,
                        cwd: index.isMultiple(of: 3) ? "/tmp/one" : "/tmp/two", title: index == 20 ? "Solo session" : "Swarm task \(index)",
                        status: .running, exitCode: nil, createdAt: updatedAt, updatedAt: updatedAt,
                        cliSessionId: nil, skipPermissions: false, worktreePath: nil,
                        usage: SessionUsage(inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0,
                                            totalTokens: 0, costUsd: nil, contextTokens: 55 + index, contextWindow: 100))
        }
        let chain = Chain(slug: "swarm", name: "Dense swarm", members: rows.dropLast().enumerated().map { index, row in
            var member = ChainMember(kind: .session, ref: row.id, role: index == 0 ? "orchestrator" : nil)
            member.done = index >= 8
            return member
        })
        let question = ChainHandoff(id: "dense-question", chainSlug: chain.slug, source: .session("dense-0"), target: .human,
                                    summary: "Keep the hover tooltip, or show the label inline?", createdAt: updatedAt)
        let core = FakeOracleCore(rows, chains: [chain], handoffs: [question])
        let model = AppModel(core: core)
        model.sessions = rows
        let working = rows.enumerated().filter { $0.offset < 8 || $0.offset == 20 }.map(\.element)
        let map = AgentMap.build(sessions: rows, activities: Dictionary(uniqueKeysWithValues: working.map { ($0.id, SessionActivity.busy) }),
                                 chains: ChainBook([chain]), handoffs: [question], trackedPrs: [], questionAskers: ["dense-0"])
        let groups = MapProjects.groups(map) { id in rows.first { $0.id == id }?.cwd }
        var opened: [String] = []
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 432, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let solo = try #require(map.unchained.first)
        let host = NSHostingView(rootView: AgentMapDenseList(map: AgentMap(chains: [], unchained: [solo], links: []), groups: groups, selected: nil,
                                                           openSession: { opened.append($0) }).environment(model))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(150)
        host.layoutSubtreeIfNeeded()
        let target = try #require(HintRegistry.shared.targets(in: window).last)
        target.activate()
        #expect(opened == ["dense-20"])
        window.setContentSize(CGSize(width: 1318, height: 600))
        host.rootView = AgentMapDenseList(map: map, groups: groups, selected: solo.id,
                                         openSession: { opened.append($0) }).environment(model)
        await Nap.ms(150)
        host.layoutSubtreeIfNeeded()
        let before = HintRegistry.shared.targets(in: window)
        let chip = try #require(before.max { $0.frame.minX < $1.frame.minX })
        chip.activate()
        await Nap.ms(150)
        host.layoutSubtreeIfNeeded()
        let after = HintRegistry.shared.targets(in: window)
        try #require(after.count > before.count)
        let child = try #require(after.first { $0.frame.maxY < chip.frame.minY })
        child.activate()
        #expect(opened == ["dense-20", "dense-1"])
        if let path = ProcessInfo.processInfo.environment["JUANCODE_MAP_SNAPSHOTS"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let data = try #require(image.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("dense-list.png"))
        }
    }

    /// juancode-kh9y: the List is the default map view, so a click on its empty space must reach
    /// the map's background tap, while a card click still opens its session.
    @Test func emptySpaceClickReachesTheMapAndCardClickStillOpens() async throws {
        _ = NSApplication.shared
        let now = Int(Date.now.timeIntervalSince1970 * 1000)
        let row = SessionMeta(id: "solo", provider: .claude, cwd: "/tmp/one", title: "Solo session",
                              status: .running, exitCode: nil, createdAt: now, updatedAt: now,
                              cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let model = AppModel(core: FakeOracleCore([row]))
        model.sessions = [row]
        let map = AgentMap.build(sessions: [row], activities: ["solo": .busy], chains: ChainBook([]),
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        let groups = MapProjects.groups(map) { _ in row.cwd }
        var opened: [String] = [], splits: [String] = [], backgroundTaps = 0
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 432, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentMapDenseList(map: map, groups: groups, selected: "solo",
                                                           openSession: { opened.append($0) },
                                                           splitSession: { splits.append($0) }, backgroundTap: { backgroundTaps += 1 }).environment(model))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(150)
        host.layoutSubtreeIfNeeded()

        func click(_ point: CGPoint) async {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                               pressure: type == .leftMouseDown ? 1 : 0)
                if let event { window.sendEvent(event) }
                await Nap.ms(30)
            }
            await Nap.ms(100)
        }
        // Window coordinates are bottom-up: near the bottom is empty list space below the one card.
        await click(CGPoint(x: 216, y: 160))
        #expect(backgroundTaps == 1)
        #expect(opened.isEmpty)
        let card = try #require(HintRegistry.shared.targets(in: window).last)
        await click(CGPoint(x: card.frame.midX, y: card.frame.midY))
        let control = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: card.frame.midX, y: card.frame.midY),
            modifierFlags: .control, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        NSApp.sendEvent(control)
        #expect(splits == ["solo"])
        #expect(opened == ["solo"])
        #expect(backgroundTaps == 1)
    }

    @Test func pastHintsOpenNewestCreatedFirstEvenWhenOlderChainIsSelectedAndUpdatedLast() async throws {
        _ = NSApplication.shared
        let now = Int(Date.now.timeIntervalSince1970 * 1000) - 2 * WorkLane.restsAfterMs
        let orch = SessionMeta(id: "old-orch", provider: .codex, cwd: "/tmp/one", title: "Lead",
                               status: .exited, exitCode: 0, createdAt: now - 300_000, updatedAt: now - 120_000,
                               cliSessionId: "cli-1", skipPermissions: false, worktreePath: nil, usage: nil)
        let worker = SessionMeta(id: "old-worker", provider: .claude, cwd: "/tmp/one", title: "Worker",
                                 status: .exited, exitCode: 0, createdAt: now - 250_000, updatedAt: now - 100_000,
                                 cliSessionId: "cli-2", skipPermissions: false, worktreePath: nil, usage: nil,
                                 parentSessionId: "old-orch")
        let solo = SessionMeta(id: "old-solo", provider: .claude, cwd: "/tmp/one", title: "Old solo",
                               status: .exited, exitCode: 0, createdAt: now - 200_000, updatedAt: now - 170_000,
                               cliSessionId: "cli-3", skipPermissions: false, worktreePath: nil, usage: nil)
        let chain = Chain(slug: "old-chain", name: "Closed chain", state: .inactive,
                          createdAt: now - 300_000, closedAt: now - 90_000,
                          members: [
                              ChainMember(kind: .session, ref: "old-worker"),
                              ChainMember(kind: .session, ref: "old-orch", role: "orchestrator"),
                          ])
        let rows = [orch, worker, solo]
        let model = AppModel(core: FakeOracleCore(rows, chains: [chain]))
        let savedProject = model.agentMapProject
        model.agentMapProject = nil
        defer { model.agentMapProject = savedProject }
        model.sessions = rows
        let map = AgentMap.build(sessions: rows, activities: [:], chains: ChainBook([chain]),
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        let groups = MapProjects.groups(map) { _ in "/tmp/one" }
        var opened: [String] = []
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 1240, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentMapDenseList(map: map, groups: groups, selected: "old-worker",
                                                             openSession: { opened.append($0) }).environment(model))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        // The chain arrives after the first layout, and its card animates in.
        for _ in 0..<50 {
            await Nap.ms(100)
            host.layoutSubtreeIfNeeded()
            if HintRegistry.shared.targets(in: window).count == 3 { break }
        }

        let targets = HintRegistry.shared.targets(in: window)
        try #require(targets.count == 3)
        targets.dropFirst().forEach { $0.activate() }
        #expect(opened == ["old-solo", "old-orch"])
        // View all opens the newest card on the wide page.
        targets[0].activate()
        await Nap.ms(200)
        host.layoutSubtreeIfNeeded()
        opened.removeAll()
        HintRegistry.shared.targets(in: window).forEach { $0.activate() }
        #expect(opened.contains("old-solo"))
    }

    @Test func liveStateFlipsAndUpdatedAtTicksKeepTheCardOrderStable() {
        let now = Int(Date.now.timeIntervalSince1970 * 1000)
        var leadA = SessionMeta(id: "lead-a", provider: .claude, cwd: "/tmp/one", title: "Swarm A",
                                status: .running, exitCode: nil, createdAt: now - 500_000, updatedAt: now - 400_000,
                                cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        var leadB = SessionMeta(id: "lead-b", provider: .codex, cwd: "/tmp/one", title: "Swarm B",
                                status: .running, exitCode: nil, createdAt: now - 450_000, updatedAt: now - 350_000,
                                cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let pinnedClosed = SessionMeta(id: "pinned-closed", provider: .claude, cwd: "/tmp/one", title: "Pinned closed",
                                       status: .exited, exitCode: 0, createdAt: now - 600_000, updatedAt: now - 500_000,
                                       cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let oldRecent = SessionMeta(id: "old-recent", provider: .claude, cwd: "/tmp/one", title: "Old recent",
                                    status: .exited, exitCode: 0, createdAt: now - 300_000, updatedAt: now - 100_000,
                                    cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        var oldEarlier = SessionMeta(id: "old-earlier", provider: .codex, cwd: "/tmp/one", title: "Old earlier",
                                     status: .exited, exitCode: 0, createdAt: now - 350_000, updatedAt: now - 250_000,
                                     cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)

        var doneLeadMember = ChainMember(kind: .session, ref: "lead-a", role: "orchestrator")
        doneLeadMember.done = true
        let chains = [
            Chain(slug: "swarm-a", name: "Swarm A", state: .active, createdAt: now - 500_000, members: [doneLeadMember]),
            Chain(slug: "swarm-b", name: "Swarm B", state: .active, createdAt: now - 450_000,
                  members: [ChainMember(kind: .session, ref: "lead-b", role: "orchestrator")]),
            Chain(slug: "swarm-closed", name: "Pinned closed", state: .active, createdAt: now - 600_000,
                  members: [ChainMember(kind: .session, ref: "pinned-closed", role: "orchestrator")]),
        ]
        let initialRows = [leadA, leadB, pinnedClosed, oldRecent, oldEarlier]
        let model = AppModel(core: FakeOracleCore(initialRows, chains: chains))
        let savedProject = model.agentMapProject
        model.agentMapProject = nil
        defer { model.agentMapProject = savedProject }
        model.sessions = initialRows

        let book = ChainBook(chains)
        let map1 = AgentMap.build(sessions: initialRows, activities: ["lead-a": .busy, "lead-b": .idle],
                                  chains: book, handoffs: [], trackedPrs: [], questionAskers: [],
                                  pinned: ["pinned-closed"])
        let layout1 = DenseMapList.layout(map: map1, unfilteredMap: map1, sessions: initialRows, chains: book,
                                          activities: ["lead-a": .busy, "lead-b": .idle],
                                          projectOf: model.repoRoot(forSession:), recency: model.restingRecency)
        let active1 = layout1.live.filter { !DenseMapList.isCompleted($0) }
        let completed1 = layout1.live.filter { DenseMapList.isCompleted($0) }
        #expect(active1.map(\.id) == ["swarm:swarm-a", "swarm:swarm-b"])
        #expect(completed1.map(\.id) == ["swarm:swarm-closed"])
        #expect(layout1.older.map(\.id) == ["session:old-recent", "session:old-earlier"])

        leadA.updatedAt = now
        leadB.updatedAt = now + 5_000
        oldEarlier.updatedAt = now + 10_000
        let updatedRows = [oldEarlier, oldRecent, pinnedClosed, leadB, leadA]
        model.sessions = updatedRows
        let map2 = AgentMap.build(sessions: updatedRows, activities: ["lead-a": .idle, "lead-b": .busy],
                                  chains: book, handoffs: [], trackedPrs: [], questionAskers: [],
                                  pinned: ["pinned-closed"])
        let layout2 = DenseMapList.layout(map: map2, unfilteredMap: map2, sessions: updatedRows, chains: book,
                                          activities: ["lead-a": .idle, "lead-b": .busy],
                                          projectOf: model.repoRoot(forSession:), recency: model.restingRecency)
        let active2 = layout2.live.filter { !DenseMapList.isCompleted($0) }
        let completed2 = layout2.live.filter { DenseMapList.isCompleted($0) }
        #expect(active2.map(\.id) == active1.map(\.id))
        #expect(completed2.map(\.id) == completed1.map(\.id))
        #expect(layout2.older.map(\.id) == layout1.older.map(\.id))
        // Live status updates in place without moving cards.
        #expect(active2[0].sessions.first?.status.state == .done)
        #expect(active2[1].sessions.first?.status.state == .working)
    }

    @Test func swarmBrowserShowsActiveThenEveryFinishedSession() {
        func pebble(_ id: String, _ state: MapState, gone: Bool, role: String? = nil) -> MapSession {
            MapSession(id: id, seatKey: id, title: id, role: role,
                       status: MapStatus(state: state, processGone: gone),
                       predecessors: [], children: [], subchains: [])
        }
        let mixed = DenseMapList.Card(
            id: "swarm:m", title: "Mixed", chain: "m",
            sessions: [
                pebble("live-orch", .done, gone: false, role: "orchestrator"),
                pebble("working-child", .working, gone: false),
                pebble("exited-child", .done, gone: true),
            ]
        )
        #expect(AgentMapSwarmBrowser.visibleSessions(in: mixed, filter: .all).map(\.id)
                == ["live-orch", "working-child", "exited-child"])
        #expect(AgentMapSwarmBrowser.visibleSessions(in: mixed, filter: .finished).map(\.id)
                == ["live-orch", "exited-child"])

        let doneOnlyWithLive = DenseMapList.Card(
            id: "swarm:l", title: "Live only", chain: "l",
            sessions: [pebble("live-orch", .done, gone: false), pebble("exited-child", .done, gone: true)]
        )
        #expect(AgentMapSwarmBrowser.visibleSessions(in: doneOnlyWithLive, filter: .all).map(\.id)
                == ["live-orch", "exited-child"])

        // Fully exited card shows every session immediately under default All.
        let allExited = DenseMapList.Card(
            id: "swarm:e", title: "Exited", chain: "e",
            sessions: [pebble("a", .done, gone: true), pebble("b", .exited, gone: true)]
        )
        #expect(AgentMapSwarmBrowser.visibleSessions(in: allExited, filter: .all).map(\.id)
                == ["a", "b"])
    }

    @Test func scrollPositionAndRowHeightsStayStableAcrossLiveUpdates() async throws {
        _ = NSApplication.shared
        let now = Int(Date.now.timeIntervalSince1970 * 1000)
        var rows: [SessionMeta] = []
        var activities: [String: SessionActivity] = [:]
        for i in 0..<20 {
            let id = "active-solo-\(i)"
            let meta = SessionMeta(
                id: id, provider: i.isMultiple(of: 2) ? .claude : .codex, cwd: "/tmp/proj-\(i % 3)",
                title: "Active task \(i)", status: .running, exitCode: nil,
                createdAt: now - (i * 30_000) - 60_000, updatedAt: now - (i * 5_000),
                cliSessionId: nil, skipPermissions: false, worktreePath: nil,
                usage: SessionUsage(inputTokens: 100, outputTokens: 50, cacheReadTokens: 0, cacheWriteTokens: 0,
                                    totalTokens: 150, costUsd: 0.2, contextTokens: 20 + i * 3, contextWindow: 100)
            )
            rows.append(meta)
            if i < 4 { activities[id] = .busy }
        }

        let suiteName = "juancode.test.scroll.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(core: FakeOracleCore(rows), dismissalsDefaults: defaults)
        let savedProject = model.agentMapProject
        model.agentMapProject = nil
        defer { model.agentMapProject = savedProject }
        model.sessions = rows
        model.activities = activities

        let map = AgentMap.build(sessions: rows, activities: activities, chains: ChainBook([]),
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        let groups = MapProjects.groups(map) { id in rows.first { $0.id == id }?.cwd }
        let live = AgentMapLiveActions()

        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 620, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentMapDenseList(
            map: map, groups: groups, selected: "active-solo-0",
            panes: ["active-solo-0"], openSession: { _ in },
            action: { live.action($0, live: true) }
        ).environment(model))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(150)
        host.layoutSubtreeIfNeeded()

        func findScrollView(_ view: NSView) -> NSScrollView? {
            if let sv = view as? NSScrollView { return sv }
            for sub in view.subviews {
                if let found = findScrollView(sub) { return found }
            }
            return nil
        }
        func flushMain() { CFRunLoopRunInMode(.defaultMode, 0.001, false) }

        let scrollView = try #require(findScrollView(host))
        let initialDocHeight = try #require(scrollView.documentView?.frame.height)
        try #require(initialDocHeight > scrollView.contentView.bounds.height)

        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 200))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        flushMain()
        host.layoutSubtreeIfNeeded()
        let scrollYBefore = scrollView.contentView.bounds.origin.y
        let framesBefore = HintRegistry.shared.targets(in: window).map(\.frame)

        // Live tool call updates, activity flips, and context usage updates must not jump scroll or row heights.
        for tick in 0..<5 {
            live.apply("active-solo-0", [
                MapCurrentAction.Record(role: "tool_use", tool: "Edit", atMs: now + tick * 1000, target: "View\(tick).swift")
            ])
            model.activities["active-solo-1"] = tick.isMultiple(of: 2) ? .idle : .busy
            var patched = rows
            patched[2].usage?.contextTokens = 40 + tick * 5
            model.sessions = patched
            flushMain()
            host.layoutSubtreeIfNeeded()
        }

        let scrollYAfter = scrollView.contentView.bounds.origin.y
        let docHeightAfter = try #require(scrollView.documentView?.frame.height)
        let framesAfter = HintRegistry.shared.targets(in: window).map(\.frame)
        #expect(abs(scrollYAfter - scrollYBefore) < 0.5)
        #expect(abs(docHeightAfter - initialDocHeight) < 0.5)
        #expect(framesAfter == framesBefore)
    }

    @Test func workRowStatusMatchesFullWorkRowAndChainBookSubscriptTracksMutations() {
        func session(_ id: String, _ state: MapState, gone: Bool = false, exit: Int? = nil, result: String? = nil) -> MapSession {
            MapSession(id: id, seatKey: id, title: id,
                       status: MapStatus(state: state, processGone: gone),
                       predecessors: [], children: [], subchains: [], exitCode: exit, result: result)
        }
        let cases: [[MapSession]] = [
            [],
            [session("a", .working)],
            [session("a", .idle, result: "- Did **work**.\n- Verified.")],
            [session("a", .done, gone: true, result: "Finished everything.")],
            [session("a", .exited, gone: true)],
            [session("a", .failed, gone: true, exit: 1)],
            [session("a", .idle), session("b", .needsYou)],
            [session("a", .done), session("b", .working)],
        ]
        for list in cases {
            #expect(WorkRow.status(of: list) == WorkRow.of(list)?.status)
        }

        let first = Chain(slug: "dup", name: "First", state: .active, members: [])
        let second = Chain(slug: "dup", name: "Second", state: .inactive, members: [])
        let other = Chain(slug: "other", name: "Other", state: .active, members: [])
        var book = ChainBook([first, second])
        #expect(book["dup"]?.name == "First")
        #expect(book["missing"] == nil)
        book.upsert(other)
        #expect(book["other"]?.name == "Other")
        book.upsert(Chain(slug: "dup", name: "Updated", state: .active, members: []))
        #expect(book["dup"]?.name == "Updated")
        book.remove(slug: "dup")
        #expect(book["dup"] == nil)
        #expect(book["other"]?.name == "Other")
        book.replace(with: [first])
        #expect(book["dup"]?.name == "First")
        #expect(book["other"] == nil)
    }
}
