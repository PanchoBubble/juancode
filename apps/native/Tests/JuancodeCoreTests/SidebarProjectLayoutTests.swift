import Foundation
import Testing
@testable import JuancodeCore

/// juancode-v68m.1: what one project shows in the redesigned sidebar.
@Suite struct SidebarProjectLayoutTests {
    private struct S {
        let id: String; let parent: String?; let chain: String?
        let live: Bool; let busy: Bool; let keep: Bool; let done: Bool; let r: Int
        init(_ id: String, parent: String? = nil, chain: String? = nil, live: Bool = false,
             busy: Bool = false, keep: Bool? = nil, done: Bool = false, r: Int = 0) {
            self.id = id; self.parent = parent; self.chain = chain; self.live = live
            self.busy = busy; self.keep = keep ?? live; self.done = done; self.r = r
        }
    }

    private func body(_ items: [S], ended: Set<String> = [], floor: Int = 0) -> SidebarProjectLayout.Body<S> {
        SidebarProjectLayout.body(items, id: \.id, parent: \.parent, chain: \.chain,
                                  chainEnded: { ended.contains($0) }, live: \.live, keep: \.keep,
                                  done: \.done, floor: floor, recency: \.r)
    }

    private func ids(_ rows: [(item: S, depth: Int)]) -> [String] { rows.map(\.item.id) }

    @Test func historyPagesIncludeDoneAndRetainContext() {
        let rows = DispatchTree.nest((0..<11).map { S("s\($0)", done: true, r: $0) },
                                     id: \.id, parent: \.parent)
        for limit in [3, 6, 9, 12] {
            let page = SidebarProjectLayout.historyPage(rows, id: \.id, limit: limit, recency: \.r)
            #expect(ids(page.shown) == (0..<11).reversed().prefix(limit).map { "s\($0)" })
            #expect(page.remaining == max(0, 11 - limit))
        }
        let tree = DispatchTree.nest([S("parent"), S("new", parent: "parent", r: 20),
                                      S("sibling", parent: "parent")], id: \.id, parent: \.parent)
        let page = SidebarProjectLayout.historyPage(tree, id: \.id, limit: 1, recency: \.r)
        #expect(ids(page.shown) == ["parent", "new"])
        #expect(page.remaining == 1)
        #expect(SidebarProjectLayout.historyPage(rows, id: \.id, limit: 0, recency: \.r).shown.isEmpty)
    }

    @Test func chainsComeFirstAndMembersNeverLoose() {
        let out = body([S("a", live: true), S("m1", chain: "c", live: true), S("idle"),
                        S("m2", chain: "c")])
        #expect(out.chains.map(\.slug) == ["c"])
        #expect(ids(out.chains[0].members) == ["m1", "m2"])
        #expect(ids(out.loose) == ["a"])
        #expect(ids(out.more) == ["idle"])
        #expect(out.sessionsCount == 2)
    }

    /// A quiet chain (no live member) with tickets left stays listed, collapsed, and
    /// its stopped members stay in the card rather than paging behind "N more".
    @Test func quietUnfinishedChainStaysListed() {
        let out = body([S("m1", chain: "q", r: 1), S("m2", chain: "q", done: true)])
        #expect(out.chains.map(\.slug) == ["q"])
        #expect(out.chains[0].hasLive == false)
        #expect(out.more.isEmpty && out.loose.isEmpty)
    }

    /// Owner decision 2026-12-10: a finished chain has no card; its members page
    /// behind "N more" like any stopped session. A live member keeps it listed.
    @Test func finishedChainMembersFallIntoMore() {
        let out = body([S("m1", chain: "f"), S("m2", chain: "f", done: true),
                        S("n1", chain: "endedButLive", live: true)],
                       ended: ["f", "endedButLive"])
        #expect(out.chains.map(\.slug) == ["endedButLive"])
        #expect(ids(out.more) == ["m1", "m2"])
        #expect(out.loose.isEmpty)
    }

    @Test func moreHoldsOnlyLooseRows() {
        let out = body([S("m", chain: "c", r: 9), S("x", r: 1), S("y", done: true)], floor: 3)
        #expect(ids(out.chains[0].members) == ["m"])
        // The floor lifts the idle loose row; the chain member never counts toward it.
        #expect(ids(out.loose) == ["x"])
        #expect(ids(out.more) == ["y"])
    }

    @Test func dispatchedChildStaysWithDispatcher() {
        let out = body([S("m", chain: "c", live: true), S("kid", parent: "m"),
                        S("grandkid", parent: "kid"), S("loose", live: true),
                        S("lkid", parent: "loose")])
        #expect(ids(out.chains[0].members) == ["m", "kid", "grandkid"])
        #expect(out.chains[0].members.map(\.depth) == [0, 1, 2])
        #expect(ids(out.loose) == ["loose", "lkid"])
        #expect(out.loose.map(\.depth) == [0, 1])
    }

    @Test func chainsOrderLiveThenNewest() {
        let out = body([S("a", chain: "old", r: 1), S("b", chain: "new", r: 5),
                        S("c", chain: "live", live: true, r: 0), S("d", chain: "tie", r: 5)])
        #expect(out.chains.map(\.slug) == ["live", "new", "tie", "old"])
    }

    @Test func countsOpenAndWorkingIncludeChainMembers() {
        let items = [S("a", live: true, busy: true), S("m", chain: "c", live: true, busy: true),
                     S("n", chain: "c", live: true), S("stopped", busy: true)]
        let c = SidebarProjectLayout.counts(items, live: \.live, busy: \.busy)
        #expect(c.open == 3 && c.working == 2)
    }

    @Test func idlePartitionKeepsOrder() {
        let p = SidebarProjectLayout.partitionIdle(["b", "A", "c", "D", "e"], isOpen: { $0 == $0.uppercased() })
        #expect(p.active == ["A", "D"])
        #expect(p.idle == ["b", "c", "e"])
    }

    /// juancode-l4im.53: a nested chain card draws inside its parent's, after its dispatching
    /// member's subtree; a folded or absent parent leaves it a top-level card.
    @Test func aNestedChainDrawsInsideItsParentUnderItsDispatcher() {
        let hosts = ["pr": MapChainHost(chain: "relay", session: "w1"),
                     "tail": MapChainHost(chain: "relay"),
                     "deep": MapChainHost(chain: "pr", session: "x"),
                     "far": MapChainHost(chain: "elsewhere", session: "z")]
        let rows: [String: [(id: String, depth: Int)]] = [
            "relay": [("lead", 0), ("w1", 1), ("w1kid", 2), ("w2", 1)], "pr": [("x", 0)]]
        func nest(_ slugs: [String], folded: Set<String> = []) -> (tops: [String], inside: [String: [SidebarProjectLayout.NestedCard]]) {
            SidebarProjectLayout.nestChains(slugs, hosts: hosts, open: { !folded.contains($0) },
                                            members: { rows[$0] ?? [] })
        }
        let out = nest(["deep", "tail", "far", "relay", "pr"])
        #expect(out.tops == ["far", "relay"])
        #expect(out.inside["relay"] == [.init(slug: "pr", after: "w1kid"), .init(slug: "deep", after: "w1kid"),
                                        .init(slug: "tail")])
        // Parent folded: the child keeps its own card; the grandchild still nests in it.
        let folded = nest(["relay", "pr", "deep"], folded: ["relay"])
        #expect(folded.tops == ["relay", "pr"])
        #expect(folded.inside["pr"] == [.init(slug: "deep", after: "x")])
        // Parent ended or in another project (no card here): top-level.
        #expect(nest(["pr", "tail"]).tops == ["pr", "tail"])
    }
}
