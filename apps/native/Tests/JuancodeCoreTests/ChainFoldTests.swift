import Testing
@testable import JuancodeCore

/// Option 3 + 3c chain folds (juancode-cd1v.3).
@Suite struct ChainFoldTests {
    private struct S { let id: String; let parent: String?; var live = true; var waiting = false }

    private func nest(_ items: [S]) -> [(item: S, depth: Int)] {
        DispatchTree.nest(items, id: \.id, parent: \.parent)
    }

    private func fold(_ items: [S], choices: [String: ChainFold.Choice] = [:], selected: String? = nil)
        -> (chain: ChainFold.Node<S>, rows: [ChainFold.Row<S>]) {
        ChainFold.fold(chainKey: "chain", nest(items), id: \.id, choices: choices,
                       running: \.live, waiting: \.waiting, selected: { $0.id == selected })
    }

    /// 3c: orch → impl → tests, review; orch → impl2 → tests2 (stopped); orch → review2.
    private var sidebarPass: [S] {
        [S(id: "orch", parent: nil),
         S(id: "impl", parent: "orch"), S(id: "tests", parent: "impl"), S(id: "rev", parent: "impl"),
         S(id: "impl2", parent: "orch"), S(id: "tests2", parent: "impl2", live: false),
         S(id: "review", parent: "orch")]
    }

    @Test func nothingWaitingFoldsTheChainByDefault() {
        let out = fold(sidebarPass)
        #expect(out.chain.fold == .folded(7))
        #expect(!out.chain.bold)
        #expect(out.rows.isEmpty)
        // Running at every depth, in tree order; the stopped tester is left out.
        // 6 running: past 4 it shows 3 and "+3".
        #expect(out.chain.strip.items.map(\.id) == ["orch", "impl", "tests"])
        #expect(out.chain.strip.overflow == 3)
    }

    @Test func stripKeepsFourAndOverflowsPastIt() {
        #expect(ChainFold.strip([1, 2, 3, 4]).items == [1, 2, 3, 4])
        #expect(ChainFold.strip([1, 2, 3, 4]).overflow == 0)
        #expect(ChainFold.strip([1, 2, 3, 4, 5]).items == [1, 2, 3])
        #expect(ChainFold.strip([1, 2, 3, 4, 5]).overflow == 2)
    }

    /// Every member with children folds too, not just one level.
    @Test func userOpenedChainFoldsMembersAtEveryDepth() {
        let out = fold(sidebarPass, choices: ["chain": .opened, "orch": .opened])
        #expect(out.chain.fold == .open(7))
        #expect(out.rows.map(\.item.id) == ["orch", "impl", "impl2", "review"])
        let impl = out.rows[1].node, impl2 = out.rows[2].node
        #expect(impl.fold == .folded(2))
        #expect(impl.strip.items.map(\.id) == ["tests", "rev"])
        // Its only child stopped: "› 1" and no glyph.
        #expect(impl2.fold == .folded(1))
        #expect(impl2.strip.items.isEmpty)
        #expect(out.rows[3].node.fold == nil)
    }

    @Test func waitingThreeLevelsDownOpensByDefaultAndBoldsEveryFoldedAncestor() {
        var items = sidebarPass
        items.append(S(id: "deep", parent: "tests", waiting: true))
        let open = fold(items)
        #expect(open.chain.fold == .open(8))
        #expect(open.rows.map(\.item.id).contains("deep"))
        #expect(open.rows.allSatisfy { !$0.node.bold })

        let folded = fold(items, choices: ["chain": .folded, "orch": .folded, "impl": .folded, "tests": .folded])
        #expect(folded.chain.fold == .folded(8))
        #expect(folded.chain.bold)
        let mid = fold(items, choices: ["orch": .folded])
        #expect(mid.rows.map(\.item.id) == ["orch"])
        #expect(mid.rows[0].node.bold)
        let low = fold(items, choices: ["impl": .folded])
        #expect(low.rows.first { $0.item.id == "impl" }?.node.bold == true)
        #expect(low.rows.first { $0.item.id == "orch" }?.node.bold == false)
    }

