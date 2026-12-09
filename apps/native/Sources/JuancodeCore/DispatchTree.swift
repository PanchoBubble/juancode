import Foundation
import CoreGraphics

/// Nested dispatches as a tree (juancode-cmew). A dispatched agent records its
/// dispatcher in `parentSessionId`; these are the pure decisions both the sidebar's
/// indentation and the chain's web view make from it.
public enum DispatchTree {
    /// `items` reordered so each child sits right after its parent (depth-first),
    /// with its nesting depth. Siblings and roots keep their order in `items`. A
    /// parent that is not in `items` does not nest its child, and a cycle is broken
    /// at the first item reached, so every item comes out exactly once.
    public static func nest<T>(_ items: [T], id: (T) -> String,
                               parent: (T) -> String?) -> [(item: T, depth: Int)] {
        let ids = Set(items.map(id))
        var children: [String: [Int]] = [:]
        var roots: [Int] = []
        for (i, item) in items.enumerated() {
            if let p = parent(item), p != id(item), ids.contains(p) {
                children[p, default: []].append(i)
            } else {
                roots.append(i)
            }
        }
        var out: [(item: T, depth: Int)] = []
        var seen = Set<Int>()
        func walk(_ i: Int, _ depth: Int) {
            guard seen.insert(i).inserted else { return }
            out.append((items[i], depth))
            for c in children[id(items[i])] ?? [] { walk(c, depth + 1) }
        }
        for r in roots { walk(r, 0) }
        // Items only reachable through a cycle: surface them flat rather than drop them.
        for i in items.indices where !seen.contains(i) { walk(i, 0) }
        return out
    }

    /// How a level-2 row's deeper subtree shows in the sidebar.
    public enum Fold: Equatable, Sendable {
        /// Hidden behind a "› N" count.
        case folded(Int)
        /// Opened by the user; N rows can fold back.
        case open(Int)
        /// Held open: a waiting or failing descendant must never be hidden.
        case forced
    }

    /// The sidebar's chain fold (juancode-i2hv.4, design G option 3): of `nested`
    /// (`nest`'s output) only the first two levels show; everything below a level-2
    /// row (depth 1) folds into a count on it, unless the user opened it (`expanded`)
    /// or a descendant is `forced` (waiting or failing), which opens the whole subtree.
    /// `level` is the depth whose subtrees fold: 0 under a chain row, which is itself a level.
    public static func fold<T>(_ nested: [(item: T, depth: Int)], id: (T) -> String,
                               expanded: Set<String>, level: Int = 1, forced: (T) -> Bool)
        -> (rows: [(item: T, depth: Int)], folds: [String: Fold]) {
        var rows: [(item: T, depth: Int)] = []
        var folds: [String: Fold] = [:]
        var i = 0
        while i < nested.count {
            let row = nested[i]
            rows.append(row)
            i += 1
            guard row.depth == level else { continue }
            var end = i
            while end < nested.count, nested[end].depth > level { end += 1 }
            let subtree = nested[i..<end]
            guard !subtree.isEmpty else { continue }
            let key = id(row.item)
            if subtree.contains(where: { forced($0.item) }) {
                folds[key] = .forced
            } else if expanded.contains(key) {
                folds[key] = .open(subtree.count)
            } else {
                folds[key] = .folded(subtree.count)
                i = end
                continue
            }
            rows.append(contentsOf: subtree)
            i = end
        }
        return (rows, folds)
    }

    /// Splits `nested` (`nest`'s output) into the rows that stay and the closed ones
    /// that tuck away: a row stays if it `keep`s or anything below it does, so a kept
    /// row never loses the dispatcher above it. Order and depths are unchanged.
    public static func splitClosed<T>(_ nested: [(item: T, depth: Int)], keep: (T) -> Bool)
        -> (shown: [(item: T, depth: Int)], closed: [(item: T, depth: Int)]) {
        var stays = nested.map { keep($0.item) }
        // Backwards, each kept row marks its nearest shallower row, which marks its own.
        var i = nested.count - 1
        while i > 0 {
            if stays[i], let p = nested[..<i].lastIndex(where: { $0.depth < nested[i].depth }) {
                stays[p] = true
            }
            i -= 1
        }
        var out: (shown: [(item: T, depth: Int)], closed: [(item: T, depth: Int)]) = ([], [])
        for (row, stay) in zip(nested, stays) {
            if stay { out.shown.append(row) } else { out.closed.append(row) }
        }
        return out
    }

