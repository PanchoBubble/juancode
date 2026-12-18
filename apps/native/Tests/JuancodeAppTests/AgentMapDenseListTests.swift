import AppKit
import SwiftUI
import Testing
import JuancodeWire
@testable import JuancodeCore
@testable import JuancodeApp

@MainActor @Suite(.serialized) struct AgentMapDenseListTests {
    /// juancode-jx9m.16: list cards read the chain status model; a crash the chain moved past is a
    /// grey ended-early shell (the card can close), one nothing took over stays Blocked.
    /// juancode-jx9m.14: Older groups by day, newest day first, keeping the list's order inside a day.
    @Test func olderGroupsByDayNewestFirstKeepingOrderWithinADay() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let day = 86_400_000
        let now = 20 * day + 3_600_000
        func card(_ id: String, _ at: Int) -> DenseMapList.Card {
            DenseMapList.Card(id: id, title: id, sessions: [], updatedAt: at)
        }
        // A selected card promoted out of recency order lands in its own day, not on top.
        let cards = [card("old", 10 * day), card("today-late", now), card("today-early", 20 * day + 60_000),
                     card("yesterday", 19 * day + 5)]
        let days = AgentMapDenseList.olderDays(cards, updated: \.updatedAt, calendar: utc)
        #expect(days.map { $0.cards.map(\.id) } == [["today-late", "today-early"], ["yesterday"], ["old"]])
        let clock = Date(timeIntervalSince1970: Double(now) / 1000)
        #expect(days.map { AgentMapDenseList.dayLabel($0.day, now: clock, calendar: utc) }.prefix(2) == ["Today", "Yesterday"])
        #expect(AgentMapDenseList.dayLabel(17 * day, now: clock, calendar: utc) != AgentMapDenseList.dayLabel(10 * day, now: clock, calendar: utc))
    }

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
        #expect(AgentMapDenseList.status(chain) == .done(endedEarly: false))
        #expect(DenseMapList.isCompleted(chain))
        let solo = try! #require(layout.live.first { $0.id == "session:solo" })
        #expect(AgentMapDenseList.status(solo)?.reason?.contains("exit 2") == true)
    }

    /// juancode-jx9m.17: an Older card is a settled chain; its crash reads ended early, not Blocked.
    @Test func olderCardsAreNeverBlocked() {
        let crashed = MapSession(id: "a", seatKey: "a", title: "a", status: MapStatus(state: .failed, processGone: true),
                                 predecessors: [], children: [], subchains: [], exitCode: 1)
        let card = DenseMapList.Card(id: "session:a", title: "a", sessions: [crashed])
        let layout = AgentMapDenseList.settled(DenseMapList.Layout(live: [], older: [card], totalOlder: 1), statuses: [:])
        #expect(AgentMapDenseList.status(layout.older[0]) == .done(endedEarly: true))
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
                        cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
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
        if let path = ProcessInfo.processInfo.environment["JUANCODE_MAP_SNAPSHOTS"] {
            var mixed = map
            let finished = MapSession(id: "finished", seatKey: "finished", title: "Finished task",
                                      status: MapStatus(state: .done, processGone: true),
                                      predecessors: [], children: [], subchains: [])
            mixed.chains.insert(MapChain(slug: "completed", name: "Completed swarm", roots: [finished], subchains: []), at: 0)
            host.rootView = AgentMapDenseList(map: mixed, groups: groups, selected: nil,
                                             openSession: { opened.append($0) }).environment(model)
            await Nap.ms(100)
            host.layoutSubtreeIfNeeded()
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let data = try #require(image.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("dense-list.png"))
        }
    }

    /// juancode-kh9y: the List is the default map view, so a click on its empty space must tuck
    /// the open session panel the way a canvas click does, while a card click still opens it.
    @Test func emptySpaceClickTucksAndCardClickStillOpens() async throws {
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
        var opened: [String] = [], tucks = 0
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 432, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentMapDenseList(map: map, groups: groups, selected: "solo",
                                                           openSession: { opened.append($0) },
                                                           backgroundTap: { tucks += 1 }).environment(model))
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
        await click(CGPoint(x: 216, y: 40))
        #expect(tucks == 1)
        #expect(opened.isEmpty)
        let card = try #require(HintRegistry.shared.targets(in: window).last)
        await click(CGPoint(x: card.frame.midX, y: card.frame.midY))
        #expect(opened == ["solo"])
        #expect(tucks == 1)
    }

    @Test func olderChainAndSoloCardsOpenLeadAndSession() async throws {
        _ = NSApplication.shared
        let now = Int(Date.now.timeIntervalSince1970 * 1000)
        let orch = SessionMeta(id: "old-orch", provider: .codex, cwd: "/tmp/one", title: "Lead",
                               status: .exited, exitCode: 0, createdAt: now - 300_000, updatedAt: now - 120_000,
                               cliSessionId: "cli-1", skipPermissions: false, worktreePath: nil, usage: nil)
        let worker = SessionMeta(id: "old-worker", provider: .claude, cwd: "/tmp/one", title: "Worker",
                                 status: .exited, exitCode: 0, createdAt: now - 250_000, updatedAt: now - 100_000,
                                 cliSessionId: "cli-2", skipPermissions: false, worktreePath: nil, usage: nil,
                                 parentSessionId: "old-orch")
        let solo = SessionMeta(id: "old-solo", provider: .claude, cwd: "/tmp/one", title: "Old solo",
                               status: .exited, exitCode: 0, createdAt: now - 200_000, updatedAt: now - 60_000,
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
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 460, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentMapDenseList(map: map, groups: groups, selected: "old-worker",
                                                             openSession: { opened.append($0) }).environment(model))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(150)
        host.layoutSubtreeIfNeeded()

        // Reading order: History, the day's chain grid card (body, lead icon, worker icon, "N/M done ›"),
        // then the bare solo row (juancode-znj8.2).
        let targets = HintRegistry.shared.targets(in: window)
        #expect(targets.count == 6)
        targets[1].activate()
        targets[2].activate()
        targets[3].activate()
        targets[5].activate()
        #expect(opened == ["old-orch", "old-orch", "old-worker", "old-solo"])
    }

    @Test func liveStateFlipsAndUpdatedAtTicksKeepDenseListOrderAndSectionsStable() async throws {
        _ = NSApplication.shared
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

        // Render initially, then flip lead-a busy -> done (still running), lead-b idle -> busy, and tick updatedAt.
        let groups1 = MapProjects.groups(map1) { _ in "/tmp/one" }
        var opened: [String] = []
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 460, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentMapDenseList(map: map1, groups: groups1, selected: nil,
                                                             openSession: { opened.append($0) }).environment(model))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(150)
        host.layoutSubtreeIfNeeded()
        let initialTargets = HintRegistry.shared.targets(in: window)
        // Row 1 headers (indices 1, 2) are Swarm A then Swarm B; last two targets are Old recent then Old earlier.
        #expect(initialTargets.count >= 5)
        for index in [1, 2, initialTargets.count - 2, initialTargets.count - 1] {
            initialTargets[index].activate()
        }
        let initialOpenedOrder = opened
        #expect(initialOpenedOrder == ["lead-a", "lead-b", "old-recent", "old-earlier"])
        let initialActiveFrames = [initialTargets[1].frame, initialTargets[2].frame]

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
        #expect(active2[0].leadState == .done)
        #expect(active2[1].leadState == .working)

        opened.removeAll()
        let groups2 = MapProjects.groups(map2) { _ in "/tmp/one" }
        host.rootView = AgentMapDenseList(map: map2, groups: groups2, selected: nil,
                                          openSession: { opened.append($0) }).environment(model)
        await Nap.ms(150)
        host.layoutSubtreeIfNeeded()
        let updatedTargets = HintRegistry.shared.targets(in: window)
        #expect(updatedTargets.count == initialTargets.count)
        for index in [1, 2, updatedTargets.count - 2, updatedTargets.count - 1] {
            updatedTargets[index].activate()
        }
        // Card and section reading order and frames stay identical across working <-> done flips and updatedAt ticks.
        #expect(opened == initialOpenedOrder)
        #expect([updatedTargets[1].frame, updatedTargets[2].frame] == initialActiveFrames)
    }

    @Test func liveDoneCardsStayActiveAndUnclosedWhileExitedDoneCardsMoveToCompleted() async throws {
        _ = NSApplication.shared
        func pebble(_ id: String, _ state: MapState, gone: Bool, role: String? = nil) -> MapSession {
            MapSession(id: id, seatKey: id, title: id, role: role,
                       status: MapStatus(state: state, processGone: gone),
                       predecessors: [], children: [], subchains: [])
        }
        // Rendered check: the live .done swarm keeps its full active card (with interactive session icon targets),
        // while the exited .done swarm renders in the compact Completed/Closed layout (no session icon targets).
        let now = Int(Date.now.timeIntervalSince1970 * 1000)
        let liveOrchMeta = SessionMeta(id: "live-orch", provider: .claude, cwd: "/tmp/one", title: "Live orch",
                                       status: .running, exitCode: nil, createdAt: now, updatedAt: now,
                                       cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let closedOrchMeta = SessionMeta(id: "closed-orch", provider: .claude, cwd: "/tmp/one", title: "Closed orch",
                                         status: .exited, exitCode: 0, createdAt: now, updatedAt: now,
                                         cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let model = AppModel(core: FakeOracleCore([liveOrchMeta, closedOrchMeta]))
        model.sessions = [liveOrchMeta, closedOrchMeta]
        let map = AgentMap(
            chains: [
                MapChain(slug: "live", name: "Live swarm", roots: [
                    MapSession(id: "live-orch", seatKey: "live-orch", title: "Live orch", role: "orchestrator",
                               status: MapStatus(state: .done, processGone: false),
                               predecessors: [], children: [pebble("exited-child", .done, gone: true)], subchains: []),
                ], subchains: []),
                MapChain(slug: "closed", name: "Closed swarm", roots: [
                    MapSession(id: "closed-orch", seatKey: "closed-orch", title: "Closed orch", role: "orchestrator",
                               status: MapStatus(state: .done, processGone: true),
                               predecessors: [], children: [pebble("closed-child", .exited, gone: true)], subchains: []),
                ], subchains: []),
            ],
            unchained: [], links: []
        )
        let groups = MapProjects.groups(map) { _ in "/tmp/one" }
        var opened: [String] = []
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 460, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentMapDenseList(map: map, groups: groups, selected: nil,
                                                             openSession: { opened.append($0) }).environment(model))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(150)
        host.layoutSubtreeIfNeeded()

        // Active card registers interactive icon targets for live-orch + exited-child; compact Closed card does not.
        // Targets: History button, live card body, live-orch icon, exited-child icon, live footer browser,
        //          closed card body, closed chevron.
        let targets = HintRegistry.shared.targets(in: window)
        #expect(targets.count == 7)
        targets[2].activate()
        targets[3].activate()
        #expect(opened == ["live-orch", "exited-child"])
    }

    @Test func swarmBrowserKeepsLiveDoneSessionsVisibleUnderDefaultAllFilter() {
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
        #expect(AgentMapSwarmBrowser.visibleSessions(in: mixed, filter: .all, expanded: false).map(\.id)
                == ["working-child", "live-orch"])
        #expect(AgentMapSwarmBrowser.collapsibleFinished(in: mixed).map(\.id) == ["exited-child"])
        #expect(AgentMapSwarmBrowser.visibleSessions(in: mixed, filter: .all, expanded: true).map(\.id)
                == ["working-child", "live-orch", "exited-child"])
        #expect(AgentMapSwarmBrowser.visibleSessions(in: mixed, filter: .finished, expanded: false).map(\.id)
                == ["live-orch", "exited-child"])

        // When only live .done + exited .done exist, default All still shows live .done and collapses exited .done.
        let doneOnlyWithLive = DenseMapList.Card(
            id: "swarm:l", title: "Live only", chain: "l",
            sessions: [pebble("live-orch", .done, gone: false), pebble("exited-child", .done, gone: true)]
        )
        #expect(AgentMapSwarmBrowser.visibleSessions(in: doneOnlyWithLive, filter: .all, expanded: false).map(\.id)
                == ["live-orch"])
        #expect(AgentMapSwarmBrowser.collapsibleFinished(in: doneOnlyWithLive).map(\.id) == ["exited-child"])

        // Fully exited card shows every session immediately under default All.
        let allExited = DenseMapList.Card(
            id: "swarm:e", title: "Exited", chain: "e",
            sessions: [pebble("a", .done, gone: true), pebble("b", .exited, gone: true)]
        )
        #expect(AgentMapSwarmBrowser.visibleSessions(in: allExited, filter: .all, expanded: false).map(\.id)
                == ["a", "b"])
    }

    @Test func eyeToggleWatchesAndUnwatchesCompletedCardAsFullCardWithoutOpeningSession() async throws {
        _ = NSApplication.shared
        let savedWatched = UserDefaults.standard.object(forKey: AgentMapDenseList.watchedStorageKey)
        UserDefaults.standard.set("[]", forKey: AgentMapDenseList.watchedStorageKey)
        defer {
            if let savedWatched {
                UserDefaults.standard.set(savedWatched, forKey: AgentMapDenseList.watchedStorageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: AgentMapDenseList.watchedStorageKey)
            }
        }

        func pebble(_ id: String, _ state: MapState, gone: Bool, role: String? = nil) -> MapSession {
            MapSession(id: id, seatKey: id, title: id, role: role,
                       status: MapStatus(state: state, processGone: gone),
                       predecessors: [], children: [], subchains: [])
        }
        let now = Int(Date.now.timeIntervalSince1970 * 1000)
        let closedOrch = SessionMeta(id: "closed-orch", provider: .claude, cwd: "/tmp/one", title: "Closed orch",
                                     status: .exited, exitCode: 0, createdAt: now, updatedAt: now,
                                     cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let closedChild = SessionMeta(id: "closed-child", provider: .codex, cwd: "/tmp/one", title: "Closed child",
                                      status: .exited, exitCode: 0, createdAt: now, updatedAt: now,
                                      cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil,
                                      parentSessionId: "closed-orch")
        let model = AppModel(core: FakeOracleCore([closedOrch, closedChild]))
        let savedProject = model.agentMapProject
        model.agentMapProject = nil
        defer { model.agentMapProject = savedProject }
        model.sessions = [closedOrch, closedChild]
        let map = AgentMap(
            chains: [
                MapChain(slug: "closed", name: "Closed swarm", roots: [
                    MapSession(id: "closed-orch", seatKey: "closed-orch", title: "Closed orch", role: "orchestrator",
                               status: MapStatus(state: .done, processGone: true),
                               predecessors: [], children: [pebble("closed-child", .exited, gone: true)], subchains: []),
                ], subchains: []),
            ],
            unchained: [], links: []
        )
        let groups = MapProjects.groups(map) { _ in "/tmp/one" }
        var opened: [String] = []
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 460, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentMapDenseList(map: map, groups: groups, selected: nil,
                                                             openSession: { opened.append($0) }).environment(model))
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

        // Initially unwatched: completed card renders compactly below History (History + card body + chevron = 3 targets).
        let initialTargets = HintRegistry.shared.targets(in: window)
        #expect(initialTargets.count == 3)
        let compactBody = initialTargets[1]
        let compactChevron = initialTargets[2]
        // The eye toggle sits between the compact card body and the chevron button.
        let compactEyePoint = CGPoint(x: (compactBody.frame.maxX + compactChevron.frame.minX) / 2, y: compactChevron.frame.midY)
        await click(compactEyePoint)
        for _ in 0..<80 where HintRegistry.shared.targets(in: window).count != 5 { await Nap.ms(20) }
        host.layoutSubtreeIfNeeded()

        // Watching persists to UserDefaults, never opens the session, and promotes the exited swarm
        // into the Watching section above Agents at work/History as a full card
        // (watched card header + closed-orch icon + closed-child icon + footer browser + History = 5 targets).
        #expect(opened.isEmpty)
        let persisted = UserDefaults.standard.string(forKey: AgentMapDenseList.watchedStorageKey) ?? ""
        #expect(DenseMapList.decodeWatched(persisted) == ["swarm:closed"])
        let watchedTargets = HintRegistry.shared.targets(in: window)
        #expect(watchedTargets.count == 5)
        // Watching section renders above the Agents at work header (which holds History), so History is last.
        let watchedHeader = watchedTargets[0]
        let historyTarget = watchedTargets[4]
        #expect(watchedHeader.frame.midY > historyTarget.frame.midY)
        // Interactive session icons prove the exited watched swarm rendered as a full card, not compact Completed.
        watchedTargets[1].activate()
        watchedTargets[2].activate()
        #expect(opened == ["closed-orch", "closed-child"])
        opened.removeAll()

        // Clicking the eye in the full watched card header unwatches it without opening the session
        // and returns it to the compact Completed card below History.
        let fullEyePoint = CGPoint(x: watchedHeader.frame.maxX + 14, y: watchedHeader.frame.maxY - 10)
        await click(fullEyePoint)
        for _ in 0..<80 where HintRegistry.shared.targets(in: window).count != 3 { await Nap.ms(20) }
        host.layoutSubtreeIfNeeded()

        #expect(opened.isEmpty)
        let persistedAfter = UserDefaults.standard.string(forKey: AgentMapDenseList.watchedStorageKey) ?? ""
        #expect(DenseMapList.decodeWatched(persistedAfter).isEmpty)
        #expect(HintRegistry.shared.targets(in: window).count == 3)
    }
}
