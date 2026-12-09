import Foundation
import CoreGraphics
import Testing
@testable import JuancodeCore

/// Nested dispatches (juancode-cmew): children follow their dispatcher, and the web
/// places every node exactly once even with loops in the records.
@Suite struct DispatchTreeTests {
    private struct S { let id: String; let parent: String? }

    @Test func childrenFollowParentsDepthFirst() {
        let items = [S(id: "c2", parent: "a"), S(id: "a", parent: nil), S(id: "b", parent: nil),
                     S(id: "g", parent: "c2"), S(id: "c1", parent: "a"), S(id: "x", parent: "missing")]
        let out = DispatchTree.nest(items, id: \.id, parent: \.parent)
        #expect(out.map(\.item.id) == ["a", "c2", "g", "c1", "b", "x"])
        #expect(out.map(\.depth) == [0, 1, 2, 1, 0, 0])
    }

    /// A chain 4 deep: root → b → c → d, plus a sibling e under the root.
    private var deepChain: [(item: S, depth: Int)] {
        DispatchTree.nest([S(id: "a", parent: nil), S(id: "b", parent: "a"), S(id: "c", parent: "b"),
                           S(id: "d", parent: "c"), S(id: "e", parent: "a")], id: \.id, parent: \.parent)
    }

    /// juancode-i2hv.5: live/pinned subtrees stay, all-merged ones are done, the rest
    /// idle, and a dispatched row never splits from its dispatcher.
    @Test func bucketsSplitByWholeSubtree() {
        let items = DispatchTree.nest([
            S(id: "a", parent: nil), S(id: "a1", parent: "a"),   // a1 live: keeps a
            S(id: "m", parent: nil), S(id: "m1", parent: "m"),   // both merged: done
            S(id: "p", parent: nil), S(id: "p1", parent: "p"),   // p merged, p1 not: idle
            S(id: "q", parent: nil),                             // nothing: idle
            S(id: "pin", parent: nil),                           // pinned, merged: shown
        ], id: \.id, parent: \.parent)
        let keep: Set = ["a1", "pin"]
        let merged: Set = ["m", "m1", "p", "pin"]
        let out = DispatchTree.buckets(items, keep: { keep.contains($0.id) },
                                       done: { merged.contains($0.id) })
        #expect(out.shown.map(\.item.id) == ["a", "a1", "pin"])
        #expect(out.shown.map(\.depth) == [0, 1, 0])
        #expect(out.done.map(\.item.id) == ["m", "m1"])
        #expect(out.idle.map(\.item.id) == ["p", "p1", "q"])
    }

    /// juancode-cd1v.2 (design B·2): rows by recency (`r`), `k` kept, `d` done.
    private struct R { let id: String; let parent: String?; let r: Int; let k: Bool; let d: Bool
        init(_ id: String, parent: String? = nil, r: Int = 0, k: Bool = false, d: Bool = false) {
            self.id = id; self.parent = parent; self.r = r; self.k = k; self.d = d
        }
    }
    private func floored(_ rows: [R], floor: Int = 3) -> DispatchTree.Buckets<R> {
        DispatchTree.buckets(DispatchTree.nest(rows, id: \.id, parent: \.parent),
                             keep: \.k, done: \.d, floor: floor, recency: \.r)
    }

    @Test func floorTopsUpWithMostRecentIdleSubtrees() {
        let out = floored([R("live", k: true), R("old", r: 1), R("new", r: 5),
                           R("mid", r: 2), R("kid", parent: "mid", r: 9), R("merged", r: 99, d: true)])
        #expect(out.shown.map(\.item.id) == ["live"])
        // A subtree counts by its newest row; it moves whole, children included.
        #expect(out.recent.map(\.item.id) == ["mid", "kid", "new"])
        #expect(out.recent.map(\.depth) == [0, 1, 0])
        #expect(out.idle.map(\.item.id) == ["old"])
        // Done (PR merged) never fills the floor, however recent.
        #expect(out.done.map(\.item.id) == ["merged"])
    }

    @Test func floorAddsNothingAtOrAboveItAndZeroIsTheOldSplit() {
        let three = floored([R("a", k: true), R("b", k: true), R("c", k: true), R("i", r: 9)])
        #expect(three.recent.isEmpty)
        #expect(three.idle.map(\.item.id) == ["i"])
        let four = floored([R("a", k: true), R("b", k: true), R("c", k: true), R("e", k: true), R("i")])
        #expect(four.shown.map(\.item.id) == ["a", "b", "c", "e"])
        #expect(four.recent.isEmpty)
        let zero = floored([R("a", k: true), R("i", r: 9)], floor: 0)
        #expect(zero.recent.isEmpty)
        #expect(zero.idle.map(\.item.id) == ["i"])
        // Fewer idle than the gap: all of them, and done still stays out.
        let short = floored([R("i"), R("m", d: true)])
        #expect(short.recent.map(\.item.id) == ["i"])
        #expect(short.idle.isEmpty)
        #expect(short.done.map(\.item.id) == ["m"])
    }

    @Test func quietIsNoKeptRowAndTheFloorDoesNotCount() {
        #expect(floored([R("i", r: 3)]).isQuiet)
        #expect(!floored([R("a", k: true)]).isQuiet)
        let groups = ["core", "mock", "panel", "blue"]
        let quiet: Set = ["mock", "blue"]
        let out = DispatchTree.partitionQuiet(groups, quiet: { quiet.contains($0) })
        #expect(out.listed == ["core", "panel"])
        #expect(out.quiet == ["mock", "blue"])
    }