    /// Where a project's sessions sit in the sidebar (juancode-i2hv.5, design A/D):
    /// `shown` stays in the list, `idle` and `done` fold behind "N more · idle and done".
    public struct Buckets<T> {
        public var shown: [(item: T, depth: Int)] = []
        public var idle: [(item: T, depth: Int)] = []
        public var done: [(item: T, depth: Int)] = []
        /// Idle subtrees lifted out of `idle` to fill the floor (juancode-cd1v.2, design
        /// B·2): shown after `shown`, faded, with their age.
        public var recent: [(item: T, depth: Int)] = []
        /// Nothing kept: the project folds into the "N quiet" line. The floor never
        /// counts, so a quiet project fills it only once opened.
        public var isQuiet: Bool { shown.isEmpty }
    }

    /// Splits `nested` (`nest`'s output) by whole top-level subtree, so a dispatched
    /// row never lands apart from its dispatcher: a subtree stays `shown` if any of its
    /// rows `keep`s (live, waiting, pinned, selected), folds as `done` when every row is
    /// `done` (not live and its PR merged), and as `idle` otherwise.
    public static func buckets<T>(_ nested: [(item: T, depth: Int)], keep: (T) -> Bool,
                                  done: (T) -> Bool) -> Buckets<T> {
        var out = Buckets<T>()
        var i = 0
        while i < nested.count {
            var end = i + 1
            while end < nested.count, nested[end].depth > 0 { end += 1 }
            let subtree = nested[i..<end]
            if subtree.contains(where: { keep($0.item) }) {
                out.shown += subtree
            } else if subtree.allSatisfy({ done($0.item) }) {
                out.done += subtree
            } else {
                out.idle += subtree
            }
            i = end
        }
        return out
    }

    /// `buckets`, then a floor (design B·2): while `shown` has fewer than `floor`
    /// top-level subtrees, the most recently used idle ones (by the newest `recency`
    /// in the subtree) move from `idle` to `recent`, newest first. Done subtrees never
    /// fill it, and it only adds rows: more kept subtrees than `floor` all stay.
    /// `floor` 0 is plain `buckets`.
    public static func buckets<T>(_ nested: [(item: T, depth: Int)], keep: (T) -> Bool,
                                  done: (T) -> Bool, floor: Int = 3,
                                  recency: (T) -> Int) -> Buckets<T> {
        var out: Buckets<T> = buckets(nested, keep: keep, done: done)
        let missing = floor - subtrees(out.shown).count
        guard missing > 0 else { return out }
        let idle = subtrees(out.idle)
        let newest = idle.map { $0.map { recency($0.item) }.max() ?? .min }
        // Stable: equal recency keeps list order.
        let picked = idle.indices.sorted { (newest[$0], -$0) > (newest[$1], -$1) }.prefix(missing)
        out.recent = picked.flatMap { idle[$0] }
        out.idle = idle.indices.filter { !picked.contains($0) }.flatMap { idle[$0] }
        return out
    }

    /// `nested` (`nest`'s output, or a bucket of it) with its top-level subtrees stably
    /// sorted by their lowest `rank`: inside a project, pinned (0), then live (1), then
    /// the rest (design B: "pinned, then live, then N more").
    public static func ordered<T>(_ nested: [(item: T, depth: Int)],
                                  rank: (T) -> Int) -> [(item: T, depth: Int)] {
        let trees = subtrees(nested)
        let ranks = trees.map { $0.map { rank($0.item) }.min() ?? .max }
        return trees.indices.sorted { (ranks[$0], $0) < (ranks[$1], $1) }.flatMap { trees[$0] }
    }

