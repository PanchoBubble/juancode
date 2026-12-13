import Foundation

/// The sidebar's project filter on the Agents at work map (juancode-l4im.27, frame 'Overview'):
/// which project each of the map's top-level groups belongs to. A group is a root chain or an
/// unchained pebble, in the map's order (`chains` then `unchained`, as the layout tree has them),
/// and it shows or hides whole: filtering never splits a chain or moves a seat.
public enum MapProjects {
    public struct Group: Equatable, Sendable {
        /// The group's project (a repo root); nil when none of its sessions has one.
        public var project: String?
        /// Every pebble in the group, nested chains included.
        public var sessions: [String]
    }

    /// One entry per top-level group. A chain belongs to its lead's project (the first session
    /// it lists), falling back to the first member that has one.
    public static func groups(_ map: AgentMap, projectOf: (String) -> String?) -> [Group] {
        func ids(_ s: MapSession) -> [String] { [s.id] + s.children.flatMap(ids) + s.subchains.flatMap(ids) }
        func ids(_ c: MapChain) -> [String] { c.roots.flatMap(ids) + c.subchains.flatMap(ids) }
        let members = map.chains.map(ids) + map.unchained.map(ids)
        return members.map { m in Group(project: m.lazy.compactMap(projectOf).first, sessions: m) }
    }

    /// Each project with at least one pebble on the map and how many, by name.
    public static func counts(_ groups: [Group]) -> [(project: String, count: Int)] {
        var out: [String: Int] = [:]
        for g in groups { if let p = g.project { out[p, default: 0] += g.sessions.count } }
        return out.map { (project: $0.key, count: $0.value) }
            .sorted { (name($0.project).lowercased(), $0.project) < (name($1.project).lowercased(), $1.project) }
    }

    /// The pebbles `project` hides: every session in another project's group (or one with none).
    public static func hidden(_ groups: [Group], showing project: String?) -> Set<String> {
        guard let project else { return [] }
        return Set(groups.filter { $0.project != project }.flatMap(\.sessions))
    }

    /// The map as `project` shows it (juancode-l4im.52): only that project's groups, so the
    /// header and the state tally count what is drawn. `groups` is `groups(map)`; nil is the whole map.
    public static func showing(_ map: AgentMap, groups: [Group], project: String?) -> AgentMap {
        guard let project, groups.count == map.chains.count + map.unchained.count else { return map }
        var out = map
        out.chains = zip(map.chains, groups).filter { $1.project == project }.map(\.0)
        out.unchained = zip(map.unchained, groups.dropFirst(map.chains.count)).filter { $1.project == project }.map(\.0)
        return out
    }

    /// Which project each pebble belongs to, for attribution on the canvas (juancode-l4im.60):
    /// its top-level group's, so a whole chain reads as one project. Empty when the map holds
    /// at most one project, where saying it on every group would only be clutter.
    public static func attribution(_ groups: [Group]) -> [String: String] {
        guard Set(groups.compactMap(\.project)).count > 1 else { return [:] }
        var out: [String: String] = [:]
        for g in groups { if let p = g.project { for s in g.sessions { out[s] = p } } }
        return out
    }

    /// A project's accent hue in 0..<1, stable across launches (FNV-1a over its name, not
    /// `hashValue`, which is seeded per process), so the canvas and the sidebar agree.
    public static func hue(_ project: String) -> Double {
        var h: UInt32 = 2_166_136_261
        for b in name(project).utf8 { h = (h ^ UInt32(b)) &* 16_777_619 }
        return Double(h % 360) / 360
    }

    public static func name(_ project: String) -> String {
        let last = (project as NSString).lastPathComponent
        return last.isEmpty ? project : last
    }
}
