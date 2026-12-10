import Foundation

/// What one project shows in the redesigned sidebar (juancode-v68m, frame
/// "Projects · proposed"): chain cards first, then loose sessions, then "N more",
/// which pages loose sessions only and never hides a chain member.
public enum SidebarProjectLayout {
    public struct Chain<T> {
        public var slug: String
        /// Members, each followed by what it dispatched (`DispatchTree.nest`).
        public var members: [(item: T, depth: Int)]
        /// A member's pty is running. A chain without one shows collapsed.
        public var hasLive: Bool
    }

    public struct Body<T> {
        public var chains: [Chain<T>] = []
        /// Loose rows listed under "SESSIONS · N": kept ones, then the recent floor.
        public var loose: [(item: T, depth: Int)] = []
        /// Loose idle and done rows behind "N more".
        public var more: [(item: T, depth: Int)] = []
        /// The N in "SESSIONS · N": every loose session, listed or behind "N more".
        public var sessionsCount: Int { loose.count + more.count }
    }

    /// Lays out one project's sessions. `items` come in list order (pinned first);
    /// `chain` is the chain a session is a member of, `chainEnded` says that chain is
    /// closed or has every ticket done. A chain gets a card unless it is finished
    /// (owner decision 2026-12-10): ended with no live member. A finished chain's
    /// members are plain loose sessions. A session a chain member dispatched sits under
    /// it in the card; `keep`/`done`/`floor`/`recency` page the loose ones as
    /// `DispatchTree.buckets` does.
    public static func body<T>(_ items: [T], id: (T) -> String, parent: (T) -> String?,
                               chain: (T) -> String?, chainEnded: (String) -> Bool,
                               live: (T) -> Bool, keep: (T) -> Bool, done: (T) -> Bool,
                               floor: Int = 3, recency: (T) -> Int) -> Body<T> {
        var liveChains = Set<String>()
        for item in items where live(item) { if let slug = chain(item) { liveChains.insert(slug) } }
        func listed(_ item: T) -> String? {
            guard let slug = chain(item), liveChains.contains(slug) || !chainEnded(slug) else { return nil }
            return slug
        }
        // Each row's card: its own, else its dispatcher's (cycle-safe), else none.
        let byId = Dictionary(items.map { (id($0), $0) }, uniquingKeysWith: { a, _ in a })
        func card(_ item: T) -> String? {
            var cur: T? = item
            var seen = Set<String>()
            while let c = cur, seen.insert(id(c)).inserted {
                if let slug = listed(c) { return slug }
                cur = parent(c).flatMap { byId[$0] }
            }
            return nil
        }
        var order: [String] = []
        var rows: [String: [T]] = [:]
        var loose: [T] = []
        for item in items {
            guard let slug = card(item) else { loose.append(item); continue }
            if rows[slug] == nil { order.append(slug) }
            rows[slug, default: []].append(item)
        }
        var out = Body<T>()
        let chains = order.map { slug in
            Chain(slug: slug, members: DispatchTree.nest(rows[slug]!, id: id, parent: parent),
                  hasLive: rows[slug]!.contains(where: live))
        }
        let newest = order.map { rows[$0]!.map(recency).max() ?? .min }
        // Live first, then newest member; stable.
        out.chains = chains.indices.sorted {
            (chains[$0].hasLive ? 1 : 0, newest[$0], -$0) > (chains[$1].hasLive ? 1 : 0, newest[$1], -$1)
        }.map { chains[$0] }
        let b = DispatchTree.buckets(DispatchTree.nest(loose, id: id, parent: parent),
                                     keep: keep, done: done, floor: floor, recency: recency)
        out.loose = b.shown + b.recent
        out.more = b.idle + b.done
        return out
    }

    /// The project header's two numbers, chain members included: open (pty running)
    /// and working right now (open and busy).
    public static func counts<T>(_ items: [T], live: (T) -> Bool, busy: (T) -> Bool)
        -> (open: Int, working: Int) {
        items.reduce(into: (open: 0, working: 0)) { acc, item in
            guard live(item) else { return }
            acc.open += 1
            if busy(item) { acc.working += 1 }
        }
    }

    /// Projects with something open (a live session or a pending create) first, then
    /// the idle ones, collapsed and dim in the same list. Each band keeps input order.
    public static func partitionIdle<G>(_ groups: [G], isOpen: (G) -> Bool) -> (active: [G], idle: [G]) {
        (groups.filter(isOpen), groups.filter { !isOpen($0) })
    }
}