    @Test func userChoiceOverridesTheDefaultAndSelectionForcesOpen() {
        let opened = fold(sidebarPass, choices: ["chain": .opened])
        #expect(opened.rows.map(\.item.id) == ["orch"])
        #expect(opened.rows[0].node.fold == .folded(6))
        let selected = fold(sidebarPass, choices: ["chain": .folded, "orch": .folded], selected: "tests2")
        #expect(selected.chain.fold == .forced)
        #expect(selected.rows.map(\.item.id) == ["orch", "impl", "impl2", "tests2", "review"])
    }

    @Test func depthCapsAtThreeWithParentPrefix() {
        let items = [S(id: "l1", parent: nil), S(id: "l2", parent: "l1"), S(id: "l3", parent: "l2"),
                     S(id: "l4", parent: "l3"), S(id: "l5", parent: "l4"),
                     S(id: "x", parent: "l1", waiting: true)]
        let out = fold(items, choices: ["l1": .opened, "l2": .opened, "l3": .opened, "l4": .opened])
        #expect(out.rows.map(\.item.id) == ["l1", "l2", "l3", "l4", "l5", "x"])
        #expect(out.rows.map(\.level) == [1, 2, 3, 3, 3, 2])
        #expect(out.rows.map { $0.cappedUnder?.id } == [nil, nil, nil, "l3", "l4", nil])
        // Level 1's line stops at l1 (its last child); level 2 runs on to x.
        #expect(out.rows[0].guides == [false])
        #expect(out.rows[1].guides == [false, true])
        #expect(out.rows[4].guides == [false, true, false])
        #expect(out.rows[5].guides == [false, false])
        #expect(ChainFold.title("fix", role: "tests", chainName: "Pass", cappedUnder: "impl") == "↳ impl tests · fix")
    }

