import Foundation

/// The collapsed sidebar's icon rail (designs/sidebar-collapsed-history-status.fig,
/// "Collapsed sidebar / A"): one tile per project with a live session, counted exactly
/// as the expanded project header counts (`SidebarProjectLayout.counts`), then the
/// projects with none.
public enum CollapsedRail {
    public struct Tile: Equatable, Sendable {
        public let project: String
        public let open: Int
        public let working: Int
        public var name: String { MapProjects.name(project) }
        public var initials: String { Self.initials(for: project) }

        /// Two letters for the tile: the first letters of the first two words of the
        /// name ("luma-core" → LC), else its first two letters ("juancode" → JU).
        public static func initials(for project: String) -> String {
            let name = MapProjects.name(project)
            let words = name.split(whereSeparator: { "-_. ".contains($0) })
            let letters = words.count > 1 ? words.prefix(2).compactMap(\.first).map(String.init).joined()
                                          : String(name.prefix(2))
            return letters.uppercased()
        }
    }

    public struct Layout: Equatable, Sendable {
        public var tiles: [Tile] = []
        /// Projects with no live session, in the same order.
        public var inactive: [Tile] = []
        public var open: Int { tiles.reduce(0) { $0 + $1.open } }
        public var working: Int { tiles.reduce(0) { $0 + $1.working } }
    }

    /// `sessions` are the sidebar's visible sessions as (project key, live, busy).
    /// A key under another listed project (`juancode/apps/native`) joins it, as the
    /// sidebar does; tiles keep the sidebar's order: `order` first, then by path.
    public static func layout(_ sessions: [(project: String, live: Bool, busy: Bool)],
                              order: [String]) -> Layout {
        var byProject: [String: (open: Int, working: Int)] = [:]
        for s in sessions {
            var acc = byProject[s.project] ?? (0, 0)
            if s.live { acc.open += 1; if s.busy { acc.working += 1 } }
            byProject[s.project] = acc
        }
        for key in Array(byProject.keys) {
            guard let owner = byProject.keys.filter({ key.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }),
                  let moved = byProject.removeValue(forKey: key) else { continue }
            byProject[owner, default: (0, 0)].open += moved.open
            byProject[owner, default: (0, 0)].working += moved.working
        }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let tiles = byProject
            .map { Tile(project: $0.key, open: $0.value.open, working: $0.value.working) }
            .sorted { a, b in
                switch (rank[a.project], rank[b.project]) {
                case let (x?, y?): return x < y
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return a.project.localizedCompare(b.project) == .orderedAscending
                }
            }
        return Layout(tiles: tiles.filter { $0.open > 0 }, inactive: tiles.filter { $0.open == 0 })
    }
}