    /// Projects split into the ones listed and the quiet ones that fold into one
    /// "N quiet" line (design B), order kept. `quiet` is the caller's: no kept row
    /// (`Buckets.isQuiet`) and no pending create.
    public static func partitionQuiet<G>(_ groups: [G], quiet: (G) -> Bool) -> (listed: [G], quiet: [G]) {
        (groups.filter { !quiet($0) }, groups.filter(quiet))
    }

    /// Design B rule 1: a chain gets its own row only with two or more visible
    /// members; with exactly one it inlines into that member's row.
    public static func chainInlines(visibleMembers: Int) -> Bool { visibleMembers == 1 }

    private static func subtrees<T>(_ nested: [(item: T, depth: Int)]) -> [[(item: T, depth: Int)]] {
        var out: [[(item: T, depth: Int)]] = []
        for row in nested {
            if row.depth == 0 || out.isEmpty { out.append([row]) } else { out[out.count - 1].append(row) }
        }
        return out
    }
}

/// Radial placement for the chain web: roots around the centre, each node's
/// children fanned out on the next ring inside its parent's slice. Slices are
/// proportional to leaf count so a wide subtree gets room.
public enum ChainWeb {
    /// A spanning tree over `edges` (first parent wins; `dispatched` edges are taken
    /// first so the dispatch tree is the spine), then each node's centre point, in a
    /// coordinate space whose origin is the web's centre.
    public static func place(nodes: [ChainGraphNodeID], edges: [ChainGraphEdge],
                             ring: CGFloat) -> [ChainGraphNodeID: CGPoint] {
        guard !nodes.isEmpty else { return [:] }
        let known = Set(nodes)
        var parent: [ChainGraphNodeID: ChainGraphNodeID] = [:]
        func reaches(_ from: ChainGraphNodeID, _ to: ChainGraphNodeID) -> Bool {
            var cur: ChainGraphNodeID? = from
            var steps = 0
            while let c = cur, steps <= nodes.count {
                if c == to { return true }
                cur = parent[c]; steps += 1
            }
            return false
        }
        let ordered = edges.filter { $0.kind == .dispatched } + edges.filter { $0.kind != .dispatched }
        for e in ordered where e.from != e.to && known.contains(e.from) && known.contains(e.to) {
            // Skip an edge that would give a second parent or close a loop.
            if parent[e.to] == nil, !reaches(e.from, e.to) { parent[e.to] = e.from }
        }
        var children: [ChainGraphNodeID: [ChainGraphNodeID]] = [:]
        for n in nodes { if let p = parent[n] { children[p, default: []].append(n) } }
        let roots = nodes.filter { parent[$0] == nil }

        var leaves: [ChainGraphNodeID: Int] = [:]
        func count(_ n: ChainGraphNodeID) -> Int {
            let c = children[n] ?? []
            let v = c.isEmpty ? 1 : c.map(count).reduce(0, +)
            leaves[n] = v
            return v
        }
        roots.forEach { _ = count($0) }

        var out: [ChainGraphNodeID: CGPoint] = [:]
        func lay(_ n: ChainGraphNodeID, depth: Int, from a0: Double, to a1: Double) {
            let mid = (a0 + a1) / 2
            let r = CGFloat(depth) * ring
            out[n] = CGPoint(x: r * CGFloat(cos(mid)), y: r * CGFloat(sin(mid)))
            let kids = children[n] ?? []
            let total = Double(leaves[n] ?? 1)
            var a = a0
            for k in kids {
                let span = (a1 - a0) * Double(leaves[k] ?? 1) / total
                lay(k, depth: depth + 1, from: a, to: a + span)
                a += span
            }
        }
        // One root sits in the middle; several share the first ring.
        let start = -Double.pi / 2
        if roots.count == 1 {
            lay(roots[0], depth: 0, from: start, to: start + 2 * .pi)
        } else {
            let total = Double(roots.map { leaves[$0] ?? 1 }.reduce(0, +))
            var a = start
            for r in roots {
                let span = 2 * .pi * Double(leaves[r] ?? 1) / total
                lay(r, depth: 1, from: a, to: a + span)
                a += span
            }
        }
        return out
    }
}