    @Test func roleLeadsTheTitleAndAnEchoIsJustTheRole() {
        #expect(ChainFold.title("Floor of 3 rows", role: "impl", chainName: "Sidebar noise pass")
            == "impl · Floor of 3 rows")
        #expect(ChainFold.title("juancode q876: PR actions", role: "review", chainName: "Juancode q876 PR actions")
            == "review")
        #expect(ChainFold.title("Claude Code", role: nil, chainName: "Claude Code") == "Claude Code")
        #expect(ChainFold.title("PR row actions", role: "", chainName: "x") == "PR row actions")
        // Stored roles read as the designs' short labels (juancode-6ra6).
        #expect(ChainFold.title("Floor", role: "implementer", chainName: "x", cappedUnder: "orchestrator")
            == "↳ orch impl · Floor")
        #expect(ChainFold.title("x", role: "tester", chainName: "x") == "tests")
        #expect(ChainFold.title("a", role: "planner", chainName: "x") == "plan · a")
    }

    /// Loose sessions (no chain row): roots draw no guide, and the cap falls one
    /// level deeper than under a chain.
    @Test func looseRowsStartAtLevelZero() {
        let items = [S(id: "a", parent: nil), S(id: "b", parent: "a"), S(id: "c", parent: "b"),
                     S(id: "d", parent: "c"), S(id: "e", parent: "d"), S(id: "z", parent: nil)]
        let rows = ChainFold.rows(nest(items), base: 0, id: \.id,
                                  choices: ["a": .opened, "b": .opened, "c": .opened, "d": .opened],
                                  running: \.live, waiting: \.waiting, selected: { _ in false })
        #expect(rows.map(\.level) == [0, 1, 2, 3, 3, 0])
        #expect(rows.map { $0.cappedUnder?.id } == [nil, nil, nil, nil, "d", nil])
        #expect(rows[0].guides.isEmpty)
        #expect(rows[1].guides == [false])
        // Nothing waiting and no choice: folded, with the running count below.
        let folded = ChainFold.rows(nest(items), base: 0, id: \.id, choices: [:],
                                    running: \.live, waiting: \.waiting, selected: { _ in false })
        #expect(folded.map(\.item.id) == ["a", "z"])
        #expect(folded[0].node.fold == .folded(4))
    }

    /// The old folded-only list keeps its chains folded; choices round-trip.
    @Test func storedChoicesMigrateTheOldFoldedList() {
        let old = ChainFold.decode("pr-actions,notify")
        #expect(old == ["chain:pr-actions": .folded, "chain:notify": .folded])
        let mixed: [String: ChainFold.Choice] = ["chain:a": .opened, "s-1": .folded]
        #expect(ChainFold.decode(ChainFold.encode(mixed)) == mixed)
        #expect(ChainFold.decode("") == [:])
    }

    /// juancode-v68m: the chain card opens while a member runs, not only on waiting.
    @Test func chainCardOpensWhileLiveWhenAskedTo() {
        func live(_ items: [S], choices: [String: ChainFold.Choice] = [:], selected: String? = nil)
            -> ChainFold.Node<S> {
            ChainFold.fold(chainKey: "chain", nest(items), id: \.id, choices: choices,
                           running: \.live, waiting: \.waiting, selected: { $0.id == selected },
                           chainOpens: .live).chain
        }
        let active = live(sidebarPass)
        #expect(active.fold == .open(7))
        let quiet = sidebarPass.map { var s = $0; s.live = false; return s }
        #expect(live(quiet).fold == .folded(7))
        #expect(live(quiet).strip.items.isEmpty)
        #expect(live(sidebarPass, choices: ["chain": .folded]).fold == .folded(7))
        #expect(live(quiet, choices: ["chain": .opened]).fold == .open(7))
        #expect(live(quiet, choices: ["chain": .folded], selected: "tests2").fold == .forced)
        // The default option leaves today's waiting rule alone.
        #expect(fold(sidebarPass).chain.fold == .folded(7))
    }

    /// juancode-dd07: in a live chain card the orchestrator row keeps its running children visible.
    @Test func liveChainKeepsRunningChildrenUnderMembersOpen() {
        func rows(_ items: [S], choices: [String: ChainFold.Choice] = [:], chainOpens: ChainFold.DefaultOpen = .live)
            -> [ChainFold.Row<S>] {
            ChainFold.fold(chainKey: "chain", nest(items), id: \.id, choices: choices,
                           running: \.live, waiting: \.waiting, selected: { _ in false },
                           chainOpens: chainOpens).rows
        }
        let ids = { (r: [ChainFold.Row<S>]) in r.map(\.item.id) }
        #expect(ids(rows(sidebarPass)).contains("impl"))
        #expect(ids(rows(sidebarPass)).contains("tests"))
        // A user's fold choice still wins.
        #expect(!ids(rows(sidebarPass, choices: ["orch": .folded])).contains("impl"))
        // A stopped branch stays folded; the default rule is unchanged.
        #expect(ids(rows(sidebarPass)).contains("impl2"))
        #expect(!ids(rows(sidebarPass)).contains("tests2"))
        #expect(ids(rows(sidebarPass, chainOpens: .waiting)).isEmpty)
    }

    @Test func labelSplitsTheRoleChipFromTheTitle() {
        #expect(ChainFold.label("Floor of 3 rows", role: "implementer", depth: 0, chainName: "x")
            == ("impl", "Floor of 3 rows"))
        #expect(ChainFold.label("Floor", role: "tester", depth: 1, chainName: "x") == (nil, "Floor"))
        #expect(ChainFold.label("Floor", role: "scout", depth: 0, chainName: "x") == ("scout", "Floor"))
        #expect(ChainFold.label("Floor", role: "", depth: 0, chainName: "x") == (nil, "Floor"))
        #expect(ChainFold.label("Pass", role: "reviewer", depth: 0, chainName: "Pass") == ("review", "Pass"))
        #expect(ChainFold.label(" ", role: "tester", depth: 1, chainName: "x") == (nil, "tests"))
        #expect(ChainFold.label("", role: nil, depth: 0, chainName: "Pass") == (nil, "Pass"))
    }

    @Test func chainNamedAfterProjectOrHashShowsFirstMemberTitle() {
        func name(_ n: String, _ first: String? = "Chain cards") -> String {
            ChainFold.displayName(n, project: "juancode", firstMemberTitle: first)
        }
        #expect(name("Juancode") == "Chain cards")
        #expect(name("f7934a1") == "Chain cards")
        #expect(name("f7934a14b2c76556f51b25540c5aa4c0f0da9316") == "Chain cards")
        #expect(name("Sidebar pass") == "Sidebar pass")
        #expect(name("f7934a") == "f7934a")
        #expect(name("decade") == "decade")
        #expect(name("juancode", nil) == "juancode")
        #expect(name("juancode", "") == "juancode")
    }
}
