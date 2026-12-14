import Foundation
import Testing
@testable import JuancodeCore

/// The map's project & origin filters: repo attribution excludes Oracle control-dir chats,
/// worktrees fold under their repo, cross-repo chains count accurately in each repo without
/// double-counting, and filtering never splits a chain or moves a seat.
@Suite struct AgentMapProjectsTests {
    private func meta(_ id: String, cwd: String = "/tmp", title: String? = nil,
                      status: SessionStatus = .running, parent: String? = nil,
                      successorOf: String? = nil, at: Int = 1) -> SessionMeta {
        SessionMeta(id: id, provider: .claude, cwd: cwd, title: title ?? id, status: status, exitCode: nil,
                    createdAt: at, updatedAt: at, cliSessionId: nil, skipPermissions: false,
                    worktreePath: nil, usage: nil, dormant: false, parentSessionId: parent,
                    successorOf: successorOf)
    }

    @Test func aChainBreaksTiesByLeadAndCountsEachRepoWithoutInflating() {
        let rows = [meta("lead"), meta("kid", parent: "lead"), meta("solo"), meta("stray")]
        let chain = Chain(slug: "c", members: ["lead", "kid"].map {
            ChainMember(kind: .session, ref: $0, role: $0 == "lead" ? "orchestrator" : nil)
        })
        let map = AgentMap.build(sessions: rows, activities: [:], chains: ChainBook([chain]),
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        // 1-1 tie across repos: primary project follows the non-oracle lead, while each repo counts
        // only the sessions that run in it.
        let project = ["lead": "/w/relay-kit", "kid": "/w/juancode", "solo": "/w/juancode"]
        let groups = MapProjects.groups(map) { project[$0] }
        #expect(groups.map(\.project) == ["/w/relay-kit", "/w/juancode", nil])
        #expect(groups[0].projects == ["/w/relay-kit", "/w/juancode"])
        #expect(MapProjects.counts(groups).map(\.project) == ["/w/juancode", "/w/relay-kit"])
        #expect(MapProjects.counts(groups).map(\.count) == [2, 1])
        #expect(MapProjects.hidden(groups, showing: nil).isEmpty)
        #expect(MapProjects.hidden(groups, showing: "/w/juancode") == ["stray"])
        #expect(MapProjects.hidden(groups, showing: "/w/relay-kit") == ["solo", "stray"])
        // The header and tally read the filtered map; chains stay whole on canvas while sessionCount
        // reports only the sessions running in the filtered repo.
        #expect(MapProjects.showing(map, groups: groups, project: "/w/juancode").sessions.map(\.id) == ["lead", "kid", "solo"])
        #expect(MapProjects.sessionCount(in: groups, project: "/w/juancode") == 2)
        #expect(MapProjects.showing(map, groups: groups, project: "/w/relay-kit").sessions.map(\.id) == ["lead", "kid"])
        #expect(MapProjects.sessionCount(in: groups, project: "/w/relay-kit") == 1)
        #expect(MapProjects.showing(map, groups: groups, project: nil) == map)
        // Attribution (juancode-l4im.60): every pebble carries its group's primary project.
        #expect(MapProjects.attribution(groups) == ["lead": "/w/relay-kit", "kid": "/w/relay-kit", "solo": "/w/juancode"])
        #expect(MapProjects.attribution([groups[1], groups[2]]).isEmpty)
        // One project, one hue, whatever the checkout path; launches agree because the hash is fixed.
        #expect(MapProjects.hue("/w/juancode") == MapProjects.hue("/other/juancode"))
        #expect(MapProjects.hue("/w/juancode") != MapProjects.hue("/w/relay-kit"))
        #expect((0..<1).contains(MapProjects.hue("/w/relay-kit")))
    }

    @Test func oracleControlDirSessionsAreExcludedAndRecordAssistantOrigin() {
        let controlDir = "/Users/me/.juancode/oracle"
        let rows = [
            // Assistant chat outside the chain that dispatches chain c1 in juancode
            meta("o1", cwd: controlDir, title: "Plan v3", at: 1),
            meta("j1", cwd: "/w/juancode", title: "Lead j1", parent: "o1", at: 2),
            meta("j2", cwd: "/w/juancode", title: "Worker j2", parent: "j1", at: 3),
            // Assistant chat that is itself the first member of chain c2 in luma-core
            meta("o2", cwd: controlDir, title: "Luma triage", at: 4),
            meta("l1", cwd: "/w/luma-core", title: "Luma lead", parent: "o2", at: 5),
            meta("l2", cwd: "/w/luma-core", title: "Luma worker", parent: "l1", at: 6),
            // Standalone Assistant chat with no spawned work
            meta("o3", cwd: controlDir, title: "Idle chat", at: 7),
            // A real repo named "oracle" outside the control dir must NOT be excluded
            meta("r1", cwd: "/w/oracle", title: "Real oracle repo", at: 8),
        ]
        let c1 = Chain(slug: "c1", name: "Juancode epic", members: [
            ChainMember(kind: .session, ref: "j1", role: "orchestrator"),
            ChainMember(kind: .session, ref: "j2", role: "implementer"),
        ])
        let c2 = Chain(slug: "c2", name: "Luma fixes", members: [
            ChainMember(kind: .session, ref: "o2", role: "orchestrator"),
            ChainMember(kind: .session, ref: "l1", role: "implementer"),
            ChainMember(kind: .session, ref: "l2", role: "tester"),
        ])
        let map = AgentMap.build(sessions: rows, activities: [:], chains: ChainBook([c1, c2]),
                                 handoffs: [], trackedPrs: [], questionAskers: [],
                                 oracleControlDir: controlDir)

        // MapChain.project excludes ~/.juancode/oracle and records the originating Assistant chat.
        #expect(map.chains.map(\.project) == ["juancode", "luma-core"])
        #expect(map.chains.map(\.origin) == [
            MapAssistantOrigin(id: "o1", title: "Plan v3"),
            MapAssistantOrigin(id: "o2", title: "Luma triage"),
        ])

