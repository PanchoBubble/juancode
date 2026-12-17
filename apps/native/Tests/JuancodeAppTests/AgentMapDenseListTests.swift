import AppKit
import SwiftUI
import Testing
import JuancodeWire
@testable import JuancodeCore
@testable import JuancodeApp

@MainActor @Suite(.serialized) struct AgentMapDenseListTests {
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
            host.rootView = AgentMapDenseList(map: map, groups: groups, selected: nil,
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
}
