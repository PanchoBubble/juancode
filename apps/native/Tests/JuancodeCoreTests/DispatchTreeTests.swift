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