    @Test func orderPinnedThenLiveThenTheRest() {
        let nested = DispatchTree.nest([R("sel"), R("live"), R("pin"), R("kid", parent: "sel"), R("live2")],
                                       id: \.id, parent: \.parent)
        let rank: [String: Int] = ["pin": 0, "live": 1, "live2": 1, "kid": 1]
        let out = DispatchTree.ordered(nested, rank: { rank[$0.id] ?? 2 })
        // "sel" rises with its live child to the live rank, keeping list order there.
        #expect(out.map(\.item.id) == ["pin", "sel", "kid", "live", "live2"])
        #expect(out.map(\.depth) == [0, 0, 1, 0, 0])
    }

    @Test func chainInlinesOnlyWithOneVisibleMember() {
        #expect(DispatchTree.chainInlines(visibleMembers: 1))
        #expect(!DispatchTree.chainInlines(visibleMembers: 2))
        #expect(!DispatchTree.chainInlines(visibleMembers: 5))
    }

    @Test func ageLabelBoundaries() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.locale = Locale(identifier: "en_US_POSIX")
        // Wednesday 2026-12-09 15:00 UTC.
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 15))!
        func age(_ ago: TimeInterval) -> String {
            SessionDateFormat.age(msSinceEpoch: Int((now.timeIntervalSince1970 - ago) * 1000), now: now, calendar: cal)
        }
        let h: TimeInterval = 3600, d = 24 * h
        #expect(age(10) == "1m")
        #expect(age(40 * 60) == "40m")
        #expect(age(h - 1) == "59m")
        #expect(age(h) == "1h")
        #expect(age(15 * h) == "15h")            // 00:00 today
        #expect(age(15 * h + 1) == "yday")       // 23:59:59 yesterday
        #expect(age(d + 15 * h) == "yday")       // 00:00 yesterday
        #expect(age(d + 15 * h + 1) == "Mon")    // 23:59:59 Dec 7
        #expect(age(6 * d) == "Thu")             // Dec 3
        #expect(age(7 * d) == "Dec 2")
        #expect(age(400 * d) == "Nov 4 25")
    }

    @Test func foldsBelowTheSecondLevelIntoACount() {
        let out = DispatchTree.fold(deepChain, id: \.id, expanded: [], forced: { _ in false })
        #expect(out.rows.map(\.item.id) == ["a", "b", "e"])
        #expect(out.folds == ["b": .folded(2)])
    }

    /// Under a chain row (itself a level) the root's children already fold.
    @Test func chainLevelFoldsUnderTheRoot() {
        let out = DispatchTree.fold(deepChain, id: \.id, expanded: [], level: 0, forced: { _ in false })
        #expect(out.rows.map(\.item.id) == ["a"])
        #expect(out.folds == ["a": .folded(4)])
    }

    /// Closed rows tuck away, but a live row keeps every dispatcher above it.
    @Test func splitClosedKeepsAncestorsOfLiveRows() {
        let out = DispatchTree.splitClosed(deepChain, keep: { $0.id == "c" })
        #expect(out.shown.map(\.item.id) == ["a", "b", "c"])
        #expect(out.shown.map(\.depth) == [0, 1, 2])
        #expect(out.closed.map(\.item.id) == ["d", "e"])
    }

    @Test func expandedFoldShowsItsSubtreeInPlace() {
        let out = DispatchTree.fold(deepChain, id: \.id, expanded: ["b"], forced: { _ in false })
        #expect(out.rows.map(\.item.id) == ["a", "b", "c", "d", "e"])
        #expect(out.rows.map(\.depth) == [0, 1, 2, 3, 1])
        #expect(out.folds == ["b": .open(2)])
    }

    @Test func waitingOrFailingDescendantForcesItOpen() {
        let out = DispatchTree.fold(deepChain, id: \.id, expanded: [], forced: { $0.id == "d" })
        #expect(out.rows.map(\.item.id) == ["a", "b", "c", "d", "e"])
        #expect(out.folds == ["b": .forced])
    }

    @Test func cycleStillEmitsEveryItemOnce() {
        let items = [S(id: "a", parent: "b"), S(id: "b", parent: "a"), S(id: "s", parent: "s")]
        let out = DispatchTree.nest(items, id: \.id, parent: \.parent)
        #expect(out.map(\.item.id).sorted() == ["a", "b", "s"])
    }

    @Test func webPlacesNestedDispatchesOnRings() {
        func n(_ id: String) -> ChainGraphNodeID { .member(ChainMemberRef(kind: .session, ref: id)) }
        func e(_ a: String, _ b: String) -> ChainGraphEdge {
            ChainGraphEdge(id: "\(a)>\(b)", from: n(a), to: n(b), kind: .dispatched)
        }
        // root → child → grandchild, plus a loop back that must not break placement.
        let nodes = ["root", "child", "grand", "lone"].map(n)
        let pos = ChainWeb.place(nodes: nodes, edges: [e("root", "child"), e("child", "grand"), e("grand", "root")],
                                 ring: 100)
        #expect(pos.count == 4)
        func r(_ id: String) -> CGFloat { let p = pos[n(id)]!; return (p.x * p.x + p.y * p.y).squareRoot() }
        // Two roots (root, lone) share ring 1; the dispatch chain goes outward.
        #expect(abs(r("root") - 100) < 0.01)
        #expect(abs(r("lone") - 100) < 0.01)
        #expect(abs(r("child") - 200) < 0.01)
        #expect(abs(r("grand") - 300) < 0.01)
    }
}