        let byId = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.cwd) })
        let groups = MapProjects.groups(map, controlDir: controlDir) { byId[$0] }
        let counts = MapProjects.counts(groups)
        // ~/.juancode/oracle is excluded; the real /w/oracle repo still counts.
        #expect(counts.map(\.project) == ["/w/juancode", "/w/luma-core", "/w/oracle"])
        #expect(counts.map(\.count) == [2, 2, 1])

        // Standalone Assistant chats have no repo project and are marked assistant-only.
        let standalone = groups.filter(\.isAssistantOnly)
        #expect(standalone.map(\.sessions) == [["o1"], ["o3"]])
        #expect(standalone.allSatisfy { $0.project == nil && $0.origin == nil })
    }

    @Test func projectCwdFoldsWorktreePathsWithoutTouchingTheDisk() {
        #expect(projectCwd(for: "/w/juancode-worktrees/slot-22") == "/w/juancode")
        #expect(projectCwd(for: "/w/juancode-worktrees/slot-22/") == "/w/juancode")
        #expect(projectCwd(for: "/juancode-worktrees/a") == "/juancode")
        #expect(projectCwd(for: "/w/-worktrees/a") == "/w/-worktrees/a")
        #expect(projectCwd(for: "/w/juancode") == "/w/juancode")
        #expect(projectCwd(for: "/") == "/")
        #expect(projectCwd(for: "") == "")
    }

    @Test func controlPathsStandardizeWithoutNSString() {
        let control = NSHomeDirectory() + "/.juancode/oracle"
        #expect(MapProjects.isControlPath("~/.juancode/oracle", controlDir: control))
        #expect(MapProjects.isControlPath(control + "/", controlDir: control))
        #expect(MapProjects.isControlPath(control + "/chat//x/../y", controlDir: control))
        #expect(MapProjects.isControlPath("/a/b/../.juancode/oracle"))
        #expect(!MapProjects.isControlPath("/w/juancode-worktrees/slot-1", controlDir: control))
        #expect(!MapProjects.isControlPath(control + "-other", controlDir: control))
    }

    /// The per-path memo (juancode-m3mt.38) must not outlive the control dir it was computed for.
    @Test func controlPathMemoFollowsTheControlDir() {
        let path = "/memo/test/control-x"
        #expect(!MapProjects.isControlPath(path, controlDir: "/memo/test/other"))
        #expect(MapProjects.isControlPath(path, controlDir: "/memo/test/control-x"))
        #expect(!MapProjects.isControlPath(path, controlDir: "/memo/test/other"))
        #expect(!MapProjects.isControlPath(path))
    }

    @Test func worktreesFoldIntoTheirRepository() {
        let rows = [
            meta("w1", cwd: "/w/juancode-worktrees/slot-22", at: 1),
            meta("w2", cwd: "/w/juancode-worktrees/slot-07", parent: "w1", at: 2),
            meta("main", cwd: "/w/juancode", at: 3),
        ]
        let chain = Chain(slug: "wt", name: "Worktree chain", members: [
            ChainMember(kind: .session, ref: "w1", role: "orchestrator"),
            ChainMember(kind: .session, ref: "w2", role: "implementer"),
        ])
        let map = AgentMap.build(sessions: rows, activities: [:], chains: ChainBook([chain]),
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        #expect(map.chains.first?.project == "juancode")

        let roots = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, projectCwd(for: $0.cwd)) })
        let groups = MapProjects.groups(map) { roots[$0] }
        #expect(MapProjects.counts(groups).map(\.project) == ["/w/juancode"])
        #expect(MapProjects.counts(groups).map(\.count) == [3])
        #expect(MapProjects.showing(map, groups: groups, project: "/w/juancode").sessions.count == 3)
    }

    @Test func crossRepoChainUsesMajorityWithoutDoubleCountingOrInflating() {
        let rows = [
            meta("l1", cwd: "/w/luma-core", at: 1),
            meta("j1", cwd: "/w/juancode", parent: "l1", at: 2),
            meta("j2", cwd: "/w/juancode", parent: "l1", at: 3),
            meta("solo", cwd: "/w/luma-core", at: 4),
        ]
        let chain = Chain(slug: "cross", name: "Cross repo", members: [
            ChainMember(kind: .session, ref: "l1", role: "orchestrator"),
            ChainMember(kind: .session, ref: "j1", role: "implementer"),
            ChainMember(kind: .session, ref: "j2", role: "tester"),
        ])
        let map = AgentMap.build(sessions: rows, activities: [:], chains: ChainBook([chain]),
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        // Majority wins (2 in juancode > 1 in luma-core) even though the lead is in luma-core.
        #expect(map.chains.first?.project == "juancode")

        let cwds = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.cwd) })
        let groups = MapProjects.groups(map) { cwds[$0] }
        #expect(groups[0].project == "/w/juancode")
        #expect(groups[0].projects == ["/w/juancode", "/w/luma-core"])
        #expect(groups[0].isCrossRepo)
        #expect(groups[0].multiRepoSummary == "juancode (2) · luma-core (1)")

        // Repo counts sum to exact total (4) without inflating either repo.
        let counts = MapProjects.counts(groups)
        #expect(counts.map(\.project) == ["/w/juancode", "/w/luma-core"])
        #expect(counts.map(\.count) == [2, 2])
        #expect(counts.reduce(0) { $0 + $1.count } == 4)

        // Filtering to luma-core keeps the cross-repo chain + solo, without inflating luma-core's count.
        #expect(MapProjects.showing(map, groups: groups, project: "/w/luma-core").sessions.map(\.id) == ["l1", "j1", "j2", "solo"])
        #expect(MapProjects.sessionCount(in: groups, project: "/w/luma-core") == 2)

        // Filtering to juancode shows only the cross-repo chain and hides luma-core's solo.
        #expect(MapProjects.showing(map, groups: groups, project: "/w/juancode").sessions.map(\.id) == ["l1", "j1", "j2"])
        #expect(MapProjects.hidden(groups, showing: "/w/juancode") == ["solo"])
        #expect(MapProjects.sessionCount(in: groups, project: "/w/juancode") == 2)

        // Picker summaries include live chain/solo/cross-repo counts.
        let summaries = MapProjects.summaries(groups)
        #expect(summaries.first { $0.project == "/w/juancode" }?.subtitle == "1 chain")
        #expect(summaries.first { $0.project == "/w/luma-core" }?.subtitle == "1 chain · 1 solo")
        #expect(summaries.allSatisfy { $0.crossRepoChainCount == 1 })
    }

    @Test func startedFromOriginFilteringSeparatesAssistantChatsFromByHand() {
        let controlDir = "/tmp/custom-oracle-dir"
        let rows = [
            // Exited Assistant chat o1 still attributes origin to c1 (juancode) and solo u1 (luma-core)
            meta("o1", cwd: controlDir, title: "Plan v3", status: .exited, at: 1),
            meta("c1a", cwd: "/w/juancode", parent: "o1", at: 2),
            meta("u1", cwd: "/w/luma-core", parent: "o1", at: 3),
            // Live Assistant chat o2 spawns chain c2 in juancode
            meta("o2", cwd: controlDir, title: "Audit", at: 4),
            meta("c2a", cwd: "/w/juancode", parent: "o2", at: 5),
            // User-started work (by hand)
            meta("h1", cwd: "/w/juancode", at: 6),
            meta("h2", cwd: "/w/juancode", at: 7),
            // Standalone live Assistant chat o3 with no spawned work
            meta("o3", cwd: controlDir, title: "Scratch", at: 8),
        ]
        let book = ChainBook([
            Chain(slug: "c1", name: "From o1", members: [ChainMember(kind: .session, ref: "c1a", role: "orchestrator")]),
            Chain(slug: "c2", name: "From o2", members: [ChainMember(kind: .session, ref: "c2a", role: "orchestrator")]),
            Chain(slug: "c3", name: "Manual chain", members: [ChainMember(kind: .session, ref: "h1", role: "orchestrator")]),
        ])
        let map = AgentMap.build(sessions: rows, activities: [:], chains: book,
                                 handoffs: [], trackedPrs: [], questionAskers: [],
                                 oracleControlDir: controlDir)
        let cwds = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.cwd) })
        let groups = MapProjects.groups(map, controlDir: controlDir) { cwds[$0] }

        // "Started from" lists Assistant chats with spawned work + By hand, excluding idle o3.
        let origins = MapProjects.origins(groups)
        #expect(origins.map(\.filter) == [.assistant("o1"), .assistant("o2"), .byHand])
        #expect(origins[0].title == "Plan v3")
        #expect(origins[0].chainCount == 1 && origins[0].soloCount == 1 && origins[0].sessionCount == 2)
        #expect(origins[0].repos == ["/w/juancode", "/w/luma-core"])
        #expect(origins[2].title == "By hand")
        #expect(origins[2].chainCount == 1 && origins[2].soloCount == 1 && origins[2].sessionCount == 2)

        // Filter by Assistant chat o1: c1 and o1's unchained tree [o1, u1] stay whole on canvas,
        // while sessionCount counts only the 2 non-oracle work sessions (c1a, u1).
        #expect(MapProjects.showing(map, groups: groups, project: nil, origin: .assistant("o1")).sessions.map(\.id) == ["c1a", "o1", "u1"])
        #expect(MapProjects.sessionCount(in: groups, project: nil, origin: .assistant("o1")) == 2)
        // Filter by By hand: only h1 and h2 show (no Assistant-spawned chains and no standalone oracle chats).
        #expect(MapProjects.showing(map, groups: groups, project: nil, origin: .byHand).sessions.map(\.id) == ["h1", "h2"])
        #expect(MapProjects.sessionCount(in: groups, project: nil, origin: .byHand) == 2)
        // Composing repo + origin filters: only o1's juancode work shows.
        #expect(MapProjects.showing(map, groups: groups, project: "/w/juancode", origin: .assistant("o1")).sessions.map(\.id) == ["c1a"])
        #expect(MapProjects.sessionCount(in: groups, project: "/w/juancode", origin: .assistant("o1")) == 1)

        // Repo summary subtitle notes Assistant-started groups.
        let juancodeSummary = MapProjects.summaries(groups).first { $0.project == "/w/juancode" }
        #expect(juancodeSummary?.assistantStartedCount == 2)
        #expect(juancodeSummary?.subtitle == "3 chains · 1 solo · 2 from Assistant")
    }

    @Test func filteringKeepsEverySeatWhereItWas() {
        let tree = [PebbleNode(id: "relay", children: (1...6).map { PebbleNode(id: "r\($0)") }),
                    PebbleNode(id: "search", children: [PebbleNode(id: "ix", children: (1...5).map { PebbleNode(id: "x\($0)") })]),
                    PebbleNode(id: "solo")]
        let full = PebbleLayout.layout(tree, seats: PebbleSeats())
        let shown = full.keeping(tree) { $0 == 1 }
        #expect(Set(shown.pebbles.map(\.id)) == Set(["search", "ix"] + (1...5).map { "x\($0)" }))
        let at = Dictionary(uniqueKeysWithValues: full.pebbles.map { ($0.id, $0.center) })
        #expect(shown.pebbles.allSatisfy { at[$0.id] == $0.center })
        #expect(shown.hollows.allSatisfy { ["search", "ix", PebbleLayout.origin].contains($0.id) })
        #expect(!shown.grounds.isEmpty && shown.grounds.allSatisfy { ["search", "ix"].contains($0.id) })
        #expect(shown.seats == full.seats)
        // All projects is the layout as it was.
        #expect(full.keeping(tree) { _ in true }.pebbles == full.pebbles)
    }
}
